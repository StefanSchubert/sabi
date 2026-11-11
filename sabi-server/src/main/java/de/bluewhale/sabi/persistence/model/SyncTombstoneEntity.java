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
 * Deletion tombstone of the sync service (spec 008-native-ios-client, data-model.md §2).
 * Written when a {@code delete} change is accepted; propagated to clients via
 * {@code sync_change_log} ({@code op=delete}, no payload — FR-027).
 *
 * <p>{@code expires_at} is {@code deleted_at + retention} (default 180 days, R6); the
 * purge is ack-gated — a tombstone is only removed once all device checkpoints passed
 * the delete's change-sequence (FR-028).
 *
 * <p>Not an {@link Auditable}: the sync metadata tables carry no uuid/optlock/created_on
 * columns. The user is referenced via the scalar FK {@code user_id} (FR-049: every query
 * is filtered by the JWT-resolved user, never by a request payload).
 */
@Table(name = "sync_tombstone", schema = "sabi")
@Entity
@IdClass(SyncTombstoneId.class)
@Data
@EqualsAndHashCode(exclude = {"user"})
public class SyncTombstoneEntity {

    @Id
    @Basic
    @Column(name = "user_id", nullable = false, insertable = true, updatable = true, length = 20, precision = 0)
    private Long userId;

    /** Data category; matches {@code sync_change_log.entity_type}. */
    @Id
    @Basic
    @Column(name = "entity_type", nullable = false, insertable = true, updatable = true, length = 64)
    private String entityType;

    /** Canonical UUIDv7 identity of the deleted entity. */
    @Id
    @Basic
    @Column(name = "entity_uuid", nullable = false, insertable = true, updatable = true, length = 36)
    private String entityUuid;

    @Basic
    @Column(name = "deleted_at", nullable = false, insertable = true, updatable = true)
    private LocalDateTime deletedAt;

    /** {@code deleted_at + retention} (default 180 days, R6); the purge is ack-gated. */
    @Basic
    @Column(name = "expires_at", nullable = false, insertable = true, updatable = true)
    private LocalDateTime expiresAt;

    /** Read-only convenience reference to the owning user (same column as {@link #userId}). */
    @ManyToOne(fetch = FetchType.LAZY)
    @JoinColumn(name = "user_id", nullable = false, insertable = false, updatable = false)
    private UserEntity user;

}
