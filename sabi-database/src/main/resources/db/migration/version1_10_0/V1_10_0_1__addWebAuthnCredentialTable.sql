/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

-- Passkey (WebAuthn) authentication: one passkey per user (sabi profile feature).
-- credential_id and public_key are personal-adjacent security material: the row is
-- removed automatically via ON DELETE CASCADE when the user account is deleted (GDPR).

CREATE TABLE `webauthn_credential`
(
    `id`            BIGINT(20) UNSIGNED NOT NULL AUTO_INCREMENT,
    `user_id`       BIGINT(20) UNSIGNED NOT NULL COMMENT 'FK → users.id; at most one passkey per user',
    `credential_id` VARBINARY(255)      NOT NULL COMMENT 'WebAuthn credential ID (raw bytes; base64url in the API)',
    `public_key`    VARBINARY(1024)     NOT NULL COMMENT 'COSE public key, X.509 encoded (java.security.PublicKey)',
    `key_algorithm` VARCHAR(16)         NOT NULL COMMENT 'COSE algorithm identifier, e.g. ES256 / RS256',
    `sign_count`    BIGINT(20) UNSIGNED NOT NULL DEFAULT 0 COMMENT 'Authenticator signature counter (cloned-authenticator detection)',
    `created_on`    TIMESTAMP           NOT NULL DEFAULT CURRENT_TIMESTAMP,
    `lastmod_on`    TIMESTAMP           NOT NULL DEFAULT CURRENT_TIMESTAMP,
    `optlock`       INT UNSIGNED        NOT NULL DEFAULT 0,
    `uuid`          CHAR(36)            NOT NULL COMMENT 'Canonical UUIDv7 identity (M0)',
    PRIMARY KEY (`id`),
    UNIQUE KEY `uq_webauthn_credential_user` (`user_id`),
    UNIQUE KEY `uq_webauthn_credential_credential_id` (`credential_id`),
    UNIQUE KEY `uq_webauthn_credential_uuid` (`uuid`),
    CONSTRAINT `fk_webauthn_user`
        FOREIGN KEY (`user_id`) REFERENCES `users` (`id`)
        ON DELETE CASCADE
)
    ENGINE = InnoDB
    AUTO_INCREMENT = 1
    DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_unicode_ci
    COMMENT = 'Passkey (WebAuthn) credentials: one row per user, deleted via CASCADE on account removal';
