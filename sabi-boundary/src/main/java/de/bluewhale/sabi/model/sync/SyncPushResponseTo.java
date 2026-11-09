/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model.sync;

import io.swagger.v3.oas.annotations.media.Schema;
import lombok.Data;

import java.io.Serializable;
import java.util.List;

/**
 * Response of {@code POST /api/v1/sync/push} (contracts/sync-api.md).
 * Always HTTP 200 — per-item status conveys the outcome, partial failure is not an
 * HTTP error.
 */
@Data
public class SyncPushResponseTo implements Serializable {

    @Schema(description = "Per-item outcomes, in batch order.", required = true)
    private List<SyncPushResultTo> results;

    @Schema(description = "Highest change-log sequence emitted by this push.", required = true)
    private long cursor;
}
