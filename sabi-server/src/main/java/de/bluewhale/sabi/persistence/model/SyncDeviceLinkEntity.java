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
 * Device linked to a Sabi account (spec 008-native-ios-client, data-model.md §2).
 * Upserted on every sync session: carries the last negotiated protocol version and the
 * device's last-seen timestamp (backlog metrics, tombstone ack-gating).
 *
 * <p>Not an {@link Auditable}: the sync metadata tables carry no uuid/optlock/created_on
 * columns. The user is referenced via the scalar FK {@code user_id} (FR-049: every query
 * is filtered by the JWT-resolved user, never by a request payload).
 */
@Table(name = "sync_device_link", schema = "sabi")
@Entity
@IdClass(SyncDeviceLinkId.class)
@Data
@EqualsAndHashCode(exclude = {"user"})
public class SyncDeviceLinkEntity {

    @Id
    @Basic
    @Column(name = "user_id", nullable = false, insertable = true, updatable = true, length = 20, precision = 0)
    private Long userId;

    @Id
    @Basic
    @Column(name = "device_id", nullable = false, insertable = true, updatable = true, length = 64)
    private String deviceId;

    /** Last negotiated X-Sabi-Sync-Version (sync-protocol.md §2). */
    @Basic
    @Column(name = "protocol_version", insertable = true, updatable = true, length = 16)
    private String protocolVersion;

    @Basic
    @Column(name = "last_seen_at", insertable = true, updatable = true)
    private LocalDateTime lastSeenAt;

    /**
     * Last push round that applied at least one change for this device (US5 status
     * surface, FR-038). Stamped by the push service; a rejected/conflict-only batch
     * must not move it (US5 AS3). {@code null} = never synced successfully.
     */
    @Basic
    @Column(name = "last_successful_sync", insertable = true, updatable = true)
    private LocalDateTime lastSuccessfulSync;

    /** Read-only convenience reference to the owning user (same column as {@link #userId}). */
    @ManyToOne(fetch = FetchType.LAZY)
    @JoinColumn(name = "user_id", nullable = false, insertable = false, updatable = false)
    private UserEntity user;

}
