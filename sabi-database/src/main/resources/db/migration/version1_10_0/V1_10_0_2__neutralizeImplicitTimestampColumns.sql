/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

-- Incident 2026-12-22 (see INCIDENT.md): with explicit_defaults_for_timestamp=0
-- (the default on MariaDB 10.x, i.e. production), the first NOT NULL TIMESTAMP column of
-- a table that has no explicit DEFAULT silently becomes
-- "DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP". The V1_9_0_2 uuid backfill
-- (raw batch UPDATE ... SET uuid=... WHERE uuid IS NULL) therefore rewrote those business
-- date columns to the migration timestamp (2026-12-22 15:06) on every touched legacy row,
-- bypassing JPA while created_on/lastmod_on/optlock stayed untouched.
--
-- Fix: convert the affected columns to DATETIME. DATETIME carries no implicit default /
-- on-update semantics in any MariaDB version, and the app already reads/writes these
-- columns as JDBC timestamps, so no entity changes are required. Newer tables such as
-- invertebrate_stock already use DATETIME for the same reason.

ALTER TABLE `measurement`        MODIFY COLUMN `measured_on`  DATETIME NOT NULL;
ALTER TABLE `plague_record`      MODIFY COLUMN `observed_on`  DATETIME NOT NULL;
ALTER TABLE `motd`               MODIFY COLUMN `publish_date` DATETIME NOT NULL;

-- Nullable first-TS columns: on MariaDB 12.x (dev) verified NOT to carry the implicit
-- attribute (nullable => plain DEFAULT NULL), but converting them as well keeps the schema
-- immune regardless of server version. Production still runs MariaDB 10.3, where the exact
-- behavior for nullable columns should be double-checked via SHOW CREATE TABLE during the
-- data repair.
-- aquarium.inception_date: not touched — it was renamed from setup_date and converted to
-- DATE back in V1_0_0_7, so it never carried TIMESTAMP semantics.
ALTER TABLE `coral_stock`        MODIFY COLUMN `deleted_at`   DATETIME NULL;
ALTER TABLE `invertebrate_stock` MODIFY COLUMN `deleted_at`   DATETIME NULL;
