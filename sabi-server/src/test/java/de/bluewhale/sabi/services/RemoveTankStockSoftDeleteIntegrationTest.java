/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services;

import de.bluewhale.sabi.exception.Message;
import de.bluewhale.sabi.model.AquariumTo;
import de.bluewhale.sabi.model.ResultTo;
import de.bluewhale.sabi.model.SizeUnit;
import de.bluewhale.sabi.model.WaterType;
import de.bluewhale.sabi.persistence.model.AquariumEntity;
import de.bluewhale.sabi.persistence.model.TankCoralStockEntity;
import de.bluewhale.sabi.persistence.model.TankFishStockEntity;
import de.bluewhale.sabi.persistence.model.TankInvertebrateStockEntity;
import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.repositories.AquariumRepository;
import de.bluewhale.sabi.persistence.repositories.TankCoralStockRepository;
import de.bluewhale.sabi.persistence.repositories.TankFishStockRepository;
import de.bluewhale.sabi.persistence.repositories.TankInvertebrateStockRepository;
import de.bluewhale.sabi.persistence.repositories.UserRepository;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.testcontainers.service.connection.ServiceConnection;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.annotation.DirtiesContext;
import org.springframework.transaction.TransactionSystemException;
import org.springframework.transaction.support.TransactionTemplate;
import org.testcontainers.containers.MariaDBContainer;
import org.testcontainers.junit.jupiter.Container;
import org.testcontainers.junit.jupiter.Testcontainers;

import java.time.LocalDate;
import java.time.LocalDateTime;
import java.time.ZoneOffset;
import java.util.Date;
import java.util.List;

import static de.bluewhale.sabi.util.TestContainerVersions.MARIADB_12_2_2;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

/**
 * Integration tests for the provider-independent soft-delete filtering of the three stock
 * repositories (fish / coral / invertebrate). The JPA provider is EclipseLink, which does not
 * process Hibernate filtering annotations — every stock query therefore carries an explicit
 * {@code deletedAt IS NULL} predicate, and these tests pin that behavior against a real
 * MariaDB (Testcontainers).
 *
 * <p><b>Deliberately NOT {@code @Transactional}</b>: each repository call runs in its own
 * transaction, exactly like production — the state under test (soft-deleted rows left behind
 * by {@code TankServiceImpl.removeTank}) must be COMMITTED to be visible across calls.
 *
 * <p><b>Fish + removeTank known limitation</b>: {@code fish.aquarium_id} is RESTRICT (no
 * ON DELETE), so the physical aquarium deletion in removeTank fails while fish rows of the
 * tank exist — soft-deleted or not. Because {@code TankService.removeTank} is a single
 * {@code @Transactional} unit, the T075 soft-delete and the aquarium deletion commit or
 * roll back together: on the FK failure NOTHING changes (no partial soft-delete state).
 * The fish tests below pin exactly that atomicity, plus — separately — the state the task
 * is about: a committed soft-deleted fish row (produced directly via the repository, the
 * same statement removeTank executes) must be hidden from every finder and from the sync
 * upsert lookup. (The sync applier deletes fish physically before tanks — see
 * {@code SyncDomainApplier} javadoc / {@code SyncDomainApplierTest}.)
 */
@SpringBootTest
@Testcontainers
@DirtiesContext
@Tag("IntegrationTest")
public class RemoveTankStockSoftDeleteIntegrationTest {

    /**
     * Database name {@code sabi} (not the container default): the entities declare
     * {@code schema = "sabi"} and Flyway migrates into the connection's database — against
     * the default {@code test} database that schema does not exist and every query on a
     * schema-qualified table fails with 1142 (the proven pattern of the sync tests).
     */
    @Container
    @ServiceConnection
    static MariaDBContainer<?> mariaDBContainer =
            new MariaDBContainer<>(MARIADB_12_2_2).withDatabaseName("sabi").withDatabaseName("sabi");

    @Autowired
    private TankService tankService;

    @Autowired
    private UserRepository userRepository;

    @Autowired
    private AquariumRepository aquariumRepository;

    @Autowired
    private TankFishStockRepository fishStockRepository;

    @Autowired
    private TankCoralStockRepository coralStockRepository;

    @Autowired
    private TankInvertebrateStockRepository invertebrateStockRepository;

    /** Used only for committed-state evidence (physical row counts) outside any test transaction. */
    @Autowired
    private JdbcTemplate jdbcTemplate;

    /** Runs the {@code @Modifying} soft-delete UPDATE in a real, committed transaction. */
    @Autowired
    private TransactionTemplate txTemplate;

    // ── helpers (DEVELOPERS_MANUAL: test users are created via UserRepository) ────────

    private UserEntity createUser(String email) {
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

    private AquariumEntity createTank(UserEntity owner, String description) {
        AquariumEntity tank = new AquariumEntity();
        tank.setUser(owner);
        tank.setDescription(description);
        tank.setWaterType(WaterType.SEA_WATER);
        tank.setSize(100);
        tank.setSizeUnit(SizeUnit.LITER);
        tank.setActive(true);
        tank.setInceptionDate(Date.from(LocalDate.of(2024, 5, 1).atStartOfDay(ZoneOffset.UTC).toInstant()));
        return aquariumRepository.saveAndFlush(tank);
    }

    private TankFishStockEntity createFish(UserEntity owner, AquariumEntity tank) {
        TankFishStockEntity fish = new TankFishStockEntity();
        fish.setUser(owner);
        fish.setAquariumId(tank.getId());
        fish.setCommonName("Clownfish");
        fish.setAddedOn(LocalDate.of(2025, 3, 1));
        return fishStockRepository.saveAndFlush(fish);
    }

    private TankCoralStockEntity createCoral(UserEntity owner, AquariumEntity tank) {
        TankCoralStockEntity coral = new TankCoralStockEntity();
        coral.setUser(owner);
        coral.setAquariumId(tank.getId());
        coral.setSpeciesName("Stag Antler Coral");
        coral.setScientificName("Acropora cervicornis");
        coral.setAddedOn(LocalDate.of(2025, 3, 2));
        return coralStockRepository.saveAndFlush(coral);
    }

    private TankInvertebrateStockEntity createInvertebrate(UserEntity owner, AquariumEntity tank) {
        TankInvertebrateStockEntity inverte = new TankInvertebrateStockEntity();
        inverte.setUser(owner);
        inverte.setAquariumId(tank.getId());
        inverte.setSpeciesName("Crimson Hermit Crab");
        inverte.setScientificName("Clibanarius erythropus");
        inverte.setTaxonomicCategory("CRUSTACEAN");
        inverte.setEcologicalRoles(List.of("Cleaner"));
        inverte.setAddedOn(LocalDate.of(2025, 3, 3));
        return invertebrateStockRepository.saveAndFlush(inverte);
    }

    private long stockRowCount(String table, Long aquariumId) {
        Integer count = jdbcTemplate.queryForObject(
                "SELECT COUNT(*) FROM sabi." + table + " WHERE aquarium_id = ?", Integer.class, aquariumId);
        return count == null ? 0 : count;
    }

    private long softDeletedRowCount(String table, Long aquariumId) {
        Integer count = jdbcTemplate.queryForObject(
                "SELECT COUNT(*) FROM sabi." + table + " WHERE aquarium_id = ? AND deleted_at IS NOT NULL",
                Integer.class, aquariumId);
        return count == null ? 0 : count;
    }

    // ── fish: removeTank is atomic — the FK failure rolls back the T075 soft-delete ────

    @Test
    public void removeTank_withFish_failsAtomicallyAndLeavesNoPartialState() {
        UserEntity user = createUser("softdel-fish@test.local");
        AquariumEntity tank = createTank(user, "Fish soft-delete tank");
        TankFishStockEntity fish = createFish(user, tank);

        // removeTank soft-deletes the fish (T075), then attempts the physical aquarium
        // deletion — blocked by the RESTRICT FK on fish.aquarium_id (no ON DELETE). Both
        // steps run in one transaction: the commit failure rolls back the soft-delete, so
        // production ends up with no state change at all. The failure surfaces as Spring's
        // TransactionSystemException (thrown by the JTM on commit, outside DAO exception
        // translation) — not a DataAccessException.
        assertThrows(TransactionSystemException.class,
                () -> tankService.removeTank(tank.getId(), user.getEmail()),
                "Aquarium delete must be blocked by the RESTRICT FK on fish.aquarium_id");

        // Nothing was committed: tank intact, fish NOT soft-deleted, fish still visible.
        assertNotNull(aquariumRepository.findByUuid(tank.getUuid()), "Tank must still exist after the failed delete");
        assertEquals(0L, softDeletedRowCount("fish", tank.getId()),
                "The rolled-back removeTank must leave no soft-deleted fish rows");
        assertEquals(1L, stockRowCount("fish", tank.getId()), "The live fish row must be unchanged");
        assertTrue(fishStockRepository.findByIdAndUserId(fish.getId(), user.getId()).isPresent(),
                "The fish must still be fully visible after the atomic failure");
    }

    // ── fish: a committed soft-delete (the T075 statement, executed in its own tx) is
    //        hidden from every finder and from the sync upsert lookup ──────────────────

    @Test
    public void softDeleteFish_hidesRowsFromAllFinders() {
        UserEntity user = createUser("softdel-fish-direct@test.local");
        AquariumEntity tank = createTank(user, "Fish direct soft-delete tank");
        TankFishStockEntity fish = createFish(user, tank);

        // The exact statement removeTank executes for the T075 soft-delete — in its own
        // committed transaction, so the persisted state survives (what removeTank would
        // leave behind if the aquarium delete ever succeeds, e.g. after the fish rows are
        // gone physically).
        txTemplate.executeWithoutResult(s ->
                fishStockRepository.softDeleteAllByAquariumId(tank.getId(), LocalDateTime.now().withNano(0)));

        assertEquals(1L, softDeletedRowCount("fish", tank.getId()),
                "The fish row must be physically present with deleted_at set");

        // The point of this task: no finder may return the soft-deleted row (EclipseLink does
        // not honor provider annotations — the explicit predicates must do the filtering).
        assertFalse(fishStockRepository.findByUuidAndDeletedAtIsNull(fish.getUuid()).isPresent(),
                "Sync lookup must not see the soft-deleted fish (upsert resurrection vector)");
        assertTrue(fishStockRepository.findAllByAquariumId(tank.getId()).isEmpty(),
                "Tank listing must not contain the soft-deleted fish");
        assertTrue(fishStockRepository.findAllByAquariumIdAndUserIdOrderByAddedOnDesc(
                        tank.getId(), user.getId()).isEmpty(),
                "User-scoped tank listing must not contain the soft-deleted fish");
        assertFalse(fishStockRepository.findByIdAndUserId(fish.getId(), user.getId()).isPresent(),
                "Ownership finder must not return the soft-deleted fish");
    }

    // ── coral: removeTank succeeds, rows cascade physically, finders return empty ─────

    @Test
    public void removeTank_withCoral_succeedsAndFindersReturnEmpty() {
        UserEntity user = createUser("softdel-coral@test.local");
        AquariumEntity tank = createTank(user, "Coral cascade tank");
        TankCoralStockEntity coral = createCoral(user, tank);

        ResultTo<AquariumTo> result = tankService.removeTank(tank.getId(), user.getEmail());

        assertEquals(Message.CATEGORY.INFO, result.getMessage().getType(),
                "removeTank must succeed for a coral-only tank");

        // Coral rows cascade via FK (ON DELETE CASCADE); the tank itself is physically gone.
        assertEquals(0L, stockRowCount("coral_stock", tank.getId()),
                "Coral rows must be physically removed with the aquarium");
        assertFalse(aquariumRepository.findByUuid(tank.getUuid()).isPresent(), "Aquarium must be deleted");

        assertFalse(coralStockRepository.findByUuidAndDeletedAtIsNull(coral.getUuid()).isPresent(),
                "Sync lookup must not see a row of a removed aquarium");
        assertTrue(coralStockRepository.findByAquariumIdAndDeletedAtIsNull(tank.getId()).isEmpty(),
                "Tank lookup must be empty");
        assertTrue(coralStockRepository.findByAquariumIdOrderByAddedOnDesc(tank.getId()).isEmpty(),
                "Ordered tank lookup must be empty");
        assertTrue(coralStockRepository.findActiveByAquariumId(tank.getId()).isEmpty(),
                "Active (public report) lookup must be empty");
    }

    // ── invertebrate: same cascade behavior as coral ───────────────────────────────────

    @Test
    public void removeTank_withInvertebrate_succeedsAndFindersReturnEmpty() {
        UserEntity user = createUser("softdel-invert@test.local");
        AquariumEntity tank = createTank(user, "Invertebrate cascade tank");
        TankInvertebrateStockEntity inverte = createInvertebrate(user, tank);

        ResultTo<AquariumTo> result = tankService.removeTank(tank.getId(), user.getEmail());

        assertEquals(Message.CATEGORY.INFO, result.getMessage().getType(),
                "removeTank must succeed for an invertebrate-only tank");

        assertEquals(0L, stockRowCount("invertebrate_stock", tank.getId()),
                "Invertebrate rows must be physically removed with the aquarium");
        assertFalse(aquariumRepository.findByUuid(tank.getUuid()).isPresent(), "Aquarium must be deleted");

        assertFalse(invertebrateStockRepository.findByUuidAndDeletedAtIsNull(inverte.getUuid()).isPresent(),
                "Sync lookup must not see a row of a removed aquarium");
        assertTrue(invertebrateStockRepository.findByAquariumIdAndUserIdAndDeletedAtIsNull(
                        tank.getId(), user.getId()).isEmpty(),
                "Tank lookup must be empty");
        assertTrue(invertebrateStockRepository.findAllByAquariumIdAndUserId(
                        tank.getId(), user.getId()).isEmpty(),
                "User-scoped tank listing must be empty");
        assertTrue(invertebrateStockRepository.findActiveByAquariumId(tank.getId()).isEmpty(),
                "Active (public report) lookup must be empty");
    }

    // ── coral / invertebrate: direct soft-delete (the persisted state the finders must
    //        hide — legacy removeTank does not soft-delete these two, the repository method
    //        is the canonical producer of that state) ──────────────────────────────────

    @Test
    public void softDeleteCoral_hidesRowsFromAllFinders() {
        UserEntity user = createUser("softdel-coral-direct@test.local");
        AquariumEntity tank = createTank(user, "Coral direct soft-delete tank");
        TankCoralStockEntity coral = createCoral(user, tank);

        // @Modifying requires an active transaction; this class is deliberately NOT
        // @Transactional (committed state is the point) — so use an explicit transaction here.
        txTemplate.executeWithoutResult(s ->
                coralStockRepository.softDeleteAllByAquariumId(tank.getId(), LocalDateTime.now().withNano(0)));

        assertEquals(1L, softDeletedRowCount("coral_stock", tank.getId()),
                "The coral row must be physically present with deleted_at set");

        assertFalse(coralStockRepository.findByUuidAndDeletedAtIsNull(coral.getUuid()).isPresent(),
                "Sync lookup must not see the soft-deleted coral");
        assertTrue(coralStockRepository.findByAquariumIdAndDeletedAtIsNull(tank.getId()).isEmpty());
        assertTrue(coralStockRepository.findByAquariumIdOrderByAddedOnDesc(tank.getId()).isEmpty());
        assertTrue(coralStockRepository.findActiveByAquariumId(tank.getId()).isEmpty());
        assertFalse(coralStockRepository.findByIdAndUserId(coral.getId(), user.getId()).isPresent(),
                "Ownership finder must not return the soft-deleted coral");
    }

    @Test
    public void softDeleteInvertebrate_hidesRowsFromAllFinders() {
        UserEntity user = createUser("softdel-invert-direct@test.local");
        AquariumEntity tank = createTank(user, "Invertebrate direct soft-delete tank");
        TankInvertebrateStockEntity inverte = createInvertebrate(user, tank);

        // @Modifying requires an active transaction (see the coral test above).
        txTemplate.executeWithoutResult(s ->
                invertebrateStockRepository.softDeleteAllByAquariumId(tank.getId(), LocalDateTime.now().withNano(0)));

        assertEquals(1L, softDeletedRowCount("invertebrate_stock", tank.getId()),
                "The invertebrate row must be physically present with deleted_at set");

        assertFalse(invertebrateStockRepository.findByUuidAndDeletedAtIsNull(inverte.getUuid()).isPresent(),
                "Sync lookup must not see the soft-deleted invertebrate");
        assertTrue(invertebrateStockRepository.findByAquariumIdAndUserIdAndDeletedAtIsNull(
                tank.getId(), user.getId()).isEmpty());
        assertTrue(invertebrateStockRepository.findAllByAquariumIdAndUserId(
                tank.getId(), user.getId()).isEmpty());
        assertTrue(invertebrateStockRepository.findActiveByAquariumId(tank.getId()).isEmpty());
        assertFalse(invertebrateStockRepository.findByIdAndUserId(inverte.getId(), user.getId()).isPresent(),
                "Ownership finder must not return the soft-deleted invertebrate");
    }
}
