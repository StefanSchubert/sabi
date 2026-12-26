/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.model.sync.SyncConflictTo;
import de.bluewhale.sabi.model.sync.SyncOp;
import de.bluewhale.sabi.model.sync.SyncPushItemTo;
import de.bluewhale.sabi.model.sync.SyncPushRequestTo;
import de.bluewhale.sabi.model.sync.SyncPushResponseTo;
import de.bluewhale.sabi.model.sync.SyncPushResultTo;
import de.bluewhale.sabi.model.sync.SyncPushStatus;
import de.bluewhale.sabi.persistence.model.AquariumEntity;
import de.bluewhale.sabi.persistence.model.SyncDeviceLinkEntity;
import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.repositories.AquariumRepository;
import de.bluewhale.sabi.persistence.repositories.SyncDeviceLinkRepository;
import de.bluewhale.sabi.persistence.repositories.UserRepository;
import de.bluewhale.sabi.util.TestContainerVersions;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.testcontainers.service.connection.ServiceConnection;
import org.springframework.dao.DataAccessException;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.annotation.DirtiesContext;
import org.springframework.transaction.annotation.Transactional;
import org.testcontainers.containers.MariaDBContainer;
import org.testcontainers.junit.jupiter.Container;

import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.List;

import static de.bluewhale.sabi.util.TestContainerVersions.MARIADB_12_2_2;
import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

/**
 * Integration tests for the push service (spec 008-native-ios-client, T052).
 *
 * <p>Written FIRST: these tests fail until {@code PushService} (T053/T054) exists.
 * Expected API:
 * <pre>{@code
 * @Service
 * public class PushService {
 *     // Per-item classification per contracts/sync-protocol.md §3.3/§4:
 *     //   accepted  -> change-log entry (revision = max+1), idempotency row stored
 *     //   conflict  -> C2 (concurrent modification, serverPayload) or C3 (delete vs. edit,
 *     //                serverTombstone / serverPayload), no state change
 *     //   rejected  -> SYNC_UNKNOWN_ENTITY / SYNC_BASE_REVISION_IN_FUTURE /
 *     //                SYNC_IDEMPOTENCY_MISMATCH / SYNC_INVALID_BASE_REVISION, no state change
 *     // Idempotency (FR-019/FR-029): re-sent (key, user) returns the stored result;
 *     // a key reused with a DIFFERENT payload is rejected (SYNC_IDEMPOTENCY_MISMATCH).
 *     public SyncPushResponseTo push(String userEmail, SyncPushRequestTo request) { ... }
 * }
 * }</pre>
 */
@SpringBootTest
@Tag("IntegrationTest")
@Transactional
@DirtiesContext
public class PushServiceTest implements TestContainerVersions {

    @Container
    @ServiceConnection
    static MariaDBContainer<?> mariaDBContainer = new MariaDBContainer<>(MARIADB_12_2_2).withDatabaseName("sabi");

    @Autowired
    PushService pushService;

    @Autowired
    ChangeLogWriter changeLogWriter;

    @Autowired
    UserRepository userRepository;

    @Autowired
    AquariumRepository aquariumRepository;

    @Autowired
    JdbcTemplate jdbcTemplate;

    @Autowired
    SyncDeviceLinkRepository deviceLinkRepository;

    @AfterAll
    static void cleanup() {
        mariaDBContainer.stop();
    }

    // ── helpers ────────────────────────────────────────────────────────────────

    private UserEntity createTestUser(String email) {
        UserEntity user = new UserEntity();
        user.setEmail(email);
        user.setUsername(email.split("@")[0]);
        user.setPassword("");
        user.setValidateToken("");
        user.setValidated(true);
        user.setOidcManaged(true);
        user.setLanguage("de");
        user.setCountry("DE");
        return userRepository.saveAndFlush(user);
    }

    private static final tools.jackson.databind.json.JsonMapper JSON =
            new tools.jackson.databind.json.JsonMapper();

    private SyncPushItemTo item(String key, String category, SyncOp op, String uuid,
                                long baseRevision, String payloadJson) {
        SyncPushItemTo item = new SyncPushItemTo();
        item.setIdempotencyKey(key);
        item.setCategory(category);
        item.setOp(op);
        item.setEntityUuid(uuid);
        item.setBaseRevision(baseRevision);
        item.setLocalRevision(baseRevision + 1);
        if (payloadJson != null) {
            item.setPayload(JSON.readTree(payloadJson));
        }
        return item;
    }

    private SyncPushResponseTo push(UserEntity user, SyncPushItemTo... items) {
        SyncPushRequestTo request = new SyncPushRequestTo();
        request.setDeviceId("push-test-device");
        request.setBatch(List.of(items));
        return pushService.push(user.getEmail(), request);
    }

    private SyncPushResultTo result(SyncPushResponseTo response, int index) {
        return response.getResults().get(index);
    }

    private void seedChange(UserEntity user, String entityType, String uuid, SyncOp op,
                            int revision, String payloadJson) {
        changeLogWriter.recordChange(user, entityType, uuid, op, revision, payloadJson);
    }

    private void seedTombstone(UserEntity user, String entityType, String uuid) {
        jdbcTemplate.update(
                "INSERT INTO sync_tombstone (user_id, entity_type, entity_uuid, deleted_at, expires_at) "
                        + "VALUES (?, ?, ?, ?, ?)",
                user.getId(), entityType, uuid, LocalDateTime.now(),
                LocalDateTime.now().plusDays(180));
    }

    private long changeLogCount(UserEntity user, String entityType, String uuid) {
        Long count = jdbcTemplate.queryForObject(
                "SELECT COUNT(*) FROM sync_change_log WHERE user_id = ? AND entity_type = ? AND entity_uuid = ?",
                Long.class, user.getId(), entityType, uuid);
        return count == null ? -1 : count;
    }

    private String changeLogPayload(UserEntity user, String entityType, String uuid) {
        return jdbcTemplate.query(
                "SELECT payload FROM sync_change_log WHERE user_id = ? AND entity_type = ? AND entity_uuid = ? "
                        + "ORDER BY revision DESC LIMIT 1",
                rs -> {
                    if (rs.next()) {
                        return rs.getString(1);
                    }
                    return null;
                }, user.getId(), entityType, uuid);
    }

    private Integer tombstoneExists(UserEntity user, String entityType, String uuid) {
        return jdbcTemplate.queryForObject(
                "SELECT COUNT(*) FROM sync_tombstone WHERE user_id = ? AND entity_type = ? AND entity_uuid = ?",
                Integer.class, user.getId(), entityType, uuid);
    }

    private static final String TANK_UUID = "0192f3c1-7a2b-7000-8000-0000000000p1";
    private static final String TANK_DOC = "{\"uuid\":\"" + TANK_UUID + "\",\"name\":\"Reef Tank\",\"volume\":250}";
    private static final String TANK_DOC_V2 = "{\"uuid\":\"" + TANK_UUID + "\",\"name\":\"Reef Tank 2.0\",\"volume\":300}";

    // ── accepted path ──────────────────────────────────────────────────────────

    @Test
    void acceptedCreateEmitsChangeLogWithRevisionOne() {
        UserEntity user = createTestUser("push-create@example.com");

        SyncPushResponseTo response = push(user,
                item("key-c1", "tank", SyncOp.CREATE, TANK_UUID, 0, TANK_DOC));

        SyncPushResultTo r = result(response, 0);
        assertThat(r.getStatus()).isEqualTo(SyncPushStatus.ACCEPTED);
        assertThat(r.getServerRevision()).isEqualTo(1L);
        assertThat(r.getSeq()).isNotNull().isPositive();
        assertThat(response.getCursor()).isEqualTo(r.getSeq());

        assertThat(changeLogCount(user, "tank", TANK_UUID)).isEqualTo(1);
        assertThat(changeLogPayload(user, "tank", TANK_UUID)).contains("\"Reef Tank\"");
    }

    @Test
    void acceptedPushStampsLastSuccessfulSyncOnTheDeviceLink() {
        UserEntity user = createTestUser("push-last-sync@example.com");

        push(user, item("key-ls1", "tank", SyncOp.CREATE, TANK_UUID, 0, TANK_DOC));

        // The device link is upserted (the client always negotiated a session first —
        // here the row simply did not exist yet) and stamped with the sync time.
        SyncDeviceLinkEntity link = deviceLinkRepository
                .findByUserIdAndDeviceId(user.getId(), "push-test-device")
                .orElseThrow(() -> new AssertionError("device link must exist after an accepted push"));
        assertThat(link.getLastSuccessfulSync()).isNotNull();
    }

    @Test
    void rejectedOnlyBatchDoesNotStampLastSuccessfulSync() {
        UserEntity user = createTestUser("push-no-last-sync@example.com");
        // A prior session already linked the device — but never synced successfully.
        SyncDeviceLinkEntity link = new SyncDeviceLinkEntity();
        link.setUserId(user.getId());
        link.setDeviceId("push-test-device");
        link.setProtocolVersion("1.0");
        deviceLinkRepository.saveAndFlush(link);

        // Unknown entity → rejected, nothing applied: the "last successful sync"
        // fact must not move (US5 AS3: a failed run is not a successful sync).
        push(user, item("key-ls2", "tank", SyncOp.UPDATE, TANK_UUID, 1, TANK_DOC));

        assertThat(deviceLinkRepository
                .findByUserIdAndDeviceId(user.getId(), "push-test-device")
                .map(SyncDeviceLinkEntity::getLastSuccessfulSync)).isEmpty();
    }

    @Test
    void acceptedUpdateIncrementsRevision() {
        UserEntity user = createTestUser("push-update@example.com");
        seedChange(user, "tank", TANK_UUID, SyncOp.CREATE, 1, TANK_DOC);

        SyncPushResponseTo response = push(user,
                item("key-u1", "tank", SyncOp.UPDATE, TANK_UUID, 1, TANK_DOC_V2));

        SyncPushResultTo r = result(response, 0);
        assertThat(r.getStatus()).isEqualTo(SyncPushStatus.ACCEPTED);
        assertThat(r.getServerRevision()).isEqualTo(2L);
        assertThat(changeLogCount(user, "tank", TANK_UUID)).isEqualTo(2);
    }

    @Test
    void acceptedDeleteWritesTombstoneWithRetention() {
        UserEntity user = createTestUser("push-delete@example.com");
        seedChange(user, "tank", TANK_UUID, SyncOp.CREATE, 1, TANK_DOC);

        SyncPushResponseTo response = push(user,
                item("key-d1", "tank", SyncOp.DELETE, TANK_UUID, 1, null));

        SyncPushResultTo r = result(response, 0);
        assertThat(r.getStatus()).isEqualTo(SyncPushStatus.ACCEPTED);
        assertThat(r.getServerRevision()).isEqualTo(2L);

        // Change-log entry op=delete carries NO payload (FR-027).
        assertThat(changeLogCount(user, "tank", TANK_UUID)).isEqualTo(2);
        // Tombstone row with expires_at ≈ deleted_at + 180 days (configurable, R6).
        assertThat(tombstoneExists(user, "tank", TANK_UUID)).isEqualTo(1);
        Long expiresAt = jdbcTemplate.queryForObject(
                "SELECT TIMESTAMPDIFF(DAY, deleted_at, expires_at) FROM sync_tombstone "
                        + "WHERE user_id = ? AND entity_type = 'tank' AND entity_uuid = ?",
                Long.class, user.getId(), TANK_UUID);
        assertThat(expiresAt).isBetween(179L, 181L);
    }

    // ── idempotency (FR-019/FR-029) ───────────────────────────────────────────

    @Test
    void idempotencyReplayReturnsStoredResultWithoutNewChangeLogEntry() {
        UserEntity user = createTestUser("push-replay@example.com");

        SyncPushResponseTo first = push(user,
                item("key-r1", "tank", SyncOp.CREATE, TANK_UUID, 0, TANK_DOC));
        SyncPushResponseTo second = push(user,
                item("key-r1", "tank", SyncOp.CREATE, TANK_UUID, 0, TANK_DOC));

        assertThat(result(second, 0).getStatus()).isEqualTo(SyncPushStatus.ACCEPTED);
        assertThat(result(second, 0).getServerRevision()).isEqualTo(result(first, 0).getServerRevision());
        assertThat(result(second, 0).getSeq()).isEqualTo(result(first, 0).getSeq());
        assertThat(changeLogCount(user, "tank", TANK_UUID)).isEqualTo(1);   // NOT re-applied
    }

    @Test
    void idempotencyKeyReuseWithDifferentPayloadIsRejected() {
        UserEntity user = createTestUser("push-mismatch@example.com");

        push(user, item("key-m1", "tank", SyncOp.CREATE, TANK_UUID, 0, TANK_DOC));

        SyncPushResponseTo second = push(user,
                item("key-m1", "tank", SyncOp.CREATE, TANK_UUID, 0, TANK_DOC_V2));

        SyncPushResultTo r = result(second, 0);
        assertThat(r.getStatus()).isEqualTo(SyncPushStatus.REJECTED);
        assertThat(r.getCode()).isEqualTo("SYNC_IDEMPOTENCY_MISMATCH");
        // Original stored result is intact: replaying the ORIGINAL payload still works.
        SyncPushResponseTo third = push(user,
                item("key-m1", "tank", SyncOp.CREATE, TANK_UUID, 0, TANK_DOC));
        assertThat(result(third, 0).getStatus()).isEqualTo(SyncPushStatus.ACCEPTED);
        assertThat(changeLogCount(user, "tank", TANK_UUID)).isEqualTo(1);
    }

    // ── conflict detection (C2 / C3, protocol §4) ─────────────────────────────

    @Test
    void concurrentUpdateDetectedAsC2WithServerDocument() {
        UserEntity user = createTestUser("push-c2@example.com");
        // Another device already pushed an update (server is at revision 2).
        seedChange(user, "tank", TANK_UUID, SyncOp.CREATE, 1, TANK_DOC);
        seedChange(user, "tank", TANK_UUID, SyncOp.UPDATE, 2, TANK_DOC_V2);

        SyncPushResponseTo response = push(user,
                item("key-c2", "tank", SyncOp.UPDATE, TANK_UUID, 1, TANK_DOC));

        SyncPushResultTo r = result(response, 0);
        assertThat(r.getStatus()).isEqualTo(SyncPushStatus.CONFLICT);
        SyncConflictTo conflict = r.getConflict();
        assertThat(conflict).isNotNull();
        assertThat(conflict.getConflictClass().toValue()).isEqualTo("C2");
        assertThat(conflict.getServerRevision()).isEqualTo(2L);
        assertThat(conflict.getServerPayload()).isNotNull();
        assertThat(conflict.getServerPayload().toString()).contains("Reef Tank 2.0");

        // No state change: the stale update was NOT applied.
        assertThat(changeLogCount(user, "tank", TANK_UUID)).isEqualTo(2);
    }

    @Test
    void updateAgainstTombstoneWithMatchingBaseIsResurrection() {
        UserEntity user = createTestUser("push-resurrect@example.com");
        seedChange(user, "tank", TANK_UUID, SyncOp.CREATE, 1, TANK_DOC);
        seedChange(user, "tank", TANK_UUID, SyncOp.DELETE, 2, null);
        seedTombstone(user, "tank", TANK_UUID);

        // The client resolved the C3 with keep_local and re-pushes its document based
        // on the tombstone revision (base == current) — explicit resurrection (T100).
        SyncPushResponseTo response = push(user,
                item("key-res", "tank", SyncOp.UPDATE, TANK_UUID, 2, TANK_DOC_V2));

        SyncPushResultTo r = result(response, 0);
        assertThat(r.getStatus()).isEqualTo(SyncPushStatus.ACCEPTED);
        assertThat(r.getServerRevision()).isEqualTo(3L);

        // The change log records the resurrection as an update at revision 3.
        assertThat(changeLogCount(user, "tank", TANK_UUID)).isEqualTo(3);
        assertThat(changeLogPayload(user, "tank", TANK_UUID)).contains("Reef Tank 2.0");
        // The tombstone is removed — the entity is live again on the server.
        assertThat(tombstoneExists(user, "tank", TANK_UUID)).isZero();
        // The domain row is re-materialized (upsert) from the resurrected document.
        AquariumEntity tank = aquariumRepository.findByUuid(TANK_UUID).orElse(null);
        assertThat(tank).isNotNull();
        assertThat(tank.getDescription()).isEqualTo("Reef Tank 2.0");
        assertThat(tank.getSize()).isEqualTo(300);
    }

    @Test
    void deleteAgainstTombstoneIsIdempotentNoOp() {
        UserEntity user = createTestUser("push-delnoop@example.com");
        seedChange(user, "tank", TANK_UUID, SyncOp.CREATE, 1, TANK_DOC);
        seedChange(user, "tank", TANK_UUID, SyncOp.DELETE, 2, null);
        seedTombstone(user, "tank", TANK_UUID);

        SyncPushResponseTo response = push(user,
                item("key-dn", "tank", SyncOp.DELETE, TANK_UUID, 2, null));

        SyncPushResultTo r = result(response, 0);
        assertThat(r.getStatus()).isEqualTo(SyncPushStatus.ACCEPTED);
        // No new revision — the delete is already reflected on the server.
        assertThat(r.getServerRevision()).isEqualTo(2L);
        assertThat(r.getSeq()).isNull();
        assertThat(changeLogCount(user, "tank", TANK_UUID)).isEqualTo(2);   // nothing re-recorded
        assertThat(tombstoneExists(user, "tank", TANK_UUID)).isEqualTo(1);  // tombstone intact
    }

    @Test
    void updateAgainstTombstoneDetectedAsC3() {
        UserEntity user = createTestUser("push-c3-edit@example.com");
        seedChange(user, "tank", TANK_UUID, SyncOp.CREATE, 1, TANK_DOC);
        seedChange(user, "tank", TANK_UUID, SyncOp.DELETE, 2, null);
        seedTombstone(user, "tank", TANK_UUID);

        SyncPushResponseTo response = push(user,
                item("key-c3", "tank", SyncOp.UPDATE, TANK_UUID, 1, TANK_DOC_V2));

        SyncPushResultTo r = result(response, 0);
        assertThat(r.getStatus()).isEqualTo(SyncPushStatus.CONFLICT);
        SyncConflictTo conflict = r.getConflict();
        assertThat(conflict).isNotNull();
        assertThat(conflict.getConflictClass().toValue()).isEqualTo("C3");
        assertThat(conflict.getServerTombstone()).isNotNull();   // tombstone metadata attached

        assertThat(changeLogCount(user, "tank", TANK_UUID)).isEqualTo(2);   // no state change
    }

    @Test
    void deleteAgainstConcurrentEditDetectedAsC3() {
        UserEntity user = createTestUser("push-c3-delete@example.com");
        // Another device edited after the client's base revision (server at revision 2).
        seedChange(user, "tank", TANK_UUID, SyncOp.CREATE, 1, TANK_DOC);
        seedChange(user, "tank", TANK_UUID, SyncOp.UPDATE, 2, TANK_DOC_V2);

        SyncPushResponseTo response = push(user,
                item("key-c3d", "tank", SyncOp.DELETE, TANK_UUID, 1, null));

        SyncPushResultTo r = result(response, 0);
        assertThat(r.getStatus()).isEqualTo(SyncPushStatus.CONFLICT);
        SyncConflictTo conflict = r.getConflict();
        assertThat(conflict).isNotNull();
        assertThat(conflict.getConflictClass().toValue()).isEqualTo("C3");
        assertThat(conflict.getServerRevision()).isEqualTo(2L);
        // Server is live → the conflicting document is attached (not a tombstone).
        assertThat(conflict.getServerPayload()).isNotNull();
        assertThat(conflict.getServerPayload().toString()).contains("Reef Tank 2.0");

        // No tombstone was written — the delete lost the race and needs user resolution.
        assertThat(tombstoneExists(user, "tank", TANK_UUID)).isZero();
    }

    @Test
    void createAgainstExistingEntityDetectedAsC2() {
        UserEntity user = createTestUser("push-c2-create@example.com");
        seedChange(user, "tank", TANK_UUID, SyncOp.CREATE, 1, TANK_DOC);

        SyncPushResponseTo response = push(user,
                item("key-c2c", "tank", SyncOp.CREATE, TANK_UUID, 0, TANK_DOC_V2));

        SyncPushResultTo r = result(response, 0);
        assertThat(r.getStatus()).isEqualTo(SyncPushStatus.CONFLICT);
        assertThat(r.getConflict().getConflictClass().toValue()).isEqualTo("C2");
        assertThat(changeLogCount(user, "tank", TANK_UUID)).isEqualTo(1);   // no duplicate create
    }

    // ── rejections ─────────────────────────────────────────────────────────────

    @Test
    void updateUnknownEntityIsRejected() {
        UserEntity user = createTestUser("push-unknown@example.com");

        SyncPushResponseTo response = push(user,
                item("key-unk", "tank", SyncOp.UPDATE, TANK_UUID, 0, TANK_DOC));

        SyncPushResultTo r = result(response, 0);
        assertThat(r.getStatus()).isEqualTo(SyncPushStatus.REJECTED);
        assertThat(r.getCode()).isEqualTo("SYNC_UNKNOWN_ENTITY");
        assertThat(changeLogCount(user, "tank", TANK_UUID)).isZero();
    }

    @Test
    void futureBaseRevisionIsRejected() {
        UserEntity user = createTestUser("push-future@example.com");
        seedChange(user, "tank", TANK_UUID, SyncOp.CREATE, 1, TANK_DOC);

        SyncPushResponseTo response = push(user,
                item("key-fut", "tank", SyncOp.UPDATE, TANK_UUID, 5, TANK_DOC_V2));

        SyncPushResultTo r = result(response, 0);
        assertThat(r.getStatus()).isEqualTo(SyncPushStatus.REJECTED);
        assertThat(r.getCode()).isEqualTo("SYNC_BASE_REVISION_IN_FUTURE");
        assertThat(changeLogCount(user, "tank", TANK_UUID)).isEqualTo(1);   // unchanged
    }

    @Test
    void createWithNonZeroBaseRevisionIsRejected() {
        UserEntity user = createTestUser("push-badbase@example.com");

        SyncPushResponseTo response = push(user,
                item("key-bb", "tank", SyncOp.CREATE, TANK_UUID, 3, TANK_DOC));

        SyncPushResultTo r = result(response, 0);
        assertThat(r.getStatus()).isEqualTo(SyncPushStatus.REJECTED);
        assertThat(r.getCode()).isEqualTo("SYNC_INVALID_BASE_REVISION");
    }

    // ── batch semantics ────────────────────────────────────────────────────────

    @Test
    void mixedBatchReturnsPerItemResultsInOrder() {
        UserEntity user = createTestUser("push-mixed@example.com");
        String otherUuid = "0192f3c1-7a2b-7000-8000-0000000000p2";
        seedChange(user, "tank", otherUuid, SyncOp.CREATE, 1, TANK_DOC);
        seedChange(user, "tank", otherUuid, SyncOp.UPDATE, 2, TANK_DOC_V2);

        SyncPushRequestTo request = new SyncPushRequestTo();
        request.setDeviceId("push-test-device");
        request.setBatch(List.of(
                item("key-ok", "tank", SyncOp.CREATE, TANK_UUID, 0, TANK_DOC),
                item("key-conflict", "tank", SyncOp.UPDATE, otherUuid, 1, TANK_DOC),
                item("key-reject", "tank", SyncOp.UPDATE, "0192f3c1-7a2b-7000-8000-0000000000p9", 0, TANK_DOC)));

        SyncPushResponseTo response = pushService.push(user.getEmail(), request);

        assertThat(response.getResults()).hasSize(3);
        assertThat(result(response, 0).getStatus()).isEqualTo(SyncPushStatus.ACCEPTED);
        assertThat(result(response, 1).getStatus()).isEqualTo(SyncPushStatus.CONFLICT);
        assertThat(result(response, 2).getStatus()).isEqualTo(SyncPushStatus.REJECTED);
        // Cursor = highest seq EMITTED by this push (only the accepted item emitted one).
        assertThat(response.getCursor()).isEqualTo(result(response, 0).getSeq());
    }

    @Test
    void batchLargerThanTwoHundredIsRejected() {
        UserEntity user = createTestUser("push-bigbatch@example.com");

        List<SyncPushItemTo> items = new ArrayList<>();
        for (int i = 0; i < 201; i++) {
            items.add(item("key-big-" + i, "measurement", SyncOp.CREATE,
                    "0192f3c1-7a2b-7000-8000-" + String.format("%012d", i), 0,
                    "{\"uuid\":\"x\",\"value\":1}"));
        }
        SyncPushRequestTo request = new SyncPushRequestTo();
        request.setDeviceId("push-test-device");
        request.setBatch(items);

        assertThatThrownBy(() -> pushService.push(user.getEmail(), request))
                .isInstanceOf(SyncApiException.class)
                .satisfies(e -> {
                    SyncApiException ex = (SyncApiException) e;
                    assertThat(ex.getCode()).isEqualTo("SYNC_BATCH_TOO_LARGE");
                });
    }

    // ── multi-tenant isolation (FR-049) ───────────────────────────────────────

    @Test
    void otherUsersChangesAreInvisible() {
        UserEntity owner = createTestUser("push-owner@example.com");
        UserEntity intruder = createTestUser("push-intruder@example.com");
        seedChange(owner, "tank", TANK_UUID, SyncOp.CREATE, 1, TANK_DOC);

        // From the intruder's perspective the entity is unknown — no cross-user read.
        SyncPushResponseTo response = push(intruder,
                item("key-x", "tank", SyncOp.UPDATE, TANK_UUID, 1, TANK_DOC_V2));

        assertThat(result(response, 0).getStatus()).isEqualTo(SyncPushStatus.REJECTED);
        assertThat(result(response, 0).getCode()).isEqualTo("SYNC_UNKNOWN_ENTITY");
    }

    // ── domain materialization (US3 round-trip: app → webclient) ─────────────

    @Test
    void acceptedPush_materializesDomainRow() {
        UserEntity user = createTestUser("push-materialize@example.com");

        SyncPushResponseTo response = push(user,
                item("key-m1", "tank", SyncOp.CREATE, TANK_UUID, 0, TANK_DOC));

        assertThat(result(response, 0).getStatus()).isEqualTo(SyncPushStatus.ACCEPTED);
        // The webclient reads domain tables — the accepted push must have written one.
        AquariumEntity tank = aquariumRepository.findByUuid(TANK_UUID).orElse(null);
        assertThat(tank).isNotNull();
        assertThat(tank.getDescription()).isEqualTo("Reef Tank");
        assertThat(tank.getSize()).isEqualTo(250);
    }

    @Test
    void acceptedDelete_removesMaterializedDomainRow() {
        UserEntity user = createTestUser("push-materialize-del@example.com");

        SyncPushResponseTo created = push(user,
                item("key-m2", "tank", SyncOp.CREATE, TANK_UUID, 0, TANK_DOC));
        assertThat(result(created, 0).getStatus()).isEqualTo(SyncPushStatus.ACCEPTED);

        SyncPushResponseTo deleted = push(user,
                item("key-m3", "tank", SyncOp.DELETE, TANK_UUID, 1, null));
        assertThat(result(deleted, 0).getStatus()).isEqualTo(SyncPushStatus.ACCEPTED);

        assertThat(aquariumRepository.findByUuid(TANK_UUID)).isEmpty();
    }
}
