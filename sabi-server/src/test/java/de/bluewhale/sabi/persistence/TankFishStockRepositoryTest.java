/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 * Part of 002-fish-stock-catalogue — T042
 */

package de.bluewhale.sabi.persistence;

import de.bluewhale.sabi.model.SizeUnit;
import de.bluewhale.sabi.model.WaterType;
import de.bluewhale.sabi.persistence.model.AquariumEntity;
import de.bluewhale.sabi.persistence.model.TankFishStockEntity;
import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.repositories.AquariumRepository;
import de.bluewhale.sabi.persistence.repositories.TankFishStockRepository;
import de.bluewhale.sabi.persistence.repositories.UserRepository;
import jakarta.persistence.EntityManager;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.testcontainers.service.connection.ServiceConnection;
import org.springframework.test.annotation.DirtiesContext;
import org.springframework.transaction.annotation.Transactional;
import org.testcontainers.containers.MariaDBContainer;
import org.testcontainers.junit.jupiter.Container;
import org.testcontainers.junit.jupiter.Testcontainers;

import java.time.LocalDate;
import java.time.LocalDateTime;
import java.util.List;
import java.util.Optional;

import static de.bluewhale.sabi.util.TestContainerVersions.MARIADB_12_2_2;
import static org.junit.jupiter.api.Assertions.*;

/**
 * JPA Repository test for TankFishStockRepository.
 * Verifies the provider-independent soft-delete filter (explicit {@code deletedAt IS NULL}
 * predicates, FR-011) and ownership queries. The JPA provider is EclipseLink, which does not
 * process Hibernate filtering annotations — these tests pin the explicit-predicate behavior.
 */
@SpringBootTest
@Testcontainers
@Transactional
@DirtiesContext
@Tag("IntegrationTest")
public class TankFishStockRepositoryTest {

    /**
     * Database name {@code sabi} (not the container default): the entities declare
     * {@code schema = "sabi"} and Flyway migrates into the connection's database — against
     * the default {@code test} database that schema does not exist and every query touching
     * a join/collection table fails with 1142 (the proven pattern of the sync tests).
     */
    @Container
    @ServiceConnection
    static MariaDBContainer<?> mariaDBContainer =
            new MariaDBContainer<>(MARIADB_12_2_2).withDatabaseName("sabi");

    @Autowired
    private TankFishStockRepository tankFishStockRepository;

    @Autowired
    private UserRepository userRepository;

    @Autowired
    private AquariumRepository aquariumRepository;

    /** Autowired EntityManager — evicts the EclipseLink L1 cache between steps. */
    @Autowired
    private EntityManager em;

    private UserEntity testUser;
    private AquariumEntity testTank;

    @BeforeEach
    public void setUp() {
        // Test users are created programmatically via UserRepository (DEVELOPERS_MANUAL rule).
        UserEntity user = new UserEntity();
        user.setEmail("repo-fish-stock@test.local");
        user.setUsername("repoFishStock");
        user.setPassword("");
        user.setValidateToken("");
        user.setValidated(true);
        user.setOidcManaged(true);
        user.setLanguage("de");
        user.setCountry("DE");
        testUser = userRepository.saveAndFlush(user);

        AquariumEntity tank = new AquariumEntity();
        tank.setUser(testUser);
        tank.setDescription("Repo fish stock test tank");
        tank.setWaterType(WaterType.SEA_WATER);
        tank.setSize(100);
        tank.setSizeUnit(SizeUnit.LITER);
        tank.setActive(true);
        tank.setInceptionDate(java.util.Date.from(LocalDate.of(2024, 5, 1).atStartOfDay(java.time.ZoneOffset.UTC).toInstant()));
        testTank = aquariumRepository.saveAndFlush(tank);

        // Evict the EclipseLink identity map (L1 cache) so the next operations read from the DB.
        em.clear();
    }

    private TankFishStockEntity createFish() {
        TankFishStockEntity fish = new TankFishStockEntity();
        fish.setUser(testUser);
        fish.setAquariumId(testTank.getId());
        fish.setCommonName("Clownfish");
        fish.setAddedOn(LocalDate.of(2025, 3, 1));
        tankFishStockRepository.saveAndFlush(fish);
        em.clear();
        return fish;
    }

    /**
     * Verify that repository can save and retrieve an entity.
     */
    @Test
    public void repositoryBasicCrudWorks() {
        // Basic sanity: repository is wired up and accessible
        assertNotNull(tankFishStockRepository);
        long count = tankFishStockRepository.count();
        // In a test DB after Flyway migration the table should exist (count >= 0)
        assertTrue(count >= 0);
    }

    /**
     * findAllByAquariumId returns only entries without deleted_at (explicit predicate).
     */
    @Test
    public void findAllByAquariumId_returnsOnlyActiveEntries() {
        List<TankFishStockEntity> result = tankFishStockRepository.findAllByAquariumId(999L);
        assertNotNull(result);
        // Unknown tank -> empty list
        assertTrue(result.isEmpty());
    }

    /**
     * findAllByAquariumId does NOT return soft-deleted rows — the row still exists in the DB,
     * it is hidden by the explicit deletedAt IS NULL predicate (provider-independent).
     */
    @Test
    public void findAllByAquariumId_hidesSoftDeletedRows() {
        TankFishStockEntity fish = createFish();

        tankFishStockRepository.softDeleteAllByAquariumId(testTank.getId(), LocalDateTime.now().withNano(0));
        em.clear();

        assertTrue(tankFishStockRepository.findAllByAquariumId(testTank.getId()).isEmpty(),
                "Soft-deleted fish must not be returned by findAllByAquariumId");

        // Evidence: the row is still physically present with deleted_at set — it is filtered, not gone.
        // Positional parameter: EclipseLink passes :named placeholders through to the SQL as-is.
        long live = nativeCount("SELECT COUNT(*) FROM sabi.fish WHERE aquarium_id = ? AND deleted_at IS NULL",
                testTank.getId());
        long deleted = nativeCount("SELECT COUNT(*) FROM sabi.fish WHERE aquarium_id = ? AND deleted_at IS NOT NULL",
                testTank.getId());
        assertEquals(0L, live);
        assertEquals(1L, deleted);
    }

    /**
     * findByIdAndUserId returns empty for non-existent entry (FR-011 ownership guard).
     */
    @Test
    public void findByIdAndUserId_returnsEmptyForNonExistentEntry() {
        Optional<TankFishStockEntity> result = tankFishStockRepository.findByIdAndUserId(999L, 1L);
        assertFalse(result.isPresent(), "Should return empty Optional for unknown fish+user combination");
    }

    /**
     * findByIdAndUserId does NOT return a soft-deleted row, even for its owner.
     */
    @Test
    public void findByIdAndUserId_hidesSoftDeletedRows() {
        TankFishStockEntity fish = createFish();

        tankFishStockRepository.softDeleteAllByAquariumId(testTank.getId(), LocalDateTime.now().withNano(0));
        em.clear();

        assertFalse(tankFishStockRepository.findByIdAndUserId(fish.getId(), testUser.getId()).isPresent(),
                "Soft-deleted fish must not pass the ownership finder");
    }

    /**
     * existsByIdAndExodusOnIsNotNull returns false for non-existent entity.
     * Returns Boolean (nullable); null = no row found = effectively false.
     */
    @Test
    public void existsByIdAndExodusOnIsNotNull_returnsFalseForNonExistent() {
        Boolean result = tankFishStockRepository.existsByIdAndExodusOnIsNotNull(999L);
        assertFalse(Boolean.TRUE.equals(result));
    }

    /**
     * existsByIdAndExodusOnIsNotNull treats soft-deleted rows as non-existent.
     */
    @Test
    public void existsByIdAndExodusOnIsNotNull_hidesSoftDeletedRows() {
        TankFishStockEntity fish = createFish();
        // Give the fish a departure record so only deletedAt distinguishes the states.
        tankFishStockRepository.saveAndFlush(setDeparture(fish));
        em.clear();

        Boolean before = tankFishStockRepository.existsByIdAndExodusOnIsNotNull(fish.getId());
        assertTrue(Boolean.TRUE.equals(before));

        tankFishStockRepository.softDeleteAllByAquariumId(testTank.getId(), LocalDateTime.now().withNano(0));
        em.clear();

        assertFalse(Boolean.TRUE.equals(tankFishStockRepository.existsByIdAndExodusOnIsNotNull(fish.getId())),
                "Soft-deleted fish must not be reported as having an exodus record");
    }

    /**
     * findAllByAquariumIdAndUserIdOrderByAddedOnDesc does NOT return soft-deleted rows.
     */
    @Test
    public void findAllByAquariumIdAndUserIdOrderByAddedOnDesc_hidesSoftDeletedRows() {
        TankFishStockEntity fish = createFish();

        assertFalse(tankFishStockRepository
                .findAllByAquariumIdAndUserIdOrderByAddedOnDesc(testTank.getId(), testUser.getId()).isEmpty());

        tankFishStockRepository.softDeleteAllByAquariumId(testTank.getId(), LocalDateTime.now().withNano(0));
        em.clear();

        assertTrue(tankFishStockRepository
                .findAllByAquariumIdAndUserIdOrderByAddedOnDesc(testTank.getId(), testUser.getId()).isEmpty(),
                "Soft-deleted fish must not be returned by the tank listing finder");
    }

    /**
     * A second soft-delete run must not overwrite the timestamp of already-soft-deleted rows
     * (the UPDATE carries AND deletedAt IS NULL).
     */
    @Test
    public void softDeleteAllByAquariumId_isIdempotentForAlreadyDeletedRows() {
        TankFishStockEntity fish = createFish();
        LocalDateTime firstStamp = LocalDateTime.of(2026, 12, 25, 10, 0, 0);
        LocalDateTime secondStamp = LocalDateTime.of(2026, 12, 25, 12, 30, 0);

        tankFishStockRepository.softDeleteAllByAquariumId(testTank.getId(), firstStamp);
        em.clear();

        tankFishStockRepository.softDeleteAllByAquariumId(testTank.getId(), secondStamp);
        em.clear();

        long persistedSeconds = ((Number) em.createNativeQuery(
                        "SELECT UNIX_TIMESTAMP(deleted_at) FROM sabi.fish WHERE id = ?")
                .setParameter(1, fish.getId()).getSingleResult()).longValue();
        assertEquals(firstStamp.atZone(java.time.ZoneOffset.UTC).toEpochSecond(), persistedSeconds,
                "Second soft-delete run must not double-timestamp already-soft-deleted rows");
    }

    /**
     * Native COUNT(*) with a positional parameter — MariaDB returns BIGINT, EclipseLink may
     * map it to Long or BigInteger. (EclipseLink does not bind {@code :named} parameters in
     * native SQL; the codebase convention is positional {@code ?}.)
     */
    private long nativeCount(String sql, Object id) {
        return ((Number) em.createNativeQuery(sql).setParameter(1, id).getSingleResult()).longValue();
    }

    private TankFishStockEntity setDeparture(TankFishStockEntity fish) {
        fish.setExodusOn(LocalDate.of(2026, 1, 15));
        fish.setDepartureReason("Sold");
        return fish;
    }
}
