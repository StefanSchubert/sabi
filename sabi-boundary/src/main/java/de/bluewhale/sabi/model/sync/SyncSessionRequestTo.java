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
 * Request body for {@code POST /api/v1/sync/session} (contracts/sync-api.md).
 * Negotiates the protocol version; the acting user is always resolved from the JWT,
 * never from this payload (FR-049).
 */
@Data
public class SyncSessionRequestTo implements Serializable {

    @NotBlank
    @Schema(description = "Stable device identifier (client-generated UUID).", required = true)
    private String deviceId;

    @NotEmpty
    @Schema(description = "Protocol versions the client supports (e.g. [\"1.1\", \"1.0\"]). "
            + "The server selects the highest mutually supported version.", required = true)
    private List<String> supportedProtocolVersions;
}
