/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model.sync;

import com.fasterxml.jackson.annotation.JsonInclude;
import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.PositiveOrZero;
import lombok.Data;
import tools.jackson.databind.JsonNode;

import java.io.Serializable;

/**
 * A single outbox entry in a sync push batch (contracts/sync-protocol.md §3.3).
 * {@code payload} is absent for {@code op=delete}; null fields are omitted on the wire.
 */
@Data
@JsonInclude(JsonInclude.Include.NON_NULL)
public class SyncPushItemTo implements Serializable {

    @NotBlank
    @Schema(description = "Idempotency key for this item; re-sends return the stored result (FR-019/FR-029).", required = true)
    private String idempotencyKey;

    @NotBlank
    @Schema(description = "Data category, e.g. tank, fish, measurement.", required = true)
    private String category;

    @NotNull
    @Schema(description = "Change operation (create, update, delete).", required = true)
    private SyncOp op;

    @NotBlank
    @Schema(description = "Canonical UUIDv7 identity of the entity.", required = true)
    private String entityUuid;

    @NotNull
    @PositiveOrZero
    @Schema(description = "Revision the change was based on (0 for creates).", required = true)
    private Long baseRevision;

    @NotNull
    @PositiveOrZero
    @Schema(description = "Client-local revision counter (informational for diagnostics only).", required = true)
    private Long localRevision;

    @Schema(description = "Entity document; absent for op=delete.")
    private JsonNode payload;
}
