/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.model.sync.SyncChangesResponseTo;
import de.bluewhale.sabi.model.sync.SyncOp;
import de.bluewhale.sabi.persistence.model.SyncChangeLogEntity;
import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.repositories.SyncChangeLogRepository;
import de.bluewhale.sabi.persistence.repositories.UserRepository;
import de.bluewhale.sabi.util.TestContainerVersions;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.testcontainers.service.connection.ServiceConnection;
import org.springframework.test.annotation.DirtiesContext;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.transaction.support.TransactionTemplate;
import org.testcontainers.containers.MariaDBContainer;
import org.testcontainers.junit.jupiter.Container;
import org.testcontainers.junit.jupiter.Testcontainers;

import java.util.UUID;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

/**
 * Integration tests for the change-log writer (spec 008-native-ios-client, T045).
 *
 * <p>Pins the write side of {@code sync_change_log} (data-model.md §2): every accepted
 * change is recorded with {@code (user_id, entity_type, entity_uuid, op, revision,
 * payload)}; the assigned id is the strictly ascending change-sequence (pull cursor, R4);
 * delete ops carry no payload (FR-027) while create/update require the entity document
 * (FR-013); contract violations are rejected before anything is written; and the writer
 * joins the caller's transaction — a failed push batch leaves no partial rows.
 *
 * <p>The final test closes the US2 data path: rows written through the writer are
 * immediately visible to {@link ChangePullService} (T044), i.e. the iOS client's
 * {@code GET /api/v1/sync/changes} reads exactly what this writer records.
 *
 * @author Stefan Schubert
 */
@SpringBootTest
@Testcontainers
@Tag("IntegrationTest")
@Transactional
@DirtiesContext
public class ChangeLogWriterTest implements TestContainerVersions {

    private static final String TX_TEST_EMAIL = "writer-tx@example.com";

    @Container
    @ServiceConnection
    static MariaDBContainer<?> mariaDBContainer = new MariaDBContainer<>(MARIADB_12_2_2).withDatabaseName("sabi");

    @Autowired
    ChangeLogWriter changeLogWriter;

    @Autowired
    ChangePullService changePullService;

    @Autowired
    UserRepository userRepository;

    @Autowired
    SyncChangeLogRepository changeLogRepository;

    @Autowired
    PlatformTransactionManager transactionManager;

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

    private static String uuid() {
        return UUID.randomUUID().toString();
    }

    /** Independent of this test's transaction — used to commit/verify across boundaries. */
    private TransactionTemplate independentTx() {
        TransactionTemplate template = new TransactionTemplate(transactionManager);
        template.setPropagationBehavior(TransactionTemplate.PROPAGATION_REQUIRES_NEW);
        return template;
    }

    // ── recording & cursor semantics (R4) ──────────────────────────────────────

    @Test
    void recordCreatePersistsAllFieldsAndReturnsAssignedSeq() {
        UserEntity user = createTestUser("writer-create@example.com");
        String entityUuid = uuid();

        long seq = changeLogWriter.recordChange(
                user, "measurement", entityUuid, SyncOp.CREATE, 1, "{\"uuid\":\"x\",\"value\":25}");

        assertThat(seq).isPositive();
        SyncChangeLogEntity row = changeLogRepository.findById(seq).orElseThrow();
        assertThat(row.getUserId()).isEqualTo(user.getId());
        assertThat(row.getEntityType()).isEqualTo("measurement");
        assertThat(row.getEntityUuid()).isEqualTo(entityUuid);
        assertThat(row.getOp()).isEqualTo("create");
        assertThat(row.getRevision()).isEqualTo(1);
        assertThat(row.getPayload()).isEqualTo("{\"uuid\":\"x\",\"value\":25}");
        assertThat(row.getCreatedAt()).isNotNull();
    }

    @Test
    void recordedSeqsAreStrictlyAscendingPerUser() {
        UserEntity user = createTestUser("writer-seq@example.com");

        long first = changeLogWriter.recordChange(user, "tank", uuid(), SyncOp.CREATE, 1, "{}");
        long second = changeLogWriter.recordChange(user, "fish", uuid(), SyncOp.CREATE, 1, "{}");
        long third = changeLogWriter.recordChange(user, "tank", uuid(), SyncOp.UPDATE, 2, "{}");

        assertThat(first).isPositive();
        assertThat(second).isGreaterThan(first);
        assertThat(third).isGreaterThan(second);
    }

    @Test
    void seqsAreIsolatedPerUser() {
        UserEntity userA = createTestUser("writer-user-a@example.com");
        UserEntity userB = createTestUser("writer-user-b@example.com");

        long aFirst = changeLogWriter.recordChange(userA, "tank", uuid(), SyncOp.CREATE, 1, "{}");
        long bFirst = changeLogWriter.recordChange(userB, "tank", uuid(), SyncOp.CREATE, 1, "{}");
        long aSecond = changeLogWriter.recordChange(userA, "tank", uuid(), SyncOp.CREATE, 1, "{}");

        // B's single row sits between A's rows in the global sequence — A's own
        // cursor stream must stay strictly ascending and complete.
        assertThat(bFirst).isBetween(aFirst, aSecond);

        SyncChangesResponseTo aPage = changePullService.pullChanges(userA.getEmail(), "tank", 0, null);
        assertThat(aPage.getChanges()).hasSize(2);
        assertThat(aPage.isComplete()).isTrue();
    }

    // ── payload rules (FR-013/FR-027) ──────────────────────────────────────────

    @Test
    void recordDeletePersistsNullPayload() {
        UserEntity user = createTestUser("writer-delete@example.com");

        long seq = changeLogWriter.recordChange(user, "fish", uuid(), SyncOp.DELETE, 3, null);

        SyncChangeLogEntity row = changeLogRepository.findById(seq).orElseThrow();
        assertThat(row.getOp()).isEqualTo("delete");
        assertThat(row.getPayload()).isNull();   // FR-027
    }

    @Test
    void deleteWithPayloadIsRejected() {
        UserEntity user = createTestUser("writer-delete-payload@example.com");

        assertThatThrownBy(() -> changeLogWriter.recordChange(
                user, "fish", uuid(), SyncOp.DELETE, 3, "{\"uuid\":\"x\"}"))
                .isInstanceOf(IllegalArgumentException.class)
                .hasMessageContaining("delete");
        assertThat(changeLogRepository.countByUserIdAndEntityTypeAndIdGreaterThan(
                user.getId(), "fish", 0L)).isZero();
    }

    @Test
    void createOrUpdateWithoutPayloadIsRejected() {
        UserEntity user = createTestUser("writer-no-payload@example.com");

        assertThatThrownBy(() -> changeLogWriter.recordChange(
                user, "tank", uuid(), SyncOp.CREATE, 1, null))
                .isInstanceOf(IllegalArgumentException.class);
        assertThatThrownBy(() -> changeLogWriter.recordChange(
                user, "tank", uuid(), SyncOp.UPDATE, 2, "   "))
                .isInstanceOf(IllegalArgumentException.class);
        assertThat(changeLogRepository.countByUserIdAndEntityTypeAndIdGreaterThan(
                user.getId(), "tank", 0L)).isZero();
    }

    // ── input contract ─────────────────────────────────────────────────────────

    @Test
    void invalidArgumentsAreRejectedBeforeAnythingIsWritten() {
        UserEntity user = createTestUser("writer-invalid@example.com");

        assertThatThrownBy(() -> changeLogWriter.recordChange(
                null, "tank", uuid(), SyncOp.CREATE, 1, "{}"))
                .isInstanceOf(IllegalArgumentException.class)
                .hasMessageContaining("user");
        assertThatThrownBy(() -> changeLogWriter.recordChange(
                user, "  ", uuid(), SyncOp.CREATE, 1, "{}"))
                .isInstanceOf(IllegalArgumentException.class)
                .hasMessageContaining("entityType");
        assertThatThrownBy(() -> changeLogWriter.recordChange(
                user, "tank".repeat(40), uuid(), SyncOp.CREATE, 1, "{}"))
                .isInstanceOf(IllegalArgumentException.class)
                .hasMessageContaining("entityType");
        assertThatThrownBy(() -> changeLogWriter.recordChange(
                user, "tank", "", SyncOp.CREATE, 1, "{}"))
                .isInstanceOf(IllegalArgumentException.class)
                .hasMessageContaining("entityUuid");
        assertThatThrownBy(() -> changeLogWriter.recordChange(
                user, "tank", "x".repeat(37), SyncOp.CREATE, 1, "{}"))
                .isInstanceOf(IllegalArgumentException.class)
                .hasMessageContaining("entityUuid");
        assertThatThrownBy(() -> changeLogWriter.recordChange(
                user, "tank", uuid(), null, 1, "{}"))
                .isInstanceOf(IllegalArgumentException.class)
                .hasMessageContaining("op");

        // Scoped to the test user: the change log already contains legacy rows backfilled
        // by the V1_9_0_4 migration (seeded test data of earlier migrations).
        assertThat(changeLogRepository.countByUserId(user.getId())).isZero();
    }

    @Test
    void revisionMustBePositive() {
        UserEntity user = createTestUser("writer-revision@example.com");

        assertThatThrownBy(() -> changeLogWriter.recordChange(
                user, "tank", uuid(), SyncOp.CREATE, 0, "{}"))
                .isInstanceOf(IllegalArgumentException.class)
                .hasMessageContaining("revision");
        assertThatThrownBy(() -> changeLogWriter.recordChange(
                user, "tank", uuid(), SyncOp.UPDATE, -1, "{}"))
                .isInstanceOf(IllegalArgumentException.class)
                .hasMessageContaining("revision");
    }

    // ── transaction semantics ──────────────────────────────────────────────────

    @Test
    void recordChangeJoinsTheCallerTransactionAndRollsBackWithIt() {
        // Production shape: the account exists (committed) before any sync change.
        // A committed user row is required for the FK check inside the independent
        // transaction below — an uncommitted test-transaction user would be invisible.
        Long userId = independentTx().execute(
                status -> createTestUser(TX_TEST_EMAIL).getId());

        // The caller's transaction fails after the write: with REQUIRED propagation
        // (the contract) the change-log row rolls back together with it. If the writer
        // ever committed in its own transaction, the row would survive and this fails.
        assertThatThrownBy(() -> independentTx().execute(status -> {
            changeLogWriter.recordChange(
                    userRepository.getByEmail(TX_TEST_EMAIL), "tank", uuid(), SyncOp.CREATE, 1, "{}");
            throw new IllegalStateException("simulate caller failure");
        })).isInstanceOf(IllegalStateException.class)
                .hasMessage("simulate caller failure");

        // Verified in a fresh transaction (new snapshot — REPEATABLE READ would hide
        // the row from this test's long-running transaction even in the bad case).
        Long count = independentTx().execute(status ->
                changeLogRepository.countByUserIdAndEntityTypeAndIdGreaterThan(userId, "tank", 0L));
        assertThat(count).isZero();
    }

    // ── US2 data path: writer feeds the pull endpoint ──────────────────────────

    @Test
    void recordedChangesAreVisibleToThePullService() {
        UserEntity user = createTestUser("writer-pull@example.com");
        String tankUuid = uuid();

        long createSeq = changeLogWriter.recordChange(
                user, "tank", tankUuid, SyncOp.CREATE, 1, "{\"uuid\":\"" + tankUuid + "\",\"name\":\"Reef\"}");
        long updateSeq = changeLogWriter.recordChange(
                user, "tank", tankUuid, SyncOp.UPDATE, 2, "{\"uuid\":\"" + tankUuid + "\",\"name\":\"Reef 2.0\"}");
        long deleteSeq = changeLogWriter.recordChange(
                user, "fish", uuid(), SyncOp.DELETE, 4, null);

        SyncChangesResponseTo tanks = changePullService.pullChanges(user.getEmail(), "tank", 0, null);
        assertThat(tanks.getChanges()).hasSize(2);
        assertThat(tanks.getChanges().get(0).getSeq()).isEqualTo(createSeq);
        assertThat(tanks.getChanges().get(1).getSeq()).isEqualTo(updateSeq);
        assertThat(tanks.getNextCursor()).isEqualTo(updateSeq);

        SyncChangesResponseTo fish = changePullService.pullChanges(user.getEmail(), "fish", 0, null);
        assertThat(fish.getChanges()).hasSize(1);
        assertThat(fish.getChanges().get(0).getSeq()).isEqualTo(deleteSeq);
        assertThat(fish.getChanges().get(0).getPayload()).isNull();   // FR-027 end-to-end
    }

}
