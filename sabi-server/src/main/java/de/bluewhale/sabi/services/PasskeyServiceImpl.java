/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services;

import com.webauthn4j.WebAuthnAuthenticationManager;
import com.webauthn4j.WebAuthnRegistrationManager;
import com.webauthn4j.authenticator.AuthenticatorImpl;
import com.webauthn4j.converter.util.ObjectConverter;
import com.webauthn4j.data.AttestationConveyancePreference;
import com.webauthn4j.data.AuthenticationParameters;
import com.webauthn4j.data.AuthenticationRequest;
import com.webauthn4j.data.AuthenticationData;
import com.webauthn4j.data.PublicKeyCredentialCreationOptions;
import com.webauthn4j.data.PublicKeyCredentialDescriptor;
import com.webauthn4j.data.PublicKeyCredentialParameters;
import com.webauthn4j.data.PublicKeyCredentialRequestOptions;
import com.webauthn4j.data.PublicKeyCredentialRpEntity;
import com.webauthn4j.data.PublicKeyCredentialType;
import com.webauthn4j.data.PublicKeyCredentialUserEntity;
import com.webauthn4j.data.AuthenticatorAttachment;
import com.webauthn4j.data.AuthenticatorSelectionCriteria;
import com.webauthn4j.data.RegistrationParameters;
import com.webauthn4j.data.RegistrationRequest;
import com.webauthn4j.data.RegistrationData;
import com.webauthn4j.data.ResidentKeyRequirement;
import com.webauthn4j.data.UserVerificationRequirement;
import com.webauthn4j.data.attestation.AttestationObject;
import com.webauthn4j.data.attestation.authenticator.AAGUID;
import com.webauthn4j.data.attestation.authenticator.AttestedCredentialData;
import com.webauthn4j.data.attestation.authenticator.COSEKey;
import com.webauthn4j.data.attestation.authenticator.EC2COSEKey;
import com.webauthn4j.data.attestation.authenticator.RSACOSEKey;
import com.webauthn4j.data.attestation.statement.COSEAlgorithmIdentifier;
import com.webauthn4j.data.attestation.statement.COSEKeyType;
import com.webauthn4j.data.attestation.statement.NoneAttestationStatement;
import com.webauthn4j.data.client.Origin;
import com.webauthn4j.data.client.challenge.DefaultChallenge;
import de.bluewhale.sabi.exception.AuthMessageCodes;
import de.bluewhale.sabi.exception.BusinessException;
import de.bluewhale.sabi.model.PasskeyAssertionOptionsTo;
import de.bluewhale.sabi.model.PasskeyCreateOptionsTo;
import de.bluewhale.sabi.model.PasskeyLoginVerifyRequestTo;
import de.bluewhale.sabi.model.PasskeyRegisterVerifyRequestTo;
import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.model.WebAuthnCredentialEntity;
import de.bluewhale.sabi.persistence.repositories.UserRepository;
import de.bluewhale.sabi.persistence.repositories.WebAuthnCredentialRepository;
import com.webauthn4j.server.ServerProperty;
import lombok.extern.slf4j.Slf4j;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.security.KeyFactory;
import java.security.PublicKey;
import java.security.interfaces.ECPublicKey;
import java.security.interfaces.RSAPublicKey;
import java.security.spec.X509EncodedKeySpec;
import java.util.Base64;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ThreadLocalRandom;

/**
 * WebAuthn (passkey) implementation based on webauthn4j.
 *
 * <p>Design notes:
 * <ul>
 *   <li>One passkey per user (unique FK in webauthn_credential).</li>
 *   <li>Email-less login: if no identity is supplied, the challenge goes into the anonymous
 *       slot (pseudo user id 0) and the account is resolved in {@link #completeLogin} from
 *       the credential id returned by the browser — possible because of the 1:1 mapping.</li>
 *   <li>Challenges are kept in an in-memory store (single-node backend deployment,
 *       one Docker container) with a 5-minute TTL.</li>
 *   <li>The browser supplies the webclient origin with every request; the server stores it
 *       together with the challenge and uses it for rpId/origin verification. The rpId is
 *       derived server-side from the origin's host (never trusted from the client).</li>
 *   <li>The COSE public key is persisted X.509-encoded and re-created per request —
 *       webauthn4j objects are never serialized into the database.</li>
 * </ul>
 *
 * @author Stefan Schubert
 */
@Service
@Slf4j
public class PasskeyServiceImpl implements PasskeyService {

    private static final String PURPOSE_LOGIN = "login";
    private static final String PURPOSE_REGISTER = "register";

    /** Pseudo user id for the challenge slot of email-less logins (real user ids start at 1). */
    private static final long ANONYMOUS_LOGIN_USER_ID = 0L;

    /** Challenges expire after 5 minutes. */
    private static final long CHALLENGE_TTL_MILLIS = 5 * 60L * 1000L;

    /** Timeout handed to the browser for the WebAuthn prompt. */
    private static final long CREDENTIAL_TIMEOUT_MS = 60_000L;

    /** Algoritms the Sabi backend accepts (WebAuthn COSE identifiers). */
    private static final List<COSEAlgorithmIdentifier> ALLOWED_ALGORITHMS =
            List.of(COSEAlgorithmIdentifier.ES256, COSEAlgorithmIdentifier.RS256);

    private final UserRepository userRepository;
    private final WebAuthnCredentialRepository credentialRepository;

    /** In-memory challenge store — see class javadoc (single-node deployment). */
    private final Map<String, ChallengeEntry> challengeStore = new ConcurrentHashMap<>();

    private final ObjectConverter objectConverter = new ObjectConverter();
    private final WebAuthnRegistrationManager registrationManager =
            WebAuthnRegistrationManager.createNonStrictWebAuthnRegistrationManager();
    private final WebAuthnAuthenticationManager authenticationManager = new WebAuthnAuthenticationManager();

    public PasskeyServiceImpl(UserRepository pUserRepository,
                              WebAuthnCredentialRepository pCredentialRepository) {
        this.userRepository = pUserRepository;
        this.credentialRepository = pCredentialRepository;
    }

    // ------------------------------------------------------------------ registration

    @Override
    public PasskeyCreateOptionsTo createRegisterOptions(UserEntity user, String origin) throws BusinessException {
        if (credentialRepository.findByUser(user).isPresent()) {
            log.warn("PASSKEY_ALREADY_EXISTS user_id={}", user.getId());
            throw BusinessException.with(AuthMessageCodes.PASSKEY_ALREADY_EXISTS);
        }

        String originChecked = checkOrigin(origin);
        byte[] challenge = randomChallenge();
        storeChallenge(user.getId(), PURPOSE_REGISTER, challenge, originChecked);

        String rpId = rpIdFrom(originChecked);
        ServerProperty serverProperty = buildServerProperty(originChecked, challenge);

        // WebAuthn user.id is an opaque byte sequence — the user's email serves as handle.
        byte[] userId = user.getEmail().getBytes(StandardCharsets.UTF_8);
        // Constructor order is (id, name) — id MUST be the rpId derived from the origin,
        // otherwise the browser rejects/hangs on credentials.create() (rp.id != site domain).
        PublicKeyCredentialRpEntity rp = new PublicKeyCredentialRpEntity(rpId, "Sabi");
        PublicKeyCredentialUserEntity webAuthnUser = new PublicKeyCredentialUserEntity(userId, user.getUsername(), user.getUsername());
        List<PublicKeyCredentialParameters> publicKeyParams = toPublicKeyParams();
        AuthenticatorSelectionCriteria selection = new AuthenticatorSelectionCriteria(
                AuthenticatorAttachment.PLATFORM, ResidentKeyRequirement.PREFERRED, UserVerificationRequirement.PREFERRED);

        PublicKeyCredentialCreationOptions options = new PublicKeyCredentialCreationOptions(
                rp, webAuthnUser, new DefaultChallenge(challenge), publicKeyParams,
                CREDENTIAL_TIMEOUT_MS, null, selection, AttestationConveyancePreference.NONE, null);

        PasskeyCreateOptionsTo to = new PasskeyCreateOptionsTo();
        to.setOptionsJson(objectConverter.getJsonConverter().writeValueAsString(options));
        return to;
    }

    @Override
    public void completeRegistration(UserEntity user, PasskeyRegisterVerifyRequestTo request) throws BusinessException {
        ChallengeEntry entry = takeChallenge(user.getId(), PURPOSE_REGISTER);

        RegistrationRequest registrationRequest;
        try {
            registrationRequest = new RegistrationRequest(
                    base64UrlDecode(request.getAttestationObject(), "attestationObject"),
                    request.getClientDataJson().getBytes(StandardCharsets.UTF_8));
        } catch (IllegalArgumentException e) {
            throw BusinessException.with(AuthMessageCodes.PASSKEY_VERIFICATION_FAILED);
        }

        RegistrationParameters parameters = new RegistrationParameters(
                buildServerProperty(entry.origin(), entry.challenge()), toPublicKeyParams(), false);

        RegistrationData data;
        try {
            data = registrationManager.verify(registrationRequest, parameters);
        } catch (Exception e) {
            log.warn("PASSKEY_REGISTRATION_REJECTED user_id={} reason={}", user.getId(), e.getMessage());
            throw BusinessException.with(AuthMessageCodes.PASSKEY_VERIFICATION_FAILED);
        }

        AttestationObject attestationObject = data.getAttestationObject();
        AttestedCredentialData credentialData = attestationObject.getAuthenticatorData().getAttestedCredentialData();
        COSEKey coseKey = credentialData.getCOSEKey();

        WebAuthnCredentialEntity entity = credentialRepository.findByUser(user)
                .orElseGet(() -> {
                    WebAuthnCredentialEntity fresh = new WebAuthnCredentialEntity();
                    fresh.setUser(user);
                    return fresh;
                });
        entity.setCredentialId(credentialData.getCredentialId());
        entity.setPublicKey(coseKey.getPublicKey().getEncoded());
        // COSE algorithm id (COSEAlgorithmIdentifier is a value class, not an enum) —
        // persisted as the numeric COSE identifier, e.g. -7 for ES256.
        entity.setKeyAlgorithm(String.valueOf(coseKey.getAlgorithm().getValue()));
        entity.setSignCount(attestationObject.getAuthenticatorData().getSignCount());
        credentialRepository.saveAndFlush(entity);

        log.info("PASSKEY_REGISTERED user_id={}", user.getId());
    }

    // ------------------------------------------------------------------ login

    @Override
    public PasskeyAssertionOptionsTo createLoginOptions(String loginIdentifier, String origin) throws BusinessException {
        String originChecked = checkOrigin(origin);
        byte[] challenge = randomChallenge();

        PublicKeyCredentialRequestOptions options;
        if (loginIdentifier == null || loginIdentifier.isBlank()) {
            // Email-less flow: no identity is given, so the challenge lands in the anonymous slot.
            // The account is identified later in completeLogin() from the credential id returned
            // by the browser (one passkey per user => 1:1 mapping). Without allowCredentials the
            // platform prompt shows a generic "sign in with a passkey" request.
            storeChallenge(ANONYMOUS_LOGIN_USER_ID, PURPOSE_LOGIN, challenge, originChecked);
            options = new PublicKeyCredentialRequestOptions(
                    new DefaultChallenge(challenge), CREDENTIAL_TIMEOUT_MS, rpIdFrom(originChecked),
                    List.of(), UserVerificationRequirement.PREFERRED, null);
            log.debug("PASSKEY_LOGIN_OPTIONS_ANONYMOUS");
        } else {
            UserEntity user = resolveUser(loginIdentifier);
            WebAuthnCredentialEntity credential = (user == null)
                    ? null
                    : credentialRepository.findByUser(user).orElse(null);
            if (credential == null) {
                // No user or no passkey — same response, don't leak which case applies.
                log.info("PASSKEY_LOGIN_OPTIONS_NO_CREDENTIAL");
                throw BusinessException.with(AuthMessageCodes.PASSKEY_NOT_REGISTERED);
            }
            storeChallenge(user.getId(), PURPOSE_LOGIN, challenge, originChecked);

            PublicKeyCredentialDescriptor descriptor = new PublicKeyCredentialDescriptor(
                    PublicKeyCredentialType.PUBLIC_KEY, credential.getCredentialId(), null);
            options = new PublicKeyCredentialRequestOptions(
                    new DefaultChallenge(challenge), CREDENTIAL_TIMEOUT_MS, rpIdFrom(originChecked),
                    List.of(descriptor), UserVerificationRequirement.PREFERRED, null);
        }

        PasskeyAssertionOptionsTo to = new PasskeyAssertionOptionsTo();
        to.setOptionsJson(objectConverter.getJsonConverter().writeValueAsString(options));
        return to;
    }

    @Override
    @Transactional
    public UserEntity completeLogin(PasskeyLoginVerifyRequestTo request) throws BusinessException {
        long challengeUserId;
        WebAuthnCredentialEntity credential;

        if (request.getEmail() == null || request.getEmail().isBlank()) {
            // Email-less flow: identify the account from the credential id (1:1 mapping —
            // every user owns exactly one passkey). The challenge was issued in the anonymous slot.
            byte[] credentialId;
            try {
                credentialId = base64UrlDecode(request.getCredentialId(), "credentialId");
            } catch (IllegalArgumentException e) {
                throw BusinessException.with(AuthMessageCodes.PASSKEY_VERIFICATION_FAILED);
            }
            credential = credentialRepository.findByCredentialId(credentialId).orElse(null);
            if (credential == null) {
                log.info("PASSKEY_LOGIN_NO_CREDENTIAL");
                throw BusinessException.with(AuthMessageCodes.PASSKEY_NOT_REGISTERED);
            }
            challengeUserId = ANONYMOUS_LOGIN_USER_ID;
        } else {
            UserEntity userByIdentifier = resolveUser(request.getEmail());
            credential = (userByIdentifier == null)
                    ? null
                    : credentialRepository.findByUser(userByIdentifier).orElse(null);
            if (credential == null) {
                log.info("PASSKEY_LOGIN_NO_CREDENTIAL");
                throw BusinessException.with(AuthMessageCodes.PASSKEY_NOT_REGISTERED);
            }
            challengeUserId = userByIdentifier.getId();
        }

        // Lazy OneToOne reference — resolves inside the transaction opened above.
        UserEntity user = credential.getUser();

        ChallengeEntry entry = takeChallenge(challengeUserId, PURPOSE_LOGIN);
        ServerProperty serverProperty = buildServerProperty(entry.origin(), entry.challenge());

        COSEKey coseKey = rebuildCoseKey(credential);
        AttestedCredentialData storedCredential = new AttestedCredentialData(
                AAGUID.NULL, credential.getCredentialId(), coseKey);
        AuthenticatorImpl storedAuthenticator = new AuthenticatorImpl(
                storedCredential, new NoneAttestationStatement(), credential.getSignCount());

        AuthenticationParameters parameters = new AuthenticationParameters(
                serverProperty, storedAuthenticator, List.of(credential.getCredentialId()), false, true);

        AuthenticationRequest authenticationRequest;
        try {
            authenticationRequest = new AuthenticationRequest(
                    base64UrlDecode(request.getCredentialId(), "credentialId"),
                    base64UrlDecode(request.getAuthenticatorData(), "authenticatorData"),
                    request.getClientDataJson().getBytes(StandardCharsets.UTF_8),
                    base64UrlDecode(request.getSignature(), "signature"));
        } catch (IllegalArgumentException e) {
            throw BusinessException.with(AuthMessageCodes.PASSKEY_VERIFICATION_FAILED);
        }

        AuthenticationData data;
        try {
            data = authenticationManager.verify(authenticationRequest, parameters);
        } catch (Exception e) {
            log.warn("PASSKEY_LOGIN_REJECTED user_id={} reason={}", user.getId(), e.getMessage());
            throw BusinessException.with(AuthMessageCodes.PASSKEY_VERIFICATION_FAILED);
        }

        long newSignCount = data.getAuthenticatorData().getSignCount();
        if (newSignCount > credential.getSignCount()) {
            credential.setSignCount(newSignCount);
            credentialRepository.save(credential);
        }

        log.info("PASSKEY_LOGIN_SUCCESS user_id={}", user.getId());
        return user;
    }

    // ------------------------------------------------------------------ profile management

    @Override
    public boolean hasPasskey(UserEntity user) {
        return credentialRepository.findByUser(user).isPresent();
    }

    @Override
    public void removePasskey(UserEntity user) throws BusinessException {
        WebAuthnCredentialEntity entity = credentialRepository.findByUser(user).orElse(null);
        if (entity == null) {
            log.warn("PASSKEY_REMOVE_NOT_FOUND user_id={}", user.getId());
            throw BusinessException.with(AuthMessageCodes.PASSKEY_NOT_REGISTERED);
        }
        credentialRepository.delete(entity);
        log.info("PASSKEY_REMOVED user_id={}", user.getId());
    }

    // ------------------------------------------------------------------ helpers

    /** Resolves the login identifier (email or username, as accepted by the login form). */
    private UserEntity resolveUser(String loginIdentifier) {
        if (loginIdentifier == null || loginIdentifier.isBlank()) {
            return null;
        }
        UserEntity byEmail = userRepository.getByEmail(loginIdentifier);
        return (byEmail != null) ? byEmail : userRepository.getByUsername(loginIdentifier);
    }

    /** Validates the browser-supplied origin and derives the rpId from its host. */
    private String checkOrigin(String origin) throws BusinessException {
        if (origin == null || origin.isBlank()) {
            throw BusinessException.with(AuthMessageCodes.PASSKEY_VERIFICATION_FAILED);
        }
        if (rpIdFrom(origin) == null) {
            throw BusinessException.with(AuthMessageCodes.PASSKEY_VERIFICATION_FAILED);
        }
        return origin;
    }

    private static String rpIdFrom(String origin) {
        try {
            return URI.create(origin.trim()).getHost();
        } catch (IllegalArgumentException e) {
            return null;
        }
    }

    private static ServerProperty buildServerProperty(String origin, byte[] challenge) {
        return ServerProperty.builder()
                .rpId(rpIdFrom(origin))
                .origin(Origin.create(origin))
                .challenge(new DefaultChallenge(challenge))
                .build();
    }

    private List<PublicKeyCredentialParameters> toPublicKeyParams() {
        return ALLOWED_ALGORITHMS.stream()
                .map(alg -> new PublicKeyCredentialParameters(PublicKeyCredentialType.PUBLIC_KEY, alg))
                .toList();
    }

    private static byte[] randomChallenge() {
        byte[] challenge = new byte[32];
        ThreadLocalRandom.current().nextBytes(challenge);
        return challenge;
    }

    private void storeChallenge(long userId, String purpose, byte[] challenge, String origin) {
        purgeExpired();
        challengeStore.put(challengeKey(userId, purpose), new ChallengeEntry(challenge, origin,
                System.currentTimeMillis() + CHALLENGE_TTL_MILLIS));
    }

    private ChallengeEntry takeChallenge(long userId, String purpose) throws BusinessException {
        purgeExpired();
        ChallengeEntry entry = challengeStore.remove(challengeKey(userId, purpose));
        if (entry == null || entry.expiresAt() < System.currentTimeMillis()) {
            log.warn("PASSKEY_CHALLENGE_EXPIRED user_id={} purpose={}", userId, purpose);
            throw BusinessException.with(AuthMessageCodes.PASSKEY_CHALLENGE_EXPIRED);
        }
        return entry;
    }

    private void purgeExpired() {
        long now = System.currentTimeMillis();
        challengeStore.values().removeIf(entry -> entry.expiresAt() < now);
    }

    private static String challengeKey(long userId, String purpose) {
        return purpose + ":" + userId;
    }

    /** Re-creates the webauthn4j COSEKey from the persisted X.509 public key. */
    private COSEKey rebuildCoseKey(WebAuthnCredentialEntity credential) throws BusinessException {
        try {
            COSEAlgorithmIdentifier algorithm = COSEAlgorithmIdentifier.create(Long.parseLong(credential.getKeyAlgorithm()));
            String jcaAlgorithm = (algorithm.getKeyType() == COSEKeyType.EC2) ? "EC" : "RSA";
            PublicKey publicKey = KeyFactory.getInstance(jcaAlgorithm)
                    .generatePublic(new X509EncodedKeySpec(credential.getPublicKey()));
            if (publicKey instanceof ECPublicKey ec) {
                return EC2COSEKey.create(ec, algorithm);
            }
            if (publicKey instanceof RSAPublicKey rsa) {
                return RSACOSEKey.create(rsa, algorithm);
            }
        } catch (Exception e) {
            log.error("PASSKEY_CREDENTIAL_CORRUPT user_id={}", credential.getUser().getId());
        }
        throw BusinessException.with(AuthMessageCodes.PASSKEY_VERIFICATION_FAILED);
    }

    private static byte[] base64UrlDecode(String value, String field) {
        if (value == null || value.isBlank()) {
            throw new IllegalArgumentException("missing " + field);
        }
        return Base64.getUrlDecoder().decode(value);
    }

    /** Stored challenge plus the origin it was issued for. */
    private record ChallengeEntry(byte[] challenge, String origin, long expiresAt) {
    }

}
