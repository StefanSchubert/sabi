/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

-- Sync metadata tables for the sync service (spec 008-native-ios-client, data-model.md §2).
-- All tables are user-scoped: every query filters by user_id resolved from the JWT (FR-049),
-- never from a request payload. utf8mb4: the JSON payloads carry arbitrary client data
-- (including 4-byte characters).
--
-- Note: data-model.md sketches entity_type / op / idempotency_key / device_id / scope as TEXT,
-- but MySQL/MariaDB cannot index or put TEXT columns into a PRIMARY KEY without a prefix
-- length — bounded VARCHARs are used instead (the values are short enum-like strings or keys).
-- User FKs intentionally have no ON DELETE CASCADE (existing schema convention): account
-- deletion removes the user's sync rows at application level before deleting the user (GDPR).
--
-- Deviation from data-model.md §2 (documented 2026-11-09): the spec references "linked
-- devices' checkpoints" for change-log retention and tombstone ack-gating (R6) and defines
-- per-category cursors in POST /sync/ack, but §2 sketches no storage for them.
-- sync_device_checkpoint fills that gap: one row per (user, device, category) holding the
-- last acknowledged sync_change_log.id. A JSON column on sync_device_link was rejected —
-- MIN(cursor) across devices and per-category pending counts must stay SQL-queryable.

CREATE TABLE `sync_change_log`
(
    `id`          BIGINT(20) UNSIGNED NOT NULL AUTO_INCREMENT COMMENT 'Cursor value: monotonic per (user_id, entity_type)',
    `user_id`     BIGINT(20) UNSIGNED NOT NULL,
    `entity_type` VARCHAR(64)         NOT NULL COMMENT 'Data category, e.g. tank, fish, measurement',
    `entity_uuid` CHAR(36)            NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); polymorphic, no FK',
    `op`          VARCHAR(16)         NOT NULL COMMENT 'create, update or delete',
    `revision`    INTEGER             NOT NULL COMMENT 'Monotonic per-entity revision (FR-026)',
    `payload`     JSON                NULL COMMENT 'Change payload; delete ops carry no payload',
    `created_at`  TIMESTAMP           NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`id`),
    KEY `idx_sync_change_log_user_type_id` (`user_id`, `entity_type`, `id`),
    CONSTRAINT `fk_sync_change_log_user`
        FOREIGN KEY (`user_id`) REFERENCES `users` (`id`)
)
    ENGINE = InnoDB
    AUTO_INCREMENT = 1
    DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_unicode_ci
    COMMENT = 'Server-side per-user change stream; sync cursor is id (FR-028)';

CREATE TABLE `sync_tombstone`
(
    `user_id`     BIGINT(20) UNSIGNED NOT NULL,
    `entity_type` VARCHAR(64)         NOT NULL,
    `entity_uuid` CHAR(36)            NOT NULL,
    `deleted_at`  TIMESTAMP           NOT NULL DEFAULT CURRENT_TIMESTAMP,
    `expires_at`  TIMESTAMP           NOT NULL COMMENT 'deleted_at + retention (default 180 d, R6); purge is ack-gated',
    PRIMARY KEY (`user_id`, `entity_type`, `entity_uuid`),
    KEY `idx_sync_tombstone_expires_at` (`expires_at`),
    CONSTRAINT `fk_sync_tombstone_user`
        FOREIGN KEY (`user_id`) REFERENCES `users` (`id`)
)
    ENGINE = InnoDB
    DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_unicode_ci
    COMMENT = 'Deletion tombstones propagated via sync_change_log (op=delete), FR-027';

CREATE TABLE `sync_idempotency`
(
    `idempotency_key` VARCHAR(64)       NOT NULL,
    `user_id`         BIGINT(20) UNSIGNED NOT NULL,
    `request_hash`    CHAR(64)            NULL COMMENT 'SHA-256 of the normalized batch; mismatch = key reuse with a different payload',
    `result`          JSON                NULL COMMENT 'Stored per-item ack response, replayed without re-applying (FR-029)',
    `created_at`      TIMESTAMP           NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`idempotency_key`, `user_id`),
    KEY `idx_sync_idempotency_created_at` (`created_at`),
    CONSTRAINT `fk_sync_idempotency_user`
        FOREIGN KEY (`user_id`) REFERENCES `users` (`id`)
)
    ENGINE = InnoDB
    DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_unicode_ci
    COMMENT = 'Dedup of re-sent push batches (FR-019/FR-029); pruned after a fixed window';

CREATE TABLE `sync_device_link`
(
    `user_id`          BIGINT(20) UNSIGNED NOT NULL,
    `device_id`        VARCHAR(64)         NOT NULL,
    `protocol_version` VARCHAR(16)         NULL COMMENT 'Last negotiated X-Sabi-Sync-Version',
    `last_seen_at`     TIMESTAMP           NULL,
    PRIMARY KEY (`user_id`, `device_id`),
    CONSTRAINT `fk_sync_device_link_user`
        FOREIGN KEY (`user_id`) REFERENCES `users` (`id`)
)
    ENGINE = InnoDB
    DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_unicode_ci
    COMMENT = 'Devices linked to an account; tombstone ack-gating + per-device backlog metrics';

CREATE TABLE `sync_device_checkpoint`
(
    `user_id`    BIGINT(20) UNSIGNED NOT NULL,
    `device_id`  VARCHAR(64)         NOT NULL,
    `category`   VARCHAR(64)         NOT NULL COMMENT 'Data category; matches sync_change_log.entity_type',
    `ack_cursor` BIGINT(20) UNSIGNED NOT NULL DEFAULT 0 COMMENT 'Last acknowledged sync_change_log.id for this category (0 = nothing acked yet). Column named ack_cursor because CURSOR is a reserved word in MariaDB',
    `updated_at` TIMESTAMP           NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`user_id`, `device_id`, `category`),
    CONSTRAINT `fk_sync_device_checkpoint_user`
        FOREIGN KEY (`user_id`) REFERENCES `users` (`id`),
    CONSTRAINT `fk_sync_device_checkpoint_link`
        FOREIGN KEY (`user_id`, `device_id`) REFERENCES `sync_device_link` (`user_id`, `device_id`)
        ON DELETE CASCADE
)
    ENGINE = InnoDB
    DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_unicode_ci
    COMMENT = 'Per-device, per-category acknowledged pull position; drives pendingRemoteChanges, change-log pruning and tombstone ack-gating (R6, FR-028)';

CREATE TABLE `sync_consent`
(
    `user_id`    BIGINT(20) UNSIGNED NOT NULL,
    `scope`      VARCHAR(64)         NOT NULL COMMENT 'Open-science consent scope (FR-053)',
    `granted_at` TIMESTAMP           NULL,
    `revoked_at` TIMESTAMP           NULL,
    PRIMARY KEY (`user_id`, `scope`),
    CONSTRAINT `fk_sync_consent_user`
        FOREIGN KEY (`user_id`) REFERENCES `users` (`id`)
)
    ENGINE = InnoDB
    DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_unicode_ci
    COMMENT = 'Server-side record of open-science consent, synced via the normal push path';
