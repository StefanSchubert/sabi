/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model.sync;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotNull;
import lombok.Data;
import tools.jackson.databind.JsonNode;

import java.io.Serializable;
import java.util.Map;

/**
 * A user decision for one merge candidate (contracts/sync-api.md, US4).
 * {@code keep_local}/{@code keep_remote}: the surviving record keeps one stable UUID on
 * both clients, the loser becomes a tombstone. {@code merge_fields}: field-level merge
 * into the surviving record via {@code fieldMerges}. {@code keep_both}: both records
 * remain as separate additive entities (C1 semantics).
 */
@Data
public class SyncMergeResolutionTo implements Serializable {

    @NotBlank
    @Schema(description = "UUID of the local entity.", required = true)
    private String localEntityUuid;

    @NotBlank
    @Schema(description = "UUID of the server entity.", required = true)
    private String serverEntityUuid;

    @NotNull
    @Schema(description = "User decision (keep_local, keep_remote, keep_both, merge_fields).", required = true)
    private SyncMergeDecision decision;

    @Schema(description = "Field-level merge overrides (field name -> value); only for decision=merge_fields.")
    private Map<String, JsonNode> fieldMerges;
}
