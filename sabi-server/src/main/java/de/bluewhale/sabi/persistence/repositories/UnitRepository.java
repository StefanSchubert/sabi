/*
 * Copyright (c) 2020 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.persistence.repositories;

import de.bluewhale.sabi.persistence.model.UnitEntity;
import org.springframework.data.jpa.repository.JpaRepository;

import java.util.Optional;

/**
 * SpringDataRepository
 *
 * @author Stefan Schubert
 */
public interface UnitRepository extends JpaRepository<UnitEntity, Integer> {

    /**
     * Sync (spec 008-native-ios-client): lookup by canonical UUIDv7 identity.
     */
    Optional<UnitEntity> findByUuid(String uuid);

}
