/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.persistence.repositories;

import de.bluewhale.sabi.persistence.model.TankFishStockEntity;
import org.springframework.data.jpa.repository.JpaRepository;
import org.springframework.data.jpa.repository.Modifying;
import org.springframework.data.jpa.repository.Query;
import org.springframework.data.repository.query.Param;

import java.time.LocalDateTime;
import java.util.List;
import java.util.Optional;

/**
 * Repository for TankFishStockEntity (fish table).
 * Every query carries an explicit {@code deletedAt IS NULL} predicate — the active JPA
 * provider is EclipseLink, which does not process Hibernate filtering annotations, so
 * soft-deleted rows must be filtered in the query itself (provider-independent).
 *
 * @author Stefan Schubert
 */
public interface TankFishStockRepository extends JpaRepository<TankFishStockEntity, Long> {

    /**
     * All active (non-departed) fish in a tank, ordered by entry date desc.
     * Soft-deleted rows are excluded explicitly (see class javadoc).
     */
    @Query("SELECT f FROM TankFishStockEntity f WHERE f.aquariumId = :aquariumId " +
            "AND f.deletedAt IS NULL " +
            "AND :userId IN (SELECT a.user.id FROM AquariumEntity a WHERE a.id = f.aquariumId) " +
            "ORDER BY f.addedOn DESC")
    List<TankFishStockEntity> findAllByAquariumIdAndUserIdOrderByAddedOnDesc(
            @Param("aquariumId") Long aquariumId, @Param("userId") Long userId);

    /**
     * Fetch a fish entry only if it belongs to the given user (ownership-check, FR-011).
     * Soft-deleted rows are excluded explicitly (see class javadoc).
     */
    @Query("SELECT f FROM TankFishStockEntity f WHERE f.id = :fishId " +
            "AND f.deletedAt IS NULL " +
            "AND :userId IN (SELECT a.user.id FROM AquariumEntity a WHERE a.id = f.aquariumId)")
    Optional<TankFishStockEntity> findByIdAndUserId(@Param("fishId") Long fishId, @Param("userId") Long userId);

    /**
     * Guard for FR-024: returns true if the fish has a departure record.
     * Returns Boolean (nullable) because an empty result (non-existent entity) maps to null,
     * which cannot be auto-unboxed to a primitive boolean by Spring AOP.
     */
    @Query("SELECT CASE WHEN f.exodusOn IS NOT NULL THEN true ELSE false END " +
            "FROM TankFishStockEntity f WHERE f.id = :fishId AND f.deletedAt IS NULL")
    Boolean existsByIdAndExodusOnIsNotNull(@Param("fishId") Long fishId);

    /**
     * Find all fish (including departed) for a tank — used for building full list in UI.
     * "Including departed" means exodusOn is set; soft-deleted rows are excluded explicitly.
     */
    @Query("SELECT f FROM TankFishStockEntity f WHERE f.aquariumId = :aquariumId AND f.deletedAt IS NULL")
    List<TankFishStockEntity> findAllByAquariumId(@Param("aquariumId") Long aquariumId);

    /**
     * Soft-delete all fish entries of an aquarium (R-5, T075).
     * The WHERE keeps {@code deletedAt IS NULL} so a second run cannot double-timestamp
     * rows that are already soft-deleted.
     */
    @Modifying
    @Query("UPDATE TankFishStockEntity f SET f.deletedAt = :now WHERE f.aquariumId = :aquariumId AND f.deletedAt IS NULL")
    void softDeleteAllByAquariumId(@Param("aquariumId") Long aquariumId, @Param("now") LocalDateTime now);

    /**
     * Sync (spec 008-native-ios-client): lookup by canonical UUIDv7 identity,
     * excluding soft-deleted rows. The explicit filter is provider-independent —
     * upserts must not resurrect or mutate rows of a removed aquarium.
     */
    Optional<TankFishStockEntity> findByUuidAndDeletedAtIsNull(String uuid);

}
