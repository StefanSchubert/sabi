/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

-- One-shot backfill of sync_change_log for legacy rows (spec 008-native-ios-client, companion to T097).
--
-- Domain rows written before change-log coverage existed (the T096 observer) are invisible to the
-- app's initial sync. This migration closes that gap at deploy time: for every user and all five
-- sync categories it emits one op=create entry (revision 1) per domain row that has no
-- sync_change_log entry yet — carrying the same canonical camelCase payload SyncPayloadBuilder
-- produces, built here in SQL (JSON_MERGE_PATCH of per-field fragments; absent fields omitted).
--
-- Semantics mirror ChangeLogBackfillService exactly:
--   * only uncovered rows (LEFT JOIN on uuid; an entity with any entry is skipped)
--   * revision 1 — uncovered entities have no prior entries, so 1 is their first revision
--   * fish / coral_stock / invertebrate_stock: live state only (deleted_at IS NULL) — a row that
--     was soft-deleted before coverage existed was never live state and gets no create entry
--   * rows with user_id NULL (orphaned by the ON DELETE SET NULL FK) are skipped:
--     sync_change_log.user_id is NOT NULL, and the per-user service never backfills them either
--
-- The T097 service stays as a safety net: it runs at session start and fills gaps that appear
-- later (rows written through a path the observer misses, users whose first session post-deploy
-- predates nothing — after this migration it finds no uncovered rows and is a no-op).
--
-- Idempotent by construction: Flyway runs it once, and a re-run would find no uncovered rows.
-- There is deliberately no unique constraint on (user_id, entity_type, entity_uuid) — a concurrent
-- session-start backfill racing this migration could in theory emit a duplicate create entry with
-- an identical payload, which clients apply idempotently (the same tolerance the service documents).

-- 1. tank (table: aquarium)
INSERT INTO sync_change_log (user_id, entity_type, entity_uuid, op, revision, payload)
SELECT d.user_id, 'tank', d.uuid, 'create', 1,
       JSON_MERGE_PATCH(
           JSON_OBJECT('name', d.description),
           IF(d.size IS NOT NULL, JSON_OBJECT('volume', CAST(d.size AS SIGNED)), '{}'),
           IF(d.size_unit IS NOT NULL, JSON_OBJECT('sizeUnit', d.size_unit), '{}'),
           IF(d.water_type IS NOT NULL, JSON_OBJECT('waterType', d.water_type), '{}'),
           JSON_OBJECT('active', CAST(d.active AS SIGNED)),
           IF(d.inception_date IS NOT NULL, JSON_OBJECT('inceptionDate', DATE_FORMAT(d.inception_date, '%Y-%m-%d')), '{}'),
           IF(d.ecosystem_type IS NOT NULL, JSON_OBJECT('ecosystemType', d.ecosystem_type), '{}')
       )
FROM aquarium d
LEFT JOIN sync_change_log c
  ON c.user_id = d.user_id AND c.entity_type = 'tank' AND c.entity_uuid = d.uuid
WHERE c.id IS NULL
  AND d.user_id IS NOT NULL;

-- 2. fish_stock (table: fish)
INSERT INTO sync_change_log (user_id, entity_type, entity_uuid, op, revision, payload)
SELECT d.user_id, 'fish_stock', d.uuid, 'create', 1,
       JSON_MERGE_PATCH(
           IF(a.uuid IS NOT NULL, JSON_OBJECT('tankId', a.uuid), '{}'),
           IF(fc.uuid IS NOT NULL, JSON_OBJECT('catalogueRef', fc.uuid), '{}'),
           JSON_OBJECT('role', d.common_name),
           JSON_OBJECT('inceptionDate', DATE_FORMAT(d.added_on, '%Y-%m-%d')),
           IF(d.exodus_on IS NOT NULL OR (d.departure_note IS NOT NULL AND d.departure_note <> ''),
              CONCAT('{"departureRecord": ',
                     JSON_MERGE_PATCH(
                         IF(d.exodus_on IS NOT NULL, JSON_OBJECT('date', DATE_FORMAT(d.exodus_on, '%Y-%m-%d')), '{}'),
                         IF(d.departure_note IS NOT NULL AND d.departure_note <> '', JSON_OBJECT('note', d.departure_note), '{}')
                     ), '}'),
              '{}')
       )
FROM fish d
LEFT JOIN aquarium a ON a.id = d.aquarium_id
LEFT JOIN fish_catalogue fc ON fc.id = d.fish_catalogue_id
LEFT JOIN sync_change_log c
  ON c.user_id = d.user_id AND c.entity_type = 'fish_stock' AND c.entity_uuid = d.uuid
WHERE c.id IS NULL
  AND d.user_id IS NOT NULL
  AND d.deleted_at IS NULL;

-- 3. coral_stock (table: coral_stock)
INSERT INTO sync_change_log (user_id, entity_type, entity_uuid, op, revision, payload)
SELECT d.user_id, 'coral_stock', d.uuid, 'create', 1,
       JSON_MERGE_PATCH(
           IF(a.uuid IS NOT NULL, JSON_OBJECT('tankId', a.uuid), '{}'),
           IF(cc.uuid IS NOT NULL, JSON_OBJECT('catalogueRef', cc.uuid), '{}'),
           IF(d.departed_on IS NOT NULL OR (d.departure_note IS NOT NULL AND d.departure_note <> ''),
              CONCAT('{"departureRecord": ',
                     JSON_MERGE_PATCH(
                         IF(d.departed_on IS NOT NULL, JSON_OBJECT('date', DATE_FORMAT(d.departed_on, '%Y-%m-%d')), '{}'),
                         IF(d.departure_note IS NOT NULL AND d.departure_note <> '', JSON_OBJECT('note', d.departure_note), '{}')
                     ), '}'),
              '{}')
       )
FROM coral_stock d
LEFT JOIN aquarium a ON a.id = d.aquarium_id
LEFT JOIN coral_catalogue cc ON cc.id = d.coral_catalogue_id
LEFT JOIN sync_change_log c
  ON c.user_id = d.user_id AND c.entity_type = 'coral_stock' AND c.entity_uuid = d.uuid
WHERE c.id IS NULL
  AND d.deleted_at IS NULL;

-- 4. invertebrate_stock (table: invertebrate_stock + ecological-roles join table)
-- The roles array mirrors the element-collection order (join-table PK: stock_id, role — i.e.
-- alphabetical), the same order EclipseLink returns to SyncPayloadBuilder.
INSERT INTO sync_change_log (user_id, entity_type, entity_uuid, op, revision, payload)
SELECT d.user_id, 'invertebrate_stock', d.uuid, 'create', 1,
       JSON_MERGE_PATCH(
           IF(a.uuid IS NOT NULL, JSON_OBJECT('tankId', a.uuid), '{}'),
           IF(ic.uuid IS NOT NULL, JSON_OBJECT('catalogueRef', ic.uuid), '{}'),
           IF(roles.roles_json IS NOT NULL, CONCAT('{"ecologicalRole": ', roles.roles_json, '}'), '{}'),
           IF(d.departed_on IS NOT NULL OR (d.departure_note IS NOT NULL AND d.departure_note <> ''),
              CONCAT('{"departureRecord": ',
                     JSON_MERGE_PATCH(
                         IF(d.departed_on IS NOT NULL, JSON_OBJECT('date', DATE_FORMAT(d.departed_on, '%Y-%m-%d')), '{}'),
                         IF(d.departure_note IS NOT NULL AND d.departure_note <> '', JSON_OBJECT('note', d.departure_note), '{}')
                     ), '}'),
              '{}')
       )
FROM invertebrate_stock d
LEFT JOIN aquarium a ON a.id = d.aquarium_id
LEFT JOIN invertebrate_catalogue ic ON ic.id = d.invertebrate_catalogue_id
LEFT JOIN (
    SELECT invertebrate_stock_id,
           CONCAT('[', GROUP_CONCAT(JSON_QUOTE(ecological_role) ORDER BY ecological_role SEPARATOR ','), ']') AS roles_json
      FROM invertebrate_stock_ecological_roles
     GROUP BY invertebrate_stock_id
) roles ON roles.invertebrate_stock_id = d.id
LEFT JOIN sync_change_log c
  ON c.user_id = d.user_id AND c.entity_type = 'invertebrate_stock' AND c.entity_uuid = d.uuid
WHERE c.id IS NULL
  AND d.deleted_at IS NULL;

-- 5. measurement (table: measurement)
INSERT INTO sync_change_log (user_id, entity_type, entity_uuid, op, revision, payload)
SELECT d.user_id, 'measurement', d.uuid, 'create', 1,
       JSON_MERGE_PATCH(
           IF(a.uuid IS NOT NULL, JSON_OBJECT('tankId', a.uuid), '{}'),
           IF(u.uuid IS NOT NULL, JSON_OBJECT('unitRef', u.uuid), '{}'),
           JSON_OBJECT('parameterRef', ''),
           JSON_OBJECT('value', CAST(d.measured_value AS DOUBLE)),
           JSON_OBJECT('measuredAt', DATE_FORMAT(d.measured_on, '%Y-%m-%dT%H:%i:%s'))
       )
FROM measurement d
LEFT JOIN aquarium a ON a.id = d.aquarium_id
LEFT JOIN unit u ON u.id = d.unit_id
LEFT JOIN sync_change_log c
  ON c.user_id = d.user_id AND c.entity_type = 'measurement' AND c.entity_uuid = d.uuid
WHERE c.id IS NULL
  AND d.user_id IS NOT NULL;
