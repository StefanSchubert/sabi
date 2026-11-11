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
 * Idempotency record of the sync push API (spec 008-native-ios-client, data-model.md §2).
 * One row per accepted push item, keyed by the client's stable {@code idempotencyKey}
 * (FR-019/FR-029): a re-sent item replays the stored {@code result} without
 * re-applying the change.
 *
 * <p>{@code request_hash} is the SHA-256 of the normalized item (category, op,
 * entityUuid, baseRevision, payload). Reusing a key with a DIFFERENT payload is
 * rejected with {@code SYNC_IDEMPOTENCY_MISMATCH} — the stored result stays intact.
 *
 * <p>Not an {@link Auditable}: the sync metadata tables carry no uuid/optlock/created_on
 * columns. The user is referenced via the scalar FK {@code user_id} (FR-049: every query
 * is filtered by the JWT-resolved user, never by a request payload).
 */
@Table(name = "sync_idempotency", schema = "sabi")
@Entity
@IdClass(SyncIdempotencyId.class)
@Data
@EqualsAndHashCode(exclude = {"user"})
public class SyncIdempotencyEntity {

    /** Client-stable key, one per logical change (FR-029). */
    @Id
    @Basic
    @Column(name = "idempotency_key", nullable = false, insertable = true, updatable = true, length = 64)
    private String idempotencyKey;

    @Id
    @Basic
    @Column(name = "user_id", nullable = false, insertable = true, updatable = true, length = 20, precision = 0)
    private Long userId;

    /** SHA-256 of the normalized item; mismatch = key reuse with a different payload. */
    @Basic
    @Column(name = "request_hash", insertable = true, updatable = true, length = 64)
    private String requestHash;

    /** Stored per-item push result (JSON), replayed without re-applying (FR-029). */
    @Basic
    @Column(name = "result", insertable = true, updatable = true)
    private String result;

    @Basic
    @Column(name = "created_at", nullable = false, insertable = true, updatable = true)
    private LocalDateTime createdAt;

    /** Read-only convenience reference to the owning user (same column as {@link #userId}). */
    @ManyToOne(fetch = FetchType.LAZY)
    @JoinColumn(name = "user_id", nullable = false, insertable = false, updatable = false)
    private UserEntity user;

}
