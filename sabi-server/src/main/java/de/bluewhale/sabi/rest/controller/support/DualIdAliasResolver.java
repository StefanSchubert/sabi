/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.rest.controller.support;

import jakarta.persistence.EntityManager;
import jakarta.persistence.Query;
import org.springframework.context.annotation.Scope;
import org.springframework.context.annotation.ScopedProxyMode;
import org.springframework.stereotype.Component;

import java.util.List;
import java.util.Locale;
import java.util.regex.Pattern;

/**
 * Dual-ID alias layer for the M0 UUID migration (spec 008-native-ios-client, T013).
 *
 * <p>During the migration period (FR-025) the legacy unversioned routes keep exposing
 * numeric IDs — byte-compatible for the existing webclient (SC-006) — while the versioned
 * API and the sync service operate on UUIDs only. This resolver is the bridge between the
 * two ID spaces: it maps a wire-format ID (legacy numeric PK or UUIDv7) to the canonical
 * numeric primary key and back.
 *
 * <p>Table names are NEVER taken from user input: every call must pass a {@link DualIdTable}
 * whitelist entry, which is the only value ever interpolated into SQL (injection guard).
 *
 * <p>Request-scoped with a CGLIB scoped proxy so singleton REST controllers may inject it
 * (M6 dual registration, T084): each request gets its own instance bound to the
 * request's {@link EntityManager}.
 */
@Component
@Scope(value = "request", proxyMode = ScopedProxyMode.TARGET_CLASS)
public class DualIdAliasResolver {

    private static final Pattern UUID_DASHED = Pattern.compile(
            "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$");
    private static final Pattern UUID_DASHLESS = Pattern.compile("^[0-9a-f]{32}$");

    private final EntityManager em;

    public DualIdAliasResolver(EntityManager em) {
        this.em = em;
    }

    /**
     * Resolves a wire-format ID to the canonical numeric primary key of the given table.
     *
     * <p>Numeric input (legacy webclient format) is returned as-is WITHOUT a database
     * round-trip, so the legacy path stays byte-compatible (SC-006). UUID input is looked
     * up through the unique {@code uq_<table>_uuid} index.
     *
     * @param table    whitelisted dual-ID table (never raw user input)
     * @param idOrUuid numeric PK digits or UUIDv7 (dashed or dashless, case-insensitive)
     * @return the numeric PK, or {@code null} if a UUID was given but no row matches
     * @throws IllegalArgumentException for blank, non-numeric and malformed input
     */
    public Long resolveToNumericPk(DualIdTable table, String idOrUuid) {
        if (table == null) {
            throw new IllegalArgumentException("table must not be null");
        }
        if (idOrUuid == null || idOrUuid.isBlank()) {
            throw new IllegalArgumentException("id must not be blank");
        }
        if (idOrUuid.chars().allMatch(Character::isDigit)) {
            // Legacy numeric PK: no DB round-trip needed (byte-compatible fast path).
            return Long.parseLong(idOrUuid);
        }
        String uuid = canonicalUuid(idOrUuid);
        Query query = em.createNativeQuery("SELECT id FROM " + table.tableName() + " WHERE uuid = ?");
        query.setParameter(1, uuid);
        List<?> results = query.getResultList();
        return results.isEmpty() ? null : (Long) results.get(0);
    }

    /**
     * Resolves a numeric legacy PK to its UUIDv7 (for versioned responses that expose both IDs).
     *
     * @param table     whitelisted dual-ID table (never raw user input)
     * @param numericPk legacy numeric primary key
     * @return the UUID, or {@code null} if no row has that PK
     */
    public String resolveToUuid(DualIdTable table, long numericPk) {
        if (table == null) {
            throw new IllegalArgumentException("table must not be null");
        }
        Query query = em.createNativeQuery("SELECT uuid FROM " + table.tableName() + " WHERE id = ?");
        query.setParameter(1, numericPk);
        List<?> results = query.getResultList();
        return results.isEmpty() ? null : (String) results.get(0);
    }

    /**
     * Normalizes a UUID candidate to its canonical 36-character lowercase dashed form.
     */
    private static String canonicalUuid(String raw) {
        String s = raw.trim().toLowerCase(Locale.ROOT);
        if (UUID_DASHLESS.matcher(s).matches()) {
            s = s.substring(0, 8) + "-" + s.substring(8, 12) + "-"
                    + s.substring(12, 16) + "-" + s.substring(16, 20) + "-" + s.substring(20);
        }
        if (!UUID_DASHED.matcher(s).matches()) {
            throw new IllegalArgumentException("id is neither a numeric PK nor a valid UUID");
        }
        return s;
    }
}
