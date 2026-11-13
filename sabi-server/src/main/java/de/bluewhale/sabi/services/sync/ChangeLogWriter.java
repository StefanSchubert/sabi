/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.model.sync.SyncOp;
import de.bluewhale.sabi.persistence.model.SyncChangeLogEntity;
import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.repositories.SyncChangeLogRepository;
import jakarta.persistence.EntityManager;
import jakarta.persistence.Query;
import lombok.extern.slf4j.Slf4j;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import java.time.LocalDateTime;

/**
 * The single write funnel for the per-user change stream {@code sync_change_log}
 * (spec 008-native-ios-client, T045, data-model.md §2).
 *
 * <p>Every accepted change is recorded here with {@code (user_id, entity_type,
 * entity_uuid, op, revision, payload)}: client pushes (US3) and — after the M0 UUID
 * migration is fully wired — canonical domain writes observed by the sync service.
 * The writer is deliberately decoupled from the domain model (FR-024): it takes
 * primitives, not entities, so no second interpretation of the domain is introduced.
 *
 * <p>Transaction semantics: default propagation ({@code REQUIRED}) — the call joins
 * the caller's transaction, so a change-log row commits atomically with the accepted
 * change. A committed domain change always has its change-log row and vice versa;
 * a failed push batch leaves no partial change-log rows.
 *
 * <p>The assigned {@code sync_change_log.id} (the change-sequence / pull cursor, R4)
 * is returned to the caller: the push service needs it per item (contracts/sync-api.md,
 * push result {@code seq} and batch {@code cursor}).
 *
 * <p>Contract violations (missing user, blank category/UUID, delete with payload) are
 * programming errors or malformed push items and surface as {@link IllegalArgumentException};
 * the push service maps them to per-item {@code rejected} results. Logs are PII-free
 * (FR-051): only the resolved user id, never the email.
 */
@Slf4j
@Service
public class ChangeLogWriter {

    /** Column width of {@code sync_change_log.entity_type} (VARCHAR(64)). */
    static final int MAX_ENTITY_TYPE_LENGTH = 64;

    /** Column width of {@code sync_change_log.entity_uuid} (CHAR(36) — UUIDv7). */
    static final int MAX_ENTITY_UUID_LENGTH = 36;

    private final SyncChangeLogRepository changeLogRepository;

    /**
     * The shared EntityManager for the direct-SQL path ({@link #recordChangeDirect}): it
     * resolves to the current transaction's EntityManager on the calling thread, so the
     * native INSERT runs on the same connection as the domain change.
     */
    private final EntityManager entityManager;

    public ChangeLogWriter(SyncChangeLogRepository changeLogRepository, EntityManager entityManager) {
        this.changeLogRepository = changeLogRepository;
        this.entityManager = entityManager;
    }

    /**
     * Records one accepted change in the owning user's change stream.
     *
     * @param user       the owning user, resolved from the JWT (FR-049) — never null
     * @param entityType data category (e.g. {@code tank}, {@code measurement}) —
     *                   non-blank, at most 64 characters
     * @param entityUuid canonical UUIDv7 identity of the affected entity —
     *                   non-blank, at most 36 characters
     * @param op         {@code create} | {@code update} | {@code delete} — never null
     * @param revision   the server-assigned per-entity revision as of this change;
     *                   always ≥ 1 (the first accepted change yields revision 1,
     *                   sync-protocol.md §3.3: {@code serverRevision = baseRevision + 1})
     * @param payloadJson the opaque entity document (FR-013) — required for
     *                    {@code create}/{@code update}, must be null for {@code delete} (FR-027)
     * @return the assigned change-sequence ({@code sync_change_log.id}) — strictly
     *         ascending per user, the pull cursor value (R4)
     * @throws IllegalArgumentException on any contract violation
     */
    @Transactional
    public long recordChange(UserEntity user, String entityType, String entityUuid, SyncOp op,
                             int revision, String payloadJson) {
        // saveAndFlush: the assigned id (seq) is returned to the caller, so it must be
        // generated before this method returns.
        SyncChangeLogEntity saved = changeLogRepository.saveAndFlush(buildEntry(
                user, entityType, entityUuid, op, revision, payloadJson));

        log.debug("Recorded sync change: user_id={}, category={}, op={}, revision={}, seq={}",
                user.getId(), entityType, op.toValue(), revision, saved.getId());
        return saved.getId();
    }

    /**
     * Records one accepted change with a direct SQL INSERT on the current transaction's
     * connection — for callers that run inside a JPA flush (the domain-write observer's
     * {@code @PostPersist}/{@code @PostUpdate} callbacks, T096).
     *
     * <p>Why not {@link #recordChange} there: JPA 3.2 removed {@code @PostFlush}, so the
     * callbacks fire mid-flush — and EclipseLink does not tolerate persistence work there
     * (a nested {@code saveAndFlush} defers the IDENTITY insert so the seq reads back
     * null; a plain {@code persist} poisons the unit of work — EclipseLink-7197 on the
     * next flush). A native INSERT bypasses the persistence context entirely: no IDENTITY
     * read-back, no unit-of-work bookkeeping. It executes immediately on the transaction's
     * connection and therefore commits or rolls back atomically with the domain change.
     * Re-entrant flushes triggered along the way are no-ops (EclipseLink's
     * {@code isWithinFlush} guard). No sequence read-back is needed: the pull cursor is
     * {@code MAX(id)} at read time, not the id of this row.
     *
     * @param user       the owning user — never null
     * @param entityType data category, non-blank, at most 64 characters
     * @param entityUuid canonical UUIDv7 identity, non-blank, at most 36 characters
     * @param op         {@code create} | {@code update} | {@code delete} — never null
     * @param revision   the server-assigned per-entity revision, always ≥ 1
     * @param payloadJson the opaque entity document — required for create/update, must be
     *                    null for delete (FR-027)
     * @throws IllegalArgumentException on any contract violation
     */
    public void recordChangeDirect(UserEntity user, String entityType, String entityUuid, SyncOp op,
                                   int revision, String payloadJson) {
        validate(user, entityType, entityUuid, op, revision, payloadJson);

        Query query = entityManager.createNativeQuery(
                "INSERT INTO sync_change_log (user_id, entity_type, entity_uuid, op, revision, payload, created_at) "
                        + "VALUES (?, ?, ?, ?, ?, ?, ?)");
        query.setParameter(1, user.getId());
        query.setParameter(2, entityType);
        query.setParameter(3, entityUuid);
        query.setParameter(4, op.toValue());
        query.setParameter(5, revision);
        // FR-027: delete never carries a payload.
        query.setParameter(6, SyncOp.DELETE == op ? null : payloadJson);
        // Application-stamped; the DB DEFAULT is only a safety net.
        query.setParameter(7, LocalDateTime.now());
        query.executeUpdate();

        log.debug("Recorded sync change (direct): user_id={}, category={}, op={}, revision={}",
                user.getId(), entityType, op.toValue(), revision);
    }

    /** Validates the change-stream contract and builds the entry (no persistence). */
    private static SyncChangeLogEntity buildEntry(UserEntity user, String entityType, String entityUuid,
                                                  SyncOp op, int revision, String payloadJson) {
        validate(user, entityType, entityUuid, op, revision, payloadJson);

        SyncChangeLogEntity entry = new SyncChangeLogEntity();
        entry.setUserId(user.getId());
        entry.setEntityType(entityType);
        entry.setEntityUuid(entityUuid);
        entry.setOp(op.toValue());
        entry.setRevision(revision);
        // FR-027: delete never carries a payload (enforced above).
        entry.setPayload(SyncOp.DELETE == op ? null : payloadJson);
        // Application-stamped (updatable=false); the DB DEFAULT is only a safety net.
        entry.setCreatedAt(LocalDateTime.now());
        return entry;
    }

    /** Enforces the change-stream contract; see {@link #recordChange} for the rules. */
    private static void validate(UserEntity user, String entityType, String entityUuid,
                                 SyncOp op, int revision, String payloadJson) {
        if (user == null || user.getId() == null) {
            throw new IllegalArgumentException("user must be resolved before recording a change");
        }
        if (entityType == null || entityType.isBlank()
                || entityType.length() > MAX_ENTITY_TYPE_LENGTH) {
            throw new IllegalArgumentException(
                    "entityType must be non-blank and at most " + MAX_ENTITY_TYPE_LENGTH + " characters");
        }
        if (entityUuid == null || entityUuid.isBlank()
                || entityUuid.length() > MAX_ENTITY_UUID_LENGTH) {
            throw new IllegalArgumentException(
                    "entityUuid must be non-blank and at most " + MAX_ENTITY_UUID_LENGTH + " characters");
        }
        if (op == null) {
            throw new IllegalArgumentException("op must not be null");
        }
        if (revision < 1) {
            throw new IllegalArgumentException(
                    "revision must be >= 1 (server-assigned revisions start at 1)");
        }
        if (SyncOp.DELETE == op) {
            // FR-027: tombstones propagate via op=delete without a payload.
            if (payloadJson != null && !payloadJson.isBlank()) {
                throw new IllegalArgumentException("delete changes must not carry a payload (FR-027)");
            }
        } else {
            // FR-013: create/update carry the full entity snapshot — the client upserts
            // from it, so an absent document would corrupt the receiving store.
            if (payloadJson == null || payloadJson.isBlank()) {
                throw new IllegalArgumentException(
                        op.toValue() + " changes must carry the entity document payload");
            }
        }
    }

}
