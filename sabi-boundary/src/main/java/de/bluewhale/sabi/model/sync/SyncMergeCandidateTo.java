/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model.sync;

import io.swagger.v3.oas.annotations.media.Schema;
import lombok.Data;
import tools.jackson.databind.JsonNode;

import java.io.Serializable;

/**
 * A suspected duplicate for the account-linking merge review (contracts/sync-api.md, US4).
 * Detection only — the server never merges automatically (FR-034/FR-035).
 */
@Data
public class SyncMergeCandidateTo implements Serializable {

    @Schema(description = "UUID of the local candidate entity.", required = true)
    private String localEntityUuid;

    @Schema(description = "UUID of the matching server entity.", required = true)
    private String serverEntityUuid;

    @Schema(description = "Entity type, e.g. fish_stock.", required = true)
    private String entityType;

    @Schema(description = "Deterministic key that produced the match, e.g. species+tankName.", required = true)
    private String similarity;

    @Schema(description = "Snapshot of the local candidate document.")
    private JsonNode localSnapshot;

    @Schema(description = "Snapshot of the server document.")
    private JsonNode serverSnapshot;
}
