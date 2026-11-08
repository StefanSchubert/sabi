# Phase 0 Research: Native iOS Client

All NEEDS CLARIFICATION items from the Technical Context are resolved below. Each entry follows **Decision / Rationale / Alternatives considered**. Items marked *(Clarifications 2026-11-07)* were decided in the clarify session and are restated here as research decisions with their implementation implications.

---

## R1. iOS UI framework and language

**Decision**: Swift 6 with SwiftUI, minimum deployment target **iOS 18**.

**Rationale**:
- SwiftUI is the current Apple-recommended framework; it provides declarative views, built-in accessibility hooks (WCAG 2.1 AA, constitution IV), and native dark-mode support needed for the app's status/consent surfaces.
- **Minimum iOS 18 — interpretation of "current major minus 2" (A10/Q5)**: Apple renumbered iOS to year-based majors (iOS 26 shipped Sept 2025, iOS 27 is the current major as of Nov 2026). "Minus 2" by release generation (two majors back) resolves to **iOS 18** — the lowest of the three most recent major releases. This floor covers all devices that run any of the last three iOS majors (iPhone 12 and newer, plus current iPads), matching A10/Q5's intent ("modern APIs, still broad coverage") while keeping one single deployment target for the initial release.
- Swift 6 gives strict concurrency checking, which directly supports FR-006 (sync must never block the UI) by making data races across the sync engine's actors a compile-time concern.

**Alternatives considered**:
- *UIKit*: rejected — higher implementation cost for equivalent functionality, no advantage for this feature.
- *Minimum iOS 17*: rejected — only marginal coverage gain, gives up modern APIs (e.g. `Observation` framework, Swift 6 concurrency idioms).
- *Minimum iOS 26/27 (current minus 0/1)*: rejected — A10/Q5 explicitly chose "minus 2" for broader coverage.

---

## R2. Local persistence technology

**Decision**: **GRDB.swift** (SQLite) with WAL journaling, versioned forward-only migrations executed at app start (GRDB `MigrationManager`).

**Rationale**:
- Spec A2 recommends an embedded relational store because SQL is the same language as the canonical backend model (MariaDB) → the entity mapping stays explicit and reviewable (FR-013: "no second, incompatible interpretation of the domain model").
- GRDB provides a type-safe query layer over SQLite, a first-class migration manager (mirroring the project's Flyway discipline for the server schema), and good tooling for indexed time-series queries (measurements are the highest-volume entity, design ceiling 50,000/user).
- WAL mode gives crash-safe concurrent read/write (FR-002/FR-003): the UI reads while the sync engine writes, and a kill at any point leaves the database intact.
- Transactions: every local write commits the data change **and** its outbox record in one transaction (A1) — GRDB supports this natively.

**Alternatives considered**:
- *Core Data*: rejected per spec A2 — object-graph convenience comes at the cost of weaker direct SQL/index control for time-series and a less transparent migration story; harder to keep an explicit, auditable mapping to the canonical backend model.
- *Raw SQLite3 C API*: rejected — no migration manager, more boilerplate, same engine underneath; GRDB adds exactly the discipline (versioned migrations, value typing) this project needs without changing the storage engine.
- *File-based (JSON/documents)*: rejected per spec A2 — no transactional integrity, poor concurrent-write safety.

---

## R3. Canonical identity for synchronized entities *(Clarifications 2026-11-07)*

**Decision**: **Full UUID migration** — all domain entities use UUIDs as their canonical identifier in the versioned API and the sync service. Legacy numeric IDs remain available as **dual-ID aliases on unversioned legacy routes** only. The breaking schema migration is follow-up milestone **M0**.

**Implementation implications**:
- **UUID variant: UUIDv7** (time-ordered). Rationale: time-ordered UUIDs give B-tree index locality for the change log and per-entity history tables (constitution II: indexed queries, no N+1), unlike random UUIDv4. Offline-created records receive client-generated UUIDv7 values that are valid from creation — no ID reassignment on upload (FR-025).
- **M0 migration shape** (new Flyway version dir, e.g. `version1_9_0` in `sabi-database`): for each of the ~45 entities — (1) add nullable `uuid` column, (2) backfill with generated UUIDv7 values in a deterministic order, (3) add unique index, (4) make non-nullable. Numeric PKs are **kept** as legacy IDs; the dual-ID alias layer in the legacy controllers maps numeric ↔ UUID so the webclient's unversioned routes keep working byte-for-byte (SC-006).
- The sync service and all `/api/v1/…` routes operate on UUIDs exclusively (FR-025).
- Consequence for the AI-JSON export format: after M0, `id` fields in `ReefDataExportTo`/`AquariumExportTo` carry UUIDs; `sabiSchemaVersion` is bumped accordingly (see R10).

**Alternatives considered**:
- *Hybrid IDs (server numeric canonical, client UUIDs adopted on upload)*: rejected in clarify — two identity schemes would leak into the sync protocol (ID reassignment on upload, dual lookup paths).
- *UUIDv4*: rejected — random ordering degrades index locality for the high-volume change log and measurement history.

---

## R4. Sync wire protocol

**Decision**: **JSON batches over HTTPS**, endpoints under `/api/v1/sync/…`, with per-category cursors, idempotency keys, and per-item acknowledgement status. Protocol version carried in the `X-Sabi-Sync-Version` header, negotiated at session start (contract: [contracts/sync-protocol.md](./contracts/sync-protocol.md)).

**Rationale**:
- JSON matches the existing backend stack (Jackson) and is platform-neutral — a future Android client can reuse the protocol without a binary codec (A10/Q6).
- Batches with per-item status satisfy FR-021 (partial batch failures never lose successful items) and FR-030 (retry/ack semantics).
- Idempotency keys on every push batch satisfy FR-029; the server stores processed keys in a dedup table (data-model.md) so re-sent batches after timeouts produce no duplicates (FR-019).
- Per-category cursors (server-authoritative monotonically increasing change-sequence numbers) satisfy FR-028 and make initial-sync resume cheap (FR-012/SC-003).
- Platform-neutral, data-driven protocol keeps the door open for other clients at near-zero v1 cost (A10/Q6).

**Alternatives considered**:
- *Binary protocol (e.g. Protocol Buffers)*: rejected for v1 — smaller payloads, but adds a codec dependency on both sides, hurts debuggability of sync problems (a core transparency requirement), and the payload sizes at this scale (≤ 50k measurements, batched) are not bandwidth-critical. Revisit if profiling shows it matters.
- *GraphQL / subscriptions*: rejected — the spec explicitly excludes real-time sync in v1 (Assumptions); a subscription transport would add infrastructure the Raspberry Pi deployment should not carry.
- *Reusing CRUD endpoints as sync transport*: rejected per spec A3 (issue §4.1 warning) — no change tracking, cursors, tombstones, or idempotency semantics.

---

## R5. Concurrent-modification detection

**Decision**: **Per-entity monotonic revision counter**. Server-authoritative on upload (server assigns the next revision when it accepts a change); client-local offline (client increments locally, server reconciles on upload). No reliance on wall-clock timestamps (spec edge case "clock skew").

**Rationale**:
- A single integer per entity is the minimal structure that detects concurrent modifications correctly under clock skew (FR-026, FR-031): on upload the client sends its base revision; if the server's stored revision differs → conflict (C2) or delete-vs-edit (C3), reported per item.
- Ordering within one entity is fully defined by the revision counter; across entities no global order is promised (eventual consistency per entity) — this matches spec A4's documented guarantee and keeps the protocol simple enough for one-maintainer operation.
- Additive records (C1) never conflict because they have distinct UUIDs — revision comparison only applies to the same stable ID (FR-033/FR-034).

**Alternatives considered**:
- *Vector clocks*: rejected — correct for many-replica setups, but with one backend and a small number of clients they add significant protocol complexity (merging, storage growth) without benefit; the conflict classes C1–C3 are fully expressible with per-entity revisions.
- *Wall-clock / Lamport timestamps*: rejected — spec edge case explicitly forbids relying on wall clock; Lamport adds no value over a server-assigned counter.

---

## R6. Deletion propagation and tombstones *(Clarifications 2026-11-07 / A10/Q2)*

**Decision**: Deletions produce **tombstone records** that propagate like any other change. Server-side retention is a **configurable operational parameter, default 180 days**; a tombstone may only be purged after all linked clients have acknowledged it.

**Rationale**:
- Tombstones are the standard mechanism to propagate deletions incrementally (FR-027/FR-018) — without them, a client that was offline during a deletion would resurrect the record on its next push.
- 180-day default covers realistic offline periods (spec edge case: "token expiry while offline for weeks") with margin; configurability lets Raspberry Pi deployments tune retention against storage.
- Ack-gated purge (data-model.md: `sync_tombstone_ack`) guarantees no client can miss a deletion even if it reconnects late — purge only happens when every linked device has a checkpoint past the tombstone.

**Alternatives considered**:
- *Fixed retention, purge by time only*: rejected — a client offline longer than the retention window would resurrect deleted data.
- *No tombstones, "delete on next full sync"*: rejected — full-sync fallback is too slow at the 50k-measurement ceiling and violates FR-018 (deletions must propagate incrementally).

---

## R7. Authentication and account linking

**Decision**: **Reuse the existing backend authentication infrastructure** — (1) email/password via `POST api/auth/login` returning the Bearer JWT; (2) Google sign-in via the existing OIDC endpoint `POST api/auth/oidc/google`. Tokens and refresh material stored **exclusively in the iOS Keychain** (FR-046). The app renews tokens before expiry; if the device was offline beyond token validity, the user signs in again on reconnect — local data and pending changes untouched (FR-047).

**Rationale**:
- The audit (spec A6/A7) confirms both paths already exist server-side (`AuthenticationController`, `OidcAuthController` + `GoogleIdTokenValidator` + `OidcProviderLinkEntity`) and are token-based — no browser session, ViewState, or cookie flow is involved, so they are directly usable by a native client (issue §7).
- Reusing the audited JWT scheme avoids redesigning auth for a single-maintainer project; `JWTAuthorizationFilter` enforces the Bearer token on all sync endpoints (FR-049: ownership checks use the JWT principal, never a client-supplied user ID).
- Keychain is the platform's secure credential store (FR-046); nothing credential-related in plain app storage or logs.
- Logout removes credentials; local data remains with an explicit separate "delete local data" action (FR-048).

**Alternatives considered**:
- *New OAuth2 authorization-code + PKCE flow*: rejected for v1 — more "standard", but requires backend rework (authorization server, token endpoint, PKCE validation) for a marginal gain over the existing working JWT scheme; can be introduced later as a new major API version if Apple's App Store review or multi-tenant needs demand it.
- *Storing tokens in app sandbox / UserDefaults*: rejected — violates FR-046.

---

## R8. Observability of the sync service *(Clarifications 2026-11-07)*

**Decision**: **Project standard** — Prometheus metrics via the existing Micrometer setup, structured logs without PII, alerts on sync failures and backlog growth. No distributed tracing in v1.

**Rationale**:
- `sabi-server/pom.xml` already includes `micrometer-core` and `micrometer-registry-prometheus`, and the actuator exposes `/actuator/prometheus` — the sync service only adds new meters, no new infrastructure (constitution V: Prometheus/Grafana must be active in production).
- Metric namespace `sabi_sync_*`: operation duration (timer), success/failure rate (counter per outcome), pending backlog size per data category (gauge) — exactly the FR-057 list.
- Structured logs follow the project's GDPR logging rules (AGENTS.md): `user_id=` / `aquarium_id=` references only, never emails or names at INFO+.
- Alerts (Grafana) on: sync failure rate above threshold, backlog growth beyond expected bounds.

**Alternatives considered**:
- *Distributed tracing (OpenTelemetry)*: rejected for v1 — clarify explicitly scoped it out; adds infrastructure on constrained ARM hardware without clear benefit at this scale.

---

## R9. Background sync triggers and app lifecycle

**Decision**: **Trigger-based synchronization** (spec Assumptions: no real-time/push in v1) — triggers per FR-016: app startup, relevant local change (outbox non-empty after a quiet period), explicit user request, connectivity restoration. Implemented as a Swift `actor`-based state machine (`idle → syncing → success | partial-failure → retry with backoff`) that never blocks the UI (FR-006). Optional `BGAppRefreshTask` registration for opportunistic background refresh when the system allows.

**Rationale**:
- The spec mandates trigger-based sync and excludes push/websockets for the initial release; `BGAppRefreshTask` is the only sanctioned background mechanism and degrades gracefully (the system may not run it — all triggers remain valid in foreground).
- An actor-based engine isolates sync state from the UI (Swift 6 strict concurrency) and is safe to terminate at any point (FR-023): all intermediate state lives in the durable outbox/checkpoints, never only in memory.
- Connectivity detection uses URLProtocol reachability checks against the actual backend host (not generic network reachability) to handle IPv4-only/IPv6-only home networks correctly (FR-040).

**Alternatives considered**:
- *Push notifications for "remote changes available"*: rejected — out of scope per spec Assumptions; adds APNs infrastructure and server push semantics.
- *Continuous polling*: rejected — battery/network waste; triggers cover all required cases (FR-016).

---

## R10. Export/recovery file format *(Clarifications 2026-11-07)*

**Decision**: **Reuse the existing AI-JSON export format** (spec 001) — top-level document `ReefDataExportTo` with `_meta` block (`exportedAt`, `sabiSchemaVersion`, `description`) and nested `aquariums[]` containing all core data types.

**Coverage verification (spec Assumptions required this in the plan phase)** — verified against `sabi-boundary/.../model/AquariumExportTo.java`:
- ✅ aquarium (name, volume, type/ecosystem, active flag, inception date)
- ✅ measurements (`MeasurementExportTo`), fish + size/role history (`FishExportTo`, `FishSizeHistoryExportTo`, `FishRoleExportTo`), corals + growth/polyp history (`CoralExportTo`, `CoralGrowthHistoryExportTo`, `CoralPolypConditionExportTo`), invertebrates + water sensitivity (`InvertebrateExportTo`), events (`EventExportTo`), dosings (`DosingExportTo`, `RegularIntervalExportTo`), maintenance (`MaintenanceExportTo`, `MaintenanceEventRecordExportTo`), plagues + treatments (`PlagueRecordExportTo`, `TreatmentExportTo`)
- ✅ activated-carbon settings (`ActivatedCarbonExportTo`)
- ➖ profile: not part of the AI-JSON document (account attribute, synced via the sync service per FR-011) — consistent with "core data types maintained by the app"

**M0 consequence**: after the UUID migration, `id` fields in the export carry UUIDs instead of numeric IDs; `sabiSchemaVersion` (currently `"1.1"`) is bumped to the next major (`2.0`) because ID type change is a breaking schema change for consumers of the format. Import must accept both 1.x (numeric) and 2.x (UUID) documents during the migration window.

**Alternatives considered**:
- *App-specific format*: rejected in clarify — a second format language would fragment the canonical data representation; one format shared by webclient and iOS app is a spec-level decision.

---

## R11. Sync service placement *(Clarifications 2026-11-07 / A10/Q3)*

**Decision**: **Inside the existing `sabi-server` deployment** — a new component (packages `de.bluewhale.sabi.rest.controller.sync` + `de.bluewhale.sabi.services.sync`), sharing authentication (`JWTAuthorizationFilter`), database (MariaDB), and Flyway. No new container, no new deployment surface on Raspberry Pi hardware.

**Rationale**:
- Clarify decision; the trade-off analysis in A10/Q3 applies: simpler operations and shared auth/DB outweigh independent scaling, which this single-deployment topology does not need.
- Staying inside the Maven reactor respects constitution VII (module structure) and the existing `server_redeploy.sh` workflow; the sync service is born versioned under `/api/v1/sync/…` (FR-041) and never needs a legacy alias.
- Splitting out later remains possible (A10/Q3: "only if load or team boundaries demand it") — the protocol contract is independent of deployment topology.

**Alternatives considered**:
- *Separate service/container*: rejected in clarify — new deployment surface on constrained ARM hardware, duplicated auth infrastructure.

---

## R12. REST API versioning mechanism (backend)

**Decision**: **URL path prefix `/api/v1/`** for the versioned surface. Existing unversioned paths remain available unchanged as legacy routes with v1-compatible behavior (dual registration / delegation to the versioned implementation). springdoc produces **one OpenAPI 3.x document per active version plus a root index** (FR-044, constitution III).

**Rationale**:
- The issue mandates URL-based versioning; the audit (A6) confirms no versioning mechanism exists anywhere today, so there is no prior convention to preserve.
- Legacy routes stay byte-compatible for the webclient (SC-006): the dual-ID alias layer (R3) keeps numeric IDs on unversioned routes while `/api/v1/…` speaks UUIDs.
- Deprecation signalling (`Deprecation` / `Sunset` headers) on legacy routes with a documented sunset period (FR-043); additive changes stay within v1, breaking changes create a new major version (FR-045) — exactly constitution principle III.
- The three versioning axes (REST API, sync protocol, domain schema) remain independent (issue §5): the sync service's `X-Sabi-Sync-Version` is negotiated separately from the URL major, and Flyway schema evolution is internal.

**Alternatives considered**:
- *Header/query-parameter versioning*: rejected — less discoverable, not what the issue asked for, harder to document per-version with springdoc.
- *Versioning only new endpoints, never touching legacy*: rejected — the issue explicitly requires the backend to adopt URL versioning with a migration path (FR-041/FR-043), not merely add new routes.

---

## R13. Local schema migration discipline

**Decision**: The local SQLite schema is **versioned with forward-only migrations**, executed at app start via GRDB `MigrationManager`, idempotent, and never silently downgraded.

**Rationale**:
- Mirrors the project's Flyway discipline for the server schema (constitution VII) and spec A2's implications — the two schemas evolve independently but with the same governance mindset.
- Forward-only + idempotent means an app update can never lose local data by rolling back schema; a failed migration leaves the previous version intact (FR-002/FR-008: existing data must remain intact).
- Because local tables mirror the canonical domain (same entity names/relationships, R2), mapping to/from the backend stays small and auditable (FR-013).

**Alternatives considered**:
- *Unversioned "create if not exists" schema*: rejected — no evolution path, silent drift between app versions.
- *Automatic migration with rollback*: rejected — rollback risks data loss on a user's local dataset; forward-only is the safe default.
