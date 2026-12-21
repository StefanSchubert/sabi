/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model;

import io.swagger.v3.oas.annotations.media.Schema;
import lombok.Data;

import java.io.Serializable;

/**
 * Request DTO for POST /api/auth/passkey/login/verify (public endpoint).
 * All binary WebAuthn values are base64url-encoded; clientDataJSON is the raw JSON string
 * returned by {@code navigator.credentials.get()}.
 *
 * @author Stefan Schubert
 */
@Data
public class PasskeyLoginVerifyRequestTo implements Serializable {

    @Schema(description = "User's email address or username (identifies whose challenge to verify).")
    private String email;

    @Schema(description = "Credential id, base64url.")
    private String credentialId;

    @Schema(description = "Raw clientDataJSON (string) from the assertion response.")
    private String clientDataJson;

    @Schema(description = "Authenticator data, base64url.")
    private String authenticatorData;

    @Schema(description = "Signature, base64url.")
    private String signature;

}
