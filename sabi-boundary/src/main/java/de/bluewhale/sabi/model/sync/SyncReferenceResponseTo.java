/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model.sync;

import io.swagger.v3.oas.annotations.media.Schema;
import lombok.Data;
import tools.jackson.databind.JsonNode;

import java.io.Serializable;
import java.util.List;

/**
 * Response of {@code GET /api/v1/sync/reference} (contracts/sync-api.md, FR-009).
 * Read-only reference data refresh; entries are opaque documents carrying their own
 * {@code uuid} and {@code serverRevision}. No outbox, no cursors beyond serverRevision.
 */
@Data
public class SyncReferenceResponseTo implements Serializable {

    @Schema(description = "Reference entries (opaque documents with uuid and serverRevision).", required = true)
    private List<JsonNode> entries;

    @Schema(description = "True when no further entries exist.", required = true)
    private boolean complete;
}
