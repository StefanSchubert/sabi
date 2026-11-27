/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.rest.controller.support;

/**
 * A UUID was supplied on a versioned route but no row carries it (M6
 * versioning, spec 008-native-ios-client T084). Mapped to HTTP 404 by the
 * REST exception advice. Numeric legacy IDs never raise this — they take the
 * fast path without a database round-trip, exactly like before (SC-006).
 */
public class UnknownEntityException extends RuntimeException {

    public UnknownEntityException() {
        super("no entity with the given UUID");
    }
}
