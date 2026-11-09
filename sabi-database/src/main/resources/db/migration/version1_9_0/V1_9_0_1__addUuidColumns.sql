/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

-- M0 step 1 of 2 (research R3): add a nullable `uuid` column plus a unique
-- index to every domain table, preparing the full UUIDv7 identity migration.
--
-- Migration shape (R3):
--   1. add nullable `uuid CHAR(36)` + unique index        <- this script (V1_9_0_1)
--   2. backfill UUIDv7 values in deterministic PK order   <- V1_9_0_2
--   3. make `uuid` non-nullable                            <- V1_9_0_2
--
-- Numeric auto-increment PKs are KEPT as legacy IDs. The dual-ID alias layer
-- in the unversioned controllers maps numeric <-> UUID so the webclient's
-- legacy routes keep working byte-for-byte (SC-006).
--
-- All 45 tables of the current schema are covered (enumerated from the
-- Flyway history on 2026-11-09). The column stays NULL until the backfill
-- runs, so this migration is safe to apply while the application keeps
-- writing rows. NULLs do not collide in the unique index (MariaDB semantics).

ALTER TABLE `aquarium`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_aquarium_uuid` (`uuid`);

ALTER TABLE `aquarium_dosing`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_aquarium_dosing_uuid` (`uuid`);

ALTER TABLE `aquarium_event`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_aquarium_event_uuid` (`uuid`);

ALTER TABLE `aquarium_maintenance`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_aquarium_maintenance_uuid` (`uuid`);

ALTER TABLE `aquarium_maintenance_profile`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_aquarium_maintenance_profile_uuid` (`uuid`);

ALTER TABLE `aquarium_photo`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_aquarium_photo_uuid` (`uuid`);

ALTER TABLE `coral_catalogue`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_coral_catalogue_uuid` (`uuid`);

ALTER TABLE `coral_catalogue_i18n`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_coral_catalogue_i18n_uuid` (`uuid`);

ALTER TABLE `coral_growth_history`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_coral_growth_history_uuid` (`uuid`);

ALTER TABLE `coral_photo`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_coral_photo_uuid` (`uuid`);

ALTER TABLE `coral_polyp_condition`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_coral_polyp_condition_uuid` (`uuid`);

ALTER TABLE `coral_stock`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_coral_stock_uuid` (`uuid`);

ALTER TABLE `fish`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_fish_uuid` (`uuid`);

ALTER TABLE `fish_catalogue`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_fish_catalogue_uuid` (`uuid`);

ALTER TABLE `fish_catalogue_i18n`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_fish_catalogue_i18n_uuid` (`uuid`);

ALTER TABLE `fish_photo`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_fish_photo_uuid` (`uuid`);

ALTER TABLE `fish_role`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_fish_role_uuid` (`uuid`);

ALTER TABLE `fish_role_assignment`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_fish_role_assignment_uuid` (`uuid`);

ALTER TABLE `fish_size_history`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_fish_size_history_uuid` (`uuid`);

ALTER TABLE `invertebrate_catalogue`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_invertebrate_catalogue_uuid` (`uuid`);

ALTER TABLE `invertebrate_catalogue_i18n`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_invertebrate_catalogue_i18n_uuid` (`uuid`);

ALTER TABLE `invertebrate_photo`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_invertebrate_photo_uuid` (`uuid`);

ALTER TABLE `invertebrate_stock`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_invertebrate_stock_uuid` (`uuid`);

ALTER TABLE `invertebrate_stock_ecological_roles`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_invertebrate_stock_ecological_roles_uuid` (`uuid`);

ALTER TABLE `invertebrate_water_sensitivity`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_invertebrate_water_sensitivity_uuid` (`uuid`);

ALTER TABLE `localized_fish_role`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_localized_fish_role_uuid` (`uuid`);

ALTER TABLE `localized_motd`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_localized_motd_uuid` (`uuid`);

ALTER TABLE `localized_parameter`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_localized_parameter_uuid` (`uuid`);

ALTER TABLE `localized_plague`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_localized_plague_uuid` (`uuid`);

ALTER TABLE `localized_plague_status`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_localized_plague_status_uuid` (`uuid`);

ALTER TABLE `localized_unit`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_localized_unit_uuid` (`uuid`);

ALTER TABLE `measurement`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_measurement_uuid` (`uuid`);

ALTER TABLE `motd`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_motd_uuid` (`uuid`);

ALTER TABLE `oidc_provider_link`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_oidc_provider_link_uuid` (`uuid`);

ALTER TABLE `parameter`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_parameter_uuid` (`uuid`);

ALTER TABLE `plague`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_plague_uuid` (`uuid`);

ALTER TABLE `plague_record`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_plague_record_uuid` (`uuid`);

ALTER TABLE `plague_status`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_plague_status_uuid` (`uuid`);

ALTER TABLE `public_report_link`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_public_report_link_uuid` (`uuid`);

ALTER TABLE `remedy`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_remedy_uuid` (`uuid`);

ALTER TABLE `reminder_delivery_record`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_reminder_delivery_record_uuid` (`uuid`);

ALTER TABLE `treatment`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_treatment_uuid` (`uuid`);

ALTER TABLE `unit`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_unit_uuid` (`uuid`);

ALTER TABLE `user_measurement_reminder`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_user_measurement_reminder_uuid` (`uuid`);

ALTER TABLE `users`
    ADD COLUMN `uuid` CHAR(36) NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2',
    ADD UNIQUE KEY `uq_users_uuid` (`uuid`);
