/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model;

import io.swagger.v3.oas.annotations.media.Schema;
import lombok.Data;

import java.io.Serializable;

/**
 * Response DTO carrying WebAuthn PublicKeyCredentialCreationOptions for the browser.
 * The JSON payload is produced by webauthn4j's JSON converter and can be passed
 * directly to {@code navigator.credentials.create({publicKey: options})}.
 * <p>
 * Deliberately a plain String field (no webauthn4j types in the boundary):
 * keeps the DTOs free of Jackson-3 specific serialization and stable for the webclient.
 *
 * @author Stefan Schubert
 */
@Data
public class PasskeyCreateOptionsTo implements Serializable {

    @Schema(description = "JSON-serialized PublicKeyCredentialCreationOptions (WebAuthn format, base64url values).")
    private String optionsJson;

}
