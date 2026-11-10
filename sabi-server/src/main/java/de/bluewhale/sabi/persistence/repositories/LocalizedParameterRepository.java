/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.persistence.repositories;

import de.bluewhale.sabi.persistence.model.LocalizedParameterEntity;
import org.springframework.data.jpa.repository.JpaRepository;
import org.springframework.data.jpa.repository.Query;
import org.springframework.data.repository.query.Param;

import java.util.Collection;
import java.util.List;

/**
 * Repository of the localized parameter descriptions (spec 008-native-ios-client,
 * T048). The entity's FK property is named {@code parameter_id} (legacy naming),
 * so the batch query is explicit JPQL.
 */
public interface LocalizedParameterRepository extends JpaRepository<LocalizedParameterEntity, Long> {

    @Query("SELECT lp FROM LocalizedParameterEntity lp WHERE lp.parameter_id IN :ids")
    List<LocalizedParameterEntity> findAllByParameterIdIn(@Param("ids") Collection<Integer> ids);

}
