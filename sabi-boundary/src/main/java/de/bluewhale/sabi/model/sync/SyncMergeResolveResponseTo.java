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
 * Response of {@code POST /api/v1/sync/merge/resolve} (contracts/sync-api.md, US4):
 * per-resolution outcome plus updated counts.
 */
@Data
public class SyncMergeResolveResponseTo implements Serializable {

    @Schema(description = "Per-resolution outcomes, in request order.", required = true)
    private List<SyncMergeResolutionResultTo> results;

    @Schema(description = "Open conflicts remaining after this resolution round.", required = true)
    private long openConflicts;
}
