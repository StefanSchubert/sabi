/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.model.sync.SyncOp;
import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.repositories.AquariumRepository;
import de.bluewhale.sabi.persistence.repositories.MeasurementRepository;
import de.bluewhale.sabi.persistence.repositories.TankCoralStockRepository;
import de.bluewhale.sabi.persistence.repositories.TankFishStockRepository;
import de.bluewhale.sabi.persistence.repositories.TankInvertebrateStockRepository;
import jakarta.persistence.EntityManager;
import jakarta.persistence.Query;
import lombok.extern.slf4j.Slf4j;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import java.util.List;
import java.util.Optional;
import java.util.function.Function;

/**
 * Legacy-state backfill for the per-user change stream (spec 008-native-ios-client, T097).
 *
 * <p>Rows that landed in the legacy domain tables before change-log coverage existed (before
 * the T096 observer, or written through paths that bypass it) are invisible to the app's
 * initial sync. This service closes the gap: for one user it finds every domain row of the
 * five sync categories that has <em>no</em> {@code sync_change_log} entry yet (native LEFT
 * JOIN on {@code uuid}) and emits an {@code op=create} entry with revision 1 — the same
 * canonical payload the observer would have recorded, built by {@link SyncPayloadBuilder}.
 *
 * <p><b>Idempotent and incremental</b>: a second call finds no uncovered rows and returns 0;
 * only the gap is filled, existing entries are never touched. The call joins the caller's
 * transaction (wired into {@code SyncSessionService.doStartSession} before the category
 * status is built, so the session's cursors already include the backfilled entries).
 * Concurrent session starts for the same user could in theory both observe the same gap;
 * the worst outcome is a duplicate {@code create} entry with an identical payload, which
 * clients apply idempotently (upsert, same revision 1).
 *
 * <p><b>Soft-deleted rows</b>: the fish/coral/invertebrate tables carry a
 * {@code deleted_at} column (set when their aquarium is removed). The stock repositories
 * filter soft-deleted rows with an explicit {@code deletedAt IS NULL} predicate in every
 * query (provider-independent — the JPA provider is EclipseLink, which does not process
 * Hibernate filtering annotations). This backfill filters live state the same way in its
 * native query ({@code AND d.deleted_at IS NULL} for those three tables): a row deleted
 * before coverage existed gets no create entry — it was never live state.
 *
 * <p><b>Table names</b>: the domain table per category comes from a fixed whitelist in
 * {@link Binding} (never user input) and is interpolated into the native query — the same
 * convention {@code DualIdAliasResolver} uses.
 *
 * <p>Logs are PII-free (FR-051): user_id and counts only.
 */
@Slf4j
@Service
public class ChangeLogBackfillService {

    /**
     * Uncovered rows of one category: domain rows of the user that have no change-log entry.
     * The {@code c.user_id} condition sits in the ON clause (not the WHERE) so the join can
     * use {@code idx_sync_change_log_user_type_id (user_id, entity_type, id)} — there is no
     * index on {@code (entity_type, entity_uuid)}. Covered entities yield only non-NULL
     * {@code c.id} rows and are filtered out; uncovered entities yield exactly one row
     * ({@code d.uuid} is unique per table). Positional parameters: EclipseLink does not
     * reliably bind named parameters in native SQL (the codebase convention, cf.
     * {@code ChangeLogWriter.recordChangeDirect}).
     */
    private static final String UNCOVERED_UUIDS_SQL = """
            SELECT d.uuid
              FROM %s d
              LEFT JOIN sync_change_log c
                ON c.user_id = ? AND c.entity_type = ? AND c.entity_uuid = d.uuid
             WHERE c.id IS NULL
               AND d.user_id = ?
               %s""";

    /** Live-state filter for tables with a soft-delete column (see class javadoc). */
    private static final String LIVE_STATE_FILTER = "AND d.deleted_at IS NULL";

    private final EntityManager entityManager;

    private final ChangeLogWriter changeLogWriter;

    private final SyncPayloadBuilder payloadBuilder;

    /** One binding per sync category — the fixed table-name whitelist and the row loader. */
    private final List<Binding> bindings;

    public ChangeLogBackfillService(EntityManager entityManager,
                                    ChangeLogWriter changeLogWriter,
                                    SyncPayloadBuilder payloadBuilder,
                                    AquariumRepository aquariumRepository,
                                    TankFishStockRepository fishStockRepository,
                                    MeasurementRepository measurementRepository,
                                    TankCoralStockRepository coralStockRepository,
                                    TankInvertebrateStockRepository invertebrateStockRepository) {
        this.entityManager = entityManager;
        this.changeLogWriter = changeLogWriter;
        this.payloadBuilder = payloadBuilder;
        this.bindings = List.of(
                new Binding(SyncDomainApplier.CATEGORY_TANK, "aquarium", "",
                        aquariumRepository::findByUuid),
                new Binding(SyncDomainApplier.CATEGORY_FISH_STOCK, "fish", LIVE_STATE_FILTER,
                        fishStockRepository::findByUuidAndDeletedAtIsNull),
                new Binding(SyncDomainApplier.CATEGORY_CORAL_STOCK, "coral_stock", LIVE_STATE_FILTER,
                        coralStockRepository::findByUuidAndDeletedAtIsNull),
                new Binding(SyncDomainApplier.CATEGORY_INVERTEBRATE_STOCK, "invertebrate_stock",
                        LIVE_STATE_FILTER, invertebrateStockRepository::findByUuidAndDeletedAtIsNull),
                new Binding(SyncDomainApplier.CATEGORY_MEASUREMENT, "measurement", "",
                        measurementRepository::findByUuid));
    }

    /**
     * Emits {@code op=create} (revision 1) change-log entries for all of the user's domain
     * rows without change-log coverage. Joins the caller's transaction, so the entries
     * commit atomically with the session start.
     *
     * @return the number of entries created (0 when the user is already fully covered)
     */
    @Transactional
    public int backfillForUser(UserEntity user) {
        if (user == null || user.getId() == null) {
            throw new IllegalArgumentException("user must be resolved before backfilling");
        }

        int total = 0;
        for (Binding binding : bindings) {
            total += backfillCategory(user, binding);
        }

        if (total > 0) {
            log.info("Sync backfill: user_id={}, entries={}", user.getId(), total);
        }
        return total;
    }

    private int backfillCategory(UserEntity user, Binding binding) {
        Query query = entityManager.createNativeQuery(
                UNCOVERED_UUIDS_SQL.formatted(binding.table(), binding.liveFilter()));
        // Plain positional parameters, bound per occurrence (user id appears in ON and WHERE).
        query.setParameter(1, user.getId());
        query.setParameter(2, binding.category());
        query.setParameter(3, user.getId());

        @SuppressWarnings("unchecked")
        List<String> uncoveredUuids = query.getResultList(); // single CHAR(36) column

        int count = 0;
        for (String uuid : uncoveredUuids) {
            Optional<?> entity = binding.loader().apply(uuid);
            if (entity.isEmpty()) {
                // Defense in depth: the row vanished between the native query and the load
                // (concurrent hard delete) — nothing to backfill.
                continue;
            }
            changeLogWriter.recordChange(user, binding.category(), uuid, SyncOp.CREATE, 1,
                    payloadBuilder.payloadOf(entity.get()));
            count++;
        }
        return count;
    }

    /**
     * Wire category, its legacy table (fixed whitelist), the live-state filter for tables
     * with a soft-delete column and the row loader by UUID.
     */
    private record Binding(String category, String table, String liveFilter,
                           Function<String, Optional<?>> loader) {
    }

}
