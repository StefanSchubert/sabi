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
 * Response of {@code POST /api/v1/sync/merge/candidates} (contracts/sync-api.md, US4).
 */
@Data
public class SyncMergeCandidatesResponseTo implements Serializable {

    @Schema(description = "Suspected duplicates for user review (detection only, never auto-merged).", required = true)
    private List<SyncMergeCandidateTo> candidates;
}
