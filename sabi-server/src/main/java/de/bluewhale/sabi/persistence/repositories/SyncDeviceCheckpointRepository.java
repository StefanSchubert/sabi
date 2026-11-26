/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.persistence.repositories;

import de.bluewhale.sabi.persistence.model.SyncDeviceCheckpointEntity;
import de.bluewhale.sabi.persistence.model.SyncDeviceCheckpointId;
import org.springframework.data.jpa.repository.JpaRepository;

import java.util.List;
import java.util.Optional;

/**
 * Repository of the per-device, per-category sync checkpoints (spec 008-native-ios-client,
 * data-model.md §2). All queries are filtered by the JWT-resolved user id (FR-049).
 */
public interface SyncDeviceCheckpointRepository extends JpaRepository<SyncDeviceCheckpointEntity, SyncDeviceCheckpointId> {

    /** All category checkpoints of one device (e.g. for the status endpoint). */
    List<SyncDeviceCheckpointEntity> findByUserIdAndDeviceId(Long userId, String deviceId);

    /**
     * All category checkpoints of the user across ALL of his devices — drives the
     * per-user pending status (MIN ack cursor per category, T064).
     */
    List<SyncDeviceCheckpointEntity> findByUserId(Long userId);

    /** Checkpoint of one category for one device; empty when the device never acked it. */
    Optional<SyncDeviceCheckpointEntity> findByUserIdAndDeviceIdAndCategory(Long userId, String deviceId, String category);

}
