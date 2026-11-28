/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.model.sync.SyncMergeCandidateTo;
import de.bluewhale.sabi.model.sync.SyncMergeCandidatesRequestTo;
import de.bluewhale.sabi.model.sync.SyncMergeCandidatesResponseTo;
import de.bluewhale.sabi.model.sync.SyncMergeDecision;
import de.bluewhale.sabi.model.sync.SyncMergeResolutionResultTo;
import de.bluewhale.sabi.model.sync.SyncMergeResolutionTo;
import de.bluewhale.sabi.model.sync.SyncMergeResolveRequestTo;
import de.bluewhale.sabi.model.sync.SyncMergeResolveResponseTo;
import de.bluewhale.sabi.model.sync.SyncOp;
import de.bluewhale.sabi.model.sync.SyncPushItemTo;
import de.bluewhale.sabi.persistence.model.SyncChangeLogEntity;
import de.bluewhale.sabi.persistence.model.SyncDeviceLinkEntity;
import de.bluewhale.sabi.persistence.model.SyncTombstoneEntity;
import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.repositories.SyncChangeLogRepository;
import de.bluewhale.sabi.persistence.repositories.SyncDeviceLinkRepository;
import de.bluewhale.sabi.persistence.repositories.SyncTombstoneRepository;
import de.bluewhale.sabi.persistence.repositories.UserRepository;
import lombok.extern.slf4j.Slf4j;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.http.HttpStatus;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Optional;

/**
 * Server side of the account-linking merge review (spec 008-native-ios-client,
 * US4 / T069–T070, contracts/sync-api.md §merge).
 *
 * <p>When a local-first client links an account, the server may already hold entities
 * from a previous session. {@link #candidates(String, SyncMergeCandidatesRequestTo)}
 * groups the user's LIVE entities (newest change-log row per {@code entity_uuid},
 * tombstones excluded) by deterministic similarity keys and reports every group with
 * more than one member as a candidate pair — <b>detection only</b>: the server never
 * merges automatically (FR-034/FR-035). The client presents both versions, the user
 * decides, and {@link #resolve(String, SyncMergeResolveRequestTo)} applies each decision:
 *
 * <ul>
 *   <li>{@code keep_local} — the server-side copy becomes a tombstone;</li>
 *   <li>{@code keep_remote} — the local-side copy becomes a tombstone;</li>
 *   <li>{@code keep_both} — no-op, both records stay live (C1 additive semantics);</li>
 *   <li>{@code merge_fields} — the surviving record (the LOCAL uuid, one stable identity
 *       on both clients) receives an update change with the field-level merge
 *       (field → {@code local}/{@code remote} side selector; unlisted fields keep the
 *       local value), and the server copy is tombstoned.</li>
 * </ul>
 *
 * <p>Labeling: the entity with the LOWER first change-sequence existed longer and is
 * reported as {@code serverEntityUuid}; the newer one as {@code localEntityUuid}. The
 * client resolves which side is its own from the UUIDs it knows locally.
 *
 * <p>Multi-tenancy (FR-049): the acting user is always the JWT principal; every lookup
 * is filtered by the resolved user id. The acting device's link row is ensured on first
 * contact ({@link #ensureDeviceLink}) — a missing {@code deviceId} is 403
 * {@code SYNC_UNKNOWN_DEVICE}. Logs and details are PII-free (FR-051).
 *
 * <p>Transaction semantics: {@code resolve} runs in ONE transaction — a failed
 * per-resolution validation (non-live entity, bad field selector) is reported via the
 * {@code applied} flag without rolling back the other resolutions.
 */
@Slf4j
@Service
public class MergeService {

    private static final JsonMapper JSON = new JsonMapper();

    /** Wire labels for the deterministic similarity keys (contracts/sync-api.md §merge). */
    private static final String SIM_TANK_NAME = "tankName";
    private static final String SIM_SPECIES_TANK = "species+tankName";
    private static final String SIM_CATALOGUE_TANK = "catalogueRef+tankName";
    private static final String SIM_MEASUREMENT_FINGERPRINT = "measurementFingerprint";

    /** A live entity as seen through its newest change-log row. */
    private record LiveEntity(String entityType, String entityUuid, Long firstSeq,
                              SyncOp op, String payloadJson, JsonNode payload) {
    }

    private final UserRepository userRepository;
    private final SyncDeviceLinkRepository deviceLinkRepository;
    private final SyncChangeLogRepository changeLogRepository;
    private final SyncTombstoneRepository tombstoneRepository;
    private final ChangeLogWriter changeLogWriter;
    private final SyncDomainApplier domainApplier;

    /** Tombstone retention in days (R6, default 180); the purge is ack-gated. */
    @Value("${sabi.sync.tombstone.retention-days:180}")
    private int tombstoneRetentionDays;

    public MergeService(UserRepository userRepository,
                        SyncDeviceLinkRepository deviceLinkRepository,
                        SyncChangeLogRepository changeLogRepository,
                        SyncTombstoneRepository tombstoneRepository,
                        ChangeLogWriter changeLogWriter,
                        SyncDomainApplier domainApplier) {
        this.userRepository = userRepository;
        this.deviceLinkRepository = deviceLinkRepository;
        this.changeLogRepository = changeLogRepository;
        this.tombstoneRepository = tombstoneRepository;
        this.changeLogWriter = changeLogWriter;
        this.domainApplier = domainApplier;
    }

    /**
     * Detects suspected duplicates among the user's live entities (US4, T069).
     * No change-log rows are written (FR-035 — the user decides); the only write is
     * the device-link upsert ({@link #ensureDeviceLink}), which makes the merge review
     * self-sufficient on a fresh store. Writable transaction for that reason.
     *
     * @throws SyncApiException {@code SYNC_UNKNOWN_USER} (403) / {@code SYNC_UNKNOWN_DEVICE} (403)
     */
    @Transactional
    public SyncMergeCandidatesResponseTo candidates(String userEmail, SyncMergeCandidatesRequestTo request) {
        UserEntity user = resolveUserOrThrow(userEmail);
        ensureDeviceLink(user, request.getDeviceId());

        List<SyncMergeCandidateTo> candidates = detect(user);
        log.info("Merge candidates for user_id={}: {}", user.getId(), candidates.size());

        SyncMergeCandidatesResponseTo response = new SyncMergeCandidatesResponseTo();
        response.setCandidates(candidates);
        return response;
    }

    /**
     * Applies the user's merge decisions (US4, T070). Each resolution is applied
     * independently in request order — a failed one (non-live entity, invalid field
     * selector) is reported via its {@code applied} flag and leaves no partial state.
     * The device link stays in {@code pending_merge}; the client activates it after a
     * successful resolve. The response carries the number of conflicts still open after
     * this round (re-run of the detection on the updated change stream).
     *
     * @throws SyncApiException {@code SYNC_UNKNOWN_USER} (403) / {@code SYNC_UNKNOWN_DEVICE} (403)
     */
    @Transactional
    public SyncMergeResolveResponseTo resolve(String userEmail, SyncMergeResolveRequestTo request) {
        UserEntity user = resolveUserOrThrow(userEmail);
        ensureDeviceLink(user, request.getDeviceId());

        List<SyncMergeResolutionResultTo> results = new ArrayList<>();
        if (request.getResolutions() != null) {
            for (SyncMergeResolutionTo resolution : request.getResolutions()) {
                results.add(applyResolution(user, resolution));
            }
        }

        long openConflicts = detect(user).size();
        log.info("Merge resolve for user_id={}: {} resolutions, {} open conflicts",
                user.getId(), results.size(), openConflicts);

        SyncMergeResolveResponseTo response = new SyncMergeResolveResponseTo();
        response.setResults(results);
        response.setOpenConflicts(openConflicts);
        return response;
    }

    // ------------------------------------------------------------------ apply

    private SyncMergeResolutionResultTo applyResolution(UserEntity user, SyncMergeResolutionTo resolution) {
        String localUuid = resolution.getLocalEntityUuid();
        String serverUuid = resolution.getServerEntityUuid();
        SyncMergeDecision decision = resolution.getDecision();

        Optional<LiveEntity> localOpt = findLive(user, localUuid);
        Optional<LiveEntity> serverOpt = findLive(user, serverUuid);
        if (localOpt.isEmpty() || serverOpt.isEmpty()) {
            // PII-free: no UUIDs in the log (FR-051).
            log.warn("Merge resolution not applied: entity missing or tombstoned, user_id={}", user.getId());
            return result(localUuid, serverUuid, decision, false, "entity not found or no longer live");
        }

        LiveEntity local = localOpt.get();
        LiveEntity server = serverOpt.get();

        switch (decision) {
            case KEEP_LOCAL -> tombstone(user, server);
            case KEEP_REMOTE -> tombstone(user, local);
            case KEEP_BOTH -> { /* no-op: both records stay live (C1 additive) */ }
            case MERGE_FIELDS -> {
                String error = mergeFields(user, local, server, resolution.getFieldMerges());
                if (error != null) {
                    return result(localUuid, serverUuid, decision, false, error);
                }
            }
            default -> { return result(localUuid, serverUuid, decision, false, "unknown decision"); }
        }
        return result(localUuid, serverUuid, decision, true, null);
    }

    /**
     * merge_fields: the survivor is the LOCAL entity (one stable identity on both
     * clients, US4 AS4). {@code fieldMerges} maps field name → side selector
     * ("local" / "remote"); unlisted fields keep their local values. Any non-selector
     * value rejects the whole resolution (applied=false, nothing written).
     *
     * @return {@code null} when the merge was applied, otherwise a PII-free rejection detail
     */
    private String mergeFields(UserEntity user, LiveEntity local, LiveEntity server,
                               Map<String, JsonNode> fieldMerges) {
        if (fieldMerges == null || fieldMerges.isEmpty()) {
            return "merge_fields requires fieldMerges";
        }
        Map<String, String> selectors = new LinkedHashMap<>();
        for (Map.Entry<String, JsonNode> entry : fieldMerges.entrySet()) {
            JsonNode value = entry.getValue();
            if (value == null || !value.isTextual()
                    || (!"local".equals(value.asText()) && !"remote".equals(value.asText()))) {
                return "fieldMerges[" + entry.getKey() + "] must select 'local' or 'remote'";
            }
            selectors.put(entry.getKey(), value.asText());
        }

        Map<String, Object> merged = toMap(local.payloadJson());
        Map<String, Object> serverDoc = toMap(server.payloadJson());
        for (Map.Entry<String, String> selector : selectors.entrySet()) {
            if ("remote".equals(selector.getValue())) {
                Object value = serverDoc.get(selector.getKey());
                if (value != null) {
                    merged.put(selector.getKey(), value);
                }
            }
            // "local" → the local value is already in place (or absent)
        }

        int revision = nextRevision(user, local.entityType(), local.entityUuid());
        String payloadJson = writeJson(merged);
        changeLogWriter.recordChange(user, local.entityType(), local.entityUuid(),
                SyncOp.UPDATE, revision, payloadJson);
        applyDomain(user, local.entityType(), local.entityUuid(), SyncOp.UPDATE, revision, payloadJson);
        tombstone(user, server);
        return null;
    }

    /** Tombstones the entity: delete change (next revision) + tombstone row + domain projection. */
    private void tombstone(UserEntity user, LiveEntity entity) {
        int revision = nextRevision(user, entity.entityType(), entity.entityUuid());
        changeLogWriter.recordChange(user, entity.entityType(), entity.entityUuid(),
                SyncOp.DELETE, revision, null);

        SyncTombstoneEntity tombstone = new SyncTombstoneEntity();
        tombstone.setUserId(user.getId());
        tombstone.setEntityType(entity.entityType());
        tombstone.setEntityUuid(entity.entityUuid());
        LocalDateTime now = LocalDateTime.now();
        tombstone.setDeletedAt(now);
        tombstone.setExpiresAt(now.plusDays(tombstoneRetentionDays));
        tombstoneRepository.saveAndFlush(tombstone);

        applyDomain(user, entity.entityType(), entity.entityUuid(), SyncOp.DELETE, revision, null);
    }

    /** Materializes the change in the domain projection through the shared applier. */
    private void applyDomain(UserEntity user, String entityType, String entityUuid,
                             SyncOp op, int revision, String payloadJson) {
        SyncPushItemTo item = new SyncPushItemTo();
        item.setCategory(entityType);
        item.setOp(op);
        item.setEntityUuid(entityUuid);
        item.setBaseRevision((long) (revision - 1));
        item.setLocalRevision((long) revision);
        if (payloadJson != null) {
            try {
                item.setPayload(JSON.readTree(payloadJson));
            } catch (Exception e) {
                throw new SyncApiException(HttpStatus.BAD_REQUEST, "SYNC_MERGE_BAD_PAYLOAD",
                        "invalid entity document");
            }
        }
        domainApplier.apply(user, item);
    }

    // ------------------------------------------------------------------ detect

    /**
     * Detection: groups the user's live entities by similarity key (star pattern —
     * the oldest entity of a group is the anchor, each newer member forms one
     * candidate with it). Deterministic order: (entityType, serverEntityUuid, localEntityUuid).
     */
    private List<SyncMergeCandidateTo> detect(UserEntity user) {
        List<LiveEntity> live = liveEntities(user);
        Map<String, String> tankNames = tankNameByUuid(live);

        Map<String, List<LiveEntity>> groups = new HashMap<>();
        for (LiveEntity entity : live) {
            String groupKey = similarityKey(entity, tankNames);
            if (groupKey != null) {
                groups.computeIfAbsent(groupKey, k -> new ArrayList<>()).add(entity);
            }
        }

        List<SyncMergeCandidateTo> candidates = new ArrayList<>();
        for (List<LiveEntity> group : groups.values()) {
            if (group.size() < 2) {
                continue;
            }
            group.sort(Comparator.comparing(LiveEntity::firstSeq, Comparator.nullsLast(Long::compareTo)));
            LiveEntity anchor = group.get(0); // oldest → existed longer → "server" side
            for (int i = 1; i < group.size(); i++) {
                LiveEntity newer = group.get(i);
                SyncMergeCandidateTo candidate = new SyncMergeCandidateTo();
                candidate.setServerEntityUuid(anchor.entityUuid());
                candidate.setLocalEntityUuid(newer.entityUuid());
                candidate.setEntityType(anchor.entityType());
                candidate.setSimilarity(similarityLabel(anchor.entityType()));
                candidate.setServerSnapshot(anchor.payload());
                candidate.setLocalSnapshot(newer.payload());
                candidates.add(candidate);
            }
        }
        candidates.sort(Comparator.comparing(SyncMergeCandidateTo::getEntityType)
                .thenComparing(SyncMergeCandidateTo::getServerEntityUuid)
                .thenComparing(SyncMergeCandidateTo::getLocalEntityUuid));
        return candidates;
    }

    /** All live entities of the user: newest change-log row per entity, op != delete. */
    private List<LiveEntity> liveEntities(UserEntity user) {
        Map<String, Long> firstSeq = new HashMap<>();
        for (Object[] row : changeLogRepository.findFirstSeqPerEntity(user.getId())) {
            firstSeq.put(key((String) row[0], (String) row[1]), (Long) row[2]);
        }

        List<LiveEntity> live = new ArrayList<>();
        for (SyncChangeLogEntity row : changeLogRepository.findLatestRowPerEntity(user.getId())) {
            SyncOp op = parseOp(row.getOp());
            if (op == null || op == SyncOp.DELETE) {
                continue; // unknown op or tombstoned → not live
            }
            live.add(new LiveEntity(row.getEntityType(), row.getEntityUuid(),
                    firstSeq.get(key(row.getEntityType(), row.getEntityUuid())),
                    op, row.getPayload(), parsePayload(row.getPayload())));
        }
        return live;
    }

    private Optional<LiveEntity> findLive(UserEntity user, String entityUuid) {
        if (entityUuid == null || entityUuid.isBlank()) {
            return Optional.empty();
        }
        for (LiveEntity entity : liveEntities(user)) {
            if (entityUuid.equals(entity.entityUuid())) {
                return Optional.of(entity);
            }
        }
        return Optional.empty();
    }

    private Map<String, String> tankNameByUuid(List<LiveEntity> live) {
        Map<String, String> names = new HashMap<>();
        for (LiveEntity entity : live) {
            if (!SyncDomainApplier.CATEGORY_TANK.equals(entity.entityType())) {
                continue;
            }
            JsonNode name = entity.payload() == null ? null : entity.payload().get("name");
            if (name != null && name.isTextual()) {
                names.put(entity.entityUuid(), name.asText());
            }
        }
        return names;
    }

    /**
     * Deterministic similarity key per category (null when the entity cannot be grouped):
     * tank → normalized name; fish_stock → role + tank name; coral/invertebrate →
     * catalogueRef + tank name (skipped without a catalogue reference); measurement →
     * tank name + parameterRef + value + measuredAt fingerprint.
     */
    private String similarityKey(LiveEntity entity, Map<String, String> tankNames) {
        JsonNode p = entity.payload();
        switch (entity.entityType()) {
            case SyncDomainApplier.CATEGORY_TANK -> {
                String name = normalize(text(p, "name"));
                return name.isEmpty() ? null : "tank:" + name;
            }
            case SyncDomainApplier.CATEGORY_FISH_STOCK -> {
                String role = normalize(text(p, "role"));
                String tank = normalize(tankNames.get(text(p, "tankId")));
                return (role.isEmpty() || tank.isEmpty()) ? null : "fish:" + role + ":" + tank;
            }
            case SyncDomainApplier.CATEGORY_CORAL_STOCK, SyncDomainApplier.CATEGORY_INVERTEBRATE_STOCK -> {
                String catalogueRef = normalize(text(p, "catalogueRef"));
                String tank = normalize(tankNames.get(text(p, "tankId")));
                return (catalogueRef.isEmpty() || tank.isEmpty())
                        ? null : entity.entityType() + ":" + catalogueRef + ":" + tank;
            }
            case SyncDomainApplier.CATEGORY_MEASUREMENT -> {
                String tank = normalize(tankNames.get(text(p, "tankId")));
                String parameter = normalize(text(p, "parameterRef"));
                JsonNode value = p == null ? null : p.get("value");
                JsonNode measuredAt = p == null ? null : p.get("measuredAt");
                if (tank.isEmpty() || parameter.isEmpty() || value == null || measuredAt == null) {
                    return null;
                }
                return "measurement:" + tank + ":" + parameter + ":"
                        + value.asText() + ":" + normalize(measuredAt.asText());
            }
            default -> { return null; }
        }
    }

    private String similarityLabel(String entityType) {
        return switch (entityType) {
            case SyncDomainApplier.CATEGORY_TANK -> SIM_TANK_NAME;
            case SyncDomainApplier.CATEGORY_FISH_STOCK -> SIM_SPECIES_TANK;
            case SyncDomainApplier.CATEGORY_CORAL_STOCK, SyncDomainApplier.CATEGORY_INVERTEBRATE_STOCK ->
                    SIM_CATALOGUE_TANK;
            case SyncDomainApplier.CATEGORY_MEASUREMENT -> SIM_MEASUREMENT_FINGERPRINT;
            default -> "unknown";
        };
    }

    // ------------------------------------------------------------------ util

    private UserEntity resolveUserOrThrow(String userEmail) {
        UserEntity user = userRepository.getByEmail(userEmail);
        if (user == null) {
            // PII-free: the email is never logged (FR-051).
            throw new SyncApiException(HttpStatus.FORBIDDEN, "SYNC_UNKNOWN_USER", "Unknown user");
        }
        return user;
    }

    /**
     * Ensures the acting device has a link row for this user, creating it on first
     * contact. The merge review IS the linking flow — it runs before the device's first
     * push/session (the other lazy creators of this row) — so a fresh store with nothing
     * to push would never get a row otherwise, and candidates/resolve would 403
     * {@code SYNC_UNKNOWN_DEVICE} forever. Upserting here (the same pattern as
     * {@code PushService}/{@code SyncSessionService}) makes the merge endpoints
     * self-sufficient. The row is always scoped to the JWT-resolved user, so there is no
     * cross-account exposure.
     */
    private void ensureDeviceLink(UserEntity user, String deviceId) {
        if (deviceId == null || deviceId.isBlank()) {
            throw new SyncApiException(HttpStatus.FORBIDDEN, "SYNC_UNKNOWN_DEVICE", "deviceId required");
        }
        SyncDeviceLinkEntity link = deviceLinkRepository.findByUserIdAndDeviceId(user.getId(), deviceId)
                .orElseGet(() -> {
                    SyncDeviceLinkEntity fresh = new SyncDeviceLinkEntity();
                    fresh.setUserId(user.getId());
                    fresh.setDeviceId(deviceId);
                    return fresh;
                });
        if (link.getLastSeenAt() == null) {
            link.setLastSeenAt(LocalDateTime.now());
        }
        deviceLinkRepository.save(link);
    }

    private int nextRevision(UserEntity user, String entityType, String entityUuid) {
        Integer max = changeLogRepository.findMaxRevision(user.getId(), entityType, entityUuid);
        return (max == null ? 0 : max) + 1;
    }

    @SuppressWarnings("unchecked")
    private Map<String, Object> toMap(String payloadJson) {
        if (payloadJson == null || payloadJson.isBlank()) {
            return new LinkedHashMap<>();
        }
        try {
            Map<String, Object> map = JSON.readValue(payloadJson, Map.class);
            return new LinkedHashMap<>(map);
        } catch (Exception e) {
            throw new SyncApiException(HttpStatus.BAD_REQUEST, "SYNC_MERGE_BAD_PAYLOAD",
                    "invalid entity document");
        }
    }

    private String writeJson(Map<String, Object> value) {
        try {
            return JSON.writeValueAsString(value);
        } catch (Exception e) {
            throw new SyncApiException(HttpStatus.BAD_REQUEST, "SYNC_MERGE_BAD_PAYLOAD",
                    "invalid entity document");
        }
    }

    private JsonNode parsePayload(String payloadJson) {
        if (payloadJson == null || payloadJson.isBlank()) {
            return null;
        }
        try {
            return JSON.readTree(payloadJson);
        } catch (Exception e) {
            return null; // unreadable payload → empty snapshot in the review UI
        }
    }

    private SyncMergeResolutionResultTo result(String localUuid, String serverUuid,
                                               SyncMergeDecision decision, boolean applied, String detail) {
        SyncMergeResolutionResultTo result = new SyncMergeResolutionResultTo();
        result.setLocalEntityUuid(localUuid);
        result.setServerEntityUuid(serverUuid);
        result.setDecision(decision);
        result.setApplied(applied);
        if (detail != null) {
            result.setDetail(detail);
        }
        return result;
    }

    private static SyncOp parseOp(String op) {
        if (op == null) {
            return null;
        }
        try {
            return SyncOp.fromValue(op);
        } catch (IllegalArgumentException e) {
            return null;
        }
    }

    private static String text(JsonNode node, String field) {
        if (node == null) {
            return "";
        }
        JsonNode value = node.get(field);
        return value != null && value.isTextual() ? value.asText() : "";
    }

    /** Case/whitespace-insensitive normalization for similarity keys. */
    private static String normalize(String value) {
        return value == null ? "" : value.trim().toLowerCase(Locale.ROOT);
    }

    private static String key(String entityType, String entityUuid) {
        return entityType + '\u001f' + entityUuid;
    }
}
