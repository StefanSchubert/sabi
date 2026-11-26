/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

-- Spec 008-native-ios-client, T064 (US5): the sync status surface reports the
-- "last successful sync" fact per device. A push round that applied at least one
-- change stamps this column; a rejected/conflict-only batch must NOT move it
-- (US5 AS3: a failed run is not a successful sync). NULL = never synced successfully.

ALTER TABLE `sync_device_link`
    ADD COLUMN `last_successful_sync` TIMESTAMP NULL COMMENT 'Last push round that applied at least one change for this device (US5 status surface); NULL = never' AFTER `last_seen_at`;
