/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model.sync;

import io.swagger.v3.oas.annotations.media.Schema;
import lombok.Data;

import java.io.Serializable;
import java.time.Instant;
import java.util.Map;

/**
 * Response of {@code GET /api/v1/sync/status} (contracts/sync-api.md, FR-038/FR-039).
 * Reports server-side state only — reachability is a separate client-side fact.
 */
@Data
public class SyncStatusResponseTo implements Serializable {

    @Schema(description = "Point in time of the last successful sync round (null when never synced).")
    private Instant lastSuccessfulSync;

    @Schema(description = "Pending remote changes per category.")
    private Map<String, Long> remotePendingPerCategory;

    @Schema(description = "Number of open conflicts awaiting user resolution.", required = true)
    private long openConflicts;

    @Schema(description = "Currently negotiated protocol version.", required = true)
    private String protocolVersion;
}
