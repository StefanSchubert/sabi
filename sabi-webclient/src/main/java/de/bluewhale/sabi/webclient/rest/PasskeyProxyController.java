/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.webclient.rest;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import de.bluewhale.sabi.exception.AuthMessageCodes;
import de.bluewhale.sabi.model.PasskeyLoginOptionsRequestTo;
import de.bluewhale.sabi.model.PasskeyLoginResponseTo;
import de.bluewhale.sabi.model.PasskeyLoginVerifyRequestTo;
import de.bluewhale.sabi.model.PasskeyRegisterOptionsRequestTo;
import de.bluewhale.sabi.model.PasskeyRegisterVerifyRequestTo;
import de.bluewhale.sabi.webclient.CDIBeans.UserSession;
import de.bluewhale.sabi.webclient.utils.JwtDecoder;
import de.bluewhale.sabi.webclient.utils.RestHelper;
import jakarta.inject.Inject;
import lombok.extern.slf4j.Slf4j;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.context.MessageSource;
import org.springframework.context.i18n.LocaleContextHolder;
import org.springframework.http.HttpEntity;
import org.springframework.http.HttpHeaders;
import org.springframework.http.HttpMethod;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.security.authentication.UsernamePasswordAuthenticationToken;
import org.springframework.security.core.context.SecurityContext;
import org.springframework.security.core.context.SecurityContextHolder;
import org.springframework.security.web.context.HttpSessionSecurityContextRepository;
import org.springframework.security.web.context.SecurityContextRepository;
import org.springframework.web.bind.annotation.DeleteMapping;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;
import org.springframework.web.client.HttpStatusCodeException;
import org.springframework.web.client.RestTemplate;

import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import java.util.Collections;
import java.util.HashMap;
import java.util.Locale;
import java.util.Map;

/**
 * REST proxy between the browser's WebAuthn JavaScript and the sabi-backend
 * passkey endpoints ({@code /api/auth/passkey/**}).
 *
 * <p>The browser never talks to the backend directly: it calls this webclient,
 * which forwards the request and — for a successful passkey login — completes
 * the webclient session exactly like {@code SabiOidcSuccessHandler} does for OIDC:
 * the Sabi JWT is stored in the {@link UserSession} and an authenticated
 * {@link SecurityContext} is persisted to the HTTP session.
 *
 * <p>Security config: {@code /webclient/passkey/login/**} is public (login happens
 * before authentication); everything else requires an authenticated webclient session.
 * The backend itself re-checks ownership via the forwarded JWT for all profile endpoints.
 *
 * @author Stefan Schubert
 */
@RestController
@RequestMapping("/webclient/passkey")
@Slf4j
public class PasskeyProxyController {

    @Value("${sabi.backend.url}")
    private String sabiBackendUrl;

    @Inject
    UserSession userSession;

    @Autowired
    private MessageSource messageSource;

    private final RestTemplate restTemplate = new RestTemplate();
    private final ObjectMapper objectMapper = new ObjectMapper();
    /** Same default repository Spring Security uses for the session-based security context. */
    private final SecurityContextRepository securityContextRepository = new HttpSessionSecurityContextRepository();

    // ------------------------------------------------------------------ login (public)

    /**
     * Proxies the assertion-options request. Public — the user is not logged in yet.
     * The email/username from the login form is optional: an empty value triggers the
     * email-less flow, where the backend resolves the account from the credential id.
     */
    @PostMapping(value = "/login/options", consumes = MediaType.APPLICATION_JSON_VALUE,
            produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<String> loginOptions(@RequestBody PasskeyLoginOptionsRequestTo request) {
        String uri = sabiBackendUrl + "/api/auth/passkey/login/options";
        try {
            HttpHeaders headers = RestHelper.buildHttpHeader();
            ResponseEntity<String> backend = restTemplate.exchange(
                    uri, HttpMethod.POST, new HttpEntity<>(request, headers), String.class);
            return jsonPassthrough(backend);
        } catch (HttpStatusCodeException e) {
            log.warn("PASSKEY_PROXY_LOGIN_OPTIONS failed: {} {}", e.getStatusCode(), e.getResponseBodyAsString());
            return errorResponse(e);
        } catch (Exception e) {
            log.error("PASSKEY_PROXY_LOGIN_OPTIONS backend call failed: {}", e.getMessage(), e);
            return genericErrorResponse();
        }
    }

    /**
     * Proxies the assertion verification. On success completes the webclient session
     * (Sabi JWT in {@link UserSession} + authenticated security context) — same pattern
     * as the OIDC success handler. The browser then navigates to the user portal.
     */
    @PostMapping(value = "/login/verify", consumes = MediaType.APPLICATION_JSON_VALUE,
            produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<String> loginVerify(@RequestBody PasskeyLoginVerifyRequestTo request,
                                              HttpServletRequest httpRequest,
                                              HttpServletResponse httpResponse) {
        String uri = sabiBackendUrl + "/api/auth/passkey/login/verify";
        try {
            HttpHeaders headers = RestHelper.buildHttpHeader();
            ResponseEntity<PasskeyLoginResponseTo> backend = restTemplate.exchange(
                    uri, HttpMethod.POST, new HttpEntity<>(request, headers), PasskeyLoginResponseTo.class);

            if (backend.getStatusCode().is2xxSuccessful() && backend.getBody() != null) {
                PasskeyLoginResponseTo body = backend.getBody();
                completeSession(body, httpRequest, httpResponse);
                Map<String, Object> result = new HashMap<>();
                result.put("success", true);
                return jsonResponse(result);
            }
            log.warn("PASSKEY_PROXY_LOGIN_VERIFY backend returned non-2xx: {}", backend.getStatusCode());
            return genericErrorResponse();
        } catch (HttpStatusCodeException e) {
            log.warn("PASSKEY_PROXY_LOGIN_VERIFY rejected: {} {}", e.getStatusCode(), e.getResponseBodyAsString());
            return errorResponse(e);
        } catch (Exception e) {
            log.error("PASSKEY_PROXY_LOGIN_VERIFY backend call failed: {}", e.getMessage(), e);
            return genericErrorResponse();
        }
    }

    // ------------------------------------------------------------------ profile (authenticated)

    /** Whether the current user has a registered passkey. */
    @GetMapping(value = "/status", produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<String> status() {
        String uri = sabiBackendUrl + "/api/auth/passkey/status";
        try {
            HttpHeaders headers = RestHelper.prepareAuthedHttpHeader(userSession.getSabiBackendToken());
            ResponseEntity<String> backend = restTemplate.exchange(
                    uri, HttpMethod.GET, new HttpEntity<>(headers), String.class);
            return jsonPassthrough(backend);
        } catch (Exception e) {
            log.error("PASSKEY_PROXY_STATUS backend call failed: {}", e.getMessage(), e);
            return genericErrorResponse();
        }
    }

    /** Creation options for registering a new passkey. */
    @PostMapping(value = "/register/options", consumes = MediaType.APPLICATION_JSON_VALUE,
            produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<String> registerOptions(@RequestBody PasskeyRegisterOptionsRequestTo request) {
        String uri = sabiBackendUrl + "/api/auth/passkey/register/options";
        try {
            HttpHeaders headers = RestHelper.prepareAuthedHttpHeader(userSession.getSabiBackendToken());
            ResponseEntity<String> backend = restTemplate.exchange(
                    uri, HttpMethod.POST, new HttpEntity<>(request, headers), String.class);
            return jsonPassthrough(backend);
        } catch (HttpStatusCodeException e) {
            log.warn("PASSKEY_PROXY_REGISTER_OPTIONS failed: {} {}", e.getStatusCode(), e.getResponseBodyAsString());
            return errorResponse(e);
        } catch (Exception e) {
            log.error("PASSKEY_PROXY_REGISTER_OPTIONS backend call failed: {}", e.getMessage(), e);
            return genericErrorResponse();
        }
    }

    /** Verifies the registration attestation and stores the credential. */
    @PostMapping(value = "/register/verify", consumes = MediaType.APPLICATION_JSON_VALUE,
            produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<String> registerVerify(@RequestBody PasskeyRegisterVerifyRequestTo request) {
        String uri = sabiBackendUrl + "/api/auth/passkey/register/verify";
        try {
            HttpHeaders headers = RestHelper.prepareAuthedHttpHeader(userSession.getSabiBackendToken());
            ResponseEntity<String> backend = restTemplate.exchange(
                    uri, HttpMethod.POST, new HttpEntity<>(request, headers), String.class);
            if (backend.getStatusCode().is2xxSuccessful()) {
                return jsonResponse(Map.of("success", true));
            }
            log.warn("PASSKEY_PROXY_REGISTER_VERIFY backend returned non-2xx: {}", backend.getStatusCode());
            return genericErrorResponse();
        } catch (HttpStatusCodeException e) {
            log.warn("PASSKEY_PROXY_REGISTER_VERIFY rejected: {} {}", e.getStatusCode(), e.getResponseBodyAsString());
            return errorResponse(e);
        } catch (Exception e) {
            log.error("PASSKEY_PROXY_REGISTER_VERIFY backend call failed: {}", e.getMessage(), e);
            return genericErrorResponse();
        }
    }

    /** Removes the current user's passkey. */
    @DeleteMapping(value = "/credential", produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<String> removeCredential() {
        String uri = sabiBackendUrl + "/api/auth/passkey/credential";
        try {
            HttpHeaders headers = RestHelper.prepareAuthedHttpHeader(userSession.getSabiBackendToken());
            ResponseEntity<String> backend = restTemplate.exchange(
                    uri, HttpMethod.DELETE, new HttpEntity<>(headers), String.class);
            if (backend.getStatusCode().is2xxSuccessful()) {
                return jsonResponse(Map.of("success", true));
            }
            log.warn("PASSKEY_PROXY_REMOVE backend returned non-2xx: {}", backend.getStatusCode());
            return genericErrorResponse();
        } catch (HttpStatusCodeException e) {
            log.warn("PASSKEY_PROXY_REMOVE rejected: {} {}", e.getStatusCode(), e.getResponseBodyAsString());
            return errorResponse(e);
        } catch (Exception e) {
            log.error("PASSKEY_PROXY_REMOVE backend call failed: {}", e.getMessage(), e);
            return genericErrorResponse();
        }
    }

    // ------------------------------------------------------------------ helpers

    /**
     * Stores the Sabi JWT in the session and persists an authenticated security context —
     * mirrors what Spring's AbstractAuthenticationProcessingFilter does after a successful
     * password/OIDC login (SabiDoorKeeper / SabiOidcSuccessHandler).
     */
    private void completeSession(PasskeyLoginResponseTo body, HttpServletRequest request, HttpServletResponse response) {
        userSession.setSabiBackendToken("Bearer " + body.getToken());
        userSession.setUserName(body.getUsername());
        userSession.setUserEmail(body.getEmail());
        userSession.setAdminRole(JwtDecoder.hasAdminRole(body.getToken()));

        // The (authenticated) token constructor; empty authority list matches SabiDoorKeeper —
        // the admin role is carried in the UserSession, not in Spring Security authorities.
        UsernamePasswordAuthenticationToken authentication = new UsernamePasswordAuthenticationToken(
                body.getEmail(), null, Collections.emptyList());
        SecurityContext context = SecurityContextHolder.createEmptyContext();
        context.setAuthentication(authentication);
        securityContextRepository.saveContext(context, request, response);
    }

    /** Returns the backend JSON body unchanged (application/json). */
    private ResponseEntity<String> jsonPassthrough(ResponseEntity<String> backend) {
        return ResponseEntity.ok()
                .contentType(MediaType.APPLICATION_JSON)
                .body(backend.getBody());
    }

    private ResponseEntity<String> jsonResponse(Map<String, Object> body) {
        try {
            return ResponseEntity.ok()
                    .contentType(MediaType.APPLICATION_JSON)
                    .body(objectMapper.writeValueAsString(body));
        } catch (Exception e) {
            log.error("PASSKEY_PROXY response serialization failed", e);
            return genericErrorResponse();
        }
    }

    /**
     * Maps the backend error code (JSON body {@code {"error":"CODE"}}) to a localized
     * message from the webclient's i18n bundles.
     */
    private ResponseEntity<String> errorResponse(HttpStatusCodeException e) {
        String code = AuthMessageCodes.PASSKEY_VERIFICATION_FAILED.name();
        try {
            JsonNode node = objectMapper.readTree(e.getResponseBodyAsString());
            if (node != null && node.hasNonNull("error")) {
                code = node.get("error").asText();
            }
        } catch (Exception ignore) {
            // fall through to the default code
        }

        String messageKey = switch (code) {
            case "PASSKEY_NOT_REGISTERED" -> "passkey.error.not_registered";
            case "PASSKEY_ALREADY_EXISTS" -> "passkey.error.already_exists";
            case "PASSKEY_CHALLENGE_EXPIRED" -> "passkey.error.challenge_expired";
            default -> "passkey.error.verification_failed";
        };

        String text = resolveMessage(messageKey);
        HttpStatus status = e.getStatusCode().value() == 401 || e.getStatusCode().value() == 403
                ? HttpStatus.UNAUTHORIZED
                : HttpStatus.BAD_REQUEST;
        return ResponseEntity.status(status)
                .contentType(MediaType.APPLICATION_JSON)
                .body("{\"error\":\"" + escapeJson(text) + "\"}");
    }

    private ResponseEntity<String> genericErrorResponse() {
        String text = resolveMessage("passkey.error.generic");
        return ResponseEntity.status(HttpStatus.BAD_REQUEST)
                .contentType(MediaType.APPLICATION_JSON)
                .body("{\"error\":\"" + escapeJson(text) + "\"}");
    }

    private String resolveMessage(String key) {
        Locale locale = LocaleContextHolder.getLocale();
        try {
            return messageSource.getMessage(key, null, locale);
        } catch (Exception e) {
            log.warn("Missing passkey i18n key: {}", key);
            return "Passkey operation failed.";
        }
    }

    private static String escapeJson(String value) {
        return value.replace("\\", "\\\\").replace("\"", "\\\"");
    }

}
