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
import java.util.Map;

/**
 * Request body for {@code POST /api/v1/sync/ack} (contracts/sync-api.md).
 * Advances the server-side knowledge of this device's pull position — enables
 * change-log pruning and tombstone ack-gated purge (R6).
 */
@Data
public class SyncAckRequestTo implements Serializable {

    @NotBlank
    @Schema(description = "Stable device identifier (client-generated UUID).", required = true)
    private String deviceId;

    @NotEmpty
    @Schema(description = "Acknowledged pull position per category (category -> cursor).", required = true)
    private Map<String, Long> categories;
}
