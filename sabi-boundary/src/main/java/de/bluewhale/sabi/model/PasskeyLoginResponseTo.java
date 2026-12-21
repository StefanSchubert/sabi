/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model;

import io.swagger.v3.oas.annotations.media.Schema;
import lombok.Data;

import java.io.Serializable;

/**
 * Response DTO for a successful passkey login (POST /api/auth/passkey/login/verify).
 * Same shape as {@link OidcLoginResponseTo} — the webclient completes the session
 * with the JWT exactly like for OIDC login.
 *
 * @author Stefan Schubert
 */
@Data
public class PasskeyLoginResponseTo implements Serializable {

    @Schema(description = "Sabi JWT — identical format to password-login JWT.")
    private String token;

    @Schema(description = "Verified email address of the authenticated user.")
    private String email;

    @Schema(description = "The Sabi username of the authenticated user.")
    private String username;

}
