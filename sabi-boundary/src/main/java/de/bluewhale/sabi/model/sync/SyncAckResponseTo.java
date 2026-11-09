/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model.sync;

import io.swagger.v3.oas.annotations.media.Schema;
import lombok.Data;

import java.io.Serializable;

/**
 * Response of {@code POST /api/v1/sync/ack} (contracts/sync-api.md).
 */
@Data
public class SyncAckResponseTo implements Serializable {

    @Schema(description = "True when the acknowledged positions were stored.", required = true)
    private boolean acknowledged;
}
