/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

-- Index on (user_id, entity_type, entity_uuid) for the legacy backfill's coverage
-- anti-join (ChangeLogBackfillService.UNCOVERED_UUIDS_SQL, spec 008-native-ios-client
-- T097): the join condition is c.entity_uuid = d.uuid, which the existing
-- idx_sync_change_log_user_type_id (user_id, entity_type, id) cannot serve. Without
-- this index MariaDB plans a block-nested-loop join (full scan x full scan,
-- O(domain rows x change-log rows)) — at the design ceiling (50k measurements, T090)
-- the session start then exceeds the client's 60 s request timeout, and the app's
-- retries hit lock-wait timeouts (1205) on the still-open session transaction.
-- With this index the anti-join degrades to one eq_ref lookup per domain row.

ALTER TABLE `sync_change_log`
    ADD KEY `idx_sync_change_log_user_type_uuid` (`user_id`, `entity_type`, `entity_uuid`);
