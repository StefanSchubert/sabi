/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model;

import io.swagger.v3.oas.annotations.media.Schema;
import lombok.Data;

import java.io.Serializable;

/**
 * Request DTO for POST /api/auth/passkey/login/options (public endpoint).
 * The user is identified by email because the request happens BEFORE any
 * authentication; the browser's origin/rpId are supplied by the page itself.
 *
 * @author Stefan Schubert
 */
@Data
public class PasskeyLoginOptionsRequestTo implements Serializable {

    @Schema(description = "User's email address or username (as entered in the login form).")
    private String email;

    @Schema(description = "Absolute origin of the webclient page, e.g. https://sabi-project.net",
            example = "https://sabi-project.net")
    private String origin;

}
