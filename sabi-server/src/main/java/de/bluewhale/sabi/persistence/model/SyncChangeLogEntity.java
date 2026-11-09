/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.persistence.model;

import jakarta.persistence.Basic;
import jakarta.persistence.Column;
import jakarta.persistence.Entity;
import jakarta.persistence.FetchType;
import jakarta.persistence.GeneratedValue;
import jakarta.persistence.GenerationType;
import jakarta.persistence.Id;
import jakarta.persistence.JoinColumn;
import jakarta.persistence.ManyToOne;
import jakarta.persistence.Table;
import lombok.Data;
import lombok.EqualsAndHashCode;

import java.time.LocalDateTime;

/**
 * Server-side per-user change stream of the sync service (spec 008-native-ios-client,
 * data-model.md §2). The {@code id} (AUTO_INCREMENT) is the sync cursor value —
 * monotonic per user, shared across categories.
 *
 * <p>Not an {@link Auditable}: the sync metadata tables carry no uuid/optlock/created_on
 * columns. The user is referenced via the scalar FK {@code user_id} (FR-049: every query
 * is filtered by the JWT-resolved user, never by a request payload).
 *
 * <p>{@code payload} is mapped as raw JSON text (String): it is opaque to the server
 * (forward compatibility, sync-protocol.md §3.1) and only parsed into a JsonNode when
 * building pull responses.
 */
@Table(name = "sync_change_log", schema = "sabi")
@Entity
@Data
@EqualsAndHashCode(exclude = {"user"})
public class SyncChangeLogEntity {

    @Id
    @GeneratedValue(strategy = GenerationType.IDENTITY)
    @Column(name = "id", nullable = false, insertable = true, updatable = true, length = 20, precision = 0)
    private Long id;

    @Basic
    @Column(name = "user_id", nullable = false, insertable = true, updatable = true, length = 20, precision = 0)
    private Long userId;

    /** Data category, e.g. tank, fish, measurement (mirrors the client's outbox categories). */
    @Basic
    @Column(name = "entity_type", nullable = false, insertable = true, updatable = true, length = 64)
    private String entityType;

    /** Canonical UUIDv7 identity of the affected entity (polymorphic, no FK). */
    @Basic
    @Column(name = "entity_uuid", nullable = false, insertable = true, updatable = true, length = 36)
    private String entityUuid;

    /** create, update or delete. */
    @Basic
    @Column(name = "op", nullable = false, insertable = true, updatable = true, length = 16)
    private String op;

    /** Monotonic per-entity revision as of this change (FR-026). */
    @Basic
    @Column(name = "revision", nullable = false, insertable = true, updatable = true)
    private Integer revision;

    /** Opaque entity document; delete ops carry no payload. */
    @Basic
    @Column(name = "payload", insertable = true, updatable = true, columnDefinition = "JSON")
    private String payload;

    @Basic
    @Column(name = "created_at", nullable = false, insertable = true, updatable = false)
    private LocalDateTime createdAt;

    /** Read-only convenience reference to the owning user (same column as {@link #userId}). */
    @ManyToOne(fetch = FetchType.LAZY)
    @JoinColumn(name = "user_id", nullable = false, insertable = false, updatable = false)
    private UserEntity user;

}
