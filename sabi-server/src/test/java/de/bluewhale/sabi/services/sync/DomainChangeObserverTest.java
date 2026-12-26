/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.model.SizeUnit;
import de.bluewhale.sabi.model.WaterType;
import de.bluewhale.sabi.persistence.model.AquariumEntity;
import de.bluewhale.sabi.persistence.model.CoralCatalogueEntity;
import de.bluewhale.sabi.persistence.model.FishCatalogueEntryEntity;
import de.bluewhale.sabi.persistence.model.InvertebrateCatalogueEntity;
import de.bluewhale.sabi.persistence.model.MeasurementEntity;
import de.bluewhale.sabi.persistence.model.SyncChangeLogEntity;
import de.bluewhale.sabi.persistence.model.TankCoralStockEntity;
import de.bluewhale.sabi.persistence.model.TankFishStockEntity;
import de.bluewhale.sabi.persistence.model.TankInvertebrateStockEntity;
import de.bluewhale.sabi.persistence.model.UnitEntity;
import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.repositories.AquariumRepository;
import de.bluewhale.sabi.persistence.repositories.CoralCatalogueRepository;
import de.bluewhale.sabi.persistence.repositories.FishCatalogueEntryRepository;
import de.bluewhale.sabi.persistence.repositories.InvertebrateCatalogueRepository;
import de.bluewhale.sabi.persistence.repositories.MeasurementRepository;
import de.bluewhale.sabi.persistence.repositories.SyncChangeLogRepository;
import de.bluewhale.sabi.persistence.repositories.TankCoralStockRepository;
import de.bluewhale.sabi.persistence.repositories.TankFishStockRepository;
import de.bluewhale.sabi.persistence.repositories.TankInvertebrateStockRepository;
import de.bluewhale.sabi.persistence.repositories.UnitRepository;
import de.bluewhale.sabi.persistence.repositories.UserRepository;
import de.bluewhale.sabi.util.TestContainerVersions;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.testcontainers.service.connection.ServiceConnection;
import org.springframework.test.annotation.DirtiesContext;
import org.testcontainers.containers.MariaDBContainer;
import org.testcontainers.junit.jupiter.Container;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

import java.time.LocalDate;
import java.time.LocalDateTime;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.Date;
import java.util.List;

import static de.bluewhale.sabi.util.TestContainerVersions.MARIADB_12_2_2;
import static org.assertj.core.api.Assertions.assertThat;

/**
 * Integration tests for the JPA domain-write observer (spec 008-native-ios-client, T096):
 * every create/update/delete of the five sync categories must produce a change-log entry
 * with the next per-entity revision and the canonical payload, so webclient changes reach
 * the app via {@code GET /changes}.
 *
 * <p><b>Not {@code @Transactional} on purpose:</b> the observer buffers its change-log rows and
 * drains them only AFTER the domain transaction committed ({@link DomainChangeObserver}). A
 * test-transaction rolled back by Spring at the end of each method would therefore never
 * produce a change-log row to assert on. Isolation comes from the unique user per method and
 * the random entity UUIDs — committed rows of one method never affect another.
 */
@SpringBootTest
@Tag("IntegrationTest")
@DirtiesContext
public class DomainChangeObserverTest implements TestContainerVersions {

    /**
     * Database name {@code sabi} (not the container default {@code test}): matches production,
     * where the JDBC default schema is {@code sabi}. EclipseLink qualifies join/collection
     * tables (fish_role_assignment, invertebrate_stock_ecological_roles) with the declared
     * schema in its SQL — against the default {@code test} database the container user has no
     * privileges on schema {@code sabi}, so those statements fail with 1142.
     */
    @Container
    @ServiceConnection
    static MariaDBContainer<?> mariaDBContainer =
            new MariaDBContainer<>(MARIADB_12_2_2).withDatabaseName("sabi");

    @Autowired
    SyncChangeLogRepository changeLogRepository;

    @Autowired
    SyncChangeLogSuppression suppression;

    @Autowired
    AquariumRepository aquariumRepository;

    @Autowired
    TankFishStockRepository fishStockRepository;

    @Autowired
    MeasurementRepository measurementRepository;

    @Autowired
    TankCoralStockRepository coralStockRepository;

    @Autowired
    TankInvertebrateStockRepository invertebrateStockRepository;

    @Autowired
    UnitRepository unitRepository;

    @Autowired
    FishCatalogueEntryRepository fishCatalogueEntryRepository;

    @Autowired
    CoralCatalogueRepository coralCatalogueRepository;

    @Autowired
    InvertebrateCatalogueRepository invertebrateCatalogueRepository;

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

    // ── tank ───────────────────────────────────────────────────────────────────

    @Test
    void tankCreateIsRecordedWithRevisionOneAndCanonicalPayload() {
        UserEntity user = createTestUser("observer-tank-create@example.com");
        AquariumEntity tank = createTank(user, "Reef One");

        List<SyncChangeLogEntity> entries = entriesFor(tank.getUuid());
        assertThat(entries).hasSize(1);
        SyncChangeLogEntity entry = entries.get(0);
        assertThat(entry.getUserId()).isEqualTo(user.getId());
        assertThat(entry.getEntityType()).isEqualTo("tank");
        assertThat(entry.getOp()).isEqualTo("create");
        assertThat(entry.getRevision()).isEqualTo(1);

        JsonNode p = payload(entry);
        assertThat(p.path("name").asText()).isEqualTo("Reef One");
        assertThat(p.path("volume").asLong()).isEqualTo(100L);
        assertThat(p.path("sizeUnit").asText()).isEqualTo("LITER");
        assertThat(p.path("waterType").asText()).isEqualTo("SEA_WATER");
        assertThat(p.path("active").asLong()).isEqualTo(1L);
        assertThat(p.path("inceptionDate").asText()).isEqualTo("2024-05-01");
    }

    @Test
    void tankUpdateIsRecordedWithNextRevision() {
        UserEntity user = createTestUser("observer-tank-update@example.com");
        AquariumEntity tank = createTank(user, "Before");

        tank.setDescription("After");
        aquariumRepository.saveAndFlush(tank);

        List<SyncChangeLogEntity> entries = entriesFor(tank.getUuid());
        assertThat(entries).hasSize(2);
        SyncChangeLogEntity update = entries.get(1);
        assertThat(update.getOp()).isEqualTo("update");
        assertThat(update.getRevision()).isEqualTo(2);
        assertThat(payload(update).path("name").asText()).isEqualTo("After");
    }

    @Test
    void tankDeleteIsRecordedWithoutPayload() {
        UserEntity user = createTestUser("observer-tank-delete@example.com");
        AquariumEntity tank = createTank(user, "Doomed");

        aquariumRepository.delete(tank);

        List<SyncChangeLogEntity> entries = entriesFor(tank.getUuid());
        assertThat(entries).hasSize(2);
        SyncChangeLogEntity delete = entries.get(1);
        assertThat(delete.getOp()).isEqualTo("delete");
        assertThat(delete.getRevision()).isEqualTo(2);
        assertThat(delete.getPayload()).isNull();
    }

    // ── fish_stock ─────────────────────────────────────────────────────────────

    @Test
    void fishCreateResolvesTankAndCatalogueReferences() {
        UserEntity user = createTestUser("observer-fish@example.com");
        AquariumEntity tank = createTank(user, "Reef");

        FishCatalogueEntryEntity catalogue = new FishCatalogueEntryEntity();
        catalogue.setScientificName("Amphiprion ocellaris");
        fishCatalogueEntryRepository.saveAndFlush(catalogue);

        TankFishStockEntity fish = new TankFishStockEntity();
        fish.setUser(user);
        fish.setAquariumId(tank.getId());
        fish.setFishCatalogueId(catalogue.getId());
        fish.setCommonName("Clownfish");
        fish.setAddedOn(LocalDate.of(2025, 3, 1));
        fishStockRepository.saveAndFlush(fish);

        SyncChangeLogEntity entry = entriesFor(fish.getUuid()).get(0);
        assertThat(entry.getEntityType()).isEqualTo("fish_stock");
        assertThat(entry.getOp()).isEqualTo("create");

        JsonNode p = payload(entry);
        assertThat(p.path("tankId").asText()).isEqualTo(tank.getUuid());
        assertThat(p.path("catalogueRef").asText()).isEqualTo(catalogue.getUuid());
        assertThat(p.path("role").asText()).isEqualTo("Clownfish");
        assertThat(p.path("inceptionDate").asText()).isEqualTo("2025-03-01");
        assertThat(p.has("departureRecord")).isFalse();
    }

    @Test
    void updateOfSoftDeletedFishIsRecordedAsDelete() {
        UserEntity user = createTestUser("observer-softdelete@example.com");
        AquariumEntity tank = createTank(user, "Reef");

        TankFishStockEntity fish = new TankFishStockEntity();
        fish.setUser(user);
        fish.setAquariumId(tank.getId());
        fish.setCommonName("Clownfish");
        fish.setAddedOn(LocalDate.of(2025, 3, 1));
        fishStockRepository.saveAndFlush(fish);

        // A soft delete arriving via an entity UPDATE must publish a tombstone, not a
        // document with deletedAt set (no live path does this today — defensive).
        fish.setDeletedAt(LocalDateTime.of(2026, 3, 1, 12, 0));
        fish.setCommonName("Gone");
        fishStockRepository.saveAndFlush(fish);

        List<SyncChangeLogEntity> entries = entriesFor(fish.getUuid());
        assertThat(entries).hasSize(2);
        SyncChangeLogEntity delete = entries.get(1);
        assertThat(delete.getOp()).isEqualTo("delete");
        assertThat(delete.getRevision()).isEqualTo(2);
        assertThat(delete.getPayload()).isNull();
    }

    // ── coral_stock / invertebrate_stock ───────────────────────────────────────

    @Test
    void coralCreateCarriesCatalogueReference() {
        UserEntity user = createTestUser("observer-coral@example.com");
        AquariumEntity tank = createTank(user, "Reef");

        CoralCatalogueEntity catalogue = new CoralCatalogueEntity();
        catalogue.setScientificName("Acropora millepora");
        catalogue.setClassification("SPS");
        catalogue.setCareLevel("MODERATE");
        coralCatalogueRepository.saveAndFlush(catalogue);

        TankCoralStockEntity coral = new TankCoralStockEntity();
        coral.setUser(user);
        coral.setAquariumId(tank.getId());
        coral.setCoralCatalogueId(catalogue.getId());
        coral.setSpeciesName("Staghorn Coral");
        coral.setAddedOn(LocalDate.of(2025, 4, 1));
        coralStockRepository.saveAndFlush(coral);

        SyncChangeLogEntity entry = entriesFor(coral.getUuid()).get(0);
        assertThat(entry.getEntityType()).isEqualTo("coral_stock");
        JsonNode p = payload(entry);
        assertThat(p.path("tankId").asText()).isEqualTo(tank.getUuid());
        assertThat(p.path("catalogueRef").asText()).isEqualTo(catalogue.getUuid());
    }

    @Test
    void invertebrateCreateCarriesRolesAndCatalogueReference() {
        UserEntity user = createTestUser("observer-invert@example.com");
        AquariumEntity tank = createTank(user, "Reef");

        InvertebrateCatalogueEntity catalogue = new InvertebrateCatalogueEntity();
        catalogue.setScientificName("Thassina imbricata");
        invertebrateCatalogueRepository.saveAndFlush(catalogue);

        TankInvertebrateStockEntity invert = new TankInvertebrateStockEntity();
        invert.setUser(user);
        invert.setAquariumId(tank.getId());
        invert.setInvertebrateCatalogueId(catalogue.getId());
        invert.setSpeciesName("Flame Scorpionfish");
        invert.setTaxonomicCategory("MOLLUSC");
        invert.setAddedOn(LocalDate.of(2025, 5, 1));
        invert.setEcologicalRoles(List.of("CLEANER", "PREY"));
        invertebrateStockRepository.saveAndFlush(invert);

        SyncChangeLogEntity entry = entriesFor(invert.getUuid()).get(0);
        assertThat(entry.getEntityType()).isEqualTo("invertebrate_stock");
        JsonNode p = payload(entry);
        assertThat(p.path("tankId").asText()).isEqualTo(tank.getUuid());
        assertThat(p.path("catalogueRef").asText()).isEqualTo(catalogue.getUuid());

        List<String> roles = new ArrayList<>();
        p.path("ecologicalRole").forEach(role -> roles.add(role.asText()));
        assertThat(roles).containsExactly("CLEANER", "PREY");
    }

    // ── measurement ────────────────────────────────────────────────────────────

    @Test
    void measurementCreateCarriesUnitTankAndValueReferences() {
        UserEntity user = createTestUser("observer-measurement@example.com");
        AquariumEntity tank = createTank(user, "Reef");
        UnitEntity unit = unitRepository.findAll().get(0);

        MeasurementEntity measurement = new MeasurementEntity();
        measurement.setUser(user);
        measurement.setAquarium(tank);
        measurement.setUnitId(unit.getId());
        measurement.setMeasuredValue(25.5f);
        measurement.setMeasuredOn(LocalDateTime.of(2026, 1, 15, 10, 30));
        measurementRepository.saveAndFlush(measurement);

        SyncChangeLogEntity entry = entriesFor(measurement.getUuid()).get(0);
        assertThat(entry.getEntityType()).isEqualTo("measurement");
        JsonNode p = payload(entry);
        assertThat(p.path("tankId").asText()).isEqualTo(tank.getUuid());
        assertThat(p.path("unitRef").asText()).isEqualTo(unit.getUuid());
        assertThat(p.path("parameterRef").asText()).isEqualTo("");
        assertThat(p.path("value").asDouble()).isEqualTo(25.5);
        assertThat(p.path("measuredAt").asText()).isEqualTo("2026-01-15T10:30");
    }

    @Test
    void measurementWithoutOwnerIsSkipped() {
        UserEntity user = createTestUser("observer-orphan@example.com");
        AquariumEntity tank = createTank(user, "Reef");
        UnitEntity unit = unitRepository.findAll().get(0);

        // measurement.user_id is nullable (FK ON DELETE SET NULL): an orphaned row has no
        // change stream — the write must succeed and stay unrecorded.
        MeasurementEntity measurement = new MeasurementEntity();
        measurement.setAquarium(tank);
        measurement.setUnitId(unit.getId());
        measurement.setMeasuredValue(20.0f);
        measurement.setMeasuredOn(LocalDateTime.of(2026, 2, 1, 8, 0));
        measurementRepository.saveAndFlush(measurement);

        assertThat(entriesFor(measurement.getUuid())).isEmpty();
    }

    // ── suppression (push path) ────────────────────────────────────────────────

    @Test
    void suppressedDomainWritesAreNotRecorded() {
        UserEntity user = createTestUser("observer-suppressed@example.com");

        AquariumEntity tank;
        suppression.suppress();
        try {
            tank = createTank(user, "Silent");
            tank.setDescription("Still Silent");
            aquariumRepository.saveAndFlush(tank);
        } finally {
            suppression.clear();
        }

        assertThat(entriesFor(tank.getUuid())).isEmpty();
    }

}
