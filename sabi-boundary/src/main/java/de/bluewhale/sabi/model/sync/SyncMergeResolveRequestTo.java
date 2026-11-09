/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model.sync;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotEmpty;
import lombok.Data;

import java.io.Serializable;
import java.util.List;

/**
 * Request body for {@code POST /api/v1/sync/merge/resolve} (contracts/sync-api.md, US4).
 * A cancelled review sends no request — the link stays pending_merge/cancelled locally.
 */
@Data
public class SyncMergeResolveRequestTo implements Serializable {

    @NotBlank
    @Schema(description = "Stable device identifier (client-generated UUID).", required = true)
    private String deviceId;

    @NotEmpty
    @Schema(description = "User decisions for the reviewed candidates.", required = true)
    private List<SyncMergeResolutionTo> resolutions;
}
