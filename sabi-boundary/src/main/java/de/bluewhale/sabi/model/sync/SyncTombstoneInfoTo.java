/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model.sync;

import io.swagger.v3.oas.annotations.media.Schema;
import lombok.Data;

import java.io.Serializable;
import java.time.Instant;

/**
 * Tombstone metadata carried by {@code op=delete} changes (contracts/sync-protocol.md §3.2, FR-027).
 */
@Data
public class SyncTombstoneInfoTo implements Serializable {

    @Schema(description = "Point in time the entity was deleted.", required = true)
    private Instant deletedAt;

    @Schema(description = "Tombstone retention in days (default 180, R6).", required = true)
    private int retentionDays;
}
