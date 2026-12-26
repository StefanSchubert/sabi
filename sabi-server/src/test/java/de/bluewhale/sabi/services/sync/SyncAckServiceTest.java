/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.model.sync.SyncAckRequestTo;
import de.bluewhale.sabi.model.sync.SyncAckResponseTo;
import de.bluewhale.sabi.persistence.model.SyncDeviceCheckpointEntity;
import de.bluewhale.sabi.persistence.model.SyncDeviceLinkEntity;
import de.bluewhale.sabi.persistence.model.UserEntity;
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
import java.util.List;
import java.util.Map;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

/**
 * Integration tests for the sync ack endpoint service (spec 008-native-ios-client,
 * T064, R6). The ack advances the server-side knowledge of ONE device's pull position:
 * a checkpoint row per category is upserted with GREATEST(existing, new) — the cursor
 * only moves forward, so a stale or re-sent ack is a natural no-op (idempotent without
 * an idempotency header). The acting device must be linked to the JWT user (403
 * {@code SYNC_UNKNOWN_DEVICE} otherwise — cross-user acks are impossible, FR-049).
 *
 * @author Stefan Schubert
 */
@SpringBootTest
@Testcontainers
@Tag("IntegrationTest")
@Transactional
@DirtiesContext
public class SyncAckServiceTest implements TestContainerVersions {

    @Container
    @ServiceConnection
    static MariaDBContainer<?> mariaDBContainer = new MariaDBContainer<>(MARIADB_12_2_2).withDatabaseName("sabi");

    @Autowired
    SyncAckService syncAckService;

    @Autowired
    UserRepository userRepository;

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

    private SyncDeviceLinkEntity link(Long userId, String deviceId) {
        SyncDeviceLinkEntity link = new SyncDeviceLinkEntity();
        link.setUserId(userId);
        link.setDeviceId(deviceId);
        link.setProtocolVersion("1.0");
        link.setLastSeenAt(LocalDateTime.now());
        return deviceLinkRepository.saveAndFlush(link);
    }

    private SyncAckRequestTo ackRequest(String deviceId, Map<String, Long> categories) {
        SyncAckRequestTo request = new SyncAckRequestTo();
        request.setDeviceId(deviceId);
        request.setCategories(categories);
        return request;
    }

    private long cursorOf(UserEntity user, String deviceId, String category) {
        return checkpointRepository.findByUserIdAndDeviceIdAndCategory(user.getId(), deviceId, category)
                .map(SyncDeviceCheckpointEntity::getAckCursor)
                .orElse(-1L);
    }

    @Test
    void ackCreatesCheckpointRowsForEveryCategory() {
        UserEntity user = createTestUser("ack-create@example.com");
        link(user.getId(), "device-1");

        SyncAckResponseTo response = syncAckService.ack(user.getEmail(),
                ackRequest("device-1", Map.of("tank", 12L, "measurement", 48213L)));

        assertThat(response.isAcknowledged()).isTrue();
        assertThat(cursorOf(user, "device-1", "tank")).isEqualTo(12L);
        assertThat(cursorOf(user, "device-1", "measurement")).isEqualTo(48213L);
    }

    @Test
    void ackOnlyMovesTheCursorForward() {
        UserEntity user = createTestUser("ack-forward@example.com");
        link(user.getId(), "device-1");

        syncAckService.ack(user.getEmail(), ackRequest("device-1", Map.of("tank", 42L)));
        // A stale ack (e.g. a slow device catching up late) must not move the cursor back.
        syncAckService.ack(user.getEmail(), ackRequest("device-1", Map.of("tank", 10L)));

        assertThat(cursorOf(user, "device-1", "tank")).isEqualTo(42L);

        // Re-sending the same position is an idempotent no-op.
        syncAckService.ack(user.getEmail(), ackRequest("device-1", Map.of("tank", 42L)));
        assertThat(cursorOf(user, "device-1", "tank")).isEqualTo(42L);
    }

    @Test
    void ackRejectsUnknownDevice() {
        UserEntity user = createTestUser("ack-device@example.com");

        assertThatThrownBy(() -> syncAckService.ack(user.getEmail(),
                ackRequest("no-such-device", Map.of("tank", 1L))))
                .isInstanceOf(SyncApiException.class)
                .satisfies(e -> {
                    SyncApiException ex = (SyncApiException) e;
                    assertThat(ex.getStatus()).isEqualTo(HttpStatus.FORBIDDEN);
                    assertThat(ex.getCode()).isEqualTo("SYNC_UNKNOWN_DEVICE");
                });

        // No checkpoint row may have been created for the unknown device.
        assertThat(checkpointRepository.findByUserIdAndDeviceId(user.getId(), "no-such-device"))
                .isEmpty();
    }

    @Test
    void ackRejectsUnknownUser() {
        // The user is resolved BEFORE the device lookup — no link row needed (and an
        // orphan link could not exist anyway: sync_device_link has an FK to users).
        assertThatThrownBy(() -> syncAckService.ack("ghost@example.com",
                ackRequest("device-orphan", Map.of("tank", 1L))))
                .isInstanceOf(SyncApiException.class)
                .satisfies(e -> {
                    SyncApiException ex = (SyncApiException) e;
                    assertThat(ex.getStatus()).isEqualTo(HttpStatus.FORBIDDEN);
                    assertThat(ex.getCode()).isEqualTo("SYNC_UNKNOWN_USER");
                });
    }

    @Test
    void ackIsIsolatedPerUser() {
        UserEntity alice = createTestUser("ack-alice@example.com");
        UserEntity bob = createTestUser("ack-bob@example.com");
        link(alice.getId(), "device-shared");

        // Bob's JWT cannot ack Alice's device — the link lookup is filtered by his user id.
        assertThatThrownBy(() -> syncAckService.ack(bob.getEmail(),
                ackRequest("device-shared", Map.of("tank", 1L))))
                .isInstanceOf(SyncApiException.class)
                .satisfies(e -> {
                    SyncApiException ex = (SyncApiException) e;
                    assertThat(ex.getCode()).isEqualTo("SYNC_UNKNOWN_DEVICE");
                });

        List<SyncDeviceCheckpointEntity> bobCheckpoints =
                checkpointRepository.findByUserIdAndDeviceId(bob.getId(), "device-shared");
        assertThat(bobCheckpoints).isEmpty();
    }

}
