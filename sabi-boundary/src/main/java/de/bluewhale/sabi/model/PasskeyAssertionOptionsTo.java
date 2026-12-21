/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model;

import io.swagger.v3.oas.annotations.media.Schema;
import lombok.Data;

import java.io.Serializable;

/**
 * Response DTO carrying WebAuthn PublicKeyCredentialRequestOptions for the browser.
 * The JSON payload is produced by webauthn4j's JSON converter and can be passed
 * directly to {@code navigator.credentials.get({publicKey: options})}.
 *
 * @author Stefan Schubert
 */
@Data
public class PasskeyAssertionOptionsTo implements Serializable {

    @Schema(description = "JSON-serialized PublicKeyCredentialRequestOptions (WebAuthn format, base64url values).")
    private String optionsJson;

}
