/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model.sync;

import io.swagger.v3.oas.annotations.media.Schema;
import lombok.Data;

import java.io.Serializable;

/**
 * Per-category cursor and backlog entry in the sync session response.
 */
@Data
public class SyncCategoryStatusTo implements Serializable {

    @Schema(description = "Data category, e.g. tank, fish, measurement.", required = true)
    private String category;

    @Schema(description = "Server change-sequence cursor for this category (0 when empty).", required = true)
    private long serverCursor;

    @Schema(description = "Number of remote changes this device has not pulled yet.", required = true)
    private long pendingRemoteChanges;
}
