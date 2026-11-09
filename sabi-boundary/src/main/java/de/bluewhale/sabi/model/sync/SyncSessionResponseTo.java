/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model.sync;

import io.swagger.v3.oas.annotations.media.Schema;
import lombok.Data;

import java.io.Serializable;
import java.time.Instant;
import java.util.List;
import java.util.Map;

/**
 * Response of {@code POST /api/v1/sync/session} (contracts/sync-api.md).
 * Returned with HTTP 200 when a common protocol version exists; the client must use
 * {@code negotiatedProtocolVersion} in the {@code X-Sabi-Sync-Version} header of all
 * subsequent requests.
 */
@Data
public class SyncSessionResponseTo implements Serializable {

    @Schema(description = "Highest mutually supported protocol version (major.minor).", required = true)
    private String negotiatedProtocolVersion;

    @Schema(description = "Server time for display/diagnostics only — never used for conflict resolution.", required = true)
    private Instant serverTime;

    @Schema(description = "Per-category cursor and backlog view.")
    private List<SyncCategoryStatusTo> categories;

    @Schema(description = "Backlog per category (category -> pending remote changes).")
    private Map<String, Long> backlogPerCategory;
}
