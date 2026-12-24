/*
 * Copyright (c) 2022 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.security;

import de.bluewhale.sabi.api.HttpHeader;
import jakarta.servlet.http.HttpServletResponse;
import lombok.extern.slf4j.Slf4j;
import org.jetbrains.annotations.NotNull;
import org.springframework.security.oauth2.core.OAuth2Error;
import org.springframework.security.oauth2.core.OAuth2TokenValidator;
import org.springframework.security.oauth2.core.OAuth2TokenValidatorResult;
import org.springframework.security.oauth2.jose.jws.MacAlgorithm;
import org.springframework.security.oauth2.jwt.Jwt;
import org.springframework.security.oauth2.jwt.JwtClaimsSet;
import org.springframework.security.oauth2.jwt.JwtEncoder;
import org.springframework.security.oauth2.jwt.JwtEncoderParameters;
import org.springframework.security.oauth2.jwt.JwsHeader;
import org.springframework.security.oauth2.jwt.JwtTimestampValidator;
import org.springframework.security.oauth2.jwt.NimbusJwtDecoder;
import org.springframework.security.oauth2.jwt.NimbusJwtEncoder;

import javax.crypto.SecretKey;
import javax.crypto.spec.SecretKeySpec;
import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.util.List;
import java.util.Optional;

/**
 * Encodes and decodes access tokens.
 * <p>
 * Implemented on top of Spring Security's Nimbus-based JWT support
 * ({@code spring-security-oauth2-jose}): tokens are signed with HMAC-SHA256
 * using the configured {@code accessToken.SECRET}. The claim layout stays
 * compatible with the tokens issued by the previous auth0/java-jwt based
 * implementation: claims {@code sub} (user email), {@code iss} =
 * {@value #SABI_JWT_ISSUER}, {@code exp} and, for admin users, the
 * {@value #CLAIM_ROLES} claim set to {@code ["ADMIN"]}.
 * <p>
 * NOTE the signature algorithm is HS256 (previously HS512 with auth0): Nimbus
 * enforces the RFC 7518 minimum key lengths per algorithm (HS512 requires a
 * 512-bit key) and the configured secret is shorter than that. Clients never
 * inspect or verify the token — they only forward it — so this has no client
 * impact. One-time consequence at deploy time: in-flight tokens still signed
 * with HS512 (TTL {@code <= 600s}) are rejected once; affected clients simply
 * re-login.
 * <p>
 * This is a regular Spring bean (see {@code AppConfig#encryptionService()}) —
 * all state lives in instance fields, no static initialization.
 *
 * @author schubert
 */
@Slf4j
public class TokenAuthenticationService {
    private static final String SABI_JWT_ISSUER = "SABI-server module";
    /** JWT claim name used to encode assigned roles (e.g. {@code ["ADMIN"]}). */
    public static final String CLAIM_ROLES = "roles";

    private final long accessTokenMaxValidityPeriodInSecs;
    private final JwtEncoder jwtEncoder;
    private final NimbusJwtDecoder jwtDecoder;

// --------------------------- CONSTRUCTORS ---------------------------

    /**
     * Creates the encoder and decoder for the given HMAC secret.
     * <p>
     * Verification semantics are identical to the previous auth0/java-jwt
     * implementation: a token is only accepted when its signature is valid,
     * it is not expired (60 s clock skew) and its issuer equals
     * {@value #SABI_JWT_ISSUER}.
     *
     * @param pSECRET           HMAC signing secret ({@code accessToken.SECRET})
     * @param pTOKEN_TTL_IN_SECS token lifetime in seconds ({@code accessToken.TTL})
     */
    public TokenAuthenticationService(String pSECRET, String pTOKEN_TTL_IN_SECS) {
        this.accessTokenMaxValidityPeriodInSecs = Long.parseLong(pTOKEN_TTL_IN_SECS);
        // NOTE the key algorithm name is not relevant for Nimbus — what matters is the raw
        // byte length, which decides the allowed JWS algorithms (HS256 requires >= 32 bytes).
        SecretKey macKey = new SecretKeySpec(pSECRET.getBytes(StandardCharsets.UTF_8), "HmacSHA256");

        this.jwtEncoder = NimbusJwtEncoder.withSecretKey(macKey)
                .algorithm(MacAlgorithm.HS256)
                .build();

        this.jwtDecoder = NimbusJwtDecoder.withSecretKey(macKey)
                .macAlgorithm(MacAlgorithm.HS256)
                .build();

        // The Nimbus processor already validates the JWS signature; on top of that
        // we enforce the timestamp claims (exp/nbf) and Sabi's fixed issuer.
        OAuth2TokenValidator<Jwt> timestampValidator = new JwtTimestampValidator();
        this.jwtDecoder.setJwtValidator(jwt -> {
            OAuth2TokenValidatorResult timestampResult = timestampValidator.validate(jwt);
            if (timestampResult.hasErrors()) {
                return timestampResult;
            }
            // NOTE use getClaimAsString: Jwt.getIssuer() returns a URL in Security 7.x and
            // would reject our plain-text issuer "SABI-server module".
            String iss = jwt.getClaimAsString("iss");
            if (!SABI_JWT_ISSUER.equals(iss)) {
                return OAuth2TokenValidatorResult.failure(new OAuth2Error(
                        "invalid_issuer",
                        "JWT issuer must be '" + SABI_JWT_ISSUER + "'",
                        null));
            }
            return OAuth2TokenValidatorResult.success();
        });
    }

// -------------------------- STATIC METHODS --------------------------

    /**
     * Returns {@code true} if the given email is contained in the admin-users property string
     * (comma-separated list of emails, case-insensitive).
     * Centralizes the admin determination logic used by {@link JWTLoginFilter} and other callers.
     *
     * @param email              the user's email address to check.
     * @param adminUsersProperty comma-separated list of admin email addresses.
     * @return {@code true} if the email matches an admin entry.
     */
    public static boolean isAdminEmail(String email, String adminUsersProperty) {
        if (adminUsersProperty == null || adminUsersProperty.isBlank() || email == null || email.isBlank()) {
            return false;
        }
        return java.util.Arrays.stream(adminUsersProperty.split(","))
                .anyMatch(a -> a.trim().equalsIgnoreCase(email));
    }

// -------------------------- INSTANCE METHODS --------------------------

    /**
     * Will be used by login or register, to provide the token belonging to the user.
     *
     * @param pResponse response to attach the {@code Authorization: Bearer <jwt>} header to.
     * @param pUserID   For sabi it's users email address.
     */
    void addAuthentication(@NotNull HttpServletResponse pResponse, String pUserID) {
        addAuthentication(pResponse, pUserID, false);
    }

    /**
     * Will be used by login or register, to provide the token belonging to the user.
     * Includes the ADMIN role in the JWT claim if {@code isAdmin} is {@code true}.
     *
     * @param pResponse response to attach the {@code Authorization: Bearer <jwt>} header to.
     * @param pUserID   For sabi it's users email address.
     * @param isAdmin   Whether to embed the ADMIN role in the token.
     */
    void addAuthentication(@NotNull HttpServletResponse pResponse, String pUserID, boolean isAdmin) {
        String jsonWebtoken = createAuthorizationTokenFor(pUserID, isAdmin);
        pResponse.addHeader(HttpHeader.AUTH_TOKEN, HttpHeader.TOKEN_PREFIX + jsonWebtoken);
    }

    /**
     * Creates a JWT without any roles (backward-compatible overload).
     */
    public String createAuthorizationTokenFor(String pUserID) {
        return createAuthorizationTokenFor(pUserID, false);
    }

    /**
     * Creates a JWT for the given user. When {@code isAdmin} is {@code true} the claim
     * {@value CLAIM_ROLES} is set to {@code ["ADMIN"]} so that the frontend and backend
     * can derive the admin role from the token rather than from a separate config.
     *
     * @param pUserID For sabi it's users email address.
     * @param isAdmin Whether to embed the ADMIN role in the token.
     * @return the signed JWT (without "Bearer " prefix).
     */
    public String createAuthorizationTokenFor(String pUserID, boolean isAdmin) {
        JwtClaimsSet.Builder claims = JwtClaimsSet.builder()
                .subject(pUserID)
                .issuer(SABI_JWT_ISSUER)
                .expiresAt(Instant.now().plusSeconds(accessTokenMaxValidityPeriodInSecs));

        if (isAdmin) {
            claims.claim(CLAIM_ROLES, List.of("ADMIN"));
        }

        // typ=JWT keeps the header identical to the legacy auth0 tokens.
        JwsHeader.Builder headerBuilder = JwsHeader.with(MacAlgorithm.HS256);
        headerBuilder.type("JWT");
        JwsHeader header = headerBuilder.build();

        // NOTE Spring Security 7: encode() returns a Jwt wrapper, the wire format is its token value.
        return jwtEncoder.encode(JwtEncoderParameters.from(header, claims.build())).getTokenValue();
    }

    /**
     * Decodes and verifies the given token (signature, expiration, issuer).
     * The "Bearer " prefix is accepted and stripped automatically.
     *
     * @param token raw JWT string, with or without "Bearer " prefix.
     * @return the verified token, or {@link Optional#empty()} if the token is missing,
     *         malformed, has an invalid signature, is expired or carries a foreign issuer.
     */
    public Optional<Jwt> decode(String token) {
        String rawToken = stripBearerPrefix(token);
        if (rawToken == null || rawToken.isBlank()) {
            return Optional.empty();
        }
        try {
            return Optional.of(jwtDecoder.decode(rawToken));
        } catch (Exception e) {
            log.error("Error parsing JWT token", e);
            return Optional.empty();
        }
    }

    /**
     * provides the user encoded with the token
     *
     * @param token JWT string, with or without "Bearer " prefix.
     * @return users identified by his email or null in case the token was not valid.
     */
    public String extractUserFromToken(String token) {
        return decode(token).map(Jwt::getSubject).orElse(null);
    }

    /**
     * Returns {@code true} if the given JWT contains the ADMIN role in the {@value CLAIM_ROLES} claim.
     *
     * @param token raw JWT string (with or without "Bearer " prefix).
     * @return {@code true} if the token is valid and contains the ADMIN role.
     */
    public boolean extractAdminFromToken(String token) {
        return decode(token).map(TokenAuthenticationService::hasAdminRole).orElse(false);
    }

    /**
     * Checks the roles claim of an already verified token for the ADMIN role.
     */
    static boolean hasAdminRole(Jwt jwt) {
        Object rolesClaim = jwt.getClaim(CLAIM_ROLES);
        if (rolesClaim instanceof List<?> roles) {
            return roles.stream().anyMatch(role -> "ADMIN".equals(String.valueOf(role)));
        }
        return false;
    }

    /**
     * Strips the "Bearer " prefix if present (tokens without a prefix are also valid).
     */
    private static String stripBearerPrefix(String token) {
        if (token == null) {
            return null;
        }
        if (token.startsWith(HttpHeader.TOKEN_PREFIX)) {
            return token.substring(HttpHeader.TOKEN_PREFIX.length());
        }
        return token;
    }
}
