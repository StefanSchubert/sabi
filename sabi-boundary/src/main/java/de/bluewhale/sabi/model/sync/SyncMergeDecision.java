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
 * User decision for an account-linking merge candidate (contracts/sync-api.md, US4).
 * Wire values are lowercase with underscores: {@code keep_local}, {@code keep_remote},
 * {@code keep_both}, {@code merge_fields}.
 */
public enum SyncMergeDecision implements Serializable {

    KEEP_LOCAL("keep_local"),
    KEEP_REMOTE("keep_remote"),
    KEEP_BOTH("keep_both"),
    MERGE_FIELDS("merge_fields");

    private final String value;

    SyncMergeDecision(String value) {
        this.value = value;
    }

    @JsonValue
    public String toValue() {
        return value;
    }

    @JsonCreator
    public static SyncMergeDecision fromValue(String value) {
        if (value == null || value.isBlank()) {
            return null;
        }
        String v = value.trim().toLowerCase(Locale.ROOT);
        for (SyncMergeDecision decision : values()) {
            if (decision.value.equals(v)) {
                return decision;
            }
        }
        throw new IllegalArgumentException("Unknown sync merge decision: " + value);
    }
}
