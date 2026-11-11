/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.persistence.repositories;

import de.bluewhale.sabi.persistence.model.SyncDeviceLinkId;
import de.bluewhale.sabi.persistence.model.SyncDeviceLinkEntity;
import org.springframework.data.jpa.repository.JpaRepository;

import java.util.List;
import java.util.Optional;

/**
 * Repository of the linked sync devices (spec 008-native-ios-client, data-model.md §2).
 * All queries are filtered by the JWT-resolved user id (FR-049).
 */
public interface SyncDeviceLinkRepository extends JpaRepository<SyncDeviceLinkEntity, SyncDeviceLinkId> {

    Optional<SyncDeviceLinkEntity> findByUserIdAndDeviceId(Long userId, String deviceId);

    /** All sync devices linked to the user (drives ack-gated tombstone purging, R6). */
    List<SyncDeviceLinkEntity> findByUserId(Long userId);

}
