/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.model.sync.SyncOp;
import de.bluewhale.sabi.persistence.model.SyncTombstoneEntity;
import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.repositories.AquariumRepository;
import de.bluewhale.sabi.persistence.repositories.MeasurementRepository;
import de.bluewhale.sabi.persistence.repositories.SyncChangeLogRepository;
import de.bluewhale.sabi.persistence.repositories.SyncTombstoneRepository;
import de.bluewhale.sabi.persistence.repositories.TankCoralStockRepository;
import de.bluewhale.sabi.persistence.repositories.TankFishStockRepository;
import de.bluewhale.sabi.persistence.repositories.TankInvertebrateStockRepository;
import lombok.extern.slf4j.Slf4j;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import java.time.LocalDateTime;
import java.util.List;

/**
 * Records buffered legacy (webclient/REST) domain changes into {@code sync_change_log}
 * AFTER the domain transaction has committed (spec 008-native-ios-client, T096).
 *
 * <p><b>Why after commit</b>: the JPA lifecycle callbacks that buffer these changes
 * ({@code @PostPersist}/{@code @PostUpdate}/{@code @PreRemove} on
 * {@link DomainChangeObserver}) fire mid-flush, where EclipseLink does not tolerate any
 * JPA query or persistence work — doing so silently drops the pending domain change
 * (T088 data loss). The callbacks therefore only buffer plain values; this recorder
 * drains the buffer in {@code TransactionSynchronization.afterCompletion} of the committed
 * transaction, where a fresh JPA transaction is safe. All data access here is plain JPA
 * (Spring Data repositories + the repository's JPQL revision lookup) — no direct SQL.
 *
 * <p><b>Non-atomic by design</b>: the change-log rows commit in their own transaction
 * after the domain commit. If this drain fails, the domain change is committed but not
 * logged — the T097 backfill reconciles such gaps (it compares domain state against the
 * change stream). The alternative (recording inside the domain transaction) is exactly
 * what corrupted EclipseLink's flush.
 *
 * <p><b>Revisions</b>: {@code MAX(revision) + 1} per entity via
 * {@link SyncChangeLogRepository#findMaxRevision} — the same JPQL source of truth
 * {@code PushService}/{@code MergeService} use. Consecutive changes to the same entity
 * within one batch get strictly increasing revisions because each {@code saveAndFlush}
 * is visible to the next lookup within this transaction.
 *
 * <p><b>Vanished entities</b>: a create/update whose row no longer exists at drain time
 * (created and hard-deleted within the same domain transaction) is recorded as a
 * tombstone {@code delete} — clients converge either way (a delete of an unknown UUID is
 * a no-op), and the per-entity revision chain stays intact.
 *
 * <p>Logs are PII-free (FR-051): user_id and UUIDs only, never emails or names.
 */
@Slf4j
@Service
public class LegacyChangeLogRecorder {

    private final SyncChangeLogRepository changeLogRepository;
    private final ChangeLogWriter changeLogWriter;
    private final SyncPayloadBuilder payloadBuilder;
    private final AquariumRepository aquariumRepository;
    private final TankFishStockRepository fishStockRepository;
    private final MeasurementRepository measurementRepository;
    private final TankCoralStockRepository coralStockRepository;
    private final TankInvertebrateStockRepository invertebrateStockRepository;
    private final SyncTombstoneRepository tombstoneRepository;

    @Value("${sabi.sync.tombstone.retention-days:180}")
    private int tombstoneRetentionDays;

    public LegacyChangeLogRecorder(SyncChangeLogRepository changeLogRepository,
                                   ChangeLogWriter changeLogWriter,
                                   SyncPayloadBuilder payloadBuilder,
                                   AquariumRepository aquariumRepository,
                                   TankFishStockRepository fishStockRepository,
                                   MeasurementRepository measurementRepository,
                                   TankCoralStockRepository coralStockRepository,
                                   TankInvertebrateStockRepository invertebrateStockRepository,
                                   SyncTombstoneRepository tombstoneRepository) {
        this.changeLogRepository = changeLogRepository;
        this.changeLogWriter = changeLogWriter;
        this.payloadBuilder = payloadBuilder;
        this.aquariumRepository = aquariumRepository;
        this.fishStockRepository = fishStockRepository;
        this.measurementRepository = measurementRepository;
        this.coralStockRepository = coralStockRepository;
        this.invertebrateStockRepository = invertebrateStockRepository;
        this.tombstoneRepository = tombstoneRepository;
    }

    /**
     * Records all changes buffered by one committed domain transaction. Called from
     * {@code TransactionSynchronization.afterCompletion}, where no transaction is active —
     * this annotation therefore starts a fresh one, and all entries of the batch commit
     * atomically together.
     */
    @Transactional
    public void record(List<DomainChangeObserver.PendingChange> changes) {
        for (DomainChangeObserver.PendingChange change : changes) {
            recordOne(change);
        }
    }

    private void recordOne(DomainChangeObserver.PendingChange change) {
        SyncOp op = change.op();
        String payload = null;

        if (op != SyncOp.DELETE) {
            Object entity = loadByUuid(change.category(), change.entityUuid());
            if (entity == null) {
                log.warn("Sync change-log: entity vanished before recording — recorded as delete: "
                        + "category={}, entity_uuid={}", change.category(), change.entityUuid());
                op = SyncOp.DELETE;
            } else {
                payload = payloadBuilder.payloadOf(entity);
            }
        }

        if (op == SyncOp.DELETE) {
            // A legacy delete must leave a sync tombstone — otherwise an offline edit of the
            // deleted entity (pushed later) is classified C2 with an empty server document
            // instead of the C3 delete-vs-edit conflict (spec FR-036, T088 Phase C).
            writeTombstone(change.user(), change.category(), change.entityUuid());
        }

        Integer max = changeLogRepository.findMaxRevision(
                change.user().getId(), change.category(), change.entityUuid());
        int revision = (max == null ? 0 : max) + 1;
        changeLogWriter.recordChange(change.user(), change.category(), change.entityUuid(),
                op, revision, payload);
        log.info("Sync change recorded: category={}, entity_uuid={}, user_id={}, op={}, revision={}",
                change.category(), change.entityUuid(), change.user().getId(), op.toValue(), revision);
    }

    /**
     * Writes the tombstone of a legacy delete (same upsert semantics as
     * {@code PushService.writeTombstone}). An existing tombstone (e.g. written by a sync
     * push delete) is kept untouched — the original stamp stays authoritative.
     */
    private void writeTombstone(UserEntity user, String entityType, String entityUuid) {
        if (tombstoneRepository
                .findByUserIdAndEntityTypeAndEntityUuid(user.getId(), entityType, entityUuid)
                .isPresent()) {
            return;
        }
        SyncTombstoneEntity tombstone = new SyncTombstoneEntity();
        tombstone.setUserId(user.getId());
        tombstone.setEntityType(entityType);
        tombstone.setEntityUuid(entityUuid);
        LocalDateTime now = LocalDateTime.now();
        tombstone.setDeletedAt(now);
        tombstone.setExpiresAt(now.plusDays(tombstoneRetentionDays));
        tombstoneRepository.saveAndFlush(tombstone);
    }

    /** Re-loads the entity inside the drain transaction (managed, lazy relations resolvable). */
    private Object loadByUuid(String category, String uuid) {
        return switch (category) {
            case SyncDomainApplier.CATEGORY_TANK -> aquariumRepository.findByUuid(uuid).orElse(null);
            case SyncDomainApplier.CATEGORY_FISH_STOCK -> fishStockRepository.findByUuidAndDeletedAtIsNull(uuid).orElse(null);
            case SyncDomainApplier.CATEGORY_MEASUREMENT -> measurementRepository.findByUuid(uuid).orElse(null);
            case SyncDomainApplier.CATEGORY_CORAL_STOCK -> coralStockRepository.findByUuidAndDeletedAtIsNull(uuid).orElse(null);
            case SyncDomainApplier.CATEGORY_INVERTEBRATE_STOCK ->
                    invertebrateStockRepository.findByUuidAndDeletedAtIsNull(uuid).orElse(null);
            default -> null;
        };
    }

}
