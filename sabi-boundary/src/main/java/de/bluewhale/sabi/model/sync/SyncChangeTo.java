/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model.sync;

import com.fasterxml.jackson.annotation.JsonInclude;
import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.NotNull;
import lombok.Data;
import tools.jackson.databind.JsonNode;

import java.io.Serializable;

/**
 * A single remote change in the pull direction (contracts/sync-protocol.md §3.2).
 * {@code payload} is absent for {@code op=delete}; {@code tombstone} is present only
 * for {@code op=delete} (FR-027). Null fields are omitted on the wire.
 */
@Data
@JsonInclude(JsonInclude.Include.NON_NULL)
public class SyncChangeTo implements Serializable {

    @Schema(description = "Server change-sequence, monotonic per (user, category); the pull cursor value.", required = true)
    private long seq;

    @NotNull
    @Schema(description = "Change operation (create, update, delete).", required = true)
    private SyncOp op;

    @Schema(description = "Canonical UUIDv7 identity of the affected entity.", required = true)
    private String entityUuid;

    @Schema(description = "Entity revision as of this change.", required = true)
    private long revision;

    @Schema(description = "Entity document; absent for op=delete.")
    private JsonNode payload;

    @Schema(description = "Tombstone metadata; present only for op=delete.")
    private SyncTombstoneInfoTo tombstone;
}
