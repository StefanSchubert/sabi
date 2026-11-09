/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model.sync;

import com.fasterxml.jackson.annotation.JsonCreator;
import com.fasterxml.jackson.annotation.JsonValue;

import java.io.Serializable;

/**
 * Conflict class of a sync push result (contracts/sync-protocol.md §4).
 * Wire values: {@code C2} (concurrent modification), {@code C3} (delete vs. edit).
 * C1 (additive) never produces a conflict and therefore has no wire value.
 */
public enum SyncConflictClass implements Serializable {

    C2("C2"),
    C3("C3");

    private final String value;

    SyncConflictClass(String value) {
        this.value = value;
    }

    @JsonValue
    public String toValue() {
        return value;
    }

    @JsonCreator
    public static SyncConflictClass fromValue(String value) {
        if (value == null || value.isBlank()) {
            return null;
        }
        for (SyncConflictClass cls : values()) {
            if (cls.value.equalsIgnoreCase(value.trim())) {
                return cls;
            }
        }
        throw new IllegalArgumentException("Unknown sync conflict class: " + value);
    }
}
