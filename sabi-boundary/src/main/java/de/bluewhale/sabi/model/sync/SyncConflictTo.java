/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model.sync;

import com.fasterxml.jackson.annotation.JsonInclude;
import com.fasterxml.jackson.annotation.JsonProperty;
import io.swagger.v3.oas.annotations.media.Schema;
import lombok.Data;
import tools.jackson.databind.JsonNode;

import java.io.Serializable;

/**
 * Conflict details attached to a {@code status=conflict} push result
 * (contracts/sync-protocol.md §3.4/§4). The client persists this into its conflict
 * store and presents it for user resolution (FR-035/FR-036).
 *
 * <p>Wire key for the conflict class is {@code "class"} (reserved word in Java, hence
 * the explicit property mapping). Null fields are omitted on the wire.
 */
@Data
@JsonInclude(JsonInclude.Include.NON_NULL)
public class SyncConflictTo implements Serializable {

    @JsonProperty("class")
    @Schema(description = "Conflict class: C2 (concurrent modification) or C3 (delete vs. edit).", required = true)
    private SyncConflictClass conflictClass;

    @Schema(description = "Server-side revision of the entity.", required = true)
    private long serverRevision;

    @Schema(description = "Server's current entity document (class C2).")
    private JsonNode serverPayload;

    @Schema(description = "Server tombstone metadata (class C3).")
    private JsonNode serverTombstone;
}
