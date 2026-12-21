/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model;

import io.swagger.v3.oas.annotations.media.Schema;
import lombok.Data;

import java.io.Serializable;

/**
 * Response DTO for GET /api/auth/passkey/status (authenticated endpoint).
 * Used by the profile page to decide whether it shows "add passkey" or "remove passkey".
 *
 * @author Stefan Schubert
 */
@Data
public class PasskeyStatusTo implements Serializable {

    @Schema(description = "true if the user has a registered passkey.")
    private boolean hasPasskey;

}
