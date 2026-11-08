# Contract: Sabi Sync Protocol v1.0

**Status**: proposed protocol for the bidirectional synchronization between the iOS client and the sync service. This document defines the **protocol version** — one of three independent versioning axes (REST API version, sync protocol version, domain schema version; issue §5, FR-032).

## 1. Design principles

| Principle | Consequence |
|---|---|
| **UUID identity** (R3) | Every synchronized entity is addressed by a UUIDv7. Offline-created records carry client-generated UUIDs valid from creation — no ID reassignment on upload (FR-025). |
| **Revision-based ordering** (R5) | Per-entity monotonic `revision` counters define order and detect concurrent modification. Wall-clock timestamps are carried for display only and **never** decide conflicts (FR-026/FR-031, clock-skew edge case). |
| **Tombstones** (R6) | Deletions are first-class changes (`op=delete` + tombstone metadata), propagated like any other change (FR-027/FR-018). |
| **Cursor-based incrementality** (R4) | Per-category server change-sequence (`seq`) for pulls; per-category local revision cursors for pushes (FR-028). |
| **Idempotency everywhere** (R4) | Every mutating request carries an idempotency key; re-sends are detected and produce no duplicate effects (FR-019/FR-029). |
| **Per-item acknowledgement** (R4) | Batches are acknowledged item by item; partial failure never loses successful items (FR-021/FR-030). |
| **Platform-neutral** (A10/Q6) | Pure JSON, no client-specific types; a future Android client reuses this contract unchanged. |

## 2. Version negotiation (FR-032)

- The client sends `supportedProtocolVersions` in `POST /sync/session` and the `X-Sabi-Sync-Version` header on all subsequent requests.
- The server selects the highest mutually supported version and returns it (`negotiatedProtocolVersion`). All further requests must use it.
- **No common version** → HTTP 426 `SYNC_VERSION_MISMATCH`. The client must stop synchronizing, show a clear "app update required" (or "server update required") message, and **not** attempt any further sync — no partial application, no data corruption (spec edge case: protocol version mismatch).
- Version semantics: `major.minor`. A **minor** bump may add optional fields/endpoints (older clients ignore them). A **major** bump is required for any incompatible change (wire shape, semantics of existing fields, conflict rules).
- The protocol version is independent of the URL major (`/api/v1/`) and of Flyway schema versions — none drives the others (issue §5).

## 3. Message schemas

### 3.1 Entity document

A change payload is the entity's canonical JSON document — same field names as the domain model (FR-013), UUIDs for all IDs and references:

```json
{
  "uuid": "0192f3c1-7a2b-7000-8000-000000000001",
  "name": "Reef Tank",
  "volume": 350,
  "sizeUnit": "l",
  "waterType": "salt",
  "ecosystemType": "reef",
  "inceptionDate": "2024-05-01",
  "active": true,
  "revision": 3
}
```

- `uuid` — stable identity (UUIDv7).
- `revision` — the entity's revision **as known to the sender** (client-local for offline writes; server-assigned after acceptance).
- Category-specific documents follow the same shape (field names mirror the canonical entities; full field lists are defined by the domain model at implementation time — this contract fixes the **envelope**, not every field).
- Unknown/extra fields in a document MUST be preserved opaquely by receivers (forward compatibility for minor protocol versions).

### 3.2 Change (pull direction)

```json
{ "seq": 48212, "op": "create|update|delete",
  "entityUuid": "<uuid>", "revision": 3,
  "payload": { "…": "entity document" },          // absent for op=delete
  "tombstone": { "deletedAt": "<iso8601>", "retentionDays": 180 }   // only for op=delete
}
```

- `seq` — server change-sequence, monotonic per (user, category); this is the pull cursor value.
- Pulls return changes in ascending `seq` order; re-pulling a range is idempotent.

### 3.3 Push batch item

```json
{ "idempotencyKey": "<uuid>", "category": "measurement",
  "op": "create|update|delete", "entityUuid": "<uuid>",
  "baseRevision": 0, "localRevision": 1,
  "payload": { "…": "entity document" } }         // absent for op=delete
```

- `baseRevision` — the revision the client's change was based on (`0` for creates). The server compares it against its stored revision:
  - equal → apply, assign `serverRevision = baseRevision + 1`, emit change-log entry.
  - server has **no** entity and op is `update`/`delete` → treat as missing-base: apply if safe (e.g. delete of unknown = no-op ack), otherwise `conflict`.
  - server revision **higher** → concurrent modification on the server side → `conflict` (class C2, or C3 if the server entity is a tombstone and the client change is newer).
  - client `baseRevision` **higher** than server → client edited after a state the server doesn't know (e.g. server-side data loss) → `conflict` C2 with the server's current version attached.
- `localRevision` — client-local counter; informational for diagnostics, not used by the server for decisions.

### 3.4 Push result item (ack)

```json
{ "idempotencyKey": "<uuid>", "status": "accepted|conflict|rejected",
  "serverRevision": 1, "seq": 48220,                       // accepted
  "conflict": { "class": "C2|C3", "serverRevision": 6,
                "serverPayload": { "…": "" },              // C2: server's current document
                "serverTombstone": { "…": "" } },          // C3: server deleted it
  "code": "VALIDATION_FAILED", "detail": "…" }             // rejected
```

## 4. Conflict classes (FR-033…FR-037)

| Class | Trigger | Protocol behavior |
|---|---|---|
| **C1 — additive** | Two records with different UUIDs (e.g. two offline measurements) | Never a conflict. Both exist after sync; no user interaction (FR-034). |
| **C2 — concurrent modification** | Same `entityUuid`, revision mismatch on push, both sides have a live version | Push result `status=conflict, class=C2` with the server's current document. Client persists to `sync_conflict`, presents both versions for user resolution (FR-035). Unrelated sync continues (FR-037). |
| **C3 — delete vs. edit** | Same `entityUuid`; one side has a tombstone, the other a newer live revision | Push result `status=conflict, class=C3` with the tombstone metadata. Client presents deletion + pending edits; user decides (FR-036). If **no** newer edit exists on the other side, the tombstone propagates automatically (no conflict). |

Resolution outcomes (from the client, via a follow-up push): `keep_local` / `keep_remote` / `merge_fields` / `keep_both` (merge review) — the surviving record keeps a single stable UUID on both clients; the loser becomes a tombstone.

## 5. Tombstone lifecycle (FR-027, R6)

1. A delete push creates a tombstone server-side (`sync_tombstone`, `expires_at = deleted_at + retention`, retention configurable, default 180 d) and a change-log entry `op=delete`.
2. The tombstone propagates to every client via normal pulls; the client stores it locally and removes (or flags) the domain row.
3. The server purges a tombstone **only** when (a) `expires_at` has passed **and** (b) every linked device's acknowledged pull position is past the tombstone's `seq` (ack-gated — R6). A device offline longer than the retention window therefore never resurrects data: its next pull starts from a cursor that already contains the tombstone, or — if the tombstone was purged — the entity simply does not exist server-side and the client's stale copy is resolved by revision comparison (server "missing + client older" → delete wins, since no newer edit exists).
4. Local tombstones are purged when the local checkpoint passes them.

## 6. Ordering & consistency guarantees (FR-031)

- **Within one entity**: total order defined by the revision counter. After a fully acknowledged sync round, both sides hold the same entity set and revisions (modulo open conflicts).
- **Across entities**: no global ordering is promised — eventual consistency per entity. Batches are processed in submission order; a batch's items are independent (per-item ack).
- **Clock skew**: irrelevant to correctness — only revisions decide. `serverTime` in the session response is for display/diagnostics only.
- **Idempotency window**: processed idempotency keys are retained server-side for 30 days; re-sends within the window return the stored result. Beyond the window, re-sends are new requests and converge via revision comparison (no duplicates: an "accepted" create with an existing UUID + equal revision is a no-op ack).

## 7. Retry & failure semantics (FR-030)

| Failure | Client behavior |
|---|---|
| Network error / timeout mid-batch | Keep outbox entries `sent`→`pending`; retry the **same** idempotency keys with exponential backoff (no duplicate effects, FR-019). |
| HTTP 401 (token expired) | Pause sync; prompt re-authentication on reconnect; local data and outbox untouched (FR-047). |
| HTTP 426 (version mismatch) | Stop syncing; show "update required"; no further requests (FR-032). |
| Per-item `rejected` | Item stays in outbox with the error; surfaced in the status UI (FR-038); unrelated items proceed. |
| Per-item `conflict` | Item moves to the conflict store; unrelated items proceed (FR-037). |
| Server 5xx | Retry whole batch with backoff; already-`accepted` items are idempotent no-ops on re-send. |

## 8. Scale parameters (dimensioned for the 50k-measurement ceiling)

| Parameter | Value | Rationale |
|---|---|---|
| Push batch size | ≤ 200 items | Small blast radius for partial failures; keeps ARM-friendly request sizes (constitution II). |
| Pull page size (`limit`) | default 500, max 2000 | 10k-measurement initial sync ≈ 5–20 pages per category (SC-003 budget). |
| Change-log retention | pruned after all linked devices' checkpoints pass an entry | Bounded storage on Raspberry Pi deployments. |
| Idempotency retention | 30 days | Covers realistic offline/retry windows. |
| Tombstone retention | default 180 days, configurable | R6. |
