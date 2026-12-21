/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model;

import io.swagger.v3.oas.annotations.media.Schema;
import lombok.Data;

import java.io.Serializable;

/**
 * Request DTO for POST /api/auth/passkey/register/verify (authenticated endpoint).
 * The user is resolved from the JWT principal — never from the request body.
 * Binary WebAuthn values are base64url-encoded; clientDataJSON is the raw JSON string
 * returned by {@code navigator.credentials.create()}.
 *
 * @author Stefan Schubert
 */
@Data
public class PasskeyRegisterVerifyRequestTo implements Serializable {

    @Schema(description = "Credential id, base64url.")
    private String credentialId;

    @Schema(description = "Attestation object, base64url.")
    private String attestationObject;

    @Schema(description = "Raw clientDataJSON (string) from the creation response.")
    private String clientDataJson;

}
