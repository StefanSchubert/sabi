/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.persistence.repositories;

import de.bluewhale.sabi.persistence.model.SyncChangeLogEntity;
import org.springframework.data.domain.Pageable;
import org.springframework.data.jpa.repository.JpaRepository;
import org.springframework.data.jpa.repository.Query;
import org.springframework.data.repository.query.Param;

import java.util.List;

/**
 * Repository of the per-user sync change stream (spec 008-native-ios-client,
 * data-model.md §2). All queries are filtered by the JWT-resolved user id (FR-049).
 */
public interface SyncChangeLogRepository extends JpaRepository<SyncChangeLogEntity, Long> {

    /**
     * Per-category server cursors: MAX(id) per entity_type for one user.
     * Categories without any change are absent from the result — the session response
     * omits them (contracts/sync-api.md, POST /session).
     *
     * @return rows of {@code [entityType (String), maxId (Long)]}
     */
    @Query("SELECT e.entityType, MAX(e.id) FROM SyncChangeLogEntity e " +
           "WHERE e.userId = :userId GROUP BY e.entityType")
    List<Object[]> findMaxIdPerEntityType(@Param("userId") Long userId);

    /**
     * Backlog of one category: number of changes a device with the given ack cursor
     * has not pulled yet ({@code pendingRemoteChanges} in the session response).
     */
    long countByUserIdAndEntityTypeAndIdGreaterThan(Long userId, String entityType, Long id);

    /**
     * Total change-log rows of one user across all categories.
     */
    long countByUserId(Long userId);

    /**
     * Paged pull (contracts/sync-api.md, GET /changes): changes of one category for one
     * user strictly after {@code id}, in ascending id (= seq) order, limited by the page.
     * The caller requests {@code limit + 1} rows to detect whether a next page exists.
     */
    List<SyncChangeLogEntity> findByIdGreaterThanAndUserIdAndEntityTypeOrderByIdAsc(
            Long id, Long userId, String entityType, Pageable pageable);

    /**
     * Server-wide pending backlog per category: change-log rows beyond the MIN
     * ack_cursor across all devices of the owning user (0 when the category was never
     * acked). Feeds the {@code sabi_sync_pending_backlog} gauge (T018, FR-057).
     *
     * @return rows of {@code [entityType (String), pendingCount (Long)]}
     */
    @Query("SELECT e.entityType, COUNT(e.id) FROM SyncChangeLogEntity e " +
           "WHERE e.id > COALESCE((SELECT MIN(c.ackCursor) FROM SyncDeviceCheckpointEntity c " +
           "WHERE c.userId = e.userId AND c.category = e.entityType), 0) " +
           "GROUP BY e.entityType")
    List<Object[]> findTotalPendingPerEntityType();

    /**
     * Current server revision of one entity for the owning user: MAX(revision) over its
     * change-log rows, or {@code null} when the entity has no change yet (the push
     * service treats that as revision 0, sync-protocol.md §3.3).
     *
     * <p>JPQL — used by the push/merge services and by {@code LegacyChangeLogRecorder}
     * (the post-commit drain of the domain-write observer). The JPA lifecycle callbacks
     * themselves must NOT query mid-flush (EclipseLink corrupts the unit of work) — they
     * buffer plain values and defer all queries to this drain transaction.
     */
    @Query("SELECT MAX(e.revision) FROM SyncChangeLogEntity e " +
            "WHERE e.userId = :userId AND e.entityType = :entityType AND e.entityUuid = :entityUuid")
    Integer findMaxRevision(@Param("userId") Long userId,
                            @Param("entityType") String entityType,
                            @Param("entityUuid") String entityUuid);

    /**
     * The newest change-log row of one entity for the owning user (highest revision,
     * id as tie-break) — its payload is the server's current document, attached to
     * {@code C2} conflict results (sync-protocol.md §4).
     */
    SyncChangeLogEntity findFirstByUserIdAndEntityTypeAndEntityUuidOrderByRevisionDescIdDesc(
            Long userId, String entityType, String entityUuid);

    /**
     * Change-sequence (id) of the newest {@code delete} change of one entity for the
     * owning user — the ack position a device must have passed before the entity's
     * tombstone may be purged (ack-gated purge, R6). {@code null} when no delete change
     * is recorded (the row was pruned or the entity was never deleted).
     */
    @Query("SELECT MAX(e.id) FROM SyncChangeLogEntity e " +
            "WHERE e.userId = :userId AND e.entityType = :entityType " +
            "AND e.entityUuid = :entityUuid AND e.op = 'delete'")
    Long findMaxDeleteSeq(@Param("userId") Long userId,
                          @Param("entityType") String entityType,
                          @Param("entityUuid") String entityUuid);

    /**
     * The newest change-log row of EVERY entity of one user (US4 merge detection):
     * the row with the MAX(id) per {@code (entityType, entityUuid)}. A row with
     * {@code op = 'delete'} marks a tombstoned entity; anything else is live and its
     * payload is the current document.
     */
    @Query("SELECT e FROM SyncChangeLogEntity e WHERE e.userId = :userId AND e.id IN (" +
            "SELECT MAX(e2.id) FROM SyncChangeLogEntity e2 WHERE e2.userId = :userId " +
            "GROUP BY e2.entityType, e2.entityUuid)")
    List<SyncChangeLogEntity> findLatestRowPerEntity(@Param("userId") Long userId);

    /**
     * The FIRST change-sequence (MIN(id)) per {@code (entityType, entityUuid)} of one
     * user (US4 merge detection) — the age of the entity, used to label the older
     * copy as {@code serverEntityUuid} and the newer one as {@code localEntityUuid}.
     *
     * @return rows of {@code [entityType (String), entityUuid (String), firstSeq (Long)]}
     */
    @Query("SELECT e.entityType, e.entityUuid, MIN(e.id) FROM SyncChangeLogEntity e " +
            "WHERE e.userId = :userId GROUP BY e.entityType, e.entityUuid")
    List<Object[]> findFirstSeqPerEntity(@Param("userId") Long userId);

}
