/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model.sync;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.NotBlank;
import lombok.Data;

import java.io.Serializable;

/**
 * Request body for {@code POST /api/v1/sync/merge/candidates} (contracts/sync-api.md, US4).
 */
@Data
public class SyncMergeCandidatesRequestTo implements Serializable {

    @NotBlank
    @Schema(description = "Stable device identifier (client-generated UUID).", required = true)
    private String deviceId;
}
