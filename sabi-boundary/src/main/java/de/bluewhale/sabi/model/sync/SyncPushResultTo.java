/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model.sync;

import com.fasterxml.jackson.annotation.JsonInclude;
import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.NotNull;
import lombok.Data;

import java.io.Serializable;

/**
 * Per-item acknowledgement of a sync push (contracts/sync-protocol.md §3.4).
 * Partial failure is a normal outcome: each item is acknowledged independently
 * (FR-021/FR-030). Fields not applicable to the status are omitted on the wire.
 */
@Data
@JsonInclude(JsonInclude.Include.NON_NULL)
public class SyncPushResultTo implements Serializable {

    @Schema(description = "Idempotency key of the processed item.", required = true)
    private String idempotencyKey;

    @NotNull
    @Schema(description = "Outcome of the item (accepted, conflict, rejected).", required = true)
    private SyncPushStatus status;

    @Schema(description = "Server-assigned revision (status=accepted).")
    private Long serverRevision;

    @Schema(description = "Change-log sequence of the emitted change (status=accepted).")
    private Long seq;

    @Schema(description = "Conflict details (status=conflict).")
    private SyncConflictTo conflict;

    @Schema(description = "Machine-readable rejection code (status=rejected), e.g. VALIDATION_FAILED.")
    private String code;

    @Schema(description = "Human-readable rejection detail without PII (status=rejected, FR-051).")
    private String detail;
}
