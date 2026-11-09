/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model.sync;

import io.swagger.v3.oas.annotations.media.Schema;
import lombok.Data;

import java.io.Serializable;
import java.util.List;

/**
 * Response of {@code GET /api/v1/sync/changes} (contracts/sync-api.md).
 * Changes are returned in ascending {@code seq} order; a pull is idempotent.
 */
@Data
public class SyncChangesResponseTo implements Serializable {

    @Schema(description = "Category this page belongs to.", required = true)
    private String category;

    @Schema(description = "Changes in ascending seq order.", required = true)
    private List<SyncChangeTo> changes;

    @Schema(description = "Cursor for the next page (last seq of this page).", required = true)
    private long nextCursor;

    @Schema(description = "True when no further changes exist for this category.", required = true)
    private boolean complete;
}
