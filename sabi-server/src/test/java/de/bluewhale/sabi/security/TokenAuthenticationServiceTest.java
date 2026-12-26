/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.security;

import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.security.oauth2.jose.jws.MacAlgorithm;
import org.springframework.security.oauth2.jwt.Jwt;
import org.springframework.security.oauth2.jwt.JwtClaimsSet;
import org.springframework.security.oauth2.jwt.JwtEncoderParameters;
import org.springframework.security.oauth2.jwt.NimbusJwtEncoder;

import javax.crypto.SecretKey;
import javax.crypto.spec.SecretKeySpec;
import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.util.List;

import static org.junit.jupiter.api.Assertions.*;

/**
 * Unit tests for {@link TokenAuthenticationService}.
 * <p>
 * The service is instantiated directly with a fixed secret — no Spring context required.
 * Covers the sign/verify contract that replaced the previous auth0/java-jwt based
 * implementation (HMAC-SHA512, fixed issuer, exp validation, roles claim).
 */
@Tag("DeveloperTest") // pure unit test: no Spring context, no database, no Docker
class TokenAuthenticationServiceTest {

    /** Must be at least 32 bytes — Nimbus rejects shorter keys for MAC algorithms. */
    private static final String SECRET = "unit-test-secret-with-256-bits-or-more!";
    private static final String USER_EMAIL = "test@bluewhale.de";

    private TokenAuthenticationService service;

    @BeforeEach
    void setUp() {
        service = new TokenAuthenticationService(SECRET, "600");
    }

    @Test
    void roundTripProducesValidTokenWithExpectedClaims() {
        String token = service.createAuthorizationTokenFor(USER_EMAIL);

        Jwt jwt = assertDecoded(token);
        assertEquals(USER_EMAIL, jwt.getSubject());
        // NOTE Jwt.getIssuer() returns a URL in Security 7.x — read the raw claim instead.
        assertEquals("SABI-server module", jwt.getClaimAsString("iss"));
        assertNotNull(jwt.getExpiresAt(), "exp claim must be present");
        assertTrue(jwt.getExpiresAt().isAfter(Instant.now()), "token must not be expired");
    }

    @Test
    void tokenHeaderMatchesLegacyWireFormat() {
        Jwt jwt = assertDecoded(service.createAuthorizationTokenFor(USER_EMAIL));

        assertEquals("HS256", jwt.getHeaders().get("alg"), "must use the HS256 signature (Nimbus key-length constraints, see TokenAuthenticationService)");
        assertEquals("JWT", jwt.getHeaders().get("typ"), "legacy tokens carry typ=JWT");
    }

    @Test
    void adminTokenCarriesRolesClaim() {
        Jwt adminJwt = assertDecoded(service.createAuthorizationTokenFor(USER_EMAIL, true));

        assertEquals(List.of("ADMIN"), adminJwt.getClaim(TokenAuthenticationService.CLAIM_ROLES));
        assertTrue(service.extractAdminFromToken("Bearer " + service.createAuthorizationTokenFor(USER_EMAIL, true)));
    }

    @Test
    void nonAdminTokenHasNoRolesClaim() {
        Jwt jwt = assertDecoded(service.createAuthorizationTokenFor(USER_EMAIL));

        assertNull(jwt.getClaim(TokenAuthenticationService.CLAIM_ROLES));
        assertFalse(service.extractAdminFromToken(service.createAuthorizationTokenFor(USER_EMAIL)));
    }

    @Test
    void decodeAcceptsBearerPrefixAndRawToken() {
        String token = service.createAuthorizationTokenFor(USER_EMAIL);

        assertEquals(USER_EMAIL, service.extractUserFromToken(token));
        assertEquals(USER_EMAIL, service.extractUserFromToken("Bearer " + token));
    }

    @Test
    void expiredTokenIsRejected() {
        String expiredToken = encodeExternalToken(Instant.now().minusSeconds(3600));

        assertFalse(service.decode(expiredToken).isPresent());
    }

    @Test
    void tamperedSignatureIsRejected() {
        String token = service.createAuthorizationTokenFor(USER_EMAIL);
        // flip the signature (last segment) — the HMAC must no longer verify
        String tampered = token.substring(0, token.lastIndexOf('.') + 1) + "AAAA";

        assertFalse(service.decode(tampered).isPresent());
    }

    @Test
    void foreignIssuerIsRejected() {
        String foreignToken = encodeExternalTokenWith(Instant.now().plusSeconds(300), "SOME-OTHER-issuer");

        assertFalse(service.decode(foreignToken).isPresent());
    }

    @Test
    void wrongSecretKeyIsRejected() {
        String token = new TokenAuthenticationService("another-different-secret-0123456789", "600")
                .createAuthorizationTokenFor(USER_EMAIL);

        assertFalse(service.decode(token).isPresent());
    }

    @Test
    void garbageOrEmptyTokensYieldEmptyResult() {
        assertTrue(service.decode(null).isEmpty());
        assertTrue(service.decode("").isEmpty());
        assertTrue(service.decode("Bearer ").isEmpty());
        assertTrue(service.decode("not-a-jwt").isEmpty());
    }

    @Test
    void isAdminEmailMatchesCaseInsensitiveCommaSeparatedList() {
        assertTrue(TokenAuthenticationService.isAdminEmail("Admin@Sabi-Project.NET", "admin@sabi-project.net, other@example.com"));
        assertTrue(TokenAuthenticationService.isAdminEmail("other@example.com", " admin@sabi-project.net , other@example.com "));
        assertFalse(TokenAuthenticationService.isAdminEmail("nobody@example.com", "admin@sabi-project.net"));
        assertFalse(TokenAuthenticationService.isAdminEmail("nobody@example.com", null));
        assertFalse(TokenAuthenticationService.isAdminEmail(null, "admin@sabi-project.net"));
        assertFalse(TokenAuthenticationService.isAdminEmail("", "  "));
    }

    // --------------------------- helpers ---------------------------

    private static Jwt assertDecoded(String token) {
        Jwt jwt = new TokenAuthenticationService(SECRET, "600").decode(token).orElse(null);
        assertNotNull(jwt, "token must decode successfully");
        return jwt;
    }

    /** Encodes a token with the same secret as {@link #service} but an explicit expiration. */
    private static String encodeExternalToken(Instant expiresAt) {
        return encodeExternalTokenWith(expiresAt, "SABI-server module");
    }

    private static String encodeExternalTokenWith(Instant expiresAt, String issuer) {
        SecretKey key = new SecretKeySpec(SECRET.getBytes(StandardCharsets.UTF_8), "HmacSHA256");
        JwtClaimsSet claims = JwtClaimsSet.builder()
                .subject(USER_EMAIL)
                .issuer(issuer)
                .expiresAt(expiresAt)
                .build();
        // Spring Security 7: encode() returns a Jwt wrapper, the wire format is its token value.
        return NimbusJwtEncoder.withSecretKey(key)
                .algorithm(MacAlgorithm.HS256)
                .build()
                .encode(JwtEncoderParameters.from(claims))
                .getTokenValue();
    }
}
