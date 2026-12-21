/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model;

import io.swagger.v3.oas.annotations.media.Schema;
import lombok.Data;

import java.io.Serializable;

/**
 * Request DTO for POST /api/auth/passkey/register/options (authenticated endpoint).
 * The user is resolved from the JWT principal — never from the request body.
 *
 * @author Stefan Schubert
 */
@Data
public class PasskeyRegisterOptionsRequestTo implements Serializable {

    @Schema(description = "Absolute origin of the webclient page, e.g. https://sabi-project.net",
            example = "https://sabi-project.net")
    private String origin;

}
