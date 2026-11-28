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
import jakarta.persistence.EntityManagerFactory;
import jakarta.persistence.PostPersist;
import jakarta.persistence.PostUpdate;
import jakarta.persistence.PreRemove;
import lombok.extern.slf4j.Slf4j;
import org.springframework.orm.jpa.EntityManagerFactoryInfo;
import org.springframework.stereotype.Component;
import org.springframework.transaction.support.TransactionSynchronization;
import org.springframework.transaction.support.TransactionSynchronizationManager;

import javax.sql.DataSource;
import java.util.ArrayList;
import java.util.List;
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
 * <p><b>Buffer + post-commit drain</b>: the callbacks ({@code @PostPersist}/{@code @PostUpdate})
 * fire mid-flush, and {@code @PreRemove} fires synchronously inside {@code em.remove()} —
 * points where EclipseLink does NOT tolerate JPA queries or persistence work (doing so
 * silently drops the pending domain change — T088 data loss). The callbacks therefore do
 * pure in-memory work only: they classify the entity and append a {@link PendingChange} to
 * a thread-local buffer. One {@link TransactionSynchronization} per transaction drains the
 * buffer in {@code afterCompletion}: on commit, {@link LegacyChangeLogRecorder} writes the
 * change-log entries in a fresh JPA transaction (repositories + JPQL, no direct SQL); on
 * rollback the buffer is discarded with the transaction.
 *
 * <p><b>DI without a Spring bean</b>: JPA instantiates entity listeners with the no-arg
 * constructor, so the collaborators live in a static holder ({@link #dependencies}) that the
 * nested {@link Wiring} component populates at context startup. The class stays a plain
 * listener — no Spring annotations on the instance methods JPA invokes.
 *
 * <p><b>Rollback safety</b>: the buffer is thread-local and discarded on rollback, so no
 * change-log row survives a failed domain transaction. The drain itself is a separate
 * (post-commit) transaction — see {@link LegacyChangeLogRecorder} for the non-atomicity
 * trade-off and the T097 backfill as safety net.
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
 * with the T097 backfill) inside the drain transaction, so UUID references are resolved from
 * the legacy numeric FKs. Deletes carry no payload (FR-027).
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

    /**
     * Kill switch for legacy (webclient/REST) change-log recording.
     *
     * <p>Recording is post-commit ({@link LegacyChangeLogRecorder}), so it no longer touches
     * EclipseLink's flush; the flag stays as an explicit, reversible switch.
     */
    private static final boolean LEGACY_RECORDING_ENABLED = true;

    /**
     * Changes buffered by the lifecycle callbacks of the current transaction — drained in
     * {@code afterCompletion}. Thread-local: JPA callbacks and the synchronization run on
     * the transaction's thread.
     */
    private static final ThreadLocal<List<PendingChange>> PENDING = ThreadLocal.withInitial(ArrayList::new);

    /** Whether a drain synchronization is already registered for the current transaction. */
    private static final ThreadLocal<Boolean> DRAIN_SCHEDULED = new ThreadLocal<>();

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
     * Classifies one domain change and buffers it for the post-commit drain. Called from the
     * lifecycle callbacks — safe at every callback point because it does NO JPA work: only
     * field reads on the entity and a thread-local append (see class javadoc for why mid-flush
     * EM work is forbidden).
     */
    private static void record(Object entity, SyncOp op) {
        if (!LEGACY_RECORDING_ENABLED) {
            return; // kill switch — see LEGACY_RECORDING_ENABLED
        }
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

        buffer(d, new PendingChange(user, category, uuid, op));
    }

    /** Appends to the thread-local buffer and schedules the post-commit drain (once per tx). */
    private static void buffer(Dependencies d, PendingChange change) {
        if (!TransactionSynchronizationManager.isSynchronizationActive()) {
            // No Spring transaction around this write — nothing will commit, so there is
            // nothing to record. All legacy domain writes are @Transactional; this only
            // fires on misconfiguration.
            log.warn("Sync change-log: callback outside a Spring transaction — skipped: "
                    + "category={}, entity_uuid={}", change.category(), change.entityUuid());
            return;
        }

        PENDING.get().add(change);

        if (Boolean.TRUE.equals(DRAIN_SCHEDULED.get())) {
            return; // drain already scheduled for this transaction
        }
        DRAIN_SCHEDULED.set(Boolean.TRUE);

        TransactionSynchronizationManager.registerSynchronization(new TransactionSynchronization() {
            @Override
            public void afterCompletion(int status) {
                DRAIN_SCHEDULED.remove();
                List<PendingChange> changes = PENDING.get();
                PENDING.remove();
                if (changes == null || changes.isEmpty()) {
                    return;
                }
                if (status != STATUS_COMMITTED) {
                    // Domain transaction rolled back — the buffered changes never happened.
                    return;
                }
                // The committed EntityManager (the open-in-view holder, or the one JTM created)
                // is still bound to this thread here — Spring unbinds it only in the cleanup
                // that runs AFTER afterCompletion. Left bound, JpaTransactionManager would
                // treat it as an existing transaction and the recorder's @Transactional would
                // skip starting a new one (EclipseLink: "No transaction is currently active").
                // Likewise the plain ConnectionHolder JTM bound for the outer transaction makes
                // a fresh doBegin fail with "Pre-bound JDBC Connection found". Unbind both,
                // drain in a clean transaction, then restore both holders: the open-in-view
                // interceptor unbinds its EM strictly after this request, and the outer JTM
                // cleanup releases the original JDBC connection holder.
                Object emHolder = TransactionSynchronizationManager
                        .unbindResourceIfPossible(d.entityManagerFactory);
                Object connectionHolder = d.dataSource != null
                        ? TransactionSynchronizationManager.unbindResourceIfPossible(d.dataSource)
                        : null;
                try {
                    d.recorder.record(changes);
                } catch (Exception e) {
                    // The domain change is committed; the missing log entries are a gap the
                    // T097 backfill reconciles. Never propagate out of afterCompletion.
                    log.error("Sync change-log: post-commit recording failed (backfill will "
                            + "reconcile): bufferedChanges={}", changes.size(), e);
                } finally {
                    if (connectionHolder != null) {
                        TransactionSynchronizationManager.bindResource(d.dataSource, connectionHolder);
                    }
                    if (emHolder != null) {
                        TransactionSynchronizationManager.bindResource(d.entityManagerFactory, emHolder);
                    }
                }
            }
        });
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

    /**
     * One buffered domain change, drained into {@code sync_change_log} after the domain
     * transaction commits. Plain values only — no live entity reference, so nothing keeps
     * a detached state the drain could misread (the recorder re-loads by UUID).
     */
    public record PendingChange(UserEntity user, String category, String entityUuid, SyncOp op) {
    }

    /** The collaborators the callbacks need — injected once by {@link Wiring}. */
    private record Dependencies(
            SyncChangeLogSuppression suppression,
            LegacyChangeLogRecorder recorder,
            EntityManagerFactory entityManagerFactory,
            DataSource dataSource) {
    }

    /**
     * Spring wiring for the static holder: JPA creates the listener without DI, so this
     * nested component (picked up by the regular component scan) injects the collaborators
     * exactly once. Kept in this file so the observer stays a single class.
     */
    @Component
    public static class Wiring {

        public Wiring(SyncChangeLogSuppression suppression, LegacyChangeLogRecorder recorder,
                      EntityManagerFactory entityManagerFactory) {
            // The same DataSource JpaTransactionManager auto-resolves from the EMF in its
            // afterPropertiesSet (Spring 7): it is the resource key of the ConnectionHolder
            // the outer transaction binds, which the drain must unbind and restore.
            DataSource dataSource = entityManagerFactory instanceof EntityManagerFactoryInfo info
                    ? info.getDataSource() : null;
            dependencies = new Dependencies(suppression, recorder, entityManagerFactory, dataSource);
        }
    }

}
