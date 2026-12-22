/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.persistence.repositories;

import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.model.WebAuthnCredentialEntity;
import jakarta.validation.constraints.NotNull;
import org.springframework.data.jpa.repository.JpaRepository;

import java.util.Optional;

/**
 * SpringDataRepository for the user's passkey (WebAuthn credential).
 *
 * @author Stefan Schubert
 */
public interface WebAuthnCredentialRepository extends JpaRepository<WebAuthnCredentialEntity, Long> {

    /**
     * Returns the passkey registered by the given user (at most one per user).
     */
    Optional<WebAuthnCredentialEntity> findByUser(@NotNull UserEntity pUser);

    /**
     * Returns the passkey with the given WebAuthn credential id (global 1:1 — a
     * credential belongs to exactly one user). Basis for the email-less login flow,
     * where the account is resolved from the credential id returned by the browser.
     */
    Optional<WebAuthnCredentialEntity> findByCredentialId(@NotNull byte[] pCredentialId);

}
