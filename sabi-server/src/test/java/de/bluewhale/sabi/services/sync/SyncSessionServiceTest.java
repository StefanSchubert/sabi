/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.model.sync.SyncCategoryStatusTo;
import de.bluewhale.sabi.model.sync.SyncSessionRequestTo;
import de.bluewhale.sabi.model.sync.SyncSessionResponseTo;
import de.bluewhale.sabi.persistence.model.SyncChangeLogEntity;
import de.bluewhale.sabi.persistence.model.SyncDeviceCheckpointEntity;
import de.bluewhale.sabi.persistence.model.SyncDeviceLinkEntity;
import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.repositories.SyncChangeLogRepository;
import de.bluewhale.sabi.persistence.repositories.SyncDeviceCheckpointRepository;
import de.bluewhale.sabi.persistence.repositories.SyncDeviceLinkRepository;
import de.bluewhale.sabi.persistence.repositories.UserRepository;
import de.bluewhale.sabi.util.TestContainerVersions;
import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.Gauge;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.Timer;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.testcontainers.service.connection.ServiceConnection;
import org.springframework.http.HttpStatus;
import org.springframework.test.annotation.DirtiesContext;
import org.springframework.transaction.annotation.Transactional;
import org.testcontainers.containers.MariaDBContainer;
import org.testcontainers.junit.jupiter.Container;
import org.testcontainers.junit.jupiter.Testcontainers;

import java.time.LocalDateTime;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.stream.Collectors;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

/**
 * Integration tests for the sync session endpoint service (spec 008-native-ios-client, T019).
 * Covers protocol version negotiation (highest mutually supported, 426 on mismatch,
 * malformed versions ignored), per-category server cursors + backlog, checkpoint-driven
 * backlog reduction, cross-user isolation (FR-049), unknown-user rejection and the
 * device-link upsert on session start.
 *
 * @author Stefan Schubert
 */
@SpringBootTest
@Testcontainers
@Tag("IntegrationTest")
@Transactional
@DirtiesContext
public class SyncSessionServiceTest implements TestContainerVersions {

    @Container
    @ServiceConnection
    static MariaDBContainer<?> mariaDBContainer = new MariaDBContainer<>(MARIADB_12_2_2).withDatabaseName("sabi");

    @Autowired
    SyncSessionService syncSessionService;

    @Autowired
    UserRepository userRepository;

    @Autowired
    SyncChangeLogRepository changeLogRepository;

    @Autowired
    SyncDeviceLinkRepository deviceLinkRepository;

    @Autowired
    SyncDeviceCheckpointRepository checkpointRepository;

    @Autowired
    MeterRegistry meterRegistry;

    @AfterAll
    static void cleanup() {
        mariaDBContainer.stop();
    }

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

    private SyncSessionRequestTo sessionRequest(String deviceId, String... versions) {
        SyncSessionRequestTo request = new SyncSessionRequestTo();
        request.setDeviceId(deviceId);
        request.setSupportedProtocolVersions(List.of(versions));
        return request;
    }

    private SyncChangeLogEntity change(UserEntity user, String entityType, String op, int revision) {
        SyncChangeLogEntity entry = new SyncChangeLogEntity();
        entry.setUserId(user.getId());
        entry.setEntityType(entityType);
        entry.setEntityUuid(UUID.randomUUID().toString());
        entry.setOp(op);
        entry.setRevision(revision);
        entry.setPayload("delete".equals(op) ? null : "{\"x\":1}");
        entry.setCreatedAt(LocalDateTime.now());
        return changeLogRepository.saveAndFlush(entry);
    }

    private SyncCategoryStatusTo categoryStatus(SyncSessionResponseTo response, String category) {
        return response.getCategories().stream()
                .filter(c -> c.getCategory().equals(category))
                .findFirst()
                .orElseThrow(() -> new AssertionError("category missing from response: " + category));
    }

    @Test
    void negotiationPicksHighestMutuallySupportedVersion() {
        UserEntity user = createTestUser("sync-negotiation@example.com");

        SyncSessionResponseTo response = syncSessionService.startSession(
                user.getEmail(), sessionRequest("device-neg", "1.0", "1.1"));

        assertThat(response.getNegotiatedProtocolVersion()).isEqualTo("1.0");
        assertThat(response.getServerTime()).isNotNull();
        // No changes yet: no categories, no backlog.
        assertThat(response.getCategories()).isEmpty();
        assertThat(response.getBacklogPerCategory()).isEmpty();
    }

    @Test
    void noCommonVersionThrows426VersionMismatch() {
        UserEntity user = createTestUser("sync-mismatch@example.com");

        assertThatThrownBy(() -> syncSessionService.startSession(
                user.getEmail(), sessionRequest("device-mm", "2.0")))
                .isInstanceOf(SyncApiException.class)
                .satisfies(ex -> {
                    SyncApiException e = (SyncApiException) ex;
                    assertThat(e.getStatus()).isEqualTo(HttpStatus.UPGRADE_REQUIRED);
                    assertThat(e.getCode()).isEqualTo("SYNC_VERSION_MISMATCH");
                });
    }

    @Test
    void malformedClientVersionsAreIgnored() {
        UserEntity user = createTestUser("sync-malformed@example.com");

        SyncSessionResponseTo response = syncSessionService.startSession(
                user.getEmail(), sessionRequest("device-mal", "garbage", "1.0"));

        assertThat(response.getNegotiatedProtocolVersion()).isEqualTo("1.0");
    }

    @Test
    void unknownUserThrows403() {
        // JWT resolves to an email that has no user row (deleted account, stale token).
        assertThatThrownBy(() -> syncSessionService.startSession(
                "ghost-unknown@example.com", sessionRequest("device-ghost", "1.0")))
                .isInstanceOf(SyncApiException.class)
                .satisfies(ex -> {
                    SyncApiException e = (SyncApiException) ex;
                    assertThat(e.getStatus()).isEqualTo(HttpStatus.FORBIDDEN);
                    assertThat(e.getCode()).isEqualTo("SYNC_UNKNOWN_USER");
                });
    }

    @Test
    void perCategoryCursorsAndBacklogReflectChangeLog() {
        UserEntity user = createTestUser("sync-cursor@example.com");
        change(user, "tank", "create", 1);
        SyncChangeLogEntity tank2 = change(user, "tank", "update", 2);
        SyncChangeLogEntity fish1 = change(user, "fish", "delete", 1);

        SyncSessionResponseTo response = syncSessionService.startSession(
                user.getEmail(), sessionRequest("device-cur", "1.0"));

        Map<String, SyncCategoryStatusTo> byCategory = response.getCategories().stream()
                .collect(Collectors.toMap(SyncCategoryStatusTo::getCategory, c -> c));
        assertThat(byCategory).containsOnlyKeys("tank", "fish");
        assertThat(byCategory.get("tank").getServerCursor()).isEqualTo(tank2.getId());
        assertThat(byCategory.get("tank").getPendingRemoteChanges()).isEqualTo(2);
        assertThat(byCategory.get("fish").getServerCursor()).isEqualTo(fish1.getId());
        assertThat(byCategory.get("fish").getPendingRemoteChanges()).isEqualTo(1);
        assertThat(response.getBacklogPerCategory())
                .containsEntry("tank", 2L)
                .containsEntry("fish", 1L);
    }

    @Test
    void advancingDeviceCheckpointReducesBacklog() {
        UserEntity user = createTestUser("sync-ack@example.com");
        SyncChangeLogEntity tank1 = change(user, "tank", "create", 1);
        change(user, "tank", "update", 2);

        // First session: nothing acked yet -> pending = 2.
        SyncSessionResponseTo first = syncSessionService.startSession(
                user.getEmail(), sessionRequest("device-ack", "1.0"));
        assertThat(categoryStatus(first, "tank").getPendingRemoteChanges()).isEqualTo(2);

        // Device acks up to tank1 -> pending = 1.
        SyncDeviceCheckpointEntity checkpoint = new SyncDeviceCheckpointEntity();
        checkpoint.setUserId(user.getId());
        checkpoint.setDeviceId("device-ack");
        checkpoint.setCategory("tank");
        checkpoint.setAckCursor(tank1.getId());
        checkpoint.setUpdatedAt(LocalDateTime.now());
        checkpointRepository.saveAndFlush(checkpoint);

        SyncSessionResponseTo second = syncSessionService.startSession(
                user.getEmail(), sessionRequest("device-ack", "1.0"));
        assertThat(categoryStatus(second, "tank").getPendingRemoteChanges()).isEqualTo(1);
    }

    @Test
    void sessionsAreIsolatedPerUser() {
        UserEntity userA = createTestUser("sync-user-a@example.com");
        UserEntity userB = createTestUser("sync-user-b@example.com");
        change(userA, "tank", "create", 1);
        change(userB, "fish", "delete", 1);

        SyncSessionResponseTo a = syncSessionService.startSession(
                userA.getEmail(), sessionRequest("device-a", "1.0"));
        SyncSessionResponseTo b = syncSessionService.startSession(
                userB.getEmail(), sessionRequest("device-b", "1.0"));

        // FR-049: each user only ever sees their own categories.
        assertThat(a.getCategories()).extracting(SyncCategoryStatusTo::getCategory).containsExactly("tank");
        assertThat(b.getCategories()).extracting(SyncCategoryStatusTo::getCategory).containsExactly("fish");
    }

    @Test
    void deviceLinkIsUpsertedOnSessionStart() {
        UserEntity user = createTestUser("sync-device@example.com");

        syncSessionService.startSession(user.getEmail(), sessionRequest("device-up", "1.0"));
        syncSessionService.startSession(user.getEmail(), sessionRequest("device-up", "1.0"));

        SyncDeviceLinkEntity link = deviceLinkRepository
                .findByUserIdAndDeviceId(user.getId(), "device-up")
                .orElseThrow();
        assertThat(link.getProtocolVersion()).isEqualTo("1.0");
        assertThat(link.getLastSeenAt()).isNotNull();
    }

    @Test
    void sessionMetricsAreRecorded() {
        UserEntity user = createTestUser("sync-metrics@example.com");

        // Baseline first: the gauge is server-wide per category (T018) and the legacy rows
        // backfilled by the V1_9_0_4 migration (seeded test data) already count as pending —
        // so assert the delta caused by this test's changes, not an absolute value.
        syncSessionService.startSession(user.getEmail(), sessionRequest("device-metrics", "1.0"));
        double baseline = meterRegistry.get("sabi_sync_pending_backlog")
                .tag("category", "tank").gauge().value();

        change(user, "tank", "create", 1);
        change(user, "tank", "update", 2);

        syncSessionService.startSession(user.getEmail(), sessionRequest("device-metrics", "1.0"));

        // Duration timer with outcome=success (count >= 1: other tests share the registry).
        Timer timer = meterRegistry.get("sabi_sync_session_duration")
                .tag("outcome", "success").timer();
        assertThat(timer.count()).isGreaterThanOrEqualTo(1);

        // Backlog gauge per category: both tank changes are un-acked → +2 over baseline.
        Gauge backlog = meterRegistry.get("sabi_sync_pending_backlog")
                .tag("category", "tank").gauge();
        assertThat(backlog.value()).isEqualTo(baseline + 2.0);

        // Failure path: 426 increments the failure counter with the problem code.
        assertThatThrownBy(() -> syncSessionService.startSession(
                user.getEmail(), sessionRequest("device-metrics", "2.0")))
                .isInstanceOf(SyncApiException.class);
        Counter failures = meterRegistry.get("sabi_sync_session_failures")
                .tag("code", "SYNC_VERSION_MISMATCH").counter();
        assertThat(failures.count()).isGreaterThanOrEqualTo(1);
    }

}
