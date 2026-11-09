# Contract: Versioned Sync REST API (`/api/v1/sync/…`)

**Status**: proposed contract for the dedicated synchronization service (FR-024), born versioned inside `sabi-server` (R11). Wire message details: [sync-protocol.md](./sync-protocol.md).

## General rules

| Rule | Value |
|---|---|
| Base path | `/api/v1/sync` (UUID-based; no legacy alias needed — FR-041) |
| Auth | `Authorization: Bearer <jwt>` on every endpoint (existing `JWTAuthorizationFilter`); the acting user is **always** resolved from the JWT — a user ID in any request body is rejected (FR-049) |
| Transport | TLS only (FR-050); JSON (`application/json`) request/response bodies |
| Protocol version header | `X-Sabi-Sync-Version: <major.minor>` — sent by the client on every request; negotiated at session start (sync-protocol.md §Version negotiation, FR-032) |
| Idempotency | `X-Sabi-Idempotency-Key: <uuid>` on every `POST` that mutates state (FR-029); re-sent keys return the stored result |
| Pagination | `cursor` + `limit` (server returns `nextCursor`; `limit` default 500, max 2000 — dimensioned for the 50k-measurement ceiling) |
| Errors | Standard problem JSON (`application/problem+json`): `status`, `code` (machine-readable, e.g. `SYNC_VERSION_MISMATCH`, `CONFLICT_DETECTED`), `detail` (human-readable, no PII — FR-051) |
| Observability | Every operation emits `sabi_sync_*` Micrometer metrics (duration, outcome, backlog per category) — FR-057 |

## Endpoints

### `POST /api/v1/sync/session` — start/negotiate a sync session

Negotiates the protocol version and returns the server's view of the client's state.

- **Request**: `{ "deviceId": "<uuid>", "supportedProtocolVersions": ["1.0", "1.1"] }`
- **Response 200**:
  ```json
  {
    "negotiatedProtocolVersion": "1.0",
    "serverTime": "2026-11-07T12:00:00Z",
    "categories": [
      { "category": "measurement", "serverCursor": 48211, "pendingRemoteChanges": 37 },
      { "category": "tank",        "serverCursor": 12,    "pendingRemoteChanges": 0 }
    ],
    "backlogPerCategory": { "measurement": 37, "tank": 0 }
  }`
  ```
- **Response 426** (`SYNC_VERSION_MISMATCH`): no common protocol version → client must show "app update required" (spec edge case: graceful degradation, no data corruption).
- **Response 401**: missing/invalid token.

### `GET /api/v1/sync/changes` — pull remote changes since a cursor

Incremental download (FR-028). One category per request; the client loops categories and pages.

- **Query**: `category` (required), `cursor` (last acknowledged, default 0), `limit`
- **Response 200**:
  ```json
  {
    "category": "measurement",
    "changes": [
      { "seq": 48212, "op": "create", "entityUuid": "0192f…", "revision": 3,
        "payload": { "…": "entity document per sync-protocol.md" } },
      { "seq": 48213, "op": "delete", "entityUuid": "0192e…", "revision": 7,
        "tombstone": { "deletedAt": "2026-11-07T11:58:00Z", "retentionDays": 180 } }
    ],
    "nextCursor": 48213,
    "complete": false
  }`
  ```
- `op ∈ {create, update, delete}`; `delete` carries a tombstone, never a payload (FR-027).
- Changes are returned in ascending `seq` order; a pull is idempotent (re-pulling a range yields the same changes).

### `POST /api/v1/sync/push` — push local changes (batch)

Uploads outbox entries; per-item acknowledgement (FR-021/FR-030).

- **Request**:
  ```json
  {
    "deviceId": "<uuid>",
    "batch": [
      { "idempotencyKey": "<uuid>", "category": "measurement", "op": "create",
        "entityUuid": "<uuid>", "baseRevision": 0, "localRevision": 1,
        "payload": { "…": "entity document" } },
      { "idempotencyKey": "<uuid>", "category": "tank", "op": "delete",
        "entityUuid": "<uuid>", "baseRevision": 4, "localRevision": 5 }
    ]
  }`
  ```
- **Response 200** (per-item status — partial failure is a normal outcome, not an HTTP error):
  ```json
  {
    "results": [
      { "idempotencyKey": "…", "status": "accepted", "serverRevision": 1, "seq": 48220 },
      { "idempotencyKey": "…", "status": "conflict",
        "conflict": { "class": "C2", "serverRevision": 6, "serverPayload": { "…": "…" } } },
      { "idempotencyKey": "…", "status": "rejected", "code": "VALIDATION_FAILED",
        "detail": "value out of range for parameter" }
    ],
    "cursor": 48220
  }`
  ```
- `status ∈ {accepted, conflict, rejected}`:
  - `accepted` → server applied; client marks outbox `acked`, advances local cursor.
  - `conflict` → revision mismatch (C2) or delete-vs-edit (C3); the response carries the server's current version for the client's conflict store (FR-035/FR-036). The change stays in the outbox.
  - `rejected` → validation failure; stays in the outbox with the error, surfaced to the user (FR-038).
- **Idempotency**: a repeated `idempotencyKey` returns the stored `results` without re-applying (FR-019).
- **Batch size**: ≤ 200 items per request (larger outbox → multiple requests; keeps partial-failure blast radius small and ARM-friendly).

### `POST /api/v1/sync/ack` — acknowledge downloaded changes

Advances the server-side knowledge of this device's pull position (enables change-log pruning and tombstone ack-gated purge, R6).

- **Request**: `{ "deviceId": "<uuid>", "categories": { "measurement": 48213, "tank": 12 } }`
- **Response 200**: `{ "acknowledged": true }`

### `GET /api/v1/sync/status` — sync status for the status surface (FR-038/FR-039)

- **Response 200**:
  ```json
  {
    "lastSuccessfulSync": "2026-11-07T11:45:00Z",
    "remotePendingPerCategory": { "measurement": 37 },
    "openConflicts": 2,
    "protocolVersion": "1.0"
  }`
  ```
- Reachability is a **separate** client-side fact (FR-039) — this endpoint reports server-side state only.

### `POST /api/v1/sync/merge` — account-linking merge operations (US4)

Used when a local-first user links an account with existing server data.

- `POST /api/v1/sync/merge/candidates` — `{ "deviceId": "<uuid>" }` → returns suspected duplicates: entities on the server that match local candidates by deterministic keys (e.g. same species + tank name, identical measurement fingerprints). **Detection only — the server never merges automatically** (FR-034: additive; FR-035: user decides).
  ```json
  { "candidates": [
      { "localEntityUuid": "…", "serverEntityUuid": "…", "entityType": "fish_stock",
        "similarity": "species+tankName", "localSnapshot": { "…": "" }, "serverSnapshot": { "…": "" } } ] }
  ```
- `POST /api/v1/sync/merge/resolve` — user's decisions: `{ "deviceId": "<uuid>", "resolutions": [ { "localEntityUuid": "…", "serverEntityUuid": "…", "decision": "keep_local" | "keep_remote" | "keep_both" | "merge_fields", "fieldMerges": { "notes": "local" } } ] }`
  - `keep_local`/`keep_remote` → the surviving record keeps **one stable UUID on both clients** (US4 AS4); the loser becomes a tombstone.
  - `merge_fields` → field-level merge into the surviving record (US4 AS4).
  - `keep_both` → both records remain, as separate additive entities (C1 semantics).
- **Response 200**: per-resolution outcome + updated counts. A cancelled review sends no request — the link stays `pending_merge`/`cancelled` locally (US4 AS6).

### `GET /api/v1/sync/reference` — reference data refresh (FR-009)

- **Query**: `kind ∈ {unit, parameter, catalogue_fish, catalogue_coral, catalogue_invertebrate}`, `sinceRevision`
- **Response 200**: `{ "entries": [ { "uuid": "…", "serverRevision": 88, "…": "" } ], "complete": true }`
- Read-only; no outbox, no cursors beyond `serverRevision`.

## Versioning & deprecation (FR-042…FR-045)

- The sync service is **born versioned** under `/api/v1/sync/…` — no legacy alias exists for it.
- Existing unversioned CRUD routes (`api/tank`, `api/fish`, …) remain unchanged for the webclient (SC-006); their versioned `/api/v1/…` counterparts are introduced in milestone M6 with the dual-ID alias layer (R3/R12).
- Deprecated routes carry `Deprecation: true` and `Sunset: <date>` headers; removal only after the documented sunset period (FR-043).
- OpenAPI: one document per active version (`/v3/api-docs/v1/sync`, `/v3/api-docs/v1`) plus a root index (FR-044, constitution III).
- Additive changes stay within v1; breaking changes create `/api/v2/…` (FR-045).

## Security properties (testable, A9 §8)

1. Cross-user access: a valid JWT for user A requesting user B's changes → **403** (user resolved from JWT, not payload).
2. Missing/invalid token → 401; request without `Authorization` never reaches the service logic.
3. No PII in responses or logs (emails/usernames never appear; `user_id` only, FR-051).
4. TLS enforced at the deployment layer; plaintext HTTP is not served in production.

### Implementation notes (M0, verified 2026-11-09)

- **Enforcement**: `/api/v1/sync/**` is covered by the existing `anyRequest().authenticated()` chain in
  `WebSecurityConfig` — no sync-specific security config exists or is needed. The existing
  `JWTAuthorizationFilter` handles the token: a **missing** (or non-`Bearer`) token passes through
  unauthenticated and is rejected by the authorization filter with **403** (the server-wide
  convention for all existing endpoints — property 2's "401" is the contract-level simplification);
  an **invalid** `Bearer` token is rejected by the filter itself with **401**.
- **Ownership (FR-049)**: the service resolves the acting user from the JWT principal
  (`principal.getName()` = email) via `UserRepository.getByEmail` and filters **every** query by
  the resolved user id. No sync request body carries a user id, so cross-user access is structurally
  impossible; a JWT that does not resolve to an existing user (deleted account, stale token) is
  rejected with **403** `SYNC_UNKNOWN_USER`. Verified by `SyncSessionServiceTest` (cross-user
  isolation + unknown-user cases).
- **PII (FR-051)**: sync service logs carry `user_id=` and the client-generated `device_id` only —
  never emails or names, at any level. Metric names/tags are low-cardinality (outcome, problem
  code, category) and PII-free.
