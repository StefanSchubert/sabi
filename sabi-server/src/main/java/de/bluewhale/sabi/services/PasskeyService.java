/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services;

import de.bluewhale.sabi.exception.BusinessException;
import de.bluewhale.sabi.model.PasskeyAssertionOptionsTo;
import de.bluewhale.sabi.model.PasskeyCreateOptionsTo;
import de.bluewhale.sabi.model.PasskeyLoginVerifyRequestTo;
import de.bluewhale.sabi.model.PasskeyRegisterVerifyRequestTo;
import de.bluewhale.sabi.persistence.model.UserEntity;

/**
 * Service for the passkey (WebAuthn) authentication feature.
 * Passkey is an ADDITIONAL login method next to password and Google OIDC:
 * one passkey per user, registered in the profile, removable any time.
 *
 * @author Stefan Schubert
 */
public interface PasskeyService {

    /**
     * Creates WebAuthn creation options for registering a passkey.
     * The browser's origin is validated against the challenge stored here.
     *
     * @param user   the authenticated user (from JWT, never from the request body)
     * @param origin absolute origin of the webclient page (from window.location)
     * @return creation options for navigator.credentials.create()
     * @throws BusinessException PASSKEY_ALREADY_EXISTS if the user already has a passkey
     */
    PasskeyCreateOptionsTo createRegisterOptions(UserEntity user, String origin) throws BusinessException;

    /**
     * Verifies the attestation returned by the browser and stores the new credential.
     *
     * @param user  the authenticated user (from JWT)
     * @param request creation response values from the browser
     * @throws BusinessException PASSKEY_VERIFICATION_FAILED / PASSKEY_CHALLENGE_EXPIRED on failure
     */
    void completeRegistration(UserEntity user, PasskeyRegisterVerifyRequestTo request) throws BusinessException;

    /**
     * Creates WebAuthn assertion options for logging in with the passkey (public call,
     * user identified by email/username before authentication).
     *
     * @param loginIdentifier email or username as entered in the login form
     * @param origin absolute origin of the webclient page (from window.location)
     * @return assertion options for navigator.credentials.get()
     * @throws BusinessException PASSKEY_NOT_REGISTERED if the user has no passkey (or is unknown)
     */
    PasskeyAssertionOptionsTo createLoginOptions(String loginIdentifier, String origin) throws BusinessException;

    /**
     * Verifies an assertion (login attempt). On success updates the stored signature counter.
     *
     * @param request assertion values from the browser (incl. email/username)
     * @return the verified user
     * @throws BusinessException PASSKEY_NOT_REGISTERED / PASSKEY_VERIFICATION_FAILED /
     *                           PASSKEY_CHALLENGE_EXPIRED on failure
     */
    UserEntity completeLogin(PasskeyLoginVerifyRequestTo request) throws BusinessException;

    /**
     * @return true if the user has a registered passkey
     */
    boolean hasPasskey(UserEntity user);

    /**
     * Removes the user's registered passkey (profile setting: "keinen Passkey").
     *
     * @throws BusinessException PASSKEY_NOT_REGISTERED if nothing to remove
     */
    void removePasskey(UserEntity user) throws BusinessException;

}
