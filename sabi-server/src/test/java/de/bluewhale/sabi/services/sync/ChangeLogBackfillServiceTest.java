/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.model.SizeUnit;
import de.bluewhale.sabi.model.WaterType;
import de.bluewhale.sabi.model.sync.SyncOp;
import de.bluewhale.sabi.persistence.model.AquariumEntity;
import de.bluewhale.sabi.persistence.model.SyncChangeLogEntity;
import de.bluewhale.sabi.persistence.model.TankFishStockEntity;
import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.repositories.AquariumRepository;
import de.bluewhale.sabi.persistence.repositories.SyncChangeLogRepository;
import de.bluewhale.sabi.persistence.repositories.TankFishStockRepository;
import de.bluewhale.sabi.persistence.repositories.UserRepository;
import de.bluewhale.sabi.util.TestContainerVersions;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.testcontainers.service.connection.ServiceConnection;
import org.springframework.test.annotation.DirtiesContext;
import org.springframework.transaction.annotation.Transactional;
import org.testcontainers.containers.MariaDBContainer;
import org.testcontainers.junit.jupiter.Container;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

import java.time.LocalDate;
import java.time.LocalDateTime;
import java.time.ZoneOffset;
import java.util.Comparator;
import java.util.Date;
import java.util.List;

import static de.bluewhale.sabi.util.TestContainerVersions.MARIADB_12_2_2;
import static org.assertj.core.api.Assertions.assertThat;

/**
 * Integration tests for the legacy-state backfill (spec 008-native-ios-client, T097):
 * domain rows without change-log coverage (created before the T096 observer existed) must
 * get an {@code op=create} revision-1 entry on session start — idempotent, incremental and
 * per-user. Legacy rows are simulated by writing under {@link SyncChangeLogSuppression}, so
 * the observer stays silent and no change-log entry exists.
 */
@SpringBootTest
@Tag("IntegrationTest")
@Transactional
@DirtiesContext
public class ChangeLogBackfillServiceTest implements TestContainerVersions {

    /**
     * Database name {@code sabi} (not the container default {@code test}): matches production,
     * where the JDBC default schema is {@code sabi}. EclipseLink qualifies join/collection
     * tables with the declared schema in its SQL — against the default {@code test} database
     * the container user has no privileges on schema {@code sabi} (1142).
     */
    @Container
    @ServiceConnection
    static MariaDBContainer<?> mariaDBContainer =
            new MariaDBContainer<>(MARIADB_12_2_2).withDatabaseName("sabi");

    @Autowired
    ChangeLogBackfillService backfillService;

    @Autowired
    SyncChangeLogRepository changeLogRepository;

    @Autowired
    SyncChangeLogSuppression suppression;

    @Autowired
    AquariumRepository aquariumRepository;

    @Autowired
    TankFishStockRepository fishStockRepository;

    @Autowired
    UserRepository userRepository;

    @AfterAll
    static void cleanup() {
        mariaDBContainer.stop();
    }

    // ── helpers ────────────────────────────────────────────────────────────────

    private static final JsonMapper JSON = new JsonMapper();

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

    private AquariumEntity createTank(UserEntity user, String name) {
        AquariumEntity tank = new AquariumEntity();
        tank.setUser(user);
        tank.setDescription(name);
        tank.setWaterType(WaterType.SEA_WATER);
        tank.setSize(100);
        tank.setSizeUnit(SizeUnit.LITER);
        tank.setActive(true);
        tank.setInceptionDate(
                Date.from(LocalDate.of(2024, 5, 1).atStartOfDay(ZoneOffset.UTC).toInstant()));
        return aquariumRepository.saveAndFlush(tank);
    }

    /** A legacy fish row: written while the observer is suppressed, so no entry exists. */
    private TankFishStockEntity createLegacyFish(UserEntity user, AquariumEntity tank) {
        TankFishStockEntity fish = new TankFishStockEntity();
        fish.setUser(user);
        fish.setAquariumId(tank.getId());
        fish.setCommonName("Clownfish");
        fish.setAddedOn(LocalDate.of(2025, 3, 1));
        return fishStockRepository.saveAndFlush(fish);
    }

    private List<SyncChangeLogEntity> entriesFor(String uuid) {
        return changeLogRepository.findAll().stream()
                .filter(e -> uuid.equals(e.getEntityUuid()))
                .sorted(Comparator.comparing(SyncChangeLogEntity::getRevision)
                        .thenComparing(SyncChangeLogEntity::getId))
                .toList();
    }

    private static JsonNode payload(SyncChangeLogEntity entry) {
        return JSON.readTree(entry.getPayload());
    }

    // ── coverage ───────────────────────────────────────────────────────────────

    @Test
    void legacyRowsGetCreateEntriesWithRevisionOneAndCanonicalPayload() {
        UserEntity user = createTestUser("backfill-legacy@example.com");

        AquariumEntity tank;
        TankFishStockEntity fish;
        suppression.suppress();
        try {
            tank = createTank(user, "Legacy Reef");
            fish = createLegacyFish(user, tank);
        } finally {
            suppression.clear();
        }

        int created = backfillService.backfillForUser(user);

        assertThat(created).isEqualTo(2);

        List<SyncChangeLogEntity> tankEntries = entriesFor(tank.getUuid());
        assertThat(tankEntries).hasSize(1);
        SyncChangeLogEntity tankEntry = tankEntries.get(0);
        assertThat(tankEntry.getUserId()).isEqualTo(user.getId());
        assertThat(tankEntry.getEntityType()).isEqualTo("tank");
        assertThat(tankEntry.getOp()).isEqualTo("create");
        assertThat(tankEntry.getRevision()).isEqualTo(1);
        JsonNode tankPayload = payload(tankEntry);
        assertThat(tankPayload.path("name").asText()).isEqualTo("Legacy Reef");
        assertThat(tankPayload.path("waterType").asText()).isEqualTo("SEA_WATER");

        List<SyncChangeLogEntity> fishEntries = entriesFor(fish.getUuid());
        assertThat(fishEntries).hasSize(1);
        SyncChangeLogEntity fishEntry = fishEntries.get(0);
        assertThat(fishEntry.getEntityType()).isEqualTo("fish_stock");
        assertThat(fishEntry.getOp()).isEqualTo("create");
        assertThat(fishEntry.getRevision()).isEqualTo(1);
        JsonNode fishPayload = payload(fishEntry);
        assertThat(fishPayload.path("tankId").asText()).isEqualTo(tank.getUuid());
        assertThat(fishPayload.path("role").asText()).isEqualTo("Clownfish");
    }

    @Test
    void backfillIsIdempotent() {
        UserEntity user = createTestUser("backfill-idempotent@example.com");

        AquariumEntity tank;
        suppression.suppress();
        try {
            tank = createTank(user, "Once");
        } finally {
            suppression.clear();
        }

        assertThat(backfillService.backfillForUser(user)).isEqualTo(1);
        // Second call: the row is covered now, nothing to do.
        assertThat(backfillService.backfillForUser(user)).isZero();
        assertThat(entriesFor(tank.getUuid())).hasSize(1);
    }

    @Test
    void coveredRowsAreSkipped() {
        UserEntity user = createTestUser("backfill-covered@example.com");

        // Written with an existing rev-1 change-log entry (simulated below).
        AquariumEntity tank = createTank(user, "Covered");
        // Written legacy: no entry yet.
        TankFishStockEntity fish;
        suppression.suppress();
        try {
            fish = createLegacyFish(user, tank);
        } finally {
            suppression.clear();
        }
        // The observer only materializes its entries in a post-commit drain (d580e04 buffer +
        // drain design), which never fires inside this rolled-back @Transactional test — the
        // observer's rev-1 create entry for the tank is therefore seeded explicitly. The
        // backfill contract under test (covered rows are skipped) is independent of how the
        // covering entry was produced.
        seedObserverEntry(tank.getUuid(), user.getId());

        int created = backfillService.backfillForUser(user);

        assertThat(created).isEqualTo(1);
        assertThat(entriesFor(tank.getUuid())).hasSize(1); // still the seeded entry
        assertThat(entriesFor(tank.getUuid()).get(0).getRevision()).isEqualTo(1);
        assertThat(entriesFor(fish.getUuid())).hasSize(1);
    }

    /** Seeds the rev-1 create entry the observer would have written for a committed tank. */
    private void seedObserverEntry(String entityUuid, Long userId) {
        SyncChangeLogEntity entry = new SyncChangeLogEntity();
        entry.setUserId(userId);
        entry.setEntityType(SyncDomainApplier.CATEGORY_TANK);
        entry.setEntityUuid(entityUuid);
        entry.setOp(SyncOp.CREATE.toValue());
        entry.setRevision(1);
        entry.setPayload("{}");
        entry.setCreatedAt(LocalDateTime.now());
        changeLogRepository.saveAndFlush(entry);
    }

    @Test
    void backfillIsPerUser() {
        UserEntity userA = createTestUser("backfill-user-a@example.com");
        UserEntity userB = createTestUser("backfill-user-b@example.com");

        AquariumEntity tankA;
        AquariumEntity tankB;
        suppression.suppress();
        try {
            tankA = createTank(userA, "Reef A");
            tankB = createTank(userB, "Reef B");
        } finally {
            suppression.clear();
        }

        int created = backfillService.backfillForUser(userA);

        assertThat(created).isEqualTo(1);
        assertThat(entriesFor(tankA.getUuid())).hasSize(1);
        // User B's legacy row must not leak into A's change stream.
        assertThat(entriesFor(tankB.getUuid())).isEmpty();
    }

    @Test
    void softDeletedRowsGetNoCreateEntry() {
        UserEntity user = createTestUser("backfill-softdelete@example.com");

        AquariumEntity tank;
        TankFishStockEntity fish;
        suppression.suppress();
        try {
            tank = createTank(user, "Reef");
            fish = createLegacyFish(user, tank);
            // The fish was removed before change-log coverage existed: a soft delete that
            // never produced a change-log entry.
            fish.setDeletedAt(LocalDateTime.of(2026, 3, 1, 12, 0));
            fishStockRepository.saveAndFlush(fish);
        } finally {
            suppression.clear();
        }

        int created = backfillService.backfillForUser(user);

        assertThat(created).isEqualTo(1); // the tank only
        assertThat(entriesFor(tank.getUuid())).hasSize(1);
        // The soft-deleted fish is filtered by the backfill's live-state predicate — no entry.
        assertThat(entriesFor(fish.getUuid())).isEmpty();
    }

}
