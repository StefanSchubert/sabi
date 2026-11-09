/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model.sync;

import com.fasterxml.jackson.annotation.JsonInclude;
import io.swagger.v3.oas.annotations.media.Schema;
import lombok.Data;

import java.io.Serializable;

/**
 * Outcome of a single merge resolution (contracts/sync-api.md, US4).
 */
@Data
@JsonInclude(JsonInclude.Include.NON_NULL)
public class SyncMergeResolutionResultTo implements Serializable {

    @Schema(description = "UUID of the local entity.", required = true)
    private String localEntityUuid;

    @Schema(description = "UUID of the server entity.", required = true)
    private String serverEntityUuid;

    @Schema(description = "Decision that was processed.", required = true)
    private SyncMergeDecision decision;

    @Schema(description = "True when the resolution was applied.", required = true)
    private boolean applied;

    @Schema(description = "Human-readable detail when the resolution could not be applied (no PII, FR-051).")
    private String detail;
}
