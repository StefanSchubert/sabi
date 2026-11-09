/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.model.sync;

import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import tools.jackson.databind.cfg.DateTimeFeature;
import tools.jackson.databind.json.JsonMapper;

import java.time.Instant;
import java.util.List;
import java.util.Map;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

/**
 * Wire-format round-trip tests for the sync DTOs (T015, spec 008-native-ios-client).
 *
 * <p>Proves that the boundary DTOs — annotated with legacy Jackson 2 annotations
 * ({@code com.fasterxml.jackson.annotation}) — produce exactly the wire shape defined in
 * contracts/sync-api.md and sync-protocol.md when serialized by the server's Jackson 3
 * runtime ({@code tools.jackson}). Covers: lowercase enum wire values, the reserved-word
 * property {@code "class"} on the conflict object, NON_NULL omission of payload/tombstone
 * per op, and ISO-8601 Z-suffixed instants.
 */
@Tag("DeveloperTest")
public class SyncDtoWireFormatTest {

    private final JsonMapper mapper = JsonMapper.builder()
            .disable(DateTimeFeature.WRITE_DATES_AS_TIMESTAMPS)
            .build();

    @Test
    void enumsUseContractWireValues() {
        assertEquals("create", SyncOp.CREATE.toValue());
        assertEquals("update", SyncOp.UPDATE.toValue());
        assertEquals("delete", SyncOp.DELETE.toValue());
        assertEquals(SyncOp.DELETE, SyncOp.fromValue("delete"));
        assertEquals(SyncOp.CREATE, SyncOp.fromValue("CREATE"));

        assertEquals("accepted", SyncPushStatus.ACCEPTED.toValue());
        assertEquals(SyncPushStatus.REJECTED, SyncPushStatus.fromValue("rejected"));

        assertEquals("keep_local", SyncMergeDecision.KEEP_LOCAL.toValue());
        assertEquals(SyncMergeDecision.MERGE_FIELDS, SyncMergeDecision.fromValue("merge_fields"));

        assertEquals("C2", SyncConflictClass.C2.toValue());
        assertEquals(SyncConflictClass.C3, SyncConflictClass.fromValue("C3"));
    }

    @Test
    void pushItemOmitsPayloadForDelete() throws Exception {
        SyncPushItemTo item = new SyncPushItemTo();
        item.setIdempotencyKey("0194a6b2-3c4d-7e5f-8a6b-1c2d3e4f5a6b");
        item.setCategory("tank");
        item.setOp(SyncOp.DELETE);
        item.setEntityUuid("0194a6b2-3c4d-7e5f-8a6b-1c2d3e4f5a6c");
        item.setBaseRevision(4L);
        item.setLocalRevision(5L);

        String json = mapper.writeValueAsString(item);

        assertTrue(json.contains("\"op\":\"delete\""), json);
        assertFalse(json.contains("payload"), json);
    }

    @Test
    void pushResultConflictUsesClassWireKey() throws Exception {
        SyncPushResultTo result = new SyncPushResultTo();
        result.setIdempotencyKey("k1");
        result.setStatus(SyncPushStatus.CONFLICT);

        SyncConflictTo conflict = new SyncConflictTo();
        conflict.setConflictClass(SyncConflictClass.C2);
        conflict.setServerRevision(6L);
        result.setConflict(conflict);

        String json = mapper.writeValueAsString(result);

        assertTrue(json.contains("\"class\":\"C2\""), json);
        assertFalse(json.contains("conflictClass"), json);
    }

    @Test
    void acceptedPushResultCarriesRevisionAndSeqOnly() throws Exception {
        SyncPushResultTo result = new SyncPushResultTo();
        result.setIdempotencyKey("k2");
        result.setStatus(SyncPushStatus.ACCEPTED);
        result.setServerRevision(1L);
        result.setSeq(48220L);

        String json = mapper.writeValueAsString(result);

        assertTrue(json.contains("\"status\":\"accepted\""), json);
        assertTrue(json.contains("\"serverRevision\":1"), json);
        assertTrue(json.contains("\"seq\":48220"), json);
        assertFalse(json.contains("conflict"), json);
        assertFalse(json.contains("\"code\""), json);
    }

    @Test
    void deleteChangeOmitsPayloadAndCarriesTombstone() throws Exception {
        SyncChangeTo change = new SyncChangeTo();
        change.setSeq(48213L);
        change.setOp(SyncOp.DELETE);
        change.setEntityUuid("0194a6b2-3c4d-7e5f-8a6b-1c2d3e4f5a6c");
        change.setRevision(7L);

        SyncTombstoneInfoTo tombstone = new SyncTombstoneInfoTo();
        tombstone.setDeletedAt(Instant.parse("2026-11-07T11:58:00Z"));
        tombstone.setRetentionDays(180);
        change.setTombstone(tombstone);

        String json = mapper.writeValueAsString(change);

        assertTrue(json.contains("\"op\":\"delete\""), json);
        assertFalse(json.contains("payload"), json);
        assertTrue(json.contains("\"deletedAt\":\"2026-11-07T11:58:00Z\""), json);
        assertTrue(json.contains("\"retentionDays\":180"), json);
    }

    @Test
    void sessionResponseRoundTripsWithIsoInstant() throws Exception {
        SyncSessionResponseTo response = new SyncSessionResponseTo();
        response.setNegotiatedProtocolVersion("1.0");
        response.setServerTime(Instant.parse("2026-11-07T12:00:00Z"));
        SyncCategoryStatusTo category = new SyncCategoryStatusTo();
        category.setCategory("measurement");
        category.setServerCursor(48211L);
        category.setPendingRemoteChanges(37L);
        response.setCategories(List.of(category));
        response.setBacklogPerCategory(Map.of("measurement", 37L, "tank", 0L));

        String json = mapper.writeValueAsString(response);
        assertTrue(json.contains("\"serverTime\":\"2026-11-07T12:00:00Z\""), json);

        SyncSessionResponseTo parsed = mapper.readValue(json, SyncSessionResponseTo.class);
        assertEquals("1.0", parsed.getNegotiatedProtocolVersion());
        assertEquals(Instant.parse("2026-11-07T12:00:00Z"), parsed.getServerTime());
        assertEquals(48211L, parsed.getCategories().get(0).getServerCursor());
        assertEquals(37L, parsed.getBacklogPerCategory().get("measurement").longValue());
    }

    @Test
    void pushRequestDeserializesContractExample() throws Exception {
        String json = """
                {"deviceId":"dev-1","batch":[
                  {"idempotencyKey":"k1","category":"measurement","op":"create",
                   "entityUuid":"0194a6b2-3c4d-7e5f-8a6b-1c2d3e4f5a6b","baseRevision":0,
                   "localRevision":1,"payload":{"name":"ph"}}]}
                """;

        SyncPushRequestTo parsed = mapper.readValue(json, SyncPushRequestTo.class);
        assertEquals("dev-1", parsed.getDeviceId());
        assertEquals(1, parsed.getBatch().size());
        SyncPushItemTo item = parsed.getBatch().get(0);
        assertEquals(SyncOp.CREATE, item.getOp());
        assertEquals(0L, item.getBaseRevision().longValue());
        assertNotNull(item.getPayload());
    }

    @Test
    void ackRequestRoundTripsCategoryCursors() throws Exception {
        SyncAckRequestTo request = new SyncAckRequestTo();
        request.setDeviceId("dev-1");
        request.setCategories(Map.of("measurement", 48213L, "tank", 12L));

        String json = mapper.writeValueAsString(request);
        SyncAckRequestTo parsed = mapper.readValue(json, SyncAckRequestTo.class);

        assertEquals("dev-1", parsed.getDeviceId());
        assertEquals(48213L, parsed.getCategories().get("measurement").longValue());
        assertEquals(12L, parsed.getCategories().get("tank").longValue());
    }
}
