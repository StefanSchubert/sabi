/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model.sync;

import com.fasterxml.jackson.annotation.JsonCreator;
import com.fasterxml.jackson.annotation.JsonValue;

import java.io.Serializable;
import java.util.Locale;

/**
 * Per-item outcome of a sync push (contracts/sync-protocol.md §3.4).
 * Wire values are lowercase: {@code accepted}, {@code conflict}, {@code rejected}.
 */
public enum SyncPushStatus implements Serializable {

    ACCEPTED("accepted"),
    CONFLICT("conflict"),
    REJECTED("rejected");

    private final String value;

    SyncPushStatus(String value) {
        this.value = value;
    }

    @JsonValue
    public String toValue() {
        return value;
    }

    @JsonCreator
    public static SyncPushStatus fromValue(String value) {
        if (value == null || value.isBlank()) {
            return null;
        }
        String v = value.trim().toLowerCase(Locale.ROOT);
        for (SyncPushStatus status : values()) {
            if (status.value.equals(v)) {
                return status;
            }
        }
        throw new IllegalArgumentException("Unknown sync push status: " + value);
    }
}
