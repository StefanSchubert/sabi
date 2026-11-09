/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.persistence.repositories;

import de.bluewhale.sabi.persistence.model.SyncChangeLogEntity;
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

}
