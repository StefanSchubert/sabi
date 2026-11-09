/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.persistence.model;

import jakarta.persistence.Basic;
import jakarta.persistence.Column;
import jakarta.persistence.Entity;
import jakarta.persistence.FetchType;
import jakarta.persistence.Id;
import jakarta.persistence.IdClass;
import jakarta.persistence.JoinColumn;
import jakarta.persistence.ManyToOne;
import jakarta.persistence.Table;
import lombok.Data;
import lombok.EqualsAndHashCode;

import java.time.LocalDateTime;

/**
 * Per-device, per-category acknowledged pull position (spec 008-native-ios-client,
 * data-model.md §2). The {@code ack_cursor} is the last acknowledged
 * {@code sync_change_log.id} for the category (0 = nothing acked yet).
 *
 * <p>Advanced by {@code POST /sync/ack}; drives {@code pendingRemoteChanges} in the
 * session response, change-log pruning (prune after MIN ack_cursor across devices passes
 * an entry) and tombstone ack-gated purge (R6, FR-028).
 *
 * <p>Not an {@link Auditable}: the sync metadata tables carry no uuid/optlock/created_on
 * columns. The user is referenced via the scalar FK {@code user_id} (FR-049: every query
 * is filtered by the JWT-resolved user, never by a request payload).
 */
@Table(name = "sync_device_checkpoint", schema = "sabi")
@Entity
@IdClass(SyncDeviceCheckpointId.class)
@Data
@EqualsAndHashCode(exclude = {"user"})
public class SyncDeviceCheckpointEntity {

    @Id
    @Basic
    @Column(name = "user_id", nullable = false, insertable = true, updatable = true, length = 20, precision = 0)
    private Long userId;

    @Id
    @Basic
    @Column(name = "device_id", nullable = false, insertable = true, updatable = true, length = 64)
    private String deviceId;

    /** Data category; matches {@code sync_change_log.entity_type}. */
    @Id
    @Basic
    @Column(name = "category", nullable = false, insertable = true, updatable = true, length = 64)
    private String category;

    /** Last acknowledged sync_change_log.id for this category (0 = nothing acked yet). */
    @Basic
    @Column(name = "ack_cursor", nullable = false, insertable = true, updatable = true, length = 20, precision = 0)
    private Long ackCursor;

    @Basic
    @Column(name = "updated_at", nullable = false, insertable = true, updatable = true)
    private LocalDateTime updatedAt;

    /** Read-only convenience reference to the owning user (same column as {@link #userId}). */
    @ManyToOne(fetch = FetchType.LAZY)
    @JoinColumn(name = "user_id", nullable = false, insertable = false, updatable = false)
    private UserEntity user;

}
