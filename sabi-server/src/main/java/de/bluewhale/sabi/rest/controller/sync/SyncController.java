/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.rest.controller.sync;

import de.bluewhale.sabi.model.sync.SyncAckRequestTo;
import de.bluewhale.sabi.model.sync.SyncAckResponseTo;
import de.bluewhale.sabi.model.sync.SyncChangesResponseTo;
import de.bluewhale.sabi.model.sync.SyncMergeCandidatesRequestTo;
import de.bluewhale.sabi.model.sync.SyncMergeCandidatesResponseTo;
import de.bluewhale.sabi.model.sync.SyncMergeResolveRequestTo;
import de.bluewhale.sabi.model.sync.SyncMergeResolveResponseTo;
import de.bluewhale.sabi.model.sync.SyncPushRequestTo;
import de.bluewhale.sabi.model.sync.SyncPushResponseTo;
import de.bluewhale.sabi.model.sync.SyncReferenceResponseTo;
import de.bluewhale.sabi.model.sync.SyncSessionRequestTo;
import de.bluewhale.sabi.model.sync.SyncSessionResponseTo;
import de.bluewhale.sabi.model.sync.SyncStatusResponseTo;
import de.bluewhale.sabi.services.sync.ChangePullService;
import de.bluewhale.sabi.services.sync.MergeService;
import de.bluewhale.sabi.services.sync.PushService;
import de.bluewhale.sabi.services.sync.ReferenceService;
import de.bluewhale.sabi.services.sync.SyncAckService;
import de.bluewhale.sabi.services.sync.SyncApiException;
import de.bluewhale.sabi.services.sync.SyncSessionService;
import de.bluewhale.sabi.services.sync.SyncStatusService;
import io.swagger.v3.oas.annotations.Operation;
import jakarta.validation.Valid;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.http.ProblemDetail;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

import java.security.Principal;

/**
 * Versioned sync REST API (spec 008-native-ios-client, contracts/sync-api.md).
 * Born versioned under {@code /api/v1/sync} — no legacy alias exists (FR-041).
 *
 * <p>Security (FR-049): the acting user is always the JWT principal — a user id in any
 * request body is never honored. Missing/invalid tokens are rejected by the existing
 * {@code JWTAuthorizationFilter} + security chain before reaching this controller.
 * Errors are problem JSON ({@code application/problem+json}) with a machine-readable
 * {@code code} and PII-free {@code detail} (FR-051).
 */
@RestController
@RequestMapping("/api/v1/sync")
public class SyncController {

    private final SyncSessionService syncSessionService;

    private final ChangePullService changePullService;

    private final ReferenceService referenceService;

    private final PushService pushService;

    private final SyncStatusService syncStatusService;

    private final SyncAckService syncAckService;

    private final MergeService mergeService;

    public SyncController(SyncSessionService syncSessionService,
                          ChangePullService changePullService,
                          ReferenceService referenceService,
                          PushService pushService,
                          SyncStatusService syncStatusService,
                          SyncAckService syncAckService,
                          MergeService mergeService) {
        this.syncSessionService = syncSessionService;
        this.changePullService = changePullService;
        this.referenceService = referenceService;
        this.pushService = pushService;
        this.syncStatusService = syncStatusService;
        this.syncAckService = syncAckService;
        this.mergeService = mergeService;
    }

    /**
     * Starts/negotiates a sync session (contracts/sync-api.md): picks the highest mutually
     * supported protocol version and returns per-category server cursors + backlog.
     * No idempotency key required — the operation is a negotiation with an idempotent
     * device-link upsert (re-POSTing yields the same result).
     */
    @Operation(summary = "Start/negotiate a sync session (protocol version + per-category cursors and backlog)")
    @PostMapping(value = "/session", consumes = MediaType.APPLICATION_JSON_VALUE, produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<?> startSession(@Valid @RequestBody SyncSessionRequestTo request, Principal principal) {
        try {
            if (principal == null || principal.getName() == null) {
                // Unreachable while the security chain requires authentication for /api/**,
                // but keep the contract's 401 behavior explicit and PII-free.
                throw new SyncApiException(HttpStatus.UNAUTHORIZED, "SYNC_UNAUTHORIZED",
                        "Authentication required");
            }
            SyncSessionResponseTo response = syncSessionService.startSession(principal.getName(), request);
            return ResponseEntity.ok(response);
        } catch (SyncApiException e) {
            return problemResponse(e);
        }
    }

    /**
     * Pulls remote changes for one category since a cursor (contracts/sync-api.md, FR-028).
     * One category per request; the client loops categories and pages until {@code complete}.
     * The pull is idempotent — re-pulling a range yields the same changes.
     */
    @Operation(summary = "Pull remote changes for one category since a cursor (paginated, idempotent)")
    @GetMapping(value = "/changes", produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<?> pullChanges(@RequestParam String category,
                                         @RequestParam(defaultValue = "0") long cursor,
                                         @RequestParam(required = false) Integer limit,
                                         Principal principal) {
        try {
            if (principal == null || principal.getName() == null) {
                // Unreachable while the security chain requires authentication for /api/**,
                // but keep the contract's 401 behavior explicit and PII-free.
                throw new SyncApiException(HttpStatus.UNAUTHORIZED, "SYNC_UNAUTHORIZED",
                        "Authentication required");
            }
            SyncChangesResponseTo response = changePullService.pullChanges(
                    principal.getName(), category, cursor, limit);
            return ResponseEntity.ok(response);
        } catch (SyncApiException e) {
            return problemResponse(e);
        }
    }

    /**
     * Pushes local changes (contracts/sync-api.md, FR-019/FR-027/FR-029): up to 200 outbox
     * entries per request. The server classifies each item as accepted (change applied,
     * revision = max+1), conflict (C2 concurrent modification / C3 delete-vs-edit) or
     * rejected — per-item, in batch order. Idempotent per item via {@code idempotencyKey}:
     * a re-sent item replays the stored result; a key reused with a different payload is
     * rejected (SYNC_IDEMPOTENCY_MISMATCH). The response cursor is the highest change-log
     * sequence emitted by this push (0 when nothing was accepted).
     */
    @Operation(summary = "Push local changes (batch ≤ 200, per-item accepted/conflict/rejected, idempotent)")
    @PostMapping(value = "/push", consumes = MediaType.APPLICATION_JSON_VALUE, produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<?> push(@Valid @RequestBody SyncPushRequestTo request, Principal principal) {
        try {
            if (principal == null || principal.getName() == null) {
                // Unreachable while the security chain requires authentication for /api/**,
                // but keep the contract's 401 behavior explicit and PII-free.
                throw new SyncApiException(HttpStatus.UNAUTHORIZED, "SYNC_UNAUTHORIZED",
                        "Authentication required");
            }
            SyncPushResponseTo response = pushService.push(principal.getName(), request);
            return ResponseEntity.ok(response);
        } catch (SyncApiException e) {
            return problemResponse(e);
        }
    }

    /**
     * Reports the server-side sync facts for the status surface (contracts/sync-api.md,
     * FR-038/FR-039): last successful sync, remote pending per category (beyond the MIN
     * ack cursor across ALL of the user's devices) and the negotiated protocol version.
     * Reachability is a SEPARATE client-side fact (FR-039) — this endpoint reports
     * server state only. {@code openConflicts} is client-reported (data-model.md: no
     * server-side conflict table) and echoed back. No idempotency key — read-only.
     */
    @Operation(summary = "Report sync status for the status surface (server-side facts, FR-038/FR-039)")
    @GetMapping(value = "/status", produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<?> status(@RequestParam(defaultValue = "0") long openConflicts, Principal principal) {
        try {
            if (principal == null || principal.getName() == null) {
                // Unreachable while the security chain requires authentication for /api/**,
                // but keep the contract's 401 behavior explicit and PII-free.
                throw new SyncApiException(HttpStatus.UNAUTHORIZED, "SYNC_UNAUTHORIZED",
                        "Authentication required");
            }
            SyncStatusResponseTo response = syncStatusService.status(principal.getName(), openConflicts);
            return ResponseEntity.ok(response);
        } catch (SyncApiException e) {
            return problemResponse(e);
        }
    }

    /**
     * Acknowledges downloaded changes (contracts/sync-api.md, R6): advances the
     * server-side knowledge of this device's pull position per category. The cursor is
     * forward-only (GREATEST(existing, new)) — a stale or re-sent ack is an idempotent
     * no-op, so no idempotency key is required. Drives change-log pruning and the
     * tombstone ack-gated purge. The device must be linked to the JWT user (403
     * {@code SYNC_UNKNOWN_DEVICE} otherwise).
     */
    @Operation(summary = "Acknowledge downloaded changes (forward-only per-category cursors, R6)")
    @PostMapping(value = "/ack", consumes = MediaType.APPLICATION_JSON_VALUE, produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<?> ack(@Valid @RequestBody SyncAckRequestTo request, Principal principal) {
        try {
            if (principal == null || principal.getName() == null) {
                // Unreachable while the security chain requires authentication for /api/**,
                // but keep the contract's 401 behavior explicit and PII-free.
                throw new SyncApiException(HttpStatus.UNAUTHORIZED, "SYNC_UNAUTHORIZED",
                        "Authentication required");
            }
            SyncAckResponseTo response = syncAckService.ack(principal.getName(), request);
            return ResponseEntity.ok(response);
        } catch (SyncApiException e) {
            return problemResponse(e);
        }
    }

    /**
     * Detects suspected duplicates for the account-linking merge review (contracts/sync-api.md,
     * US4): groups the user's live entities by deterministic similarity keys and returns both
     * versions per pair. Detection only — the server never merges automatically (FR-035).
     * The device must be linked to the JWT user (403 {@code SYNC_UNKNOWN_DEVICE}).
     */
    @Operation(summary = "Detect suspected duplicates for the account-linking merge review (US4)")
    @PostMapping(value = "/merge/candidates", consumes = MediaType.APPLICATION_JSON_VALUE, produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<?> mergeCandidates(@Valid @RequestBody SyncMergeCandidatesRequestTo request, Principal principal) {
        try {
            if (principal == null || principal.getName() == null) {
                // Unreachable while the security chain requires authentication for /api/**,
                // but keep the contract's 401 behavior explicit and PII-free.
                throw new SyncApiException(HttpStatus.UNAUTHORIZED, "SYNC_UNAUTHORIZED",
                        "Authentication required");
            }
            SyncMergeCandidatesResponseTo response = mergeService.candidates(principal.getName(), request);
            return ResponseEntity.ok(response);
        } catch (SyncApiException e) {
            return problemResponse(e);
        }
    }

    /**
     * Applies the user's merge decisions (contracts/sync-api.md, US4): keep_local /
     * keep_remote tombstone the losing copy, keep_both keeps both (C1), merge_fields
     * merges into the LOCAL uuid (one stable identity on both clients). Per-resolution
     * {@code applied} flag; the response carries the remaining open conflicts. A
     * cancelled review sends no request — the link stays pending_merge/cancelled locally.
     */
    @Operation(summary = "Apply the user's merge decisions (US4, one stable identity per resolved pair)")
    @PostMapping(value = "/merge/resolve", consumes = MediaType.APPLICATION_JSON_VALUE, produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<?> mergeResolve(@Valid @RequestBody SyncMergeResolveRequestTo request, Principal principal) {
        try {
            if (principal == null || principal.getName() == null) {
                // Unreachable while the security chain requires authentication for /api/**,
                // but keep the contract's 401 behavior explicit and PII-free.
                throw new SyncApiException(HttpStatus.UNAUTHORIZED, "SYNC_UNAUTHORIZED",
                        "Authentication required");
            }
            SyncMergeResolveResponseTo response = mergeService.resolve(principal.getName(), request);
            return ResponseEntity.ok(response);
        } catch (SyncApiException e) {
            return problemResponse(e);
        }
    }

    /**
     * Refreshes one kind of reference data (contracts/sync-api.md, FR-009): units,
     * parameters or community catalogues strictly newer than {@code sinceRevision}.
     * Read-only and single page ({@code complete} always true) — no outbox, no cursors.
     * Reference data is global; the JWT only authenticates the request (FR-049).
     */
    @Operation(summary = "Refresh reference data (unit/parameter/catalogue_*) since a revision (FR-009)")
    @GetMapping(value = "/reference", produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<?> refreshReference(@RequestParam(required = false) String kind,
                                              @RequestParam(defaultValue = "0") long sinceRevision,
                                              Principal principal) {
        try {
            if (principal == null || principal.getName() == null) {
                // Unreachable while the security chain requires authentication for /api/**,
                // but keep the contract's 401 behavior explicit and PII-free.
                throw new SyncApiException(HttpStatus.UNAUTHORIZED, "SYNC_UNAUTHORIZED",
                        "Authentication required");
            }
            SyncReferenceResponseTo response = referenceService.reference(kind, sinceRevision);
            return ResponseEntity.ok(response);
        } catch (SyncApiException e) {
            return problemResponse(e);
        }
    }

    /** Translates a {@link SyncApiException} to problem JSON (status, code, detail). */
    private ResponseEntity<ProblemDetail> problemResponse(SyncApiException e) {
        ProblemDetail problem = ProblemDetail.forStatusAndDetail(e.getStatus(), e.getDetail());
        problem.setTitle(e.getStatus().getReasonPhrase());
        problem.setProperty("code", e.getCode());
        return ResponseEntity.status(e.getStatus())
                .contentType(MediaType.APPLICATION_PROBLEM_JSON)
                .body(problem);
    }

}
