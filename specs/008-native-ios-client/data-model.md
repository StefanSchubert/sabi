# Phase 1 Data Model: Native iOS Client

Two schemas are designed here, evolving **independently** (spec A2, R13):

1. **Local SQLite schema** (iOS app) — mirrors the canonical domain + sync metadata. Source of truth for the UI.
2. **Backend sync metadata schema** (MariaDB, via Flyway) — change tracking, tombstones, idempotency, device links. The ~45 canonical domain entities themselves are **not redesigned** here; they receive the M0 UUID migration (R3) and keep their existing structure.

Conventions:
- All synchronized entity IDs are **UUIDv7** (TEXT in SQLite, `CHAR(36)`/`BINARY(16)` on the backend after M0).
- Every synchronized domain table carries the same **sync column set**: `revision INTEGER NOT NULL DEFAULT 0` (per-entity monotonic counter, R5), `deleted INTEGER NOT NULL DEFAULT 0` (tombstone flag), `local_updated_at TEXT` (informational only — **never** used for conflict detection, R5).
- Reference data tables (units, parameters, catalogue) are read-only locally and carry `server_revision` for refresh comparison instead of the sync column set.

---

## 1. Local SQLite Schema (iOS app)

### 1.1 Meta & device/account tables

| Table | Fields | Notes / validation |
|---|---|---|
| `schema_version` | `version INTEGER PK`, `applied_at TEXT` | GRDB MigrationManager bookkeeping; forward-only (R13) |
| `device_profile` | `device_id TEXT PK` (client-generated UUIDv7), `created_at TEXT`, `privacy_state TEXT CHECK IN ('S0','S1','S2')` | One row per device. `privacy_state` = current highest privacy tier (A8): S0 local-only, S1 account+sync, S2 +open-science consent. Transitions: `S0→S1` on sign-in, `S1→S2` on consent grant, `S2→S1` on revocation, `S*→S0` on account unlink. |
| `account_link` | `id TEXT PK`, `user_id BIGINT NOT NULL` (server user id from JWT), `linked_at TEXT`, `state TEXT CHECK IN ('pending_merge','active','cancelled')`, `merge_completed_at TEXT NULL` | Links the local dataset to a Sabi account (FR-010/US4). `pending_merge` while the merge review is open; `active` after confirmation; `cancelled` if the user abandons the review (US4 AS6: sync stays disabled, local data untouched). One active link per device. |
| `consent_record` | `id TEXT PK`, `scope TEXT NOT NULL` (e.g. `open_science`), `granted_at TEXT`, `revoked_at TEXT NULL`, `metadata TEXT` (JSON: what was consented to) | Open-science contribution consent (FR-052/FR-053). `revoked_at NULL` = active. Grant/revoke are local writes that also enqueue outbox records for the server-side consent state. |

### 1.2 Domain tables (mirror canonical entities)

Each table mirrors the corresponding backend entity's columns (same names, same meaning — FR-013) plus the sync column set. Representative detail; full column lists follow the canonical entities at implementation time:

| Table | Key fields (beyond sync columns) | Relationships | Validation rules (from FRs) |
|---|---|---|---|
| `tank` | `id TEXT PK`, `name TEXT NOT NULL`, `volume INTEGER`, `size_unit TEXT`, `water_type TEXT`, `ecosystem_type TEXT`, `inception_date TEXT`, `active INTEGER NOT NULL DEFAULT 1` | root of livestock/measurements/events/dosing/maintenance/plagues; `user_id` implicit via account link (local-only: no user) | name required; volume ≥ 0 when present (FR-001) |
| `fish_stock` | `id TEXT PK`, `tank_id TEXT NOT NULL → tank.id`, `catalogue_ref TEXT NULL` (catalogue entry id), `role TEXT`, `size INTEGER`, `size_unit TEXT`, `inception_date TEXT`, `departure_record JSON NULL` | → `fish_size_history`, `fish_role` (or embedded role list) | tank must exist locally (offline FK, FR-001); catalogue ref optional (offline-first: record without catalogue entry is valid) |
| `fish_size_history` | `id TEXT PK`, `fish_id TEXT NOT NULL → fish_stock.id`, `size INTEGER NOT NULL`, `measured_at TEXT` | ordered history per fish | size ≥ 0 (FR-001) |
| `coral_stock` | `id TEXT PK`, `tank_id TEXT NOT NULL → tank.id`, `catalogue_ref TEXT NULL`, `growth_state TEXT`, `polyp_condition TEXT`, `departure_record JSON NULL` | → `coral_growth_history`, `coral_polyp_condition` | same as fish_stock |
| `coral_growth_history` / `coral_polyp_condition` | `id TEXT PK`, `coral_id TEXT NOT NULL → coral_stock.id`, domain fields, `recorded_at TEXT` | per-coral history | — |
| `invertebrate_stock` | `id TEXT PK`, `tank_id TEXT NOT NULL → tank.id`, `catalogue_ref TEXT NULL`, ecological role (multi-value), `departure_record JSON NULL` | → `invertebrate_water_sensitivity` | — |
| `invertebrate_water_sensitivity` | `id TEXT PK`, `invertebrate_id TEXT NOT NULL → invertebrate_stock.id`, parameter/value fields | per-invertebrate | — |
| `measurement` | `id TEXT PK`, `tank_id TEXT NOT NULL → tank.id`, `parameter_ref TEXT NOT NULL` (→ reference `parameter`), `value REAL NOT NULL`, `unit_ref TEXT`, `measured_at TEXT NOT NULL` | **highest-volume table** — indexes: `(tank_id, parameter_ref, measured_at)` and `(revision)` for sync | value finite; `measured_at` required (FR-001); indexes dimensioned for 50,000 rows/user ceiling |
| `aquarium_event` | `id TEXT PK`, `tank_id TEXT NOT NULL → tank.id`, `event_type TEXT`, `description TEXT`, `occurred_at TEXT` | per tank | — |
| `dosing` | `id TEXT PK`, `tank_id TEXT NOT NULL → tank.id`, `product TEXT`, `amount REAL`, `unit TEXT`, `dosed_at TEXT`, interval fields (manual/automatic) | per tank | — |
| `maintenance` | `id TEXT PK`, `tank_id TEXT NOT NULL → tank.id`, type (water change / activated carbon / …), fields per maintenance kind, `occurred_at TEXT` | per tank; includes activated-carbon settings | — |
| `plague_record` | `id TEXT PK`, `tank_id TEXT NOT NULL → tank.id`, `plague_type TEXT NOT NULL`, `status TEXT`, `observed_at TEXT` | → `treatment` | — |
| `treatment` | `id TEXT PK`, `plague_id TEXT NOT NULL → plague_record.id`, `remedy TEXT`, `applied_at TEXT` | per plague record | — |

**Offline FK rule**: all local FKs are enforced locally (SQLite `PRAGMA foreign_keys=ON`); a record may reference catalogue entries that are not yet downloaded (reference data is refreshed opportunistically, FR-009) — catalogue refs are therefore nullable and validated against the local cache only as a warning, never a block.

### 1.3 Reference data (read-only, refreshed from server)

| Table | Fields | Notes |
|---|---|---|
| `unit` | `id TEXT PK`, `name TEXT`, `symbol TEXT`, `server_revision INTEGER` | FR-009: available offline, refreshed from `/api/v1/sync/reference` |
| `parameter` | `id TEXT PK`, `name TEXT`, `unit_ref TEXT → unit.id`, `server_revision INTEGER` | parameter definitions for measurements |
| `catalogue_fish` / `catalogue_coral` / `catalogue_invertebrate` | `id TEXT PK`, i18n name fields, taxonomy fields, `server_revision INTEGER` | community catalogue entries; read-only in the app (spec Assumptions) |

Refresh strategy: on connectivity, compare `server_revision` per category; download changed entries. No outbox records for reference data (read-only).

### 1.4 Sync metadata tables (local)

| Table | Fields | Notes / validation |
|---|---|---|
| `sync_outbox` | `id TEXT PK`, `idempotency_key TEXT NOT NULL UNIQUE` (per logical change; stable across retries — FR-029), `entity_type TEXT NOT NULL` (e.g. `tank`, `measurement`), `entity_id TEXT NOT NULL` (UUID), `op TEXT CHECK IN ('create','update','delete')`, `base_revision INTEGER NOT NULL` (revision the change was based on, R5), `local_revision INTEGER NOT NULL`, `payload_ref TEXT` (JSON payload or pointer to the domain row), `status TEXT CHECK IN ('pending','sent','acked','failed')`, `attempts INTEGER NOT NULL DEFAULT 0`, `error TEXT NULL`, `created_at TEXT`, `acked_at TEXT NULL` | **The durable outbox (A1)**: written in the same transaction as the domain write. Indexes: `(status, created_at)`, `(entity_type, entity_id)`. `sent` → waiting for ack; `acked` → purged after checkpoint passes (retained briefly for audit); `failed` → stays pending with `error`, surfaced in the status UI (FR-038). |
| `sync_checkpoint` | `category TEXT PK` (data category, e.g. `tank`, `measurement`), `cursor INTEGER NOT NULL` (last acknowledged server change-sequence for pulls; R4), `local_cursor INTEGER NOT NULL` (last revision pushed/acked for pushes), `updated_at TEXT` | One row per category (FR-028). Cursors advance **only** for acknowledged changes (spec A4) — this is what makes resume safe (FR-012/FR-023). |
| `sync_tombstone` | `entity_type TEXT`, `entity_id TEXT`, `deleted_at TEXT`, `local_revision INTEGER`, `expires_at TEXT NULL`, PK `(entity_type, entity_id)` | Local copy of propagated deletions; kept until the checkpoint passes it, then the domain row is physically removed. `expires_at` mirrors server retention for display. |
| `sync_conflict` | `id TEXT PK`, `class TEXT CHECK IN ('C2','C3')` (FR-035/FR-036; C1 never stored — auto-merged), `entity_type TEXT`, `entity_id TEXT`, `local_payload TEXT` (JSON), `remote_payload TEXT` (JSON), `local_revision INTEGER`, `remote_revision INTEGER`, `created_at TEXT`, `resolved_at TEXT NULL`, `resolution TEXT NULL` (e.g. `keep_local`, `keep_remote`, `field_merge:{…}`) | Persisted until resolved and **re-presented** on every status view (FR-037); unrelated sync continues (state machine never blocks on open conflicts). |
| `sync_session` | `session_id TEXT PK`, `protocol_version TEXT NOT NULL` (negotiated, FR-032), `server_time TEXT`, `started_at TEXT` | Last negotiated protocol version; on reconnect the app offers its supported versions and the server picks (contract: sync-protocol.md §Version negotiation). |

### 1.5 Local state transitions

**Outbox record**: `pending → sent` (batch dispatched) `→ acked` (server acknowledged; purged after checkpoint passes) or `sent → failed` (per-item failure, error stored, retryable; FR-021).

**Account link**: `pending_merge → active` (merge confirmed) | `pending_merge → cancelled` (review abandoned — sync disabled, local data untouched, US4 AS6).

**Privacy state**: `S0 → S1` (sign-in) `→ S2` (open-science consent granted); `S2 → S1` (consent revoked, FR-053); any `S* → S0` (account unlinked/logged out — local data remains, FR-048).

**Sync engine**: `idle → syncing → success (→ idle)` | `syncing → partial-failure → retry with backoff (→ syncing)` — termination-safe at any point (FR-023).

---

## 2. Backend Sync Metadata Schema (MariaDB, Flyway)

New tables added by the sync-service migrations (and M0). All user-scoped; **every query is filtered by `user_id` resolved from the JWT** (FR-049 — never from the request body).

| Table | Fields | Notes |
|---|---|---|
| `sync_change_log` | `id BIGINT PK AUTO_INCREMENT` (the **cursor value** — monotonic per user), `user_id BIGINT NOT NULL`, `entity_type TEXT NOT NULL`, `entity_uuid CHAR(36) NOT NULL`, `op TEXT NOT NULL` (`create`/`update`/`delete`), `revision INTEGER NOT NULL`, `payload JSON`, `created_at TIMESTAMP` | Server-side change stream (A3: "per-user change tracking"). Written by the sync service whenever a change is accepted (from a client push **or** — after M0 — from canonical domain writes that the service observes). Indexes: `(user_id, entity_type, id)` for "changes since cursor" pulls; retention: pruned after all linked devices' checkpoints pass the entry (see `sync_device_checkpoint`). |
| `sync_tombstone` | `user_id BIGINT`, `entity_type TEXT`, `entity_uuid CHAR(36)`, `deleted_at TIMESTAMP`, `expires_at TIMESTAMP NOT NULL` (`deleted_at + retention`, configurable, default 180 d — R6), PK `(user_id, entity_type, entity_uuid)` | Propagated via `sync_change_log` (`op=delete`) like any other change. Purge job removes rows past `expires_at` **only if** no linked device's checkpoint predates the tombstone (ack-gated, R6). |
| `sync_idempotency` | `idempotency_key TEXT NOT NULL`, `user_id BIGINT NOT NULL`, `request_hash CHAR(64)`, `result JSON` (per-item ack response), `created_at TIMESTAMP`, PK `(idempotency_key, user_id)` | Dedup for re-sent push batches (FR-019/FR-029): if a key was already processed, the stored `result` is returned without re-applying. Retention: pruned after a fixed window (e.g. 30 d) — re-sends beyond that are treated as new requests and resolved by revision comparison. |
| `sync_device_link` | `user_id BIGINT`, `device_id TEXT NOT NULL`, `protocol_version TEXT`, `last_seen_at TIMESTAMP`, PK `(user_id, device_id)` | Tracks which devices are linked to an account (tombstone ack-gating, backlog metrics per device). Updated on every sync session. |
| `sync_device_checkpoint` | `user_id BIGINT`, `device_id TEXT NOT NULL`, `category TEXT NOT NULL`, `ack_cursor BIGINT NOT NULL` (last acknowledged `sync_change_log.id` for the category, 0 = nothing acked; column named `ack_cursor` because CURSOR is a reserved word in MariaDB), PK `(user_id, device_id, category)` | Per-device, per-category acknowledged pull position — the storage behind "linked devices' checkpoints" referenced above. Advanced by `POST /sync/ack`; drives `pendingRemoteChanges` in the session response, change-log pruning (prune after MIN ack_cursor across devices passes an entry) and tombstone ack-gated purge. FK to `sync_device_link` with ON DELETE CASCADE (unlinked device → its checkpoints vanish). |
| `sync_consent` | `user_id BIGINT`, `scope TEXT`, `granted_at TIMESTAMP`, `revoked_at TIMESTAMP NULL`, PK `(user_id, scope)` | Server-side record of open-science consent (FR-053); synced from the app's `consent_record` via the normal push path. |

**M0 UUID migration** (new Flyway version dir, e.g. `version1_9_0`; details in R3): for each of the ~45 domain entities — add `uuid` column → backfill UUIDv7 → unique index → non-nullable. Numeric PKs retained as legacy IDs; the dual-ID alias layer in legacy controllers maps numeric ↔ UUID. The sync service and `/api/v1/…` routes operate on `uuid` exclusively.

**What is NOT added**: no server-side conflict table — conflicts are detected by revision comparison at push time and resolved client-side (R5); no per-field audit history beyond `sync_change_log` payloads.

---

## 3. Entity Relationships (summary)

```text
device_profile 1—0..1 account_link 1—* consent_record
account_link → (server) user

tank 1—* fish_stock 1—* fish_size_history
tank 1—* coral_stock 1—* coral_growth_history / coral_polyp_condition
tank 1—* invertebrate_stock 1—* invertebrate_water_sensitivity
tank 1—* measurement (parameter_ref → parameter; unit_ref → unit)
tank 1—* aquarium_event | dosing | maintenance
tank 1—* plague_record 1—* treatment

sync_outbox / sync_tombstone / sync_conflict → (entity_type, entity_id) polymorphic refs
sync_checkpoint 1 per category; sync_session 1 active per device

Backend: user 1—* sync_change_log | sync_tombstone | sync_device_link | sync_device_checkpoint | sync_consent
```

## 4. Validation & Consistency Rules (cross-cutting)

1. **Atomicity**: every local domain write + its `sync_outbox` row commit in one SQLite transaction (FR-003/FR-004); a failed write leaves no partial state.
2. **Cursor discipline**: checkpoints advance only on acknowledgement (FR-017/FR-028); a crash between dispatch and ack re-sends the same idempotency key (FR-019).
3. **Revision discipline**: conflict detection uses `base_revision` vs. server `revision` only — never wall clock (FR-026/FR-031).
4. **Ownership**: all backend sync queries are user-filtered from the JWT principal (FR-049); cross-user access returns 403.
5. **Reference integrity**: local catalogue refs are nullable and non-blocking offline (FR-009); domain FKs are enforced locally.
6. **Storage exhaustion**: writes fail with a clear error; existing data intact (FR-008) — SQLite returns `SQLITE_FULL`, surfaced as a user-facing error without touching committed state.
