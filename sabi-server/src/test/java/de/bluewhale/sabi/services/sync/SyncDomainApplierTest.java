/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.model.EcosystemType;
import de.bluewhale.sabi.model.SizeUnit;
import de.bluewhale.sabi.model.WaterType;
import de.bluewhale.sabi.model.sync.SyncOp;
import de.bluewhale.sabi.model.sync.SyncPushItemTo;
import de.bluewhale.sabi.persistence.model.AquariumEntity;
import de.bluewhale.sabi.persistence.model.CoralCatalogueEntity;
import de.bluewhale.sabi.persistence.model.MeasurementEntity;
import de.bluewhale.sabi.persistence.model.ParameterEntity;
import de.bluewhale.sabi.persistence.model.TankCoralStockEntity;
import de.bluewhale.sabi.persistence.model.TankFishStockEntity;
import de.bluewhale.sabi.persistence.model.TankInvertebrateStockEntity;
import de.bluewhale.sabi.persistence.model.UnitEntity;
import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.repositories.AquariumRepository;
import de.bluewhale.sabi.persistence.repositories.CoralCatalogueRepository;
import de.bluewhale.sabi.persistence.repositories.InvertebrateCatalogueRepository;
import de.bluewhale.sabi.persistence.repositories.MeasurementRepository;
import de.bluewhale.sabi.persistence.repositories.ParameterRepository;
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
import org.springframework.transaction.annotation.Transactional;
import org.testcontainers.containers.MariaDBContainer;
import org.testcontainers.junit.jupiter.Container;

import java.time.LocalDate;
import java.time.LocalDateTime;
import java.time.ZoneOffset;

import static de.bluewhale.sabi.util.TestContainerVersions.MARIADB_12_2_2;
import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatCode;

/**
 * Integration tests for domain materialization (spec 008-native-ios-client, US3):
 * accepted pushes must produce the same DB state as the equivalent legacy operation,
 * so the webclient (which reads domain tables) sees app changes.
 */
@SpringBootTest
@Tag("IntegrationTest")
@Transactional
@DirtiesContext
public class SyncDomainApplierTest implements TestContainerVersions {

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
    SyncDomainApplier domainApplier;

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
    ParameterRepository parameterRepository;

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

    private static final String TANK_UUID = "0192a3f0-aaaa-7000-8000-000000000001";
    private static final String FISH_UUID = "0192a3f0-aaaa-7000-8000-000000000002";
    private static final String MEASUREMENT_UUID = "0192a3f0-aaaa-7000-8000-000000000003";
    private static final String CORAL_UUID = "0192a3f0-aaaa-7000-8000-000000000004";
    private static final String INVERT_UUID = "0192a3f0-aaaa-7000-8000-000000000005";
    private static final String UNKNOWN_TANK_UUID = "0192a3f0-bbbb-7000-8000-000000009999";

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

    /** Creates a tank domain row via the applier (full canonical payload). */
    private AquariumEntity createTank(UserEntity user, String name) {
        domainApplier.apply(user, item("tank-" + name, "tank", SyncOp.CREATE, TANK_UUID, 0,
                "{\"name\":\"" + name + "\",\"volume\":200,\"sizeUnit\":\"LITER\","
                        + "\"waterType\":\"SEA_WATER\",\"active\":1}"));
        return aquariumRepository.findByUuid(TANK_UUID).orElseThrow();
    }

    private UnitEntity anyUnit() {
        UnitEntity unit = unitRepository.findAll().get(0);
        // M0 backfill (V1_9_0_2) must have given every unit a uuid.
        assertThat(unit.getUuid()).isNotBlank();
        return unit;
    }

    // ── tank ───────────────────────────────────────────────────────────────────

    @Test
    void tankCreate_materializesDomainRow() {
        UserEntity user = createTestUser("tank-create@example.com");

        domainApplier.apply(user, item("k1", "tank", SyncOp.CREATE, TANK_UUID, 0,
                "{\"name\":\"Reef Tank\",\"volume\":200,\"sizeUnit\":\"LITER\","
                        + "\"waterType\":\"SEA_WATER\",\"active\":1,"
                        + "\"inceptionDate\":\"2024-05-01\",\"ecosystemType\":\"SPS\"}"));

        AquariumEntity tank = aquariumRepository.findByUuid(TANK_UUID).orElse(null);
        assertThat(tank).isNotNull();
        assertThat(tank.getDescription()).isEqualTo("Reef Tank");
        assertThat(tank.getSize()).isEqualTo(200);
        assertThat(tank.getSizeUnit()).isEqualTo(SizeUnit.LITER);
        assertThat(tank.getWaterType()).isEqualTo(WaterType.SEA_WATER);
        assertThat(tank.getActive()).isTrue();
        assertThat(tank.getEcosystemType()).isEqualTo(EcosystemType.SPS);
        assertThat(tank.getInceptionDate().toInstant())
                .isEqualTo(LocalDate.of(2024, 5, 1).atStartOfDay(ZoneOffset.UTC).toInstant());
        assertThat(tank.getUser().getId()).isEqualTo(user.getId());
    }

    @Test
    void tankCreate_appliesDefaultsForMissingFields() {
        UserEntity user = createTestUser("tank-defaults@example.com");

        domainApplier.apply(user, item("k1", "tank", SyncOp.CREATE, TANK_UUID, 0,
                "{\"name\":\"Minimal\"}"));

        AquariumEntity tank = aquariumRepository.findByUuid(TANK_UUID).orElseThrow();
        assertThat(tank.getWaterType()).isEqualTo(WaterType.SEA_WATER); // NOT NULL default
        assertThat(tank.getActive()).isTrue();                          // canonical default 1
        assertThat(tank.getSize()).isNull();
    }

    @Test
    void tankCreate_withoutName_fallsBackToUnknown() {
        UserEntity user = createTestUser("tank-noname@example.com");

        domainApplier.apply(user, item("k1", "tank", SyncOp.CREATE, TANK_UUID, 0, "{}"));

        assertThat(aquariumRepository.findByUuid(TANK_UUID).orElseThrow().getDescription())
                .isEqualTo("Unknown");
    }

    @Test
    void tankUpdate_overwritesMappedFields() {
        UserEntity user = createTestUser("tank-update@example.com");
        createTank(user, "Before");

        domainApplier.apply(user, item("k2", "tank", SyncOp.UPDATE, TANK_UUID, 1,
                "{\"name\":\"After\",\"volume\":300,\"waterType\":\"FRESH_WATER\",\"active\":0}"));

        AquariumEntity tank = aquariumRepository.findByUuid(TANK_UUID).orElseThrow();
        assertThat(tank.getDescription()).isEqualTo("After");
        assertThat(tank.getSize()).isEqualTo(300);
        assertThat(tank.getWaterType()).isEqualTo(WaterType.FRESH_WATER);
        assertThat(tank.getActive()).isFalse();
    }

    @Test
    void tankDelete_cascadesToFishAndMeasurements() {
        UserEntity user = createTestUser("tank-delete@example.com");
        createTank(user, "To Delete");

        domainApplier.apply(user, item("k-fish", "fish_stock", SyncOp.CREATE, FISH_UUID, 0,
                "{\"tankId\":\"" + TANK_UUID + "\",\"role\":\"Cleaner\"}"));
        UnitEntity unit = anyUnit();
        domainApplier.apply(user, item("k-meas", "measurement", SyncOp.CREATE, MEASUREMENT_UUID, 0,
                "{\"tankId\":\"" + TANK_UUID + "\",\"unitRef\":\"" + unit.getUuid()
                        + "\",\"value\":7.5,\"measuredAt\":\"2024-06-01T10:30:00\"}"));

        domainApplier.apply(user, item("k-del", "tank", SyncOp.DELETE, TANK_UUID, 1, null));

        assertThat(aquariumRepository.findByUuid(TANK_UUID)).isEmpty();
        // Fish: physically removed (fish.aquarium_id is RESTRICT — soft-deleted rows would
        // block the physical tank delete; legacy removeTank has this latent bug).
        assertThat(fishStockRepository.findByUuidAndDeletedAtIsNull(FISH_UUID)).isEmpty();
        // Measurements: physically removed (FK RESTRICT on measurement.aquarium_id).
        assertThat(measurementRepository.findByUuid(MEASUREMENT_UUID)).isEmpty();
    }

    // ── fish_stock ─────────────────────────────────────────────────────────────

    @Test
    void fishCreate_resolvesTankAndRole() {
        UserEntity user = createTestUser("fish-create@example.com");
        AquariumEntity tank = createTank(user, "Reef");

        domainApplier.apply(user, item("k1", "fish_stock", SyncOp.CREATE, FISH_UUID, 0,
                "{\"tankId\":\"" + TANK_UUID + "\",\"role\":\"Cleaner\","
                        + "\"inceptionDate\":\"2024-06-01\"}"));

        TankFishStockEntity fish = fishStockRepository.findByUuidAndDeletedAtIsNull(FISH_UUID).orElse(null);
        assertThat(fish).isNotNull();
        assertThat(fish.getAquariumId()).isEqualTo(tank.getId());
        assertThat(fish.getCommonName()).isEqualTo("Cleaner");
        assertThat(fish.getAddedOn()).isEqualTo(LocalDate.of(2024, 6, 1));
        assertThat(fish.getFishCatalogueId()).isNull();
    }

    @Test
    void fishCreate_withoutRoleOrCatalogue_fallsBackToUnknown() {
        UserEntity user = createTestUser("fish-unknown@example.com");
        createTank(user, "Reef");

        domainApplier.apply(user, item("k1", "fish_stock", SyncOp.CREATE, FISH_UUID, 0,
                "{\"tankId\":\"" + TANK_UUID + "\"}"));

        assertThat(fishStockRepository.findByUuidAndDeletedAtIsNull(FISH_UUID).orElseThrow().getCommonName())
                .isEqualTo("Unknown");
    }

    @Test
    void fishCreate_unknownTank_skipsWithoutFailing() {
        UserEntity user = createTestUser("fish-notank@example.com");

        assertThatCode(() -> domainApplier.apply(user,
                item("k1", "fish_stock", SyncOp.CREATE, FISH_UUID, 0,
                        "{\"tankId\":\"" + UNKNOWN_TANK_UUID + "\",\"role\":\"Cleaner\"}")))
                .doesNotThrowAnyException();

        assertThat(fishStockRepository.findByUuidAndDeletedAtIsNull(FISH_UUID)).isEmpty();
    }

    // ── measurement ────────────────────────────────────────────────────────────

    @Test
    void measurementCreate_resolvesUnitByUnitRef() {
        UserEntity user = createTestUser("meas-unit@example.com");
        createTank(user, "Reef");
        UnitEntity unit = anyUnit();

        domainApplier.apply(user, item("k1", "measurement", SyncOp.CREATE, MEASUREMENT_UUID, 0,
                "{\"tankId\":\"" + TANK_UUID + "\",\"unitRef\":\"" + unit.getUuid()
                        + "\",\"value\":7.5,\"measuredAt\":\"2024-06-01T10:30:00\"}"));

        MeasurementEntity measurement =
                measurementRepository.findByUuid(MEASUREMENT_UUID).orElse(null);
        assertThat(measurement).isNotNull();
        assertThat(measurement.getUnitId()).isEqualTo(unit.getId());
        assertThat(measurement.getMeasuredValue()).isEqualTo(7.5f);
        assertThat(measurement.getMeasuredOn())
                .isEqualTo(LocalDateTime.of(2024, 6, 1, 10, 30));
    }

    @Test
    void measurementCreate_fallsBackToParameterUnit() {
        UserEntity user = createTestUser("meas-param@example.com");
        createTank(user, "Reef");
        UnitEntity unit = anyUnit();
        ParameterEntity parameter = new ParameterEntity();
        parameter.setBelongingUnitId(unit.getId());
        parameterRepository.saveAndFlush(parameter);

        domainApplier.apply(user, item("k1", "measurement", SyncOp.CREATE, MEASUREMENT_UUID, 0,
                "{\"tankId\":\"" + TANK_UUID + "\",\"parameterRef\":\"" + parameter.getUuid()
                        + "\",\"value\":1.0,\"measuredAt\":\"2024-06-01T10:30:00\"}"));

        MeasurementEntity measurement =
                measurementRepository.findByUuid(MEASUREMENT_UUID).orElseThrow();
        assertThat(measurement.getUnitId()).isEqualTo(unit.getId());
    }

    @Test
    void measurementCreate_unresolvableUnit_skipsWithoutFailing() {
        UserEntity user = createTestUser("meas-nounit@example.com");
        createTank(user, "Reef");

        assertThatCode(() -> domainApplier.apply(user,
                item("k1", "measurement", SyncOp.CREATE, MEASUREMENT_UUID, 0,
                        "{\"tankId\":\"" + TANK_UUID + "\",\"unitRef\":\"" + UNKNOWN_TANK_UUID
                                + "\",\"value\":1.0}")))
                .doesNotThrowAnyException();

        assertThat(measurementRepository.findByUuid(MEASUREMENT_UUID)).isEmpty();
    }

    // ── coral_stock / invertebrate_stock ───────────────────────────────────────

    @Test
    void coralCreate_mapsCatalogueAndDefaults() {
        UserEntity user = createTestUser("coral-create@example.com");
        createTank(user, "Reef");
        CoralCatalogueEntity catalogue = new CoralCatalogueEntity();
        catalogue.setScientificName("Acropora millepora");
        catalogue.setClassification("SPS");
        catalogue.setCareLevel("MEDIUM");
        catalogue.setStatus("PUBLIC");
        coralCatalogueRepository.saveAndFlush(catalogue);

        domainApplier.apply(user, item("k1", "coral_stock", SyncOp.CREATE, CORAL_UUID, 0,
                "{\"tankId\":\"" + TANK_UUID + "\",\"catalogueRef\":\"" + catalogue.getUuid() + "\"}"));

        TankCoralStockEntity coral = coralStockRepository.findByUuidAndDeletedAtIsNull(CORAL_UUID).orElse(null);
        assertThat(coral).isNotNull();
        assertThat(coral.getSpeciesName()).isEqualTo("Acropora millepora");
        assertThat(coral.getScientificName()).isEqualTo("Acropora millepora");
        assertThat(coral.getCoralCatalogueId()).isEqualTo(catalogue.getId());
        assertThat(coral.getAddedOn()).isEqualTo(LocalDate.now());
    }

    @Test
    void invertebrateCreate_mapsEcologicalRolesAndDefaults() {
        UserEntity user = createTestUser("invert-create@example.com");
        createTank(user, "Reef");

        domainApplier.apply(user, item("k1", "invertebrate_stock", SyncOp.CREATE, INVERT_UUID, 0,
                "{\"tankId\":\"" + TANK_UUID + "\",\"ecologicalRole\":[\"Cleaner\",\"Prey\"]}"));

        TankInvertebrateStockEntity invert =
                invertebrateStockRepository.findByUuidAndDeletedAtIsNull(INVERT_UUID).orElse(null);
        assertThat(invert).isNotNull();
        assertThat(invert.getSpeciesName()).isEqualTo("Unknown");
        assertThat(invert.getTaxonomicCategory()).isEqualTo("CRUSTACEAN");
        assertThat(invert.getEcologicalRoles()).containsExactly("Cleaner", "Prey");
    }

    // ── deletes + misc ─────────────────────────────────────────────────────────

    @Test
    void individualDeletes_removeDomainRows() {
        UserEntity user = createTestUser("delete-all@example.com");
        createTank(user, "Reef");
        UnitEntity unit = anyUnit();

        domainApplier.apply(user, item("k-fish", "fish_stock", SyncOp.CREATE, FISH_UUID, 0,
                "{\"tankId\":\"" + TANK_UUID + "\",\"role\":\"Cleaner\"}"));
        domainApplier.apply(user, item("k-meas", "measurement", SyncOp.CREATE, MEASUREMENT_UUID, 0,
                "{\"tankId\":\"" + TANK_UUID + "\",\"unitRef\":\"" + unit.getUuid()
                        + "\",\"value\":1.0,\"measuredAt\":\"2024-06-01T10:30:00\"}"));
        domainApplier.apply(user, item("k-coral", "coral_stock", SyncOp.CREATE, CORAL_UUID, 0,
                "{\"tankId\":\"" + TANK_UUID + "\"}"));
        domainApplier.apply(user, item("k-invert", "invertebrate_stock", SyncOp.CREATE, INVERT_UUID, 0,
                "{\"tankId\":\"" + TANK_UUID + "\"}"));

        domainApplier.apply(user, item("d-fish", "fish_stock", SyncOp.DELETE, FISH_UUID, 1, null));
        domainApplier.apply(user, item("d-meas", "measurement", SyncOp.DELETE, MEASUREMENT_UUID, 1, null));
        domainApplier.apply(user, item("d-coral", "coral_stock", SyncOp.DELETE, CORAL_UUID, 1, null));
        domainApplier.apply(user, item("d-invert", "invertebrate_stock", SyncOp.DELETE, INVERT_UUID, 1, null));

        assertThat(fishStockRepository.findByUuidAndDeletedAtIsNull(FISH_UUID)).isEmpty();
        assertThat(measurementRepository.findByUuid(MEASUREMENT_UUID)).isEmpty();
        assertThat(coralStockRepository.findByUuidAndDeletedAtIsNull(CORAL_UUID)).isEmpty();
        assertThat(invertebrateStockRepository.findByUuidAndDeletedAtIsNull(INVERT_UUID)).isEmpty();
        // The tank itself is untouched.
        assertThat(aquariumRepository.findByUuid(TANK_UUID)).isPresent();
    }

    @Test
    void unknownCategory_isNoOp() {
        UserEntity user = createTestUser("unknown-cat@example.com");

        assertThatCode(() -> domainApplier.apply(user,
                item("k1", "plague_record", SyncOp.CREATE, TANK_UUID, 0, "{}")))
                .doesNotThrowAnyException();

        assertThat(aquariumRepository.findByUuid(TANK_UUID)).isEmpty();
    }

    @Test
    void apply_clearsSuppressionFlagAfterwards() {
        UserEntity user = createTestUser("suppression@example.com");
        assertThat(suppression.isSuppressed()).isFalse();

        domainApplier.apply(user, item("k1", "tank", SyncOp.CREATE, TANK_UUID, 0,
                "{\"name\":\"Flag Check\"}"));

        assertThat(suppression.isSuppressed()).isFalse();
    }

}
