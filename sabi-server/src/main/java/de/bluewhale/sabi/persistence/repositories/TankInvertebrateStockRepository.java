/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.persistence.repositories;

import de.bluewhale.sabi.persistence.model.TankInvertebrateStockEntity;
import org.springframework.data.jpa.repository.JpaRepository;
import org.springframework.data.jpa.repository.Modifying;
import org.springframework.data.jpa.repository.Query;
import org.springframework.data.repository.query.Param;

import java.time.LocalDateTime;
import java.util.List;
import java.util.Optional;

/**
 * Repository for TankInvertebrateStockEntity.
 * Every query carries an explicit {@code deletedAt IS NULL} predicate — the active JPA
 * provider is EclipseLink, which does not process Hibernate filtering annotations, so
 * soft-deleted rows must be filtered in the query itself (provider-independent).
 * Part of 006-invertebrate-tracking.
 *
 * @author Stefan Schubert
 */
public interface TankInvertebrateStockRepository extends JpaRepository<TankInvertebrateStockEntity, Long> {

    /**
     * MANDATORY ownership check — always use this instead of findById for mutations.
     * Soft-deleted rows are excluded explicitly (see class javadoc).
     */
    @Query("SELECT i FROM TankInvertebrateStockEntity i WHERE i.id = :invertebrateId AND i.user.id = :userId AND i.deletedAt IS NULL")
    Optional<TankInvertebrateStockEntity> findByIdAndUserId(@Param("invertebrateId") Long invertebrateId, @Param("userId") Long userId);

    /**
     * All invertebrates (active + departed) in a tank filtered by user ownership;
     * soft-deleted rows are excluded explicitly (see class javadoc).
     */
    @Query("SELECT i FROM TankInvertebrateStockEntity i WHERE i.aquariumId = :aquariumId AND i.user.id = :userId " +
            "AND i.deletedAt IS NULL ORDER BY i.addedOn DESC")
    List<TankInvertebrateStockEntity> findAllByAquariumIdAndUserId(@Param("aquariumId") Long aquariumId, @Param("userId") Long userId);

    /**
     * All invertebrates for a tank (non-soft-deleted) — used for public report and export.
     */
    @Query("SELECT i FROM TankInvertebrateStockEntity i WHERE i.aquariumId = :aquariumId AND i.user.id = :userId AND i.deletedAt IS NULL")
    List<TankInvertebrateStockEntity> findByAquariumIdAndUserIdAndDeletedAtIsNull(@Param("aquariumId") Long aquariumId, @Param("userId") Long userId);

    /**
     * Active invertebrates only (departedOn IS NULL) — used for public report.
     * Soft-deleted rows are excluded explicitly (see class javadoc).
     */
    @Query("SELECT i FROM TankInvertebrateStockEntity i WHERE i.aquariumId = :aquariumId AND i.departedOn IS NULL AND i.deletedAt IS NULL")
    List<TankInvertebrateStockEntity> findActiveByAquariumId(@Param("aquariumId") Long aquariumId);

    /**
     * Soft-delete all invertebrate entries of an aquarium.
     * The WHERE keeps {@code deletedAt IS NULL} so a second run cannot double-timestamp
     * rows that are already soft-deleted.
     */
    @Modifying
    @Query("UPDATE TankInvertebrateStockEntity i SET i.deletedAt = :now WHERE i.aquariumId = :aquariumId AND i.deletedAt IS NULL")
    void softDeleteAllByAquariumId(@Param("aquariumId") Long aquariumId, @Param("now") LocalDateTime now);

    /**
     * Sync (spec 008-native-ios-client): lookup by canonical UUIDv7 identity,
     * excluding soft-deleted rows. The explicit filter is provider-independent —
     * upserts must not resurrect or mutate rows of a removed aquarium.
     */
    Optional<TankInvertebrateStockEntity> findByUuidAndDeletedAtIsNull(String uuid);
}
