/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model.sync;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotEmpty;
import jakarta.validation.constraints.Size;
import lombok.Data;

import java.io.Serializable;
import java.util.List;

/**
 * Request body for {@code POST /api/v1/sync/push} (contracts/sync-api.md).
 * Batch size is limited to 200 items per request (sync-protocol.md §8) to keep the
 * partial-failure blast radius small.
 */
@Data
public class SyncPushRequestTo implements Serializable {

    @NotBlank
    @Schema(description = "Stable device identifier (client-generated UUID).", required = true)
    private String deviceId;

    @NotEmpty
    @Size(max = 200)
    @Schema(description = "Outbox entries to apply, max 200 per request.", required = true)
    private List<SyncPushItemTo> batch;
}
