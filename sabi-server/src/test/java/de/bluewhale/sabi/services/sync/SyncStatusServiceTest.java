/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.model.sync.SyncStatusResponseTo;
import de.bluewhale.sabi.persistence.model.SyncChangeLogEntity;
import de.bluewhale.sabi.persistence.model.SyncDeviceCheckpointEntity;
import de.bluewhale.sabi.persistence.model.SyncDeviceLinkEntity;
import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.repositories.SyncChangeLogRepository;
import de.bluewhale.sabi.persistence.repositories.SyncDeviceCheckpointRepository;
import de.bluewhale.sabi.persistence.repositories.SyncDeviceLinkRepository;
import de.bluewhale.sabi.persistence.repositories.UserRepository;
import de.bluewhale.sabi.util.TestContainerVersions;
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
import java.time.ZoneId;
import java.util.UUID;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

/**
 * Integration tests for the sync status endpoint service (spec 008-native-ios-client,
 * T064, FR-038/FR-039). Covers the server-side facts reported to the status surface:
 * last successful sync (MAX across the user's devices), remote pending per category
 * (change-log rows beyond the MIN ack cursor across ALL of the user's devices — a
 * single device behind keeps its changes pending for the others), client-reported
 * open conflicts (echoed, data-model.md: no server-side conflict table) and the
 * negotiated protocol version (fallback to the server's max supported version when
 * no device is linked yet). Cross-user isolation (FR-049) and unknown-user rejection
 * are pinned as well.
 *
 * @author Stefan Schubert
 */
@SpringBootTest
@Testcontainers
@Tag("IntegrationTest")
@Transactional
@DirtiesContext
public class SyncStatusServiceTest implements TestContainerVersions {

    @Container
    @ServiceConnection
    static MariaDBContainer<?> mariaDBContainer = new MariaDBContainer<>(MARIADB_12_2_2).withDatabaseName("sabi");

    @Autowired
    SyncStatusService syncStatusService;

    @Autowired
    UserRepository userRepository;

    @Autowired
    SyncChangeLogRepository changeLogRepository;

    @Autowired
    SyncDeviceLinkRepository deviceLinkRepository;

    @Autowired
    SyncDeviceCheckpointRepository checkpointRepository;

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

    private SyncChangeLogEntity change(UserEntity user, String entityType, int revision) {
        SyncChangeLogEntity entry = new SyncChangeLogEntity();
        entry.setUserId(user.getId());
        entry.setEntityType(entityType);
        entry.setEntityUuid(UUID.randomUUID().toString());
        entry.setOp("create");
        entry.setRevision(revision);
        entry.setPayload("{\"x\":1}");
        entry.setCreatedAt(LocalDateTime.now());
        return changeLogRepository.saveAndFlush(entry);
    }

    private SyncDeviceLinkEntity link(Long userId, String deviceId, String protocolVersion) {
        SyncDeviceLinkEntity link = new SyncDeviceLinkEntity();
        link.setUserId(userId);
        link.setDeviceId(deviceId);
        link.setProtocolVersion(protocolVersion);
        link.setLastSeenAt(LocalDateTime.now());
        return deviceLinkRepository.saveAndFlush(link);
    }

    private void checkpoint(Long userId, String deviceId, String category, long ackCursor) {
        SyncDeviceCheckpointEntity checkpoint = new SyncDeviceCheckpointEntity();
        checkpoint.setUserId(userId);
        checkpoint.setDeviceId(deviceId);
        checkpoint.setCategory(category);
        checkpoint.setAckCursor(ackCursor);
        checkpoint.setUpdatedAt(LocalDateTime.now());
        checkpointRepository.saveAndFlush(checkpoint);
    }

    @Test
    void statusWithoutAnyDeviceReportsServerDefaults() {
        UserEntity user = createTestUser("status-none@example.com");

        SyncStatusResponseTo status = syncStatusService.status(user.getEmail(), 0);

        assertThat(status.getLastSuccessfulSync()).isNull();
        assertThat(status.getRemotePendingPerCategory()).isEmpty();
        assertThat(status.getOpenConflicts()).isZero();
        // Fallback: the server's highest supported protocol version (sync-protocol.md §2).
        assertThat(status.getProtocolVersion()).isEqualTo("1.0");
    }

    @Test
    void statusPendingIsChangesBeyondTheMinAckCursorAcrossAllDevices() {
        UserEntity user = createTestUser("status-pending@example.com");
        SyncChangeLogEntity c1 = change(user, "measurement", 1);
        SyncChangeLogEntity c2 = change(user, "measurement", 2);
        change(user, "measurement", 3);
        change(user, "tank", 1);

        link(user.getId(), "device-a", "1.0");
        link(user.getId(), "device-b", "1.0");
        // device-a acked up to c2, but device-b never acked → MIN across devices is 0,
        // so ALL three measurement changes are still pending for the user as a whole.
        checkpoint(user.getId(), "device-a", "measurement", c2.getId());

        SyncStatusResponseTo status = syncStatusService.status(user.getEmail(), 0);

        assertThat(status.getRemotePendingPerCategory())
                .containsEntry("measurement", 3L)
                .containsEntry("tank", 1L);
    }

    @Test
    void statusPendingDropsOnceEveryDeviceAcked() {
        UserEntity user = createTestUser("status-acked@example.com");
        SyncChangeLogEntity c1 = change(user, "measurement", 1);
        SyncChangeLogEntity c2 = change(user, "measurement", 2);

        link(user.getId(), "device-a", "1.0");
        link(user.getId(), "device-b", "1.0");
        checkpoint(user.getId(), "device-a", "measurement", c2.getId());
        checkpoint(user.getId(), "device-b", "measurement", c1.getId());

        SyncStatusResponseTo status = syncStatusService.status(user.getEmail(), 0);
        assertThat(status.getRemotePendingPerCategory()).containsEntry("measurement", 1L);

        // device-b catches up → nothing pending for this category anymore.
        checkpoint(user.getId(), "device-b", "measurement", c2.getId());

        status = syncStatusService.status(user.getEmail(), 0);
        assertThat(status.getRemotePendingPerCategory()).containsEntry("measurement", 0L);
    }

    @Test
    void statusReportsLastSuccessfulSyncAsMaxAcrossDevices() {
        UserEntity user = createTestUser("status-last-sync@example.com");
        SyncDeviceLinkEntity a = link(user.getId(), "device-a", "1.0");
        SyncDeviceLinkEntity b = link(user.getId(), "device-b", "1.0");
        a.setLastSuccessfulSync(LocalDateTime.of(2026, 11, 1, 10, 0));
        b.setLastSuccessfulSync(LocalDateTime.of(2026, 11, 7, 11, 45));
        deviceLinkRepository.saveAndFlush(a);
        deviceLinkRepository.saveAndFlush(b);

        SyncStatusResponseTo status = syncStatusService.status(user.getEmail(), 0);

        assertThat(status.getLastSuccessfulSync()).isNotNull();
        // The MAX across devices wins; the conversion zone is the server's default zone.
        assertThat(status.getLastSuccessfulSync())
                .isEqualTo(LocalDateTime.of(2026, 11, 7, 11, 45)
                        .atZone(ZoneId.systemDefault()).toInstant());
    }

    @Test
    void statusEchoesClientReportedOpenConflicts() {
        UserEntity user = createTestUser("status-conflicts@example.com");

        assertThat(syncStatusService.status(user.getEmail(), 2).getOpenConflicts()).isEqualTo(2);
        assertThat(syncStatusService.status(user.getEmail(), 0).getOpenConflicts()).isZero();
    }

    @Test
    void statusReportsProtocolVersionOfLinkedDevices() {
        UserEntity user = createTestUser("status-version@example.com");
        link(user.getId(), "device-a", "1.0");

        SyncStatusResponseTo status = syncStatusService.status(user.getEmail(), 0);

        assertThat(status.getProtocolVersion()).isEqualTo("1.0");
    }

    @Test
    void statusIsIsolatedPerUser() {
        UserEntity alice = createTestUser("status-alice@example.com");
        UserEntity bob = createTestUser("status-bob@example.com");
        change(alice, "measurement", 1);

        SyncStatusResponseTo bobStatus = syncStatusService.status(bob.getEmail(), 0);

        assertThat(bobStatus.getRemotePendingPerCategory()).isEmpty();
        assertThat(bobStatus.getLastSuccessfulSync()).isNull();
    }

    @Test
    void statusRejectsUnknownUser() {
        assertThatThrownBy(() -> syncStatusService.status("ghost@example.com", 0))
                .isInstanceOf(SyncApiException.class)
                .satisfies(e -> {
                    SyncApiException ex = (SyncApiException) e;
                    assertThat(ex.getStatus()).isEqualTo(HttpStatus.FORBIDDEN);
                    assertThat(ex.getCode()).isEqualTo("SYNC_UNKNOWN_USER");
                });
    }

}
