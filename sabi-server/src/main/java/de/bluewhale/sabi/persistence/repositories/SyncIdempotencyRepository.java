/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.persistence.repositories;

import de.bluewhale.sabi.persistence.model.SyncIdempotencyEntity;
import de.bluewhale.sabi.persistence.model.SyncIdempotencyId;
import org.springframework.data.jpa.repository.JpaRepository;

import java.util.Optional;

/**
 * Repository of the sync push idempotency records (spec 008-native-ios-client,
 * data-model.md §2). All lookups are filtered by the JWT-resolved user id (FR-049).
 */
public interface SyncIdempotencyRepository extends JpaRepository<SyncIdempotencyEntity, SyncIdempotencyId> {

    /** The stored result for one idempotency key of the owning user, if it exists. */
    Optional<SyncIdempotencyEntity> findByIdempotencyKeyAndUserId(String idempotencyKey, Long userId);

}
