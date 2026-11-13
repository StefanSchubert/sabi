/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.model.sync.SyncOp;
import de.bluewhale.sabi.persistence.model.AquariumEntity;
import de.bluewhale.sabi.persistence.model.Auditable;
import de.bluewhale.sabi.persistence.model.MeasurementEntity;
import de.bluewhale.sabi.persistence.model.TankCoralStockEntity;
import de.bluewhale.sabi.persistence.model.TankFishStockEntity;
import de.bluewhale.sabi.persistence.model.TankInvertebrateStockEntity;
import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.repositories.SyncChangeLogRepository;
import jakarta.persistence.PostPersist;
import jakarta.persistence.PostUpdate;
import jakarta.persistence.PreRemove;
import lombok.extern.slf4j.Slf4j;
import org.springframework.stereotype.Component;

import java.util.concurrent.atomic.AtomicBoolean;

/**
 * JPA lifecycle observer that records every domain write of the five sync categories into
 * {@code sync_change_log} (spec 008-native-ios-client, T096).
 *
 * <p>Attached via {@code @EntityListeners} on {@link AquariumEntity}, {@link TankFishStockEntity},
 * {@link MeasurementEntity}, {@link TankCoralStockEntity} and {@link TankInvertebrateStockEntity}.
 * This is what makes webclient (legacy REST) changes visible to the app: every create/update/
 * delete that lands in the domain tables produces a change-log entry with the next per-entity
 * revision, which the app pulls via {@code GET /changes}.
 *
 * <p><b>DI without a Spring bean</b>: JPA instantiates entity listeners with the no-arg
 * constructor, so the collaborators live in a static holder ({@link #dependencies}) that the
 * nested {@link Wiring} component populates at context startup. The class stays a plain
 * listener — no Spring annotations on the instance methods JPA invokes.
 *
 * <p><b>Why direct SQL from inside the callbacks</b>: JPA 3.2 removed
 * {@code @PreFlush}/{@code @PostFlush}, so the callbacks fire mid-flush ({@code @PostPersist}
 * and {@code @PostUpdate}) or synchronously inside {@code em.remove()} ({@code @PreRemove}).
 * EclipseLink does not tolerate JPA persistence work mid-flush — a nested {@code saveAndFlush}
 * defers the IDENTITY insert (the seq reads back null) and a plain {@code persist} poisons the
 * unit of work (EclipseLink-7197 on the next flush). The callbacks therefore record through
 * {@link ChangeLogWriter#recordChangeDirect}, a native INSERT on the transaction's connection:
 * it bypasses the persistence context entirely (no IDENTITY read-back, no unit-of-work
 * bookkeeping), executes immediately, and commits or rolls back atomically with the domain
 * change. Re-entrant flushes triggered along the way are no-ops (EclipseLink's
 * {@code isWithinFlush} guard), and the revision lookup (JPQL) sees this transaction's own
 * change-log rows, which are visible as soon as the native INSERTs execute. No sequence
 * read-back is needed — the pull cursor is {@code MAX(id)} at read time.
 *
 * <p><b>Rollback safety</b>: the change-log row lives in the same transaction as the domain
 * change, so a rollback removes both — no queue cleanup or transaction synchronization is
 * required.
 *
 * <p><b>Revision</b>: {@code MAX(revision) + 1} over the entity's change-log rows (0 → 1),
 * the same source of truth the push service uses — the domain tables carry no revision column.
 *
 * <p><b>Push-path suppression</b>: when the push service materializes an accepted change into
 * the domain ({@link SyncDomainApplier}), the writes run under {@link SyncChangeLogSuppression}
 * — the push already recorded its own entry and returned its sequence, so the observer stays
 * silent. The flush happens inside that window, so callbacks fire while the flag is active.
 *
 * <p><b>Payload</b>: the canonical document (data-model.md §1.2 field names) — the reverse of
 * {@link SyncDomainApplier}'s wire→entity mapping, built by {@link SyncPayloadBuilder} (shared
 * with the T097 backfill) so UUID references are resolved from the legacy numeric FKs. Deletes
 * carry no payload (FR-027).
 *
 * <p><b>Known gaps</b>: bulk {@code @Modifying} updates (e.g. the tank-removal fish
 * soft-delete) and DB-level FK cascades fire no JPA callbacks — those dependents disappear
 * with their parent's {@code op=delete} (the client cascades locally, T060).
 *
 * <p>Logs are PII-free (FR-051): user_id and UUIDs only, never emails or names.
 */
@Slf4j
public class DomainChangeObserver {

    /**
     * JPA instantiates entity listeners without dependency injection — the collaborators
     * live here, populated by {@link Wiring} at context startup. Null before that (and in
     * contexts without the sync service) — callbacks are skipped, not failed.
     */
    private static volatile Dependencies dependencies;

    /** Warns at most once when callbacks fire without a wired context (misconfiguration). */
    private static final AtomicBoolean UNWIRED_WARNED = new AtomicBoolean();

    /** JPA requires a no-arg constructor; the instance carries no state. */
    public DomainChangeObserver() {
    }

    @PostPersist
    public void onPostPersist(Object entity) {
        record(entity, SyncOp.CREATE);
    }

    @PostUpdate
    public void onPostUpdate(Object entity) {
        // Defensive: a soft delete arriving via an entity UPDATE is a tombstone, not an
        // update. No live path does this today (the bulk soft deletes fire no callbacks),
        // but a future one must not publish stale documents.
        record(entity, softDeleted(entity) ? SyncOp.DELETE : SyncOp.UPDATE);
    }

    @PreRemove
    public void onPreRemove(Object entity) {
        record(entity, SyncOp.DELETE);
    }

    /**
     * Resolves and records one domain change. Called from the lifecycle callbacks — safe at
     * every callback point because the recording is a native INSERT (see class javadoc), not
     * JPA persistence work.
     */
    private static void record(Object entity, SyncOp op) {
        Dependencies d = dependencies;
        if (d == null) {
            warnUnwired();
            return;
        }
        if (d.suppression.isSuppressed()) {
            return; // push-path materialization — the push owns its change-log entry (T098)
        }

        String category = categoryOf(entity);
        if (category == null) {
            return; // defensive: the listener is attached to the five sync entities only
        }

        String uuid = entity instanceof Auditable auditable ? auditable.getUuid() : null;
        if (uuid == null || uuid.isBlank()) {
            log.warn("Sync change-log: entity without UUID skipped: category={}, op={}",
                    category, op.toValue());
            return;
        }

        UserEntity user = extractUser(entity);
        if (user == null || user.getId() == null) {
            // measurement.user_id is nullable (FK ON DELETE SET NULL): a row whose owner was
            // deleted has no change stream to record into.
            log.warn("Sync change-log: entity without owner skipped: category={}, entity_uuid={}",
                    category, uuid);
            return;
        }

        Integer maxRevision = d.changeLogRepository.findMaxRevision(user.getId(), category, uuid);
        int revision = (maxRevision == null ? 0 : maxRevision) + 1;
        String payload = op == SyncOp.DELETE ? null : d.payloadBuilder.payloadOf(entity);
        d.changeLogWriter.recordChangeDirect(user, category, uuid, op, revision, payload);
        log.info("Sync change recorded: category={}, entity_uuid={}, user_id={}, op={}, revision={}",
                category, uuid, user.getId(), op.toValue(), revision);
    }

    private static void warnUnwired() {
        if (UNWIRED_WARNED.compareAndSet(false, true)) {
            log.warn("Sync change-log observer not wired; domain writes are not recorded");
        }
    }

    // ── entity classification ──────────────────────────────────────────────────

    private static String categoryOf(Object entity) {
        if (entity instanceof AquariumEntity) {
            return SyncDomainApplier.CATEGORY_TANK;
        }
        if (entity instanceof TankFishStockEntity) {
            return SyncDomainApplier.CATEGORY_FISH_STOCK;
        }
        if (entity instanceof MeasurementEntity) {
            return SyncDomainApplier.CATEGORY_MEASUREMENT;
        }
        if (entity instanceof TankCoralStockEntity) {
            return SyncDomainApplier.CATEGORY_CORAL_STOCK;
        }
        if (entity instanceof TankInvertebrateStockEntity) {
            return SyncDomainApplier.CATEGORY_INVERTEBRATE_STOCK;
        }
        return null;
    }

    private static UserEntity extractUser(Object entity) {
        if (entity instanceof AquariumEntity e) {
            return e.getUser();
        }
        if (entity instanceof TankFishStockEntity e) {
            return e.getUser();
        }
        if (entity instanceof MeasurementEntity e) {
            return e.getUser();
        }
        if (entity instanceof TankCoralStockEntity e) {
            return e.getUser();
        }
        if (entity instanceof TankInvertebrateStockEntity e) {
            return e.getUser();
        }
        return null;
    }

    private static boolean softDeleted(Object entity) {
        if (entity instanceof TankFishStockEntity e) {
            return e.getDeletedAt() != null;
        }
        if (entity instanceof TankCoralStockEntity e) {
            return e.getDeletedAt() != null;
        }
        if (entity instanceof TankInvertebrateStockEntity e) {
            return e.getDeletedAt() != null;
        }
        return false; // tank and measurement have no soft-delete column
    }

    /** The collaborators the callbacks need — injected once by {@link Wiring}. */
    private record Dependencies(
            SyncChangeLogSuppression suppression,
            ChangeLogWriter changeLogWriter,
            SyncChangeLogRepository changeLogRepository,
            SyncPayloadBuilder payloadBuilder) {
    }

    /**
     * Spring wiring for the static holder: JPA creates the listener without DI, so this
     * nested component (picked up by the regular component scan) injects the collaborators
     * exactly once. Kept in this file so the observer stays a single class.
     */
    @Component
    public static class Wiring {

        public Wiring(SyncChangeLogSuppression suppression,
                      ChangeLogWriter changeLogWriter,
                      SyncChangeLogRepository changeLogRepository,
                      SyncPayloadBuilder payloadBuilder) {
            dependencies = new Dependencies(suppression, changeLogWriter, changeLogRepository,
                    payloadBuilder);
        }
    }

}
