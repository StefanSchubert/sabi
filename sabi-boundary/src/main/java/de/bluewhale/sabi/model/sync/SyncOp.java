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
 * Operation type of a sync change (contracts/sync-protocol.md §3.2/§3.3).
 * Wire values are lowercase: {@code create}, {@code update}, {@code delete}.
 */
public enum SyncOp implements Serializable {

    CREATE("create"),
    UPDATE("update"),
    DELETE("delete");

    private final String value;

    SyncOp(String value) {
        this.value = value;
    }

    @JsonValue
    public String toValue() {
        return value;
    }

    @JsonCreator
    public static SyncOp fromValue(String value) {
        if (value == null || value.isBlank()) {
            return null;
        }
        String v = value.trim().toLowerCase(Locale.ROOT);
        for (SyncOp op : values()) {
            if (op.value.equals(v)) {
                return op;
            }
        }
        throw new IllegalArgumentException("Unknown sync op: " + value);
    }
}
