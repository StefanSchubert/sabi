/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

-- M0 steps 2-3 of R3 (specs/008-native-ios-client/research.md): backfill every
-- `uuid` column added by V1_9_0_1 with a deterministic UUIDv7 value, then make
-- the column NOT NULL. Numeric auto-increment PKs are kept as legacy IDs (the
-- dual-ID alias layer in the unversioned controllers maps numeric <-> UUID).
--
-- UUIDv7 layout (RFC 9562):
--   48-bit unix-ms timestamp | version '7' | 12-bit rand_a | variant '10' | rand_b
--
-- Determinism (and idempotency, via WHERE uuid IS NULL):
--   timestamp = BASE_MS + seq        with BASE_MS = 1767225600000 (2026-01-01T00:00:00Z)
--   seq       = `id` for single-PK tables,
--               ROW_NUMBER() OVER (ORDER BY <pk cols>) for composite-PK tables
--   rand bits = SHA2('<table>:' + pk expression, 256)
-- The table name inside the hash input keeps UUIDs unique across tables as well.
-- The variant nibble is fixed to '8' (binary 10xx = RFC 4122 variant), so all
-- generated values are standard UUIDv7. Re-running the script (e.g. after a
-- `flyway repair`) is safe: filled rows are skipped, MODIFY is re-entrant.
--
-- IMPORTANT: run with the application stopped (server_redeploy.sh --flyway stops
-- sabi-backend before running Flyway) so no concurrent writes interleave with
-- the backfill.


-- ── Step 2: backfill UUIDv7 values (deterministic, idempotent) ─────────────

UPDATE `aquarium`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('aquarium:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('aquarium:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('aquarium:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `aquarium_dosing`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('aquarium_dosing:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('aquarium_dosing:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('aquarium_dosing:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `aquarium_event`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('aquarium_event:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('aquarium_event:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('aquarium_event:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `aquarium_maintenance`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('aquarium_maintenance:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('aquarium_maintenance:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('aquarium_maintenance:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `aquarium_maintenance_profile`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('aquarium_maintenance_profile:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('aquarium_maintenance_profile:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('aquarium_maintenance_profile:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `aquarium_photo`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('aquarium_photo:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('aquarium_photo:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('aquarium_photo:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `coral_catalogue`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('coral_catalogue:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('coral_catalogue:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('coral_catalogue:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `coral_catalogue_i18n`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('coral_catalogue_i18n:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('coral_catalogue_i18n:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('coral_catalogue_i18n:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `coral_growth_history`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('coral_growth_history:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('coral_growth_history:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('coral_growth_history:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `coral_photo`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('coral_photo:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('coral_photo:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('coral_photo:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `coral_polyp_condition`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('coral_polyp_condition:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('coral_polyp_condition:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('coral_polyp_condition:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `coral_stock`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('coral_stock:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('coral_stock:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('coral_stock:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `fish`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('fish:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('fish:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('fish:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `fish_catalogue`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('fish_catalogue:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('fish_catalogue:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('fish_catalogue:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `fish_catalogue_i18n`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('fish_catalogue_i18n:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('fish_catalogue_i18n:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('fish_catalogue_i18n:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `fish_photo`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('fish_photo:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('fish_photo:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('fish_photo:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `fish_role`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('fish_role:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('fish_role:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('fish_role:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

-- fish_role_assignment: composite PK (fish_id, role_id) -> ROW_NUMBER() over PK order
UPDATE `fish_role_assignment` t
    JOIN (
        SELECT `fish_id`, `role_id`,
               LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (ROW_NUMBER() OVER (ORDER BY `fish_id`, `role_id`))), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (ROW_NUMBER() OVER (ORDER BY `fish_id`, `role_id`))), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('fish_role_assignment:', `fish_id`, ':', `role_id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('fish_role_assignment:', `fish_id`, ':', `role_id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('fish_role_assignment:', `fish_id`, ':', `role_id`), 256), 7, 12))) AS new_uuid
        FROM `fish_role_assignment`
    ) g ON t.`fish_id` = g.`fish_id` AND t.`role_id` = g.`role_id`
SET t.`uuid` = g.new_uuid
WHERE t.`uuid` IS NULL;

UPDATE `fish_size_history`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('fish_size_history:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('fish_size_history:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('fish_size_history:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `invertebrate_catalogue`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('invertebrate_catalogue:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('invertebrate_catalogue:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('invertebrate_catalogue:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `invertebrate_catalogue_i18n`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('invertebrate_catalogue_i18n:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('invertebrate_catalogue_i18n:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('invertebrate_catalogue_i18n:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `invertebrate_photo`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('invertebrate_photo:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('invertebrate_photo:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('invertebrate_photo:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `invertebrate_stock`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('invertebrate_stock:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('invertebrate_stock:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('invertebrate_stock:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

-- invertebrate_stock_ecological_roles: composite PK (invertebrate_stock_id, ecological_role) -> ROW_NUMBER() over PK order
UPDATE `invertebrate_stock_ecological_roles` t
    JOIN (
        SELECT `invertebrate_stock_id`, `ecological_role`,
               LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (ROW_NUMBER() OVER (ORDER BY `invertebrate_stock_id`, `ecological_role`))), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (ROW_NUMBER() OVER (ORDER BY `invertebrate_stock_id`, `ecological_role`))), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('invertebrate_stock_ecological_roles:', `invertebrate_stock_id`, ':', `ecological_role`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('invertebrate_stock_ecological_roles:', `invertebrate_stock_id`, ':', `ecological_role`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('invertebrate_stock_ecological_roles:', `invertebrate_stock_id`, ':', `ecological_role`), 256), 7, 12))) AS new_uuid
        FROM `invertebrate_stock_ecological_roles`
    ) g ON t.`invertebrate_stock_id` = g.`invertebrate_stock_id` AND t.`ecological_role` = g.`ecological_role`
SET t.`uuid` = g.new_uuid
WHERE t.`uuid` IS NULL;

UPDATE `invertebrate_water_sensitivity`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('invertebrate_water_sensitivity:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('invertebrate_water_sensitivity:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('invertebrate_water_sensitivity:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `localized_fish_role`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('localized_fish_role:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('localized_fish_role:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('localized_fish_role:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `localized_motd`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('localized_motd:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('localized_motd:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('localized_motd:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `localized_parameter`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('localized_parameter:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('localized_parameter:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('localized_parameter:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `localized_plague`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('localized_plague:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('localized_plague:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('localized_plague:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `localized_plague_status`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('localized_plague_status:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('localized_plague_status:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('localized_plague_status:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `localized_unit`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('localized_unit:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('localized_unit:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('localized_unit:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `measurement`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('measurement:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('measurement:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('measurement:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `motd`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('motd:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('motd:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('motd:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `oidc_provider_link`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('oidc_provider_link:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('oidc_provider_link:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('oidc_provider_link:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `parameter`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('parameter:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('parameter:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('parameter:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `plague`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('plague:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('plague:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('plague:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `plague_record`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('plague_record:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('plague_record:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('plague_record:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `plague_status`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('plague_status:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('plague_status:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('plague_status:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `public_report_link`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('public_report_link:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('public_report_link:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('public_report_link:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `remedy`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('remedy:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('remedy:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('remedy:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `reminder_delivery_record`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('reminder_delivery_record:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('reminder_delivery_record:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('reminder_delivery_record:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `treatment`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('treatment:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('treatment:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('treatment:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `unit`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('unit:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('unit:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('unit:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `user_measurement_reminder`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('user_measurement_reminder:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('user_measurement_reminder:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('user_measurement_reminder:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;

UPDATE `users`
SET `uuid` = LOWER(CONCAT(
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 1, 8), '-',
        SUBSTRING(LPAD(HEX(1767225600000 + (`id`)), 12, '0'), 9, 4), '-',
        '7', SUBSTRING(SHA2(CONCAT('users:', `id`), 256), 1, 3), '-',
        '8', SUBSTRING(SHA2(CONCAT('users:', `id`), 256), 4, 3), '-',
        SUBSTRING(SHA2(CONCAT('users:', `id`), 256), 7, 12)))
WHERE `uuid` IS NULL;


-- ── Step 3: enforce NOT NULL (all rows are backfilled by step 2) ────────────

ALTER TABLE `aquarium` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `aquarium_dosing` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `aquarium_event` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `aquarium_maintenance` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `aquarium_maintenance_profile` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `aquarium_photo` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `coral_catalogue` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `coral_catalogue_i18n` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `coral_growth_history` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `coral_photo` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `coral_polyp_condition` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `coral_stock` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `fish` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `fish_catalogue` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `fish_catalogue_i18n` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `fish_photo` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `fish_role` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `fish_role_assignment` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `fish_size_history` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `invertebrate_catalogue` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `invertebrate_catalogue_i18n` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `invertebrate_photo` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `invertebrate_stock` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `invertebrate_stock_ecological_roles` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `invertebrate_water_sensitivity` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `localized_fish_role` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `localized_motd` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `localized_parameter` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `localized_plague` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `localized_plague_status` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `localized_unit` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `measurement` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `motd` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `oidc_provider_link` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `parameter` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `plague` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `plague_record` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `plague_status` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `public_report_link` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `remedy` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `reminder_delivery_record` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `treatment` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `unit` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `user_measurement_reminder` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';

ALTER TABLE `users` MODIFY COLUMN `uuid` CHAR(36) NOT NULL COMMENT 'Canonical UUIDv7 identity (M0); backfilled by V1_9_0_2';
