/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.persistence.repositories;

import de.bluewhale.sabi.persistence.model.TankCoralStockEntity;
import org.springframework.data.jpa.repository.JpaRepository;
import org.springframework.data.jpa.repository.Modifying;
import org.springframework.data.jpa.repository.Query;
import org.springframework.data.repository.query.Param;

import java.time.LocalDateTime;
import java.util.List;
import java.util.Optional;

/**
 * Repository for TankCoralStockEntity.
 * Every query carries an explicit {@code deletedAt IS NULL} predicate — the active JPA
 * provider is EclipseLink, which does not process Hibernate filtering annotations, so
 * soft-deleted rows must be filtered in the query itself (provider-independent).
 *
 * @author Stefan Schubert
 */
public interface TankCoralStockRepository extends JpaRepository<TankCoralStockEntity, Long> {

    /**
     * MANDATORY ownership check — always use this instead of findById for mutations.
     * Soft-deleted rows are excluded explicitly (see class javadoc).
     */
    @Query("SELECT c FROM TankCoralStockEntity c WHERE c.id = :coralId AND c.user.id = :userId AND c.deletedAt IS NULL")
    Optional<TankCoralStockEntity> findByIdAndUserId(@Param("coralId") Long coralId, @Param("userId") Long userId);

    /**
     * All corals in a tank, ordered by entry date desc; soft-deleted rows are excluded
     * explicitly (see class javadoc).
     */
    @Query("SELECT c FROM TankCoralStockEntity c WHERE c.aquariumId = :aquariumId AND c.deletedAt IS NULL ORDER BY c.addedOn DESC")
    List<TankCoralStockEntity> findByAquariumIdOrderByAddedOnDesc(@Param("aquariumId") Long aquariumId);

    /**
     * All corals for a tank including departed (filters only soft-deleted).
     */
    List<TankCoralStockEntity> findByAquariumIdAndDeletedAtIsNull(Long aquariumId);

    /**
     * Soft-delete all coral entries of an aquarium.
     * The WHERE keeps {@code deletedAt IS NULL} so a second run cannot double-timestamp
     * rows that are already soft-deleted.
     */
    @Modifying
    @Query("UPDATE TankCoralStockEntity c SET c.deletedAt = :now WHERE c.aquariumId = :aquariumId AND c.deletedAt IS NULL")
    void softDeleteAllByAquariumId(@Param("aquariumId") Long aquariumId, @Param("now") LocalDateTime now);

    /**
     * Active corals only (departedOn IS NULL) — used for public report.
     * Soft-deleted rows are excluded explicitly (see class javadoc).
     */
    @Query("SELECT c FROM TankCoralStockEntity c WHERE c.aquariumId = :aquariumId AND c.departedOn IS NULL AND c.deletedAt IS NULL")
    List<TankCoralStockEntity> findActiveByAquariumId(@Param("aquariumId") Long aquariumId);

    /**
     * Sync (spec 008-native-ios-client): lookup by canonical UUIDv7 identity,
     * excluding soft-deleted rows. The explicit filter is provider-independent —
     * upserts must not resurrect or mutate rows of a removed aquarium.
     */
    Optional<TankCoralStockEntity> findByUuidAndDeletedAtIsNull(String uuid);
}
