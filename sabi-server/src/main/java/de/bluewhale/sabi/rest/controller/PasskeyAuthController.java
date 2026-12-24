/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.rest.controller;

import de.bluewhale.sabi.exception.AuthMessageCodes;
import de.bluewhale.sabi.exception.BusinessException;
import de.bluewhale.sabi.model.PasskeyAssertionOptionsTo;
import de.bluewhale.sabi.model.PasskeyCreateOptionsTo;
import de.bluewhale.sabi.model.PasskeyLoginResponseTo;
import de.bluewhale.sabi.model.PasskeyLoginVerifyRequestTo;
import de.bluewhale.sabi.model.PasskeyRegisterOptionsRequestTo;
import de.bluewhale.sabi.model.PasskeyLoginOptionsRequestTo;
import de.bluewhale.sabi.model.PasskeyRegisterVerifyRequestTo;
import de.bluewhale.sabi.model.PasskeyStatusTo;
import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.repositories.UserRepository;
import de.bluewhale.sabi.security.TokenAuthenticationService;
import de.bluewhale.sabi.services.PasskeyService;
import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.responses.ApiResponse;
import io.swagger.v3.oas.annotations.responses.ApiResponses;
import io.swagger.v3.oas.annotations.tags.Tag;
import jakarta.validation.Valid;
import lombok.extern.slf4j.Slf4j;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.*;

import java.security.Principal;
import java.util.Map;

/**
 * REST controller for the passkey (WebAuthn) endpoints.
 * Passkey is an ADDITIONAL authentication method next to password and Google OIDC.
 *
 * <p>Public endpoints (login flow, no JWT required):
 * <ul>
 *   <li>POST /api/auth/passkey/login/options — assertion options (user identity optional;
 *       email-less logins are resolved from the credential id in the verify step)</li>
 *   <li>POST /api/auth/passkey/login/verify — verifies the assertion, issues a Sabi JWT</li>
 * </ul>
 *
 * <p>Authenticated endpoints (profile management, user resolved from the JWT principal):
 * <ul>
 *   <li>GET    /api/auth/passkey/status — whether the user has a passkey</li>
 *   <li>POST   /api/auth/passkey/register/options — creation options</li>
 *   <li>POST   /api/auth/passkey/register/verify — stores the attested credential</li>
 *   <li>DELETE /api/auth/passkey/credential — removes the user's passkey</li>
 * </ul>
 *
 * @author Stefan Schubert
 */
@RestController
@RequestMapping(value = "api/auth/passkey")
@Tag(name = "Passkey Authentication", description = "WebAuthn passkey endpoints (additional login method)")
@Slf4j
public class PasskeyAuthController {

    @Autowired
    private PasskeyService passkeyService;

    @Autowired
    private UserRepository userRepository;

    /** Issues the Sabi JWT after successful passkey authentication. */
    @Autowired
    private TokenAuthenticationService tokenAuthService;

    /** Comma-separated list of admin emails — used to embed the ADMIN role in the issued JWT. */
    @Value("${sabi.admin.users:admin@sabi-project.net}")
    private String adminUsers;

    // ------------------------------------------------------------------ login (public)

    @Operation(summary = "Create WebAuthn assertion options for passkey login")
    @ApiResponses({
            @ApiResponse(responseCode = "200", description = "OK – assertion options returned."),
            @ApiResponse(responseCode = "404", description = "Not found – user has no registered passkey."),
            @ApiResponse(responseCode = "400", description = "Bad request – invalid origin or body.")
    })
    @PostMapping(value = "/login/options", consumes = MediaType.APPLICATION_JSON_VALUE, produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<?> createLoginOptions(@Valid @RequestBody PasskeyLoginOptionsRequestTo request) {
        try {
            return ResponseEntity.ok(passkeyService.createLoginOptions(request.getEmail(), request.getOrigin()));
        } catch (BusinessException e) {
            return errorResponse(e);
        }
    }

    @Operation(summary = "Verify a passkey assertion and issue a Sabi JWT",
            description = "Same response shape as the OIDC login endpoint; the webclient completes the session with the JWT.")
    @ApiResponses({
            @ApiResponse(responseCode = "200", description = "OK – Sabi JWT returned."),
            @ApiResponse(responseCode = "404", description = "Not found – user has no registered passkey."),
            @ApiResponse(responseCode = "410", description = "Gone – challenge expired, retry from the options step."),
            @ApiResponse(responseCode = "400", description = "Bad request – verification failed.")
    })
    @PostMapping(value = "/login/verify", consumes = MediaType.APPLICATION_JSON_VALUE, produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<?> verifyLogin(@Valid @RequestBody PasskeyLoginVerifyRequestTo request) {
        try {
            UserEntity user = passkeyService.completeLogin(request);

            boolean isAdmin = TokenAuthenticationService.isAdminEmail(user.getEmail(), adminUsers);
            String sabiJwt = tokenAuthService.createAuthorizationTokenFor(user.getEmail(), isAdmin);

            PasskeyLoginResponseTo response = new PasskeyLoginResponseTo();
            response.setToken(sabiJwt);
            response.setEmail(user.getEmail());
            response.setUsername(user.getUsername());

            return ResponseEntity.ok(response);
        } catch (BusinessException e) {
            return errorResponse(e);
        }
    }

    // ------------------------------------------------------------------ profile (authenticated)

    @Operation(summary = "Whether the authenticated user has a registered passkey")
    @GetMapping(value = "/status", produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<?> status(Principal principal) {
        try {
            UserEntity user = requireUser(principal);
            PasskeyStatusTo to = new PasskeyStatusTo();
            to.setHasPasskey(passkeyService.hasPasskey(user));
            return ResponseEntity.ok(to);
        } catch (BusinessException e) {
            return errorResponse(e);
        }
    }

    @Operation(summary = "Create WebAuthn creation options for registering a passkey")
    @ApiResponses({
            @ApiResponse(responseCode = "200", description = "OK – creation options returned."),
            @ApiResponse(responseCode = "409", description = "Conflict – a passkey is already registered.")
    })
    @PostMapping(value = "/register/options", consumes = MediaType.APPLICATION_JSON_VALUE, produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<?> createRegisterOptions(@Valid @RequestBody PasskeyRegisterOptionsRequestTo request,
                                                   Principal principal) {
        try {
            UserEntity user = requireUser(principal);
            return ResponseEntity.ok(passkeyService.createRegisterOptions(user, request.getOrigin()));
        } catch (BusinessException e) {
            return errorResponse(e);
        }
    }

    @Operation(summary = "Verify the registration attestation and store the credential")
    @ApiResponses({
            @ApiResponse(responseCode = "204", description = "No content – passkey registered."),
            @ApiResponse(responseCode = "410", description = "Gone – challenge expired, retry from the options step."),
            @ApiResponse(responseCode = "400", description = "Bad request – verification failed.")
    })
    @PostMapping(value = "/register/verify", consumes = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<?> verifyRegistration(@Valid @RequestBody PasskeyRegisterVerifyRequestTo request,
                                                Principal principal) {
        try {
            UserEntity user = requireUser(principal);
            passkeyService.completeRegistration(user, request);
            return ResponseEntity.noContent().build();
        } catch (BusinessException e) {
            return errorResponse(e);
        }
    }

    @Operation(summary = "Remove the authenticated user's passkey")
    @ApiResponses({
            @ApiResponse(responseCode = "204", description = "No content – passkey removed."),
            @ApiResponse(responseCode = "404", description = "Not found – no passkey registered.")
    })
    @DeleteMapping(value = "/credential")
    public ResponseEntity<?> removeCredential(Principal principal) {
        try {
            UserEntity user = requireUser(principal);
            passkeyService.removePasskey(user);
            return ResponseEntity.noContent().build();
        } catch (BusinessException e) {
            return errorResponse(e);
        }
    }

    // ------------------------------------------------------------------ helpers

    /** Resolves the authenticated user from the JWT principal (email). */
    private UserEntity requireUser(Principal principal) throws BusinessException {
        UserEntity user = userRepository.getByEmail(principal.getName());
        if (user == null) {
            log.warn("PASSKEY_UNKNOWN_PRINCIPAL");
            throw BusinessException.with(AuthMessageCodes.PASSKEY_VERIFICATION_FAILED);
        }
        return user;
    }

    /** Maps the passkey BusinessExceptions to their HTTP status and error code. */
    private ResponseEntity<?> errorResponse(BusinessException e) {
        de.bluewhale.sabi.exception.MessageCode code = (e.getMessages().isEmpty())
                ? AuthMessageCodes.PASSKEY_VERIFICATION_FAILED
                : e.getMessages().get(0).getCode();

        HttpStatus status;
        if (code == AuthMessageCodes.PASSKEY_NOT_REGISTERED) {
            status = HttpStatus.NOT_FOUND;
        } else if (code == AuthMessageCodes.PASSKEY_ALREADY_EXISTS) {
            status = HttpStatus.CONFLICT;
        } else if (code == AuthMessageCodes.PASSKEY_CHALLENGE_EXPIRED) {
            status = HttpStatus.GONE;
        } else {
            status = HttpStatus.BAD_REQUEST;
        }

        return ResponseEntity.status(status).body(Map.of("error", String.valueOf(code)));
    }

}
