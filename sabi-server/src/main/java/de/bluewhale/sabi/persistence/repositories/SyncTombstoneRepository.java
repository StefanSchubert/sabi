/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.persistence.repositories;

import de.bluewhale.sabi.persistence.model.SyncTombstoneEntity;
import de.bluewhale.sabi.persistence.model.SyncTombstoneId;
import org.springframework.data.jpa.repository.JpaRepository;

import java.time.LocalDateTime;
import java.util.List;
import java.util.Optional;

/**
 * Repository of the sync deletion tombstones (spec 008-native-ios-client,
 * data-model.md §2). All lookups are filtered by the JWT-resolved user id (FR-049).
 */
public interface SyncTombstoneRepository extends JpaRepository<SyncTombstoneEntity, SyncTombstoneId> {

    /** The tombstone of one entity for the owning user, if it exists. */
    Optional<SyncTombstoneEntity> findByUserIdAndEntityTypeAndEntityUuid(Long userId, String entityType,
                                                                          String entityUuid);

    /** All tombstones whose retention has passed (purge candidates, R6). */
    List<SyncTombstoneEntity> findByExpiresAtBefore(LocalDateTime expiresAt);

}
