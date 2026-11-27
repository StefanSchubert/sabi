/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.rest.controller.support;

/**
 * Bridge between the wire-format ID and the canonical numeric primary key for
 * the dual-registered routes (M6, spec 008-native-ios-client T084).
 *
 * <p>Every legacy controller now serves both its unversioned path (legacy,
 * numeric IDs — byte-compatible for the webclient, SC-006) and its
 * {@code /api/v1/…} path (UUID-based, FR-025) from the SAME handler. This
 * helper is the single place where a {@code String} path variable becomes the
 * numeric PK the services expect:
 *
 * <ul>
 *   <li>numeric input → parsed, NO database round-trip (legacy fast path);</li>
 *   <li>UUID input → looked up via the unique {@code uq_<table>_uuid} index;</li>
 *   <li>malformed input → {@link MalformedIdException} (HTTP 400);</li>
 *   <li>unknown UUID → {@link UnknownEntityException} (HTTP 404).</li>
 * </ul>
 */
public final class DualIds {

    private DualIds() {
        // static utility
    }

    /**
     * Resolves a wire-format ID (numeric legacy PK or UUIDv7) to the canonical
     * numeric primary key of the given table.
     *
     * @param resolver dual-ID alias layer (request-scoped)
     * @param table    whitelisted entity table (never user input)
     * @param idOrUuid the path variable value
     * @return the numeric primary key
     * @throws MalformedIdException  for blank / non-numeric / malformed input
     * @throws UnknownEntityException if a UUID was given but no row matches
     */
    public static long requirePk(DualIdAliasResolver resolver, DualIdTable table, String idOrUuid) {
        Long pk;
        try {
            pk = resolver.resolveToNumericPk(table, idOrUuid);
        } catch (IllegalArgumentException e) {
            throw new MalformedIdException("id must be a numeric PK or a valid UUID: " + e.getMessage());
        }
        if (pk == null) {
            throw new UnknownEntityException();
        }
        return pk;
    }
}
