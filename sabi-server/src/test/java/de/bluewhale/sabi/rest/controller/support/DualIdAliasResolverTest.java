/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.rest.controller.support;

import jakarta.persistence.EntityManager;
import jakarta.persistence.Query;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;

import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Set;
import java.util.regex.Pattern;
import java.util.stream.Collectors;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.mockito.ArgumentMatchers.anyInt;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.BDDMockito.given;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.verifyNoInteractions;

/**
 * Unit tests for the M0 dual-ID alias layer (T013):
 * numeric fast path without DB round-trip (SC-006 byte-compatibility), UUID resolution
 * through the whitelisted tables, input validation, and enum/migration consistency.
 */
@Tag("DeveloperTest")
public class DualIdAliasResolverTest {

    private static final String UUID_A = "0194a6b2-3c4d-7e5f-8a6b-1c2d3e4f5a6b";

    private EntityManager em;
    private Query query;
    private DualIdAliasResolver resolver;

    @BeforeEach
    void setUp() {
        em = mock(EntityManager.class);
        query = mock(Query.class);
        resolver = new DualIdAliasResolver(em);
    }

    private void stubNativeQuery(Object... rows) {
        given(em.createNativeQuery(anyString())).willReturn(query);
        given(query.setParameter(anyInt(), org.mockito.ArgumentMatchers.any())).willReturn(query);
        given(query.getResultList()).willReturn(List.of(rows));
    }

    // ── resolveToNumericPk ──────────────────────────────────────────────────

    @Test
    void numericInputReturnsPkWithoutDbAccess() {
        Long pk = resolver.resolveToNumericPk(DualIdTable.AQUARIUM, "42");

        assertEquals(42L, pk);
        verifyNoInteractions(em);
    }

    @Test
    void uuidInputResolvesViaWhitelistedNativeQuery() {
        stubNativeQuery(104L);

        Long pk = resolver.resolveToNumericPk(DualIdTable.AQUARIUM, UUID_A);

        assertEquals(104L, pk);
        verify(em).createNativeQuery("SELECT id FROM aquarium WHERE uuid = ?");
        verify(query).setParameter(1, UUID_A);
    }

    @Test
    void unknownUuidReturnsNull() {
        stubNativeQuery(); // empty result list

        assertNull(resolver.resolveToNumericPk(DualIdTable.FISH, UUID_A));
    }

    @Test
    void dashlessUuidIsNormalizedToDashedForm() {
        stubNativeQuery(7L);

        Long pk = resolver.resolveToNumericPk(DualIdTable.UNIT, UUID_A.replace("-", ""));

        assertEquals(7L, pk);
        verify(query).setParameter(1, UUID_A);
    }

    @Test
    void uppercaseUuidIsLowercased() {
        stubNativeQuery(7L);

        Long pk = resolver.resolveToNumericPk(DualIdTable.UNIT, UUID_A.toUpperCase());

        assertEquals(7L, pk);
        verify(query).setParameter(1, UUID_A);
    }

    @Test
    void malformedIdThrowsWithoutDbAccess() {
        assertThrows(IllegalArgumentException.class,
                () -> resolver.resolveToNumericPk(DualIdTable.AQUARIUM, "abc"));
        assertThrows(IllegalArgumentException.class,
                () -> resolver.resolveToNumericPk(DualIdTable.AQUARIUM, "12-34"));
        assertThrows(IllegalArgumentException.class,
                () -> resolver.resolveToNumericPk(DualIdTable.AQUARIUM, "   "));
        assertThrows(IllegalArgumentException.class,
                () -> resolver.resolveToNumericPk(DualIdTable.AQUARIUM, null));
        verifyNoInteractions(em);
    }

    @Test
    void nullTableThrows() {
        assertThrows(IllegalArgumentException.class,
                () -> resolver.resolveToNumericPk(null, "42"));
    }

    // ── resolveToUuid ───────────────────────────────────────────────────────

    @Test
    void numericPkResolvesToUuid() {
        stubNativeQuery(UUID_A);

        String uuid = resolver.resolveToUuid(DualIdTable.AQUARIUM, 104L);

        assertEquals(UUID_A, uuid);
        verify(em).createNativeQuery("SELECT uuid FROM aquarium WHERE id = ?");
        verify(query).setParameter(1, 104L);
    }

    @Test
    void unknownNumericPkReturnsNullUuid() {
        stubNativeQuery();

        assertNull(resolver.resolveToUuid(DualIdTable.USERS, 9999L));
    }

    // ── DualIdTable whitelist / migration consistency ───────────────────────

    @Test
    void enumCoversExactlyTheMigratedTables() throws IOException {
        // The migration resources are on the test classpath (sabi-server pom: testResources).
        String sql;
        try (InputStream in = getClass().getClassLoader()
                .getResourceAsStream("db/migration/version1_9_0/V1_9_0_1__addUuidColumns.sql")) {
            if (in == null) {
                throw new IllegalStateException("V1_9_0_1 migration not on test classpath");
            }
            sql = new String(in.readAllBytes(), StandardCharsets.UTF_8);
        }

        Set<String> migrated = Pattern.compile("^ALTER TABLE `([a-z0-9_]+)`", Pattern.MULTILINE)
                .matcher(sql)
                .results()
                .map(m -> m.group(1))
                .collect(Collectors.toSet());

        Set<String> enumTables = java.util.Arrays.stream(DualIdTable.values())
                .map(DualIdTable::tableName)
                .collect(Collectors.toSet());

        assertEquals(migrated, enumTables,
                "DualIdTable whitelist must match the tables migrated by V1_9_0_1 exactly");
        assertEquals(43, enumTables.size(), "M0 covers 43 entity-backed tables (join tables excluded)");
    }

    @Test
    void fromTableNameIsCaseInsensitiveAndExact() {
        assertEquals(DualIdTable.AQUARIUM, DualIdTable.fromTableName("aquarium").orElseThrow());
        assertEquals(DualIdTable.AQUARIUM, DualIdTable.fromTableName("AQUARIUM").orElseThrow());
        assertEquals(DualIdTable.USERS, DualIdTable.fromTableName("users").orElseThrow());
        // join tables are NOT part of the whitelist
        assertEquals(java.util.Optional.empty(), DualIdTable.fromTableName("fish_role_assignment"));
        assertEquals(java.util.Optional.empty(), DualIdTable.fromTableName("invertebrate_stock_ecological_roles"));
        assertEquals(java.util.Optional.empty(), DualIdTable.fromTableName("coral"));
        assertEquals(java.util.Optional.empty(), DualIdTable.fromTableName(null));
    }
}
