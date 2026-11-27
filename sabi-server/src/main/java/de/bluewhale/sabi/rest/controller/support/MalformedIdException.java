/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.rest.controller.support;

/**
 * A wire-format ID that is neither a numeric legacy PK nor a valid UUIDv7
 * (M6 versioning, spec 008-native-ios-client T084). Mapped to HTTP 400 by
 * the REST exception advice — same client-visible outcome as the old
 * {@code @PathVariable Long} binding failure (Spring returned 400 for a
 * non-numeric path variable), so legacy clients see no behavior change (SC-006).
 */
public class MalformedIdException extends RuntimeException {

    public MalformedIdException(String message) {
        super(message);
    }
}
