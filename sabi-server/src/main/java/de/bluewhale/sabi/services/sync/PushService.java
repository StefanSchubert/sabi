/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.model.sync.SyncConflictClass;
import de.bluewhale.sabi.model.sync.SyncConflictTo;
import de.bluewhale.sabi.model.sync.SyncOp;
import de.bluewhale.sabi.model.sync.SyncPushItemTo;
import de.bluewhale.sabi.model.sync.SyncPushRequestTo;
import de.bluewhale.sabi.model.sync.SyncPushResponseTo;
import de.bluewhale.sabi.model.sync.SyncPushResultTo;
import de.bluewhale.sabi.model.sync.SyncPushStatus;
import de.bluewhale.sabi.persistence.model.SyncChangeLogEntity;
import de.bluewhale.sabi.persistence.model.SyncDeviceLinkEntity;
import de.bluewhale.sabi.persistence.model.SyncIdempotencyEntity;
import de.bluewhale.sabi.persistence.model.SyncTombstoneEntity;
import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.repositories.SyncChangeLogRepository;
import de.bluewhale.sabi.persistence.repositories.SyncDeviceLinkRepository;
import de.bluewhale.sabi.persistence.repositories.SyncIdempotencyRepository;
import de.bluewhale.sabi.persistence.repositories.SyncTombstoneRepository;
import de.bluewhale.sabi.persistence.repositories.UserRepository;
import lombok.extern.slf4j.Slf4j;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.http.HttpStatus;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.List;
import java.util.Objects;

/**
 * Server side of the sync push API (spec 008-native-ios-client, T053/T054,
 * contracts/sync-protocol.md §3.3/§4). Classifies each pushed outbox item
 * against the owning user's change stream:
 *
 * <ul>
 *   <li><b>accepted</b> — the change is applied: a {@code sync_change_log} row with
 *       {@code revision = max(revision) + 1} (0 if none), and for deletes a
 *       {@code sync_tombstone} row. The per-item result is stored in
 *       {@code sync_idempotency} for replay (FR-019/FR-029).</li>
 *   <li><b>conflict</b> — no state change: {@code C2} (concurrent modification,
 *       server's current document attached) or {@code C3} (delete vs. edit,
 *       tombstone metadata or the live document attached).</li>
 *   <li><b>rejected</b> — no state change: {@code SYNC_UNKNOWN_ENTITY},
 *       {@code SYNC_BASE_REVISION_IN_FUTURE}, {@code SYNC_INVALID_BASE_REVISION},
 *       {@code SYNC_IDEMPOTENCY_MISMATCH}.</li>
 * </ul>
 *
 * <p>Idempotency (FR-019/FR-029): a re-sent {@code (idempotencyKey, user)} replays the
 * stored result without re-applying; a key reused with a DIFFERENT payload is rejected
 * with {@code SYNC_IDEMPOTENCY_MISMATCH} (the stored result stays intact).
 *
 * <p>Transaction semantics: the whole batch runs in ONE transaction (REQUIRED) — a
 * failed batch leaves no partial change-log rows and no partial idempotency state.
 *
 * <p>Multi-tenancy (FR-049): the acting user is always the JWT principal; every lookup
 * is filtered by the resolved user id, so other users' state is invisible. Logs are
 * PII-free (FR-051): only the resolved user id, never the email.
 */
@Slf4j
@Service
public class PushService {

    /** Contract limit: max items per push request (contracts/sync-api.md §8). */
    static final int MAX_BATCH_SIZE = 200;

    private static final JsonMapper JSON = new JsonMapper();

    private final UserRepository userRepository;
    private final SyncChangeLogRepository changeLogRepository;
    private final SyncTombstoneRepository tombstoneRepository;
    private final SyncIdempotencyRepository idempotencyRepository;
    private final SyncDeviceLinkRepository deviceLinkRepository;
    private final ChangeLogWriter changeLogWriter;
    private final SyncDomainApplier domainApplier;

    /** Tombstone retention in days (R6, default 180); the purge is ack-gated. */
    @Value("${sabi.sync.tombstone.retention-days:180}")
    private int tombstoneRetentionDays;

    public PushService(UserRepository userRepository,
                       SyncChangeLogRepository changeLogRepository,
                       SyncTombstoneRepository tombstoneRepository,
                       SyncIdempotencyRepository idempotencyRepository,
                       SyncDeviceLinkRepository deviceLinkRepository,
                       ChangeLogWriter changeLogWriter,
                       SyncDomainApplier domainApplier) {
        this.userRepository = userRepository;
        this.changeLogRepository = changeLogRepository;
        this.tombstoneRepository = tombstoneRepository;
        this.idempotencyRepository = idempotencyRepository;
        this.deviceLinkRepository = deviceLinkRepository;
        this.changeLogWriter = changeLogWriter;
        this.domainApplier = domainApplier;
    }

    /**
     * Processes one push batch for the acting user.
     *
     * @param userEmail the JWT principal's email (FR-049) — the only identity honored
     * @param request   the batch (deviceId + ≤ {@value MAX_BATCH_SIZE} items)
     * @return per-item results in batch order + the highest change-sequence emitted
     *         by this push (0 when nothing was accepted)
     * @throws SyncApiException {@code SYNC_BATCH_TOO_LARGE} (400) for oversized batches,
     *                           {@code SYNC_EMPTY_BATCH} (400) for an empty batch,
     *                           {@code SYNC_UNKNOWN_USER} (403) when the principal is not a user
     */
    @Transactional
    public SyncPushResponseTo push(String userEmail, SyncPushRequestTo request) {
        if (request.getBatch() == null || request.getBatch().isEmpty()) {
            throw new SyncApiException(HttpStatus.BAD_REQUEST, "SYNC_EMPTY_BATCH",
                    "batch must not be empty");
        }
        if (request.getBatch().size() > MAX_BATCH_SIZE) {
            throw new SyncApiException(HttpStatus.BAD_REQUEST, "SYNC_BATCH_TOO_LARGE",
                    "batch size must not exceed " + MAX_BATCH_SIZE);
        }

        UserEntity user = userRepository.getByEmail(userEmail);
        if (user == null) {
            // PII-free: the email is never logged (FR-051).
            throw new SyncApiException(HttpStatus.FORBIDDEN, "SYNC_UNKNOWN_USER",
                    "Unknown user");
        }

        List<SyncPushResultTo> results = new ArrayList<>(request.getBatch().size());
        long cursor = 0;
        boolean anyAccepted = false;
        for (SyncPushItemTo item : request.getBatch()) {
            SyncPushResultTo result = processItem(user, item);
            results.add(result);
            if (result.getSeq() != null && result.getSeq() > cursor) {
                cursor = result.getSeq();
            }
            if (result.getStatus() == SyncPushStatus.ACCEPTED) {
                anyAccepted = true;
            }
        }

        if (anyAccepted) {
            // US5 status surface (FR-038): a round that applied at least one change is a
            // successful sync for this device. Rejected/conflict-only batches must NOT
            // move the stamp (US5 AS3: a failed run is not a successful sync).
            stampSuccessfulSync(user.getId(), request.getDeviceId());
        }

        log.debug("Push processed: user_id={}, items={}, cursor={}",
                user.getId(), results.size(), cursor);

        SyncPushResponseTo response = new SyncPushResponseTo();
        response.setResults(results);
        response.setCursor(cursor);
        return response;
    }

    /** Classifies one item (idempotency replay first, then op-specific rules). */
    private SyncPushResultTo processItem(UserEntity user, SyncPushItemTo item) {
        // FR-019/FR-029: a re-sent (key, user) replays the stored result — no re-apply.
        SyncIdempotencyEntity stored = idempotencyRepository
                .findByIdempotencyKeyAndUserId(item.getIdempotencyKey(), user.getId())
                .orElse(null);
        if (stored != null) {
            if (!Objects.equals(stored.getRequestHash(), requestHash(item))) {
                log.warn("Idempotency key reused with a different payload: user_id={}, key={}",
                        user.getId(), item.getIdempotencyKey());
                return rejected(item, "SYNC_IDEMPOTENCY_MISMATCH",
                        "Idempotency key was already used with a different payload");
            }
            return JSON.readValue(stored.getResult(), SyncPushResultTo.class);
        }

        int current = maxRevision(user.getId(), item.getCategory(), item.getEntityUuid());
        SyncTombstoneEntity tombstone = tombstoneRepository
                .findByUserIdAndEntityTypeAndEntityUuid(
                        user.getId(), item.getCategory(), item.getEntityUuid())
                .orElse(null);

        SyncPushResultTo result = switch (item.getOp()) {
            case CREATE -> processCreate(user, item, current, tombstone);
            case UPDATE -> processUpdate(user, item, current, tombstone);
            case DELETE -> processDelete(user, item, current, tombstone);
        };

        if (result.getStatus() == SyncPushStatus.ACCEPTED) {
            // Materialize the accepted change into the domain tables (legacy webclient
            // projection, US3 round-trip). The applier suppresses the T096 change-log
            // observer while writing — this push already recorded its own change.
            domainApplier.apply(user, item);
        }
        return result;
    }

    /**
     * create: baseRevision must be 0 (SYNC_INVALID_BASE_REVISION); an existing live
     * entity is C2, an existing tombstone is C3 (delete vs. edit); otherwise the first
     * change of the entity (revision 1).
     */
    private SyncPushResultTo processCreate(UserEntity user, SyncPushItemTo item, int current,
                                           SyncTombstoneEntity tombstone) {
        if (item.getBaseRevision() != 0) {
            return rejected(item, "SYNC_INVALID_BASE_REVISION",
                    "create requires baseRevision 0");
        }
        if (tombstone != null) {
            // The entity was deleted on the server — a create against it is delete-vs-edit.
            return conflict(item, SyncConflictClass.C3, current, null, tombstoneMetadata(tombstone));
        }
        if (current > 0) {
            // The entity already exists on the server — concurrent creation.
            return conflict(item, SyncConflictClass.C2, current, latestPayload(user, item), null);
        }
        if (item.getPayload() == null) {
            return rejected(item, "SYNC_INVALID_PAYLOAD", "create requires a payload");
        }
        long seq = changeLogWriter.recordChange(user, item.getCategory(), item.getEntityUuid(),
                SyncOp.CREATE, 1, payloadJson(item));
        return acceptedAndStored(user, item, 1, seq);
    }

    /**
     * update: unknown entity → SYNC_UNKNOWN_ENTITY; baseRevision ahead of the server →
     * SYNC_BASE_REVISION_IN_FUTURE; tombstone with a MATCHING baseRevision → explicit
     * resurrection (the client resolved delete-vs-edit with keep_local and re-pushes its
     * document based on the deletion — the tombstone is removed and the change accepted
     * at revision N+1); tombstone with an older baseRevision → C3 (serverTombstone, the
     * delete lost the race); baseRevision behind the live revision → C2 (server document);
     * otherwise applied at revision N+1.
     */
    private SyncPushResultTo processUpdate(UserEntity user, SyncPushItemTo item, int current,
                                           SyncTombstoneEntity tombstone) {
        if (current == 0 && tombstone == null) {
            return rejected(item, "SYNC_UNKNOWN_ENTITY", "entity is unknown to the server");
        }
        if (item.getBaseRevision() > current) {
            return rejected(item, "SYNC_BASE_REVISION_IN_FUTURE",
                    "baseRevision is ahead of the server revision");
        }
        if (tombstone != null) {
            if (item.getBaseRevision() == current) {
                // Explicit resurrection (US3 Scenario 5): the client saw the deletion and
                // deliberately re-pushes its document based on the tombstone revision.
                // Remove the tombstone and accept at N+1; SyncDomainApplier re-materializes
                // the domain row (upsert) in processItem. baseRevision < current below
                // stays C3 — that client never saw the deletion (delete lost the race).
                if (item.getPayload() == null) {
                    return rejected(item, "SYNC_INVALID_PAYLOAD", "update requires a payload");
                }
                tombstoneRepository.delete(tombstone);
                int next = current + 1;
                long seq = changeLogWriter.recordChange(user, item.getCategory(), item.getEntityUuid(),
                        SyncOp.UPDATE, next, payloadJson(item));
                return acceptedAndStored(user, item, next, seq);
            }
            // Editing an entity that was deleted on the server — delete-vs-edit.
            return conflict(item, SyncConflictClass.C3, current, null, tombstoneMetadata(tombstone));
        }
        if (item.getBaseRevision() < current) {
            // Someone else changed the entity after the client's base revision.
            return conflict(item, SyncConflictClass.C2, current, latestPayload(user, item), null);
        }
        if (item.getPayload() == null) {
            return rejected(item, "SYNC_INVALID_PAYLOAD", "update requires a payload");
        }
        int next = current + 1;
        long seq = changeLogWriter.recordChange(user, item.getCategory(), item.getEntityUuid(),
                SyncOp.UPDATE, next, payloadJson(item));
        return acceptedAndStored(user, item, next, seq);
    }

    /**
     * delete: unknown entity → SYNC_UNKNOWN_ENTITY; baseRevision ahead → 
     * SYNC_BASE_REVISION_IN_FUTURE; already tombstoned → idempotent no-op (ACCEPTED,
     * no new change); baseRevision behind the live revision → C3 (the live document is
     * attached, NO tombstone written — the delete lost the race); otherwise applied at
     * revision N+1 + tombstone row.
     */
    private SyncPushResultTo processDelete(UserEntity user, SyncPushItemTo item, int current,
                                           SyncTombstoneEntity tombstone) {
        if (current == 0 && tombstone == null) {
            return rejected(item, "SYNC_UNKNOWN_ENTITY", "entity is unknown to the server");
        }
        if (item.getBaseRevision() > current) {
            return rejected(item, "SYNC_BASE_REVISION_IN_FUTURE",
                    "baseRevision is ahead of the server revision");
        }
        if (tombstone != null) {
            // Already deleted on the server — idempotent no-op, nothing re-recorded.
            SyncPushResultTo result = new SyncPushResultTo();
            result.setIdempotencyKey(item.getIdempotencyKey());
            result.setStatus(SyncPushStatus.ACCEPTED);
            result.setServerRevision((long) current);
            return result;
        }
        if (item.getBaseRevision() < current) {
            // Someone else edited the entity after the client's base revision —
            // delete-vs-edit; the conflicting live document is attached for resolution.
            return conflict(item, SyncConflictClass.C3, current, latestPayload(user, item), null);
        }
        int next = current + 1;
        long seq = changeLogWriter.recordChange(user, item.getCategory(), item.getEntityUuid(),
                SyncOp.DELETE, next, null);
        writeTombstone(user, item);
        return acceptedAndStored(user, item, next, seq);
    }

    /** Accepted result + stored idempotency row (replay without re-applying, FR-029). */
    private SyncPushResultTo acceptedAndStored(UserEntity user, SyncPushItemTo item,
                                               int revision, long seq) {
        SyncPushResultTo result = new SyncPushResultTo();
        result.setIdempotencyKey(item.getIdempotencyKey());
        result.setStatus(SyncPushStatus.ACCEPTED);
        result.setServerRevision((long) revision);
        result.setSeq(seq);

        SyncIdempotencyEntity row = new SyncIdempotencyEntity();
        row.setIdempotencyKey(item.getIdempotencyKey());
        row.setUserId(user.getId());
        row.setRequestHash(requestHash(item));
        row.setResult(JSON.writeValueAsString(result));
        row.setCreatedAt(LocalDateTime.now());
        idempotencyRepository.saveAndFlush(row);

        return result;
    }

    /** Conflict result (no state change): C2 carries the server document, C3 the tombstone. */
    private SyncPushResultTo conflict(SyncPushItemTo item, SyncConflictClass cls, int serverRevision,
                                      JsonNode serverPayload, JsonNode serverTombstone) {
        SyncPushResultTo result = new SyncPushResultTo();
        result.setIdempotencyKey(item.getIdempotencyKey());
        result.setStatus(SyncPushStatus.CONFLICT);

        SyncConflictTo conflict = new SyncConflictTo();
        conflict.setConflictClass(cls);
        conflict.setServerRevision(serverRevision);
        conflict.setServerPayload(serverPayload);
        conflict.setServerTombstone(serverTombstone);
        result.setConflict(conflict);

        return result;
    }

    /** Rejection result (no state change): machine-readable code + PII-free detail. */
    private SyncPushResultTo rejected(SyncPushItemTo item, String code, String detail) {
        SyncPushResultTo result = new SyncPushResultTo();
        result.setIdempotencyKey(item.getIdempotencyKey());
        result.setStatus(SyncPushStatus.REJECTED);
        result.setCode(code);
        result.setDetail(detail);
        return result;
    }

    /** Writes the tombstone of an accepted delete (retention: deleted_at + retention). */
    private void writeTombstone(UserEntity user, SyncPushItemTo item) {
        SyncTombstoneEntity tombstone = new SyncTombstoneEntity();
        tombstone.setUserId(user.getId());
        tombstone.setEntityType(item.getCategory());
        tombstone.setEntityUuid(item.getEntityUuid());
        LocalDateTime now = LocalDateTime.now();
        tombstone.setDeletedAt(now);
        tombstone.setExpiresAt(now.plusDays(tombstoneRetentionDays));
        tombstoneRepository.saveAndFlush(tombstone);
    }

    /** Tombstone metadata attached to C3 results (what the iOS client stores verbatim). */
    private JsonNode tombstoneMetadata(SyncTombstoneEntity tombstone) {
        return JSON.createObjectNode()
                .put("deletedAt", tombstone.getDeletedAt().toString())
                .put("revision", maxRevision(tombstone.getUserId(), tombstone.getEntityType(),
                        tombstone.getEntityUuid()));
    }

    /** The server's current document of the entity (payload of its newest change row). */
    private JsonNode latestPayload(UserEntity user, SyncPushItemTo item) {
        SyncChangeLogEntity latest = changeLogRepository
                .findFirstByUserIdAndEntityTypeAndEntityUuidOrderByRevisionDescIdDesc(
                        user.getId(), item.getCategory(), item.getEntityUuid());
        if (latest == null || latest.getPayload() == null) {
            return null;
        }
        return JSON.readTree(latest.getPayload());
    }

    /** Current server revision of the entity (0 when it has no change yet). */
    private int maxRevision(Long userId, String entityType, String entityUuid) {
        Integer max = changeLogRepository.findMaxRevision(userId, entityType, entityUuid);
        return max == null ? 0 : max;
    }

    /**
     * Stamps the device link with the successful-sync time (US5, FR-038). Upserts the
     * link on the composite PK — a device that never negotiated a session still gets a
     * row (the FK to users keeps it account-scoped). The negotiated protocol version is
     * untouched here: only the session knows it.
     */
    private void stampSuccessfulSync(Long userId, String deviceId) {
        LocalDateTime now = LocalDateTime.now();
        SyncDeviceLinkEntity link = deviceLinkRepository.findByUserIdAndDeviceId(userId, deviceId)
                .orElseGet(() -> {
                    SyncDeviceLinkEntity fresh = new SyncDeviceLinkEntity();
                    fresh.setUserId(userId);
                    fresh.setDeviceId(deviceId);
                    return fresh;
                });
        link.setLastSeenAt(now);
        link.setLastSuccessfulSync(now);
        deviceLinkRepository.save(link);
    }

    /** Opaque payload document as stored JSON (null for deletes). */
    private static String payloadJson(SyncPushItemTo item) {
        return item.getPayload() == null ? null : item.getPayload().toString();
    }

    /**
     * SHA-256 of the normalized item (category, op, entityUuid, baseRevision, payload) —
     * detects key reuse with a different payload (SYNC_IDEMPOTENCY_MISMATCH). A re-sent
     * item parses to the same canonical JSON, so its hash matches the stored one.
     */
    private static String requestHash(SyncPushItemTo item) {
        String canonical = String.join("|",
                item.getCategory() == null ? "" : item.getCategory(),
                item.getOp() == null ? "" : item.getOp().toValue(),
                item.getEntityUuid() == null ? "" : item.getEntityUuid(),
                String.valueOf(item.getBaseRevision()),
                item.getPayload() == null ? "" : item.getPayload().toString());
        try {
            MessageDigest digest = MessageDigest.getInstance("SHA-256");
            byte[] hash = digest.digest(canonical.getBytes(StandardCharsets.UTF_8));
            StringBuilder sb = new StringBuilder(hash.length * 2);
            for (byte b : hash) {
                sb.append(Character.forDigit((b >> 4) & 0xF, 16));
                sb.append(Character.forDigit(b & 0xF, 16));
            }
            return sb.toString();
        } catch (NoSuchAlgorithmException e) {
            // SHA-256 is mandated by the JCA — unreachable on any supported runtime.
            throw new IllegalStateException("SHA-256 not available", e);
        }
    }

}
