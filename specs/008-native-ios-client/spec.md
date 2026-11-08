# Feature Specification: Native iOS Client — Offline-First with Bidirectional Sabi Synchronization

**Feature Branch**: `008-native-ios-client`  
**Created**: 2026-11-07  
**Status**: Draft  
**Input**: User description: "https://github.com/StefanSchubert/sabi/issues/38 — Implementing a native mobile client (iOS): specify a standalone, offline-first iOS application with optional bidirectional synchronization against the existing Sabi backend. Specification and architecture analysis task only — no implementation."

---

## Overview

### Problem Statement

Sabi is today only reachable through its browser-based webclient. Recording data at the aquarium — a measurement after adding livestock, an observation at night, a water change on the weekend — means fumbling with a browser, and every operation depends on network connectivity. Without connectivity (home network outage, travel, weak signal) no data can be recorded at all, and users either skip recording or keep it in notebooks that never make it into Sabi.

Additionally, there is no client that owns its data locally: every Sabi client today is a thin frontend over the backend. For an open-science project whose value depends on the completeness and reliability of collected aquarium data, this is a structural weakness — the more frictionless and resilient data capture is, the better the scientific dataset becomes.

The issue (StefanSchubert/sabi#38) explicitly requires that the new client **not** be another backend-dependent frontend: it must be a standalone application with a persistent local database that works fully offline, while optionally synchronizing bidirectionally with the existing Sabi backend.

### Proposed Solution

A native iOS application as an independent, offline-first Sabi client:

1. **Local ownership**: a persistent local database is the primary source for all application operations. Creating, editing, and deleting aquarium data never depends on backend availability.
2. **Optional cloud**: the app is fully usable without a Sabi account (local-only mode). Existing users sign in and synchronize their existing data; local-first users can link an account later with a carefully defined merge process.
3. **Bidirectional synchronization** from the initial release, implemented as a dedicated backend synchronization service that is architecturally decoupled from the existing CRUD REST endpoints and carries its own protocol versioning.
4. **REST API versioning**: the backend adopts URL-based versioning (`/api/v1/…`); existing unversioned endpoints remain available as legacy routes so the current webclient keeps working unchanged.
5. **Transparency**: the app always shows local persistence status, backend reachability, pending changes, sync progress, failures, and unresolved conflicts.

### Business Value

- **Higher data quality for open science**: offline-capable, low-friction recording increases the volume and completeness of the structured aquarium dataset that Sabi exists to collect.
- **Resilience**: users lose no data when the network or backend is unavailable — a core reliability property for a project running on climate-friendly Raspberry Pi hardware.
- **Independent evolution**: the iOS app, the existing webclient, and future clients (e.g. Android) can be released independently once a stable, versioned synchronization contract exists.
- **Data sovereignty and portability**: users can move their data between devices and keep it even without an account.

---

## Scope

### In Scope (this specification)

- Complete product specification of the native iOS application: user stories, functional and non-functional requirements, success criteria.
- User journeys for (a) existing Sabi users and (b) new local-only users.
- Architecture analysis and recommendations, as explicitly required by the issue:
  - offline-first application architecture,
  - local persistence and data migration strategy (with alternatives evaluated),
  - bidirectional synchronization architecture (dedicated sync service),
  - proposed synchronization protocol and conflict model,
  - REST API versioning and migration strategy (including a repository-wide audit of the existing API — performed as part of this specification, see A6),
  - authentication and account-linking concept (based on the audited existing auth infrastructure, see A7),
  - privacy and consent model (local-only / account+sync / open-science contribution),
  - testing strategy (offline, interruption, concurrency, multi-client scenarios),
  - open architectural questions with alternatives, trade-offs, and recommendations,
  - proposed implementation sequence with logical milestones.

### Out of Scope (this iteration)

- **Implementation of the iOS application** — this task is strictly analysis, specification, and architectural recommendation (per issue §10).
- **Modifications to existing backend, webclient, database, or production code**, database migrations, and changes to existing REST endpoints — these are follow-up implementation tasks derived from this specification.
- **Android or other mobile clients** — separate feature; the synchronization protocol must nevertheless be designed platform-neutrally so future clients can reuse it.
- **Real-time synchronization** (push, websockets) — explicitly not required for the initial release; sync is trigger-based (startup, local change, user request, connectivity restoration).
- **Analytical functionality inside the app** — Sabi does not duplicate analysis that external tools (including LLM-based systems) can provide; the app focuses on collecting, maintaining, structuring, and exporting reliable data.
- **Catalogue administration features** (entry approval/rejection) — these remain webclient-only admin functions.

---

## Clarifications

### Session 2026-11-07

- Q: How should stable identifiers for synchronized records be assigned — keep existing server IDs and issue client-generated UUIDs for offline records (hybrid), or migrate all entities to UUIDs? → A: **Full UUID migration**: all domain entities use UUIDs as their canonical identifier; the versioned API and the synchronization service operate on UUIDs exclusively. Legacy unversioned routes keep their numeric-ID behavior via a dual-ID alias layer, so the existing webclient is unaffected. The breaking schema migration itself is a follow-up implementation task (milestone M0), not part of this specification task.
- Q: What observability requirements (metrics, logging, alerts) must the new synchronization service fulfill? → A: **Project standard** — Prometheus metrics for sync operations (operation duration, success/failure rate, pending backlog size per data category), structured logs without PII (per the project's GDPR logging rules), and alerts on sync failures and backlog growth. Consistent with constitution principle V and the existing Prometheus/Grafana setup; no distributed tracing in v1.
- Q: In which format should the app write data for export/recovery (device change) — in the project's existing AI-JSON export format or in an app-specific format? → A: **AI-JSON format** — the existing AI JSON export format (spec 001, versioned via `sabiSchemaVersion`) is the portable file format for both export and import. One canonical data representation shared by webclient and iOS app; no second format language is introduced.
- Q: Should the new synchronization service run as a component within the existing sabi-server deployment or as a separate service? → A: **Within sabi-server** — a new component inside the existing deployment (Docker Compose, ARM-compatible), sharing authentication and database infrastructure; no new deployment surface on Raspberry Pi hardware.
- Q: For what maximum data volume per user should the synchronization mechanism (pagination, bulk sizes, local indexing) be dimensioned? → A: **50,000 measurements** — the design ceiling is 50,000 measurements per user (≈ 10 years of intensive operation, multiple tanks); pagination/bulk sizes and local indexing are dimensioned accordingly. The SC-003 budget (10,000 in < 10 min) remains the test criterion.

---

## User Scenarios & Testing

### User Story 1 — Manage My Aquarium Completely Offline, Without an Account (Priority: P1)

A new user installs the app and starts using it immediately — no registration, no sign-in, no network required. They create an aquarium (name, volume, type), add livestock (e.g. a clownfish with size history), record measurements against parameter definitions, log aquarium events, dosing and maintenance records, and plague observations. Everything works with the device in airplane mode. The app keeps all data locally across restarts and reboots, queues every change for later synchronization, and never blocks the user interface.

**Why this priority**: This is the foundation of the entire feature — "offline first" and "local ownership" are mandatory principles (issue §1). Without a fully functional local-only app, there is nothing to synchronize. This story alone delivers a viable MVP: a complete aquarium data manager that works on any device, anywhere.

**Independent Test**: Install the app on a device in airplane mode (no network at all). Create an aquarium, add fish and coral with size/growth history, record measurements, events, dosing, a water change, and a plague record; edit and delete entries; restart the app and verify all data is intact. Verify no operation ever requires or attempts a network connection.

**Acceptance Scenarios**:

1. **Given** a freshly installed app with no account and no network, **When** the user creates an aquarium (name, volume, type), **Then** the aquarium is saved locally and appears in the tank list.
2. **Given** a local aquarium, **When** the user adds livestock (fish/coral/invertebrate) including size entries and catalogue references, **Then** the records are saved locally with all details (role, size history, polyp condition, water sensitivity where applicable).
3. **Given** a local aquarium, **When** the user records a measurement (parameter, value, unit, timestamp), an event, a dosing entry, or a maintenance record, **Then** all records are saved locally and listed chronologically.
4. **Given** any local record, **When** the user edits or deletes it, **Then** the change is persisted locally immediately and the pending-change count increases accordingly.
5. **Given** data created in a previous session, **When** the user restarts the app or reboots the device, **Then** all data is fully intact and unchanged.
6. **Given** the app in use, **When** a synchronization process runs (or would run), **Then** the user interface remains fully responsive and no operation is blocked by synchronization.
7. **Given** a low disk space situation on the device, **When** the user attempts to save data, **Then** a clear error is shown and no existing data is corrupted.

---

### User Story 2 — Existing Sabi User: Sign In and Sync My Existing Data (Priority: P1)

An existing Sabi user signs in with their account (email/password or the already-supported Google sign-in). The app then performs an initial synchronization that downloads all of their server-side data — aquariums, livestock with history, measurements, events, dosing/maintenance, plague records, profile — into the local database. The user sees progress per data category, can continue using already-downloaded parts while the rest is still downloading, and an interrupted initial sync resumes where it left off without re-downloading completed parts.

**Why this priority**: The value proposition for the largest existing user group — they must not start with an empty app. Initial synchronization is the gateway that makes the iOS client a real alternative to the webclient rather than a parallel notebook. Together with US1 this forms the complete initial release core.

**Independent Test**: Sign in with an account that has existing data on the server (at least one tank, livestock, and measurements). Verify the initial sync completes with visible per-category progress; verify the local data matches the server data (spot-check counts and values); kill the app mid-download, restart, and verify the sync resumes without re-downloading completed parts and without duplicating data.

**Acceptance Scenarios**:

1. **Given** the app with no account, **When** an existing Sabi user signs in successfully (email/password or Google), **Then** the app is linked to their account and offers/starts the initial synchronization.
2. **Given** an in-progress initial sync, **When** the user views the sync status, **Then** progress is shown per data category (e.g. "measurements: 4,200 / 10,000") and the overall state is "initial sync in progress".
3. **Given** an interrupted initial sync (app termination, network loss), **When** the user reconnects and the app resumes, **Then** the sync continues from the interruption point; completed parts are not re-downloaded and no data is duplicated.
4. **Given** a completed initial sync, **When** the user opens their aquariums and records, **Then** all server-side data is available locally and editable offline.
5. **Given** a re-run of the initial sync (e.g. after a device restore), **When** it completes, **Then** the local data is consistent with the server without duplicates or corruption.
6. **Given** a sign-in attempt with invalid credentials, **When** the user submits them, **Then** a clear error is shown, no partial account state is created, and the app remains usable in local-only mode.

---

### User Story 3 — Bidirectional Synchronization of Changes (Priority: P2)

A user with a linked account works on the iOS app at home and edits data in the webclient at work. When connectivity is available, changes flow in both directions: local changes are uploaded, remote changes are downloaded, deletions propagate, and the two clients converge. Synchronization runs on app startup, after relevant local changes, on explicit user request, and when connectivity is restored. It is incremental — only changes since the last acknowledged point are exchanged. Failures (network, server) trigger retries; partially failed batches do not lose the successfully processed parts.

**Why this priority**: Bidirectional synchronization is explicitly part of the initial release (issue §4) and is what makes the two clients interchangeable views on one dataset. It depends on US1 (local changes to sync) and US2 (an account to sync against), but delivers the core "one dataset, multiple clients" value on its own.

**Independent Test**: With a linked account and completed initial sync: (a) create/modify/delete records in the app while offline, go online, and verify they appear in the webclient; (b) make changes in the webclient, trigger a sync in the app, and verify they appear locally; (c) delete an aquarium in the webclient and verify the deletion propagates to the app; (d) kill the network mid-sync and verify retry and eventual consistency.

**Acceptance Scenarios**:

1. **Given** pending local changes and an available connection, **When** synchronization runs (startup/change/explicit/connectivity), **Then** the local changes are uploaded and acknowledged, and the pending-change count decreases accordingly.
2. **Given** remote changes made in the webclient, **When** synchronization runs, **Then** the remote changes are downloaded and visible locally.
3. **Given** a record deleted in one client, **When** synchronization completes, **Then** the deletion is visible in the other client (deletion propagation).
4. **Given** a synchronization that fails partway (network drop, server error), **When** the next synchronization runs, **Then** it retries from the last acknowledged point; successfully processed changes are not re-applied and not lost.
5. **Given** a batch in which some changes fail server-side validation, **When** the sync completes, **Then** the successful changes are acknowledged and persisted while the failed ones remain pending with a visible error.
6. **Given** repeated or re-sent synchronization requests (e.g. after a timeout), **When** they are processed, **Then** no duplicate records or side effects occur (idempotency).
7. **Given** the app terminated during synchronization, **When** it starts again later, **Then** no local data is lost or corrupted and synchronization resumes safely.

---

### User Story 4 — Local-First User Links an Account Later, Without Data Loss (Priority: P2)

A user who has been working locally for weeks creates (or links) a Sabi account and enables synchronization. The app must merge the locally maintained data with any existing server-side data carefully: it detects potential duplicates (e.g. the same aquarium or fish maintained on both sides), shows the user what matches and what does not, and lets them decide how to resolve differences. Nothing is silently overwritten on either side.

**Why this priority**: This journey is mandatory (issue §3.2) and is where naive implementations destroy user data — a local-first user's weeks of offline records must survive account linking. It depends on US1 and the sync engine (US3), but is a distinct, testable merge workflow.

**Independent Test**: Create substantial local data (tank + livestock + measurements) in local-only mode. Sign in with an account that has different data on the server (another tank, plus one "similar" fish/tank to trigger duplicate detection). Verify the merge review shows: clearly new local items, clearly new remote items, and suspected duplicates with both versions; resolve each (keep one / keep both / pick fields); verify the final state on both clients matches the user's decisions and that no data was silently dropped.

**Acceptance Scenarios**:

1. **Given** local-only data and a newly linked account with empty server-side data, **When** the user enables synchronization, **Then** all local data is uploaded as new server-side data without a merge review (nothing to merge).
2. **Given** local data and server-side data that share no entities, **When** the user enables synchronization, **Then** both data sets are combined (union) and the user sees a summary of what was added from each side.
3. **Given** suspected duplicate entities on both sides (e.g. same species in a tank with the same name), **When** the merge review runs, **Then** each suspected duplicate is presented with both versions and the user chooses: keep local, keep remote, or keep both as separate records.
4. **Given** a suspected duplicate the user resolves as "same entity", **When** the resolution is confirmed, **Then** the records are merged with a field-level comparison where values differ, and the surviving record keeps a single stable identity on both clients.
5. **Given** any merge, **When** it completes, **Then** the user sees a final summary (what was uploaded, downloaded, merged, and what remains pending) and no local data was silently overwritten.
6. **Given** the merge review, **When** the user cancels it, **Then** synchronization with the account remains disabled and all local data is untouched.

---

### User Story 5 — Synchronization Status and Error Feedback (Priority: P2)

At any time the user can see, in one place: whether data is persisted locally, whether the backend is reachable (including IPv4/IPv6 home-network situations), when the last successful synchronization happened, how many local changes are pending, whether a sync is currently running, which operations failed, and which conflicts await resolution. Reachability and "everything synchronized" are shown as separate facts — a reachable backend does not mean all changes are synced.

**Why this priority**: Transparency is a mandatory principle (issue §1, §4.4). Users of an offline-first app must always be able to answer "is my data safe and where does it stand?" — this is the trust foundation for the whole feature and a distinct, testable UI surface.

**Independent Test**: In each of the states (offline / online-not-synced / syncing / failed sync / unresolved conflict), open the status surface and verify the correct combination of indicators; simulate a failure and an unresolved conflict and verify they are visible until resolved; verify the "last successful sync" timestamp updates after a successful run.

**Acceptance Scenarios**:

1. **Given** the app in any state, **When** the user opens the sync status, **Then** they see: local persistence status, backend reachability, last successful sync time, pending change count, in-progress indicator, failed operations, and unresolved conflicts — each as a separate, clearly labelled fact.
2. **Given** a reachable backend with pending local changes, **When** the user views the status, **Then** reachability is shown as "reachable" while pending changes are still counted — the two dimensions are not conflated.
3. **Given** a failed synchronization, **When** the user views the status, **Then** the failure is shown with a human-readable reason and the failed changes remain pending (not lost).
4. **Given** an unresolved conflict, **When** the user views the status, **Then** the conflict is listed and tapping it opens the resolution view.
5. **Given** a home network where only IPv6 (or only IPv4) reaches the backend, **When** connectivity is checked, **Then** reachability reflects the actually working path without false "offline" states.

---

### User Story 6 — Data Portability: Move My Data to a New Device (Priority: P3)

A user buys a new iPhone. They export their complete local dataset from the old device (file) and restore it on the new one — or, if they have a linked account, simply sign in on the new device and let synchronization bring the data. In both paths the user can verify that everything arrived (record counts per category) and continues working without data loss.

**Why this priority**: Data portability is a mandatory principle (issue §1) and the safety net for local-only users who never link an account. It reuses the export/recovery capability of US1 and the sync of US2, hence P3 — but it is the answer to "what happens to my data when I change devices?"

**Independent Test**: On device A: create data, export to a file. On device B (fresh install): import the file and verify per-category record counts match; edit one record on B, re-export, and verify the change round-trips. For the account path: sign in on device B and verify synchronization restores the dataset.

**Acceptance Scenarios**:

1. **Given** local data on device A, **When** the user exports it, **Then** they receive a portable file covering all locally maintained data types.
2. **Given** the exported file on a fresh install of device B, **When** the user imports it, **Then** all data is restored and per-category counts are shown for verification.
3. **Given** a linked account, **When** the user signs in on device B, **Then** synchronization restores the complete dataset without manual export.
4. **Given** an interrupted import, **When** the user retries, **Then** the import completes without duplicating or corrupting data.

---

### User Story 7 — Open Science Consent: I Decide What Is Shared (Priority: P3)

A user understands, at a glance, three separate things: (1) their data is stored locally on the device; (2) with a linked account, data is synchronized to their own Sabi backend account (private cloud backup/sync); (3) contributing data to the Sabi Open Science project is a separate, explicit opt-in that can be given and revoked at any time. The app explains what data is synchronized, what data may be used for scientific evaluation, and how consent can be managed.

**Why this priority**: Issue §8 mandates that registration, cloud backup/sync, and open-science consent are **not** conflated. This is a trust and compliance requirement (GDPR-adjacent, open-science ethics) that rides on the account feature but is a distinct, testable consent workflow.

**Independent Test**: In local-only mode verify no open-science prompts exist at all. Link an account and verify sync works without any consent prompt being required for sync itself. Grant open-science consent, verify the state is visible and recorded; revoke it, verify the revocation takes effect and is visible.

**Acceptance Scenarios**:

1. **Given** local-only usage, **When** the user uses the app, **Then** no data leaves the device and no open-science consent is requested or implied.
2. **Given** a linked account, **When** synchronization runs, **Then** synchronization does not require open-science consent and does not imply any data contribution.
3. **Given** the consent screen, **When** the user grants open-science contribution, **Then** the consent (scope and time) is recorded and visible in the app.
4. **Given** an active consent, **When** the user revokes it, **Then** the revocation takes effect and is visible; previously contributed data handling follows the documented policy.
5. **Given** any state, **When** the user opens "what data is where?", **Then** they see a plain-language explanation of local storage, account synchronization, and open-science usage.

---

### Edge Cases

- **Network drops during initial or incremental sync**: sync must resume from the last acknowledged point; completed parts are not re-downloaded; no duplicates.
- **App termination or OS-killed process mid-sync** (including low-battery shutdown): local database and pending-change queue must remain intact; next start resumes safely.
- **Very large initial datasets** (e.g. 10,000+ measurements): sync must be paginated/bulk and resumable; progress must remain meaningful; the UI must not freeze.
- **Concurrent edits of the same record on both clients**: detected via version metadata; user is presented with both versions (see conflict model, A5).
- **Delete-vs-edit**: a record deleted on one side but edited on the other after the deletion — surfaced to the user, not silently resolved.
- **Two independently created "similar" records** (e.g. two clownfish added offline on two devices): treated as additive, separate records — never merged automatically.
- **Clock skew** between device and server: ordering/conflict detection must not rely on wall-clock timestamps alone.
- **Token expiry while offline for weeks**: re-authentication is required on reconnect; local data must be unaffected and pending changes preserved.
- **Backend unreachable for extended periods**: the app remains fully functional; status shows "offline"; no error spam.
- **IPv6-only or IPv4-only home networks** (Raspberry Pi backend): connectivity detection must handle dual-stack correctly.
- **Protocol version mismatch** (old app vs. newer server, or vice versa): the app must degrade gracefully with a clear message (e.g. "app update required") rather than corrupting data.
- **Storage exhaustion on the device**: writes fail with a clear error; existing data stays intact.
- **Bulk deletion** (aquarium with thousands of measurements): tombstones/deletions propagate efficiently without degrading other sync operations.
- **Merge review abandoned mid-way**: local data untouched, sync with the account stays disabled until explicitly re-enabled.

---

## Requirements

### Functional Requirements

#### Local Operation (Offline-First)

- **FR-001**: The application MUST support full create/read/update/delete operations for all core data types — aquariums/tanks, livestock (fish, corals, invertebrates including size/growth history, polyp condition, water sensitivity, departure records), measurements, aquarium events/observations, dosing and maintenance records, and plague/disease records — without any network connectivity.
- **FR-002**: The application MUST persist all local data in a durable local store that survives application restarts and device reboots.
- **FR-003**: All local data operations MUST be transactional: a failed operation leaves no partial state (atomic commit or rollback).
- **FR-004**: The application MUST maintain a durable queue of local changes not yet synchronized; pending changes MUST survive crashes, terminations, and reboots.
- **FR-005**: The application MUST be fully usable without a Sabi account (local-only mode); no feature of the core data management MAY require an account.
- **FR-006**: Synchronization MUST run without blocking the user interface; no user operation MAY wait for a network operation.
- **FR-007**: The application MUST support exporting the complete local dataset to a portable file in the project's AI-JSON export format (versioned via `sabiSchemaVersion`) and restoring from such a file.
- **FR-008**: The application MUST handle device storage constraints gracefully: writes fail with a clear error and existing data MUST remain intact.
- **FR-009**: Reference data (units, parameter definitions, catalogue entries) MUST be available locally for offline use and refreshed from the server; it is read-only in the application.

#### Accounts and Initial Data Acquisition

- **FR-010**: Existing Sabi users MUST be able to sign in with their existing account (email/password) and/or via the already-supported OIDC provider (Google), reusing the existing backend authentication infrastructure.
- **FR-011**: After sign-in, the application MUST perform an initial synchronization that downloads all of the user's server-side data (aquariums, livestock with history, measurements, events, dosing/maintenance, plague records, profile) into the local store.
- **FR-012**: The initial synchronization MUST report progress per data category, MUST be resumable after interruption without re-downloading completed parts, and MUST be idempotent (re-runs create no duplicates or corruption).
- **FR-013**: The mapping between backend domain entities and the application's local model MUST be explicit and documented; the application MUST NOT introduce a second, incompatible interpretation of the existing domain model.
- **FR-014**: Sign-in failures MUST leave the application fully usable in local-only mode with no partial account state.

#### Bidirectional Synchronization

- **FR-015**: The application MUST synchronize data bidirectionally (local→server and server→local) with the existing Sabi backend from the initial release.
- **FR-016**: Synchronization MUST be triggerable by application startup, relevant local data changes, explicit user request, and restoration of network connectivity.
- **FR-017**: Synchronization MUST be incremental: only changes since the last acknowledged synchronization point are exchanged.
- **FR-018**: Deletions MUST propagate to the other client (deletion propagation).
- **FR-019**: Synchronization operations MUST be idempotent: repeated or re-sent requests MUST NOT produce duplicate records or side effects.
- **FR-020**: The backend MUST acknowledge successfully processed changes; unacknowledged changes MUST be retried.
- **FR-021**: Partial failures in a synchronization batch MUST NOT lose unrelated successful changes (per-item status within a batch).
- **FR-022**: Synchronization MUST detect concurrent modifications and handle them according to the conflict model (FR-032…FR-036).
- **FR-023**: Synchronization MUST recover safely after application termination or interrupted transfers: no corruption, no lost pending changes.
- **FR-024**: Synchronization MUST be implemented as a dedicated backend synchronization service, architecturally decoupled from the existing CRUD REST endpoints and from client-specific domain models; it is responsible for the synchronization contract and for mapping between client representations and the canonical backend domain model.

#### Synchronization Protocol

- **FR-025**: The protocol MUST use stable identifiers for all synchronized entities that remain valid across clients and backend systems, including records created offline. Identifiers are UUIDs in the versioned API and synchronization service; legacy numeric identifiers remain available as aliases on legacy routes during the migration period.
- **FR-026**: The protocol MUST carry per-entity version/revision metadata sufficient to detect concurrent modifications without relying on wall-clock timestamps alone.
- **FR-027**: The protocol MUST use tombstones for deleted entities so that deletions can be propagated to all clients.
- **FR-028**: The protocol MUST support incremental synchronization via cursors or equivalent checkpoint mechanisms per data category.
- **FR-029**: The protocol MUST define idempotency and duplicate-request handling (idempotency keys or equivalent).
- **FR-030**: The protocol MUST define retry behavior and acknowledgement semantics, including partial batch failures.
- **FR-031**: The protocol MUST define ordering and consistency guarantees, including behavior under device/server clock skew.
- **FR-032**: The protocol MUST have its own versioning strategy, independent of REST API versions and internal domain schema versions; incompatible protocol changes MUST require a new protocol version, and clients MUST handle version mismatch gracefully.

#### Conflict Handling

- **FR-033**: The conflict model MUST distinguish additive records (e.g. two independently created measurement records) from concurrent modifications of the same entity/field; additive records are NOT conflicts.
- **FR-034**: Additive records MUST merge automatically without user interaction.
- **FR-035**: Concurrent modifications to the same master-data entity MUST be presented to the user with both versions for explicit resolution; a universal last-write-wins strategy is NOT permitted.
- **FR-036**: Delete-vs-edit conflicts (record deleted on one side, edited on the other) MUST be surfaced to the user when a newer edit exists.
- **FR-037**: Unresolved conflicts MUST be persisted and re-presented until resolved; they MUST NOT block unrelated synchronization operations.

#### Synchronization Status and User Feedback

- **FR-038**: The application MUST expose, in one place: local persistence status, backend reachability, last successful synchronization time, count of pending local changes, in-progress synchronization indicator, failed operations with human-readable reasons, and unresolved conflicts.
- **FR-039**: Backend reachability and synchronization completeness MUST be reported as separate dimensions (a reachable backend does NOT mean all changes are synchronized).
- **FR-040**: Connectivity detection MUST account for IPv4/IPv6 dual-stack networks (relevant for home-network Raspberry Pi backends) and MUST NOT report false "offline" states when a working path exists.

#### REST API Versioning (Backend Requirements)

- **FR-041**: The backend MUST introduce URL-based API versioning (e.g. `/api/v1/…`) for new clients; the dedicated synchronization service MUST be born versioned.
- **FR-042**: Existing unversioned endpoints MUST remain available as legacy routes with v1-compatible behavior; the existing webclient MUST NOT break as a side effect of introducing versioning.
- **FR-043**: Multiple API versions MUST be able to coexist during migration, with a defined deprecation process (deprecation signalling and eventual removal of deprecated routes).
- **FR-044**: OpenAPI documentation MUST cover each active API version (separate document per version plus an index), consistent with the constitution's OpenAPI 3.x mandate.
- **FR-045**: Additive, non-breaking changes MUST remain within the existing major version; a new major API version is required ONLY for breaking changes.

#### Authentication and Security

- **FR-046**: Authentication credentials MUST be stored in the platform's secure credential store (iOS Keychain); they MUST NOT be stored in plaintext or in unencrypted application storage.
- **FR-047**: Token renewal and expiration MUST be handled transparently; an expired token while offline MUST NOT corrupt local data or lose pending changes.
- **FR-048**: Logout MUST remove credentials from the device; local data retention after logout MUST follow the documented policy (local data remains on the device; the user can explicitly delete it).
- **FR-049**: Authorization boundaries MUST ensure a user can only read, modify, and synchronize their own data (server-side ownership checks on all synchronization operations).
- **FR-050**: All authentication and synchronization traffic MUST use TLS; error handling MUST NOT leak credentials or personal data.
- **FR-051**: Personal data (email addresses, user names) MUST NOT appear in application or server logs at INFO level or above (GDPR).

#### Privacy and Open Science

- **FR-052**: The application MUST keep three states separate and independently manageable: local-only use (no account), account + cloud synchronization, and explicit consent to contribute data to the Sabi Open Science project.
- **FR-053**: Contribution of aquarium data to the Open Science project MUST require explicit, informed consent and MUST be revocable at any time.
- **FR-054**: The application MUST explain, in plain language: which data is synchronized, which data may be used for scientific evaluation, and how consent can be managed.

#### Data Portability

- **FR-055**: Users MUST be able to recover their complete local dataset when changing devices (export from the old device, import into the new one, in the AI-JSON format per FR-007), with per-category record counts for verification.
- **FR-056**: Export/import MUST be idempotent and resumable: an interrupted import can be retried without duplication or corruption.

#### Observability (Backend)

- **FR-057**: The synchronization service MUST expose Prometheus metrics for sync operations (operation duration, success/failure rate, pending backlog size per data category), MUST emit structured logs without personal data (GDPR logging rules), and MUST support alerts on sync failures and backlog growth, consistent with constitution principle V.

### Non-Functional Requirements (ISO 25010) *(fill applicable rows)*

| ISO 25010 Merkmal         | Anforderung / Constraint für dieses Feature                              |
|---------------------------|--------------------------------------------------------------------------|
| Funktionale Eignung       | Volle CRUD-Parität zu den Kern-Datentypen des Webclients (Aquarien, Besatz inkl. Historie, Messungen, Events, Dosierung/Wartung, Plaguen) — offline. Synchronisation bidirektional inkl. Lösch-Propagation. Referenzdaten (Einheiten, Parameter, Katalog) offline verfügbar, read-only. |
| Leistungseffizienz        | Lokale Operationen < 100 ms wahrgenommene Antwortzeit. Initial-Sync eines typischen Datensatzes (≤ 10.000 Messungen) in < 10 min auf Mobilfunk mit sichtbarem Fortschritt. Inkrementeller Sync typischer Änderungsmengen in < 30 s. App bleibt auf Mittelklasse-Geräten flüssig; Sync läuft im Hintergrund ohne UI-Blockade. Design-Obergrenze: 50.000 Messungen pro Nutzer — Paginierung, Bulk-Größen und lokale Indexierung werden darauf dimensioniert (Clarifications 2026-11-07). |
| Kompatibilität            | iOS: Mindestversion wird im Plan festgelegt (Empfehlung: aktuelle Major-Version minus 2, siehe A10/Q5). Sync-Protokoll plattformneutral designed (Zukunft: Android, weitere Clients). Bestehender Webclient bleibt zu 100 % kompatibel (Legacy-Routes, FR-042). Sync-Protokoll-Versioning unabhängig von REST-API- und Schema-Versionen (FR-032). |
| Benutzbarkeit             | i18n mindestens Deutsch + Englisch (Konstitution IV), Konvention: alle 5 Projekt-Sprachen (de/en/es/fr/it) für neue UI-Texte. WCAG 2.1 Level AA. Sync-Status auf einen Blick verständlich (FR-038/FR-039). Kern-Workflows ≤ 3 Interaktionsschritte. |
| Zuverlässigkeit           | Zero-Data-Loss bei Unterbrechung/Beendigung (durable Outbox + transaktionale lokale Schreibvorgänge, FR-003/FR-004/FR-023). Idempotente Sync (FR-019). Recovery aus jedem unterbrochenen Zustand. Tombstone-Retention konfigurierbar (A4). Sync-Observability: Prometheus-Metriken, strukturierte Logs ohne PII, Alerts (FR-057). |
| Sicherheit                | Credentials ausschließlich im iOS Keychain (FR-046). TLS für alle Auth/Sync-Kommunikation (FR-050). Serverseitige Ownership-Checks auf allen Sync-Operationen (FR-049). Keine PII in Logs (FR-051). OWASP Dependency Check für App-Abhängigkeiten (Konstitution VI). |
| Wartbarkeit               | Lokales Schema versioniert mit Forward-Migrations (A2). Sync-Protokoll eigenständig versioniert (FR-032). Test-Coverage-Ziel ≥ 90 % für die Sync-Engine (Kern: Outbox, Cursor, Conflict-Detection). Signifikante Architekturentscheidungen als ADRs dokumentiert (Konstitution VII, Liste in A10). |
| Übertragbarkeit           | iOS-only in diesem Feature (Android = separates Feature, A10/Q6). Sync-Service und Protokoll müssen auf der bestehenden Backend-Infrastruktur (Raspberry Pi/ARM, Docker Compose) betreibbar sein ohne neue Zielplattformen. |

### Key Entities

- **Aquarium (Tank)**: the user's aquarium — name, volume, type/configuration; owned by exactly one user; root of most other entities.
- **Livestock record** (fish / coral / invertebrate): species with catalogue reference, role within the tank, size/growth history, polyp condition (corals), water sensitivity (invertebrates), departure records, photos; belongs to an aquarium.
- **Measurement**: a parameter value with unit and timestamp for an aquarium (time-series data; highest-volume entity).
- **Aquarium event / observation**: dated free-text or typed observation for an aquarium.
- **Dosing & maintenance record**: supplement/product dosing (manual/automatic, interval), water change events, activated-carbon filtering settings per tank.
- **Plague/disease record**: disease observation with status, remedies/treatments per aquarium.
- **Unit & parameter definition** (reference data): catalogue of measurable parameters and units; read-only, server-managed.
- **Catalogue entry** (reference data): community species catalogue entries (fish/coral/invertebrate) with i18n; read-only in the app.
- **Sync change record**: a pending or processed change — stable entity ID, operation (create/update/delete), payload reference, local revision, acknowledgement state.
- **Tombstone**: marker for a deleted entity — stable ID, deletion time, retention expiry; enables deletion propagation.
- **Sync checkpoint / cursor**: per-data-category marker of the last acknowledged synchronization point, enabling incremental sync.
- **Device/account link**: association between a local dataset and a Sabi account, including merge-review state for the local-first linking journey.
- **Consent record**: open-science contribution consent — scope, granted/revoked timestamps.

---

## Architecture & Protocol Analysis

> Per issue §9/§10 this section contains the required architecture analysis: proposals with evaluated alternatives, trade-offs, and recommendations. Concrete technology selection and code-level design belong to the subsequent `/speckit.plan` phase.

### A1. Offline-First Application Architecture (Proposal)

**Proposed architecture**: local-database-first with a durable outbox and a background synchronization engine.

- **Local database is the single source of truth for the UI.** Every read and write goes through the local store; the backend is never on the critical path of a user operation.
- **Outbox pattern**: every committed local change is written transactionally together with a durable pending-change record (the outbox). Synchronization consumes the outbox; nothing else may enqueue changes. This guarantees FR-003/FR-004 (atomicity, crash safety) because the data write and its sync record commit or roll back together.
- **Background sync engine** as a state machine: `idle → syncing → (success | partial-failure → retry with backoff)`. Triggers per FR-016 (startup, local change, explicit request, connectivity restoration). The engine never blocks the UI (FR-006) and is safe to terminate at any point (FR-023).
- **Read path for reference data**: units/parameters/catalogue are cached locally and refreshed opportunistically (FR-009).

**Why this shape**: it is the standard, proven pattern for offline-first clients (local ownership + outbox + background sync), it maps 1:1 onto the mandatory principles of issue §1, and it keeps all synchronization complexity in one component that can be tested in isolation (A9).

**Rejected alternative**: "backend-first with local cache" (write-through to backend, local copy as cache) — rejected because it violates "local ownership": writes would depend on backend availability, contradicting FR-001/FR-005.

### A2. Local Persistence and Data Migration Strategy (Proposal)

**Requirement on the solution**: a persistent, transactional, locally embedded store with versioned schema evolution, capable of handling time-series data (measurements) efficiently and queryable for reporting/export.

**Evaluated options**:

| Option | Strengths | Weaknesses | Verdict |
|--------|-----------|------------|---------|
| **Embedded relational store (SQLite-based)** | SQL is the same language as the canonical backend model (MariaDB) → explicit, reviewable entity mapping (FR-013); mature transactional integrity; strong tooling for indexed time-series queries; well-understood migration discipline (versioned forward migrations) | Schema must be managed in-app; no object-graph convenience | **Recommended** |
| Object graph / Core Data style | iOS-native conveniences, relationships as objects | Weaker direct control over SQL/indexes for time-series; harder to keep an explicit mapping to the canonical backend model; migration tooling less transparent | Not recommended for this domain |
| File-based (JSON/documents) | Simple to implement | No transactional integrity, poor concurrent-write safety, expensive queries over large time series, weak migration story | Rejected (violates FR-003/FR-002 quality bar) |

**Implications (per issue §2)**:
- **Data integrity**: transactional writes with the outbox in the same transaction (A1); WAL-mode journaling for crash safety.
- **Migrations**: the local schema is versioned; migrations are forward-only, executed on app start, and must be idempotent. This mirrors the project's Flyway discipline for the server schema (constitution VII) and keeps the two schemas independently evolvable.
- **Long-term maintainability**: because the local model uses SQL tables that mirror the canonical domain (same entity names, same relationships), the mapping layer to/from the backend stays small and auditable — a direct answer to FR-013 ("no second, incompatible interpretation of the domain model").

### A3. Bidirectional Synchronization Architecture (Proposal)

**Dedicated synchronization service** (FR-024), per issue §4.1:

- A new backend component that owns the **synchronization contract** (protocol, versioning, endpoints) and the **mapping** between client representations and the canonical domain model. It is architecturally decoupled from the existing CRUD REST endpoints: the iOS client talks to the sync service (plus authentication), not to the legacy CRUD API.
- **Born versioned**: as a new service it starts directly under the versioned URL scheme (e.g. `/api/v1/sync/…`), so it never needs a legacy alias.
- **Server-side change tracking**: the service maintains per-user change tracking (change log / version metadata) so that "changes since checkpoint" queries are efficient and stable.
- **Single canonical mapping**: all clients (today iOS, later others) map through the same service to the same canonical model — this is what makes independent client evolution (issue §1) possible.
- **Deployment**: runs within the existing backend deployment (Docker Compose, ARM-compatible) — no new target platform (constitution VIII).

**Rejected alternative**: reusing the existing CRUD endpoints as the synchronization protocol (explicitly warned against in issue §4.1) — rejected because CRUD endpoints are request/response oriented without change tracking, cursors, tombstones, or idempotency semantics; bolting sync onto them would couple the client to the CRUD contract and prevent independent evolution.

### A4. Synchronization Protocol (Proposal)

The protocol must satisfy FR-025…FR-032. Proposed design:

- **Stable identifiers (FR-025)** — *full UUID identity* (Clarifications 2026-11-07): all domain entities use **UUIDs as their canonical identifier** across clients and backend systems. Existing numeric IDs are migrated to UUID-backed entities (breaking schema change, follow-up task M0). During the migration period, legacy unversioned routes keep exposing numeric IDs through a **dual-ID alias layer** so the existing webclient is unaffected; the versioned API and the synchronization service operate on UUIDs only. Offline-created records receive client-generated UUIDs that are valid from creation — no ID reassignment on upload.
- **Version metadata (FR-026)**: a per-entity **monotonic revision counter** (server-authoritative on upload, client-local offline) — not wall-clock timestamps — so concurrent-modification detection is correct under clock skew.
- **Tombstones (FR-027)**: deletions produce tombstone records that propagate like any other change. Retention is a configurable operational parameter (recommendation: 180 days); a tombstone may only be purged after all linked clients have acknowledged it.
- **Incremental sync via cursors (FR-028)**: per-data-category checkpoints; each sync round exchanges "changes since cursor C" in both directions, then advances the cursors only for acknowledged changes.
- **Idempotency (FR-029)**: every uploaded change batch carries an idempotency key; re-sent batches are detected and produce no duplicate effects.
- **Retry & acknowledgement (FR-030)**: batches are acknowledged with **per-item status** (success / validation-failed / conflict), so partial failures never lose successful items (FR-021). Failed items stay in the outbox with their error for retry or user attention.
- **Ordering & consistency (FR-031)**: within one entity, the revision counter defines order; across entities no global ordering is promised — eventual consistency per entity. Documented guarantee: after a fully acknowledged sync round, both sides hold the same set of entities and revisions (modulo unresolved conflicts).
- **Protocol versioning (FR-032)**: the protocol carries its own version identifier, negotiated at sync start. Incompatible changes → new protocol version; older clients receive a graceful "update required" outcome instead of data corruption. The three versioning axes — REST API version, sync protocol version, domain schema version — are explicitly **independent** (issue §5).

### A5. Conflict Model (Proposal)

Per issue §4.3: **no universal last-write-wins.** Three conflict classes with distinct handling (FR-033…FR-037):

| Class | Example | Detection | Resolution |
|-------|---------|-----------|------------|
| **C1 — Additive records** | Two devices each create a measurement; two "clownfish" added offline on different devices | Same entity type, different stable IDs — never a conflict | **Automatic merge** (union). No user interaction. |
| **C2 — Concurrent modification of the same entity** | App edits a fish's size while the webclient edits the same fish's notes | Same stable ID, revision mismatch on both sides | **User-assisted**: both versions shown side by side; user picks per field or per record. Until resolved, the conflict is persisted and re-presented (FR-037); unrelated sync continues. |
| **C3 — Delete vs. edit** | Aquarium deleted in webclient; a measurement added to it offline in the app | Tombstone vs. newer revision | **User-assisted** when a newer edit exists on the other side (present deletion + pending edits; user decides). If no newer edit exists, the tombstone propagates automatically. |

**Rationale**: C1 shows that "two independently created measurement records are normally separate records, not conflicting modifications" (issue §4.3) — treating them as conflicts would make offline use unusable. C2/C3 protect master data (livestock records, aquariums) where silent overwrites would corrupt the scientific dataset.

### A6. REST API Versioning Strategy (Proposal + Audit Results)

**Repository-wide audit (performed for this specification, issue §5)**:
- All existing REST endpoints are **unversioned**: `api/tank`, `api/fish`, `api/coral`, `api/invertebrate`, `api/measurement`, `api/units`, `api/userprofile`, `api/auth`, `api/app`, `api/stats`, `api/plagues`, `api/aquarium_iot`, `api/admin/*`, `api/*/catalogue`, plus public report endpoints.
- **No URL-based versioning mechanism exists** (no `/v1/` or similar prefixes anywhere); no header/query-parameter versioning was found either.
- Authentication infrastructure already includes **OIDC (Google)** alongside the existing JWT scheme — relevant for A7.
- The domain model comprises ~45 JPA entities across tanks, livestock (fish/coral/invertebrate with history tables), measurements/parameters/units, events, dosing/maintenance, plagues/treatments, catalogue (with i18n), and user/account entities.

**Proposed strategy** (satisfies FR-041…FR-045):

1. **Legacy routes preserved**: existing unversioned paths remain available and keep serving v1-compatible behavior (dual registration or forwarding to the versioned implementation). The webclient is untouched.
2. **New clients use explicit versions**: the iOS app (via the sync service) and any future client use `/api/v1/…` exclusively.
3. **Coexistence**: v1 (legacy) and versioned routes run side by side during migration; both are documented.
4. **Deprecation management**: deprecated routes carry standard deprecation signalling (e.g. `Deprecation`/`Sunset` headers) and are removed only after a documented sunset period.
5. **OpenAPI**: one OpenAPI 3.x document per active version plus a root index (constitution III).
6. **Backward compatibility**: additive changes stay within v1; only breaking changes create a new major version — consistent with constitution principle III ("API-Änderungen MÜSSEN rückwärtskompatibel sein; Breaking Changes erfordern eine neue API-Versionsnummer").
7. **Three independent versioning axes** (issue §5): REST API version, sync protocol version (A4), and internal domain schema evolution (Flyway) are managed independently; none implicitly drives the others.

**Constitution/ADR assessment**: principle III already mandates backward-compatible evolution and new versions for breaking changes, so the URL-versioning strategy **does not require a constitution amendment**. ADRs are recommended (list in A10): sync service architecture, UUID identity migration strategy (incl. dual-ID legacy alias layer), conflict model, legacy-route coexistence mechanism.

---

### A7. Authentication and Account-Linking Concept (Proposal)

**Audit result**: the backend already implements (a) the existing JWT-based authentication (login returns a Bearer token; `JWTAuthorizationFilter` enforces it) and (b) **OIDC with Google** (`OidcAuthController`, `GoogleIdTokenValidator`, `OidcProviderLinkEntity`). A native client must not reuse browser-oriented flows (session cookies, ViewState-carrying forwards) — per issue §7.

**Proposed concept**:
- **Native sign-in paths**: (1) email/password against the existing login endpoint, receiving the Bearer token; (2) Google sign-in via the existing OIDC infrastructure. Both are server-side, token-based — no browser session is involved.
- **Secure storage (FR-046)**: tokens and the refresh material live exclusively in the iOS Keychain; nothing credential-related in plain app storage or logs.
- **Token lifecycle (FR-047)**: the app transparently renews tokens before expiry; if the device was offline beyond token validity, the user is prompted to sign in again on reconnect — local data and pending changes are untouched.
- **Logout (FR-048)**: removes credentials from the device; local data remains (offline-first principle) with an explicit, separate "delete local data" action.
- **Authorization (FR-049)**: all synchronization operations are server-side ownership-checked against the authenticated account — the sync service never accepts a user ID from the client payload.
- **Account linking for local-first users**: linking = sign-in + merge review (US4); the device/account link entity tracks state until the merge is confirmed or cancelled.

### A8. Privacy and Consent Model (Proposal)

Per issue §8, four strictly separated states — registration, cloud backup/sync, and open-science contribution are **never conflated**:

| State | Data location | Requires | User control |
|-------|---------------|----------|--------------|
| **S0 — Local-only** | Device only, no account | Nothing | Full; data never leaves the device |
| **S1 — Account + sync** | Device + user's own Sabi backend account | Sign-in (S0 → S1) | Revoke by logging out / deleting the account; local data stays (FR-048) |
| **S2 — Open-science contribution** | As S1, plus explicit consent recorded server-side | Explicit informed opt-in on top of S1 | Revocable at any time (FR-053) |
| **S3 — Export/backup files** | User-chosen storage (file) | Nothing | User-managed file |

The app explains in plain language what is synchronized (S1), what may be used for scientific evaluation (S2 only, and only what the user consented to), and how to change each state (FR-054). Personal account information and scientific data are treated as separate consent categories.

### A9. Testing Strategy (Proposal)

Per issue §9/13, the test strategy must cover:

1. **Offline tests**: full CRUD and export/import with network disabled (US1 acceptance scenarios); no operation may attempt or require a connection.
2. **Interruption/termination tests**: randomized app termination, network loss, and low-battery shutdown at arbitrary points during initial and incremental sync; assert zero data loss/corruption and safe resume (SC-004).
3. **Concurrency tests**: two clients (app + webclient, or two app instances) modifying the same entities simultaneously; assert C1 auto-merge, C2/C3 user-assisted resolution, no silent overwrites (SC-005).
4. **Multi-client round-trip tests**: create/modify/delete on each client, sync, and verify convergence to an identical entity set (modulo open conflicts).
5. **Protocol version-mismatch tests**: old client vs. new server and vice versa; assert graceful degradation, no corruption.
6. **Large-dataset performance tests**: initial sync of a dataset at the upper bound (e.g. 10,000+ measurements) within the performance budget (NFR table).
7. **Webclient regression**: the existing webclient test suite must remain 100 % green after any backend change introduced for versioning/sync (SC-006).
8. **Security tests**: ownership boundary checks on sync endpoints (cross-user access attempts rejected), TLS enforcement, no PII in logs.

### A10. Open Questions, Alternatives, and Recommendations

| # | Question | Alternatives | Trade-offs | Recommendation |
|---|----------|--------------|------------|----------------|
| Q1 | Canonical identity for synced entities | (a) Hybrid: existing server IDs stay canonical, offline records get client-generated UUIDs adopted on upload; (b) Full migration of all entities to UUIDs | (a) no breaking schema change, small sync-metadata layer; (b) uniform IDs everywhere but a large, risky migration of ~45 entities and all existing clients | **Resolved (2026-11-07): (b) Full UUID migration** — see Clarifications; legacy numeric IDs remain as dual-ID aliases on unversioned routes during the migration period (milestone M0) |
| Q2 | Tombstone retention period | Fixed (e.g. 180 days) vs. configurable operational parameter | Fixed is simpler; configurable allows tuning per deployment (Raspberry Pi storage) | **Configurable, default 180 days**; purge only after all linked clients acknowledged |
| Q3 | Sync service placement | (a) New component inside the existing `sabi-server` deployment; (b) Separate service/container | (a) simpler ops, shared auth/DB; (b) independent scaling but new deployment surface on constrained ARM hardware | **Resolved (2026-11-07): (a) inside sabi-server** — see Clarifications; split out only if load or team boundaries demand it |
| Q4 | Feature parity scope | (a) Core data management parity, catalogue administration stays web-only; (b) full parity including admin | (a) smaller surface, admin is a low-frequency expert workflow; (b) higher cost, little user value | **(a)** — documented in Scope (Out of Scope) |
| Q5 | Minimum iOS version | Current major minus 1 vs. minus 2 | Minus 1: larger user base, less API headroom; minus 2: more modern APIs, still broad coverage | **Minus 2**, to be fixed in the plan phase with device-coverage data |
| Q6 | Future client reuse of the sync service | Design platform-neutral now vs. iOS-specific first | Platform-neutrality costs little now (protocol is data-driven) and pays off for Android/other clients later | **Platform-neutral protocol** (already assumed in NFR Kompatibilität) |

### A11. Proposed Implementation Sequence (Milestones)

Logical sequence for the *follow-up implementation tasks* derived from this specification (not part of this task, per issue §10):

| Milestone | Content | User stories | Dependencies |
|-----------|---------|--------------|--------------|
| **M0** | Backend prerequisite: canonical UUID migration of the domain schema (Flyway, breaking), dual-ID alias layer so unversioned legacy routes keep numeric IDs, versioned API + sync service operate on UUIDs | — (backend) | — |
| **M1** | Local offline-first app: local store, migrations, full core CRUD, outbox, export/import | US1 (P1) | — |
| **M2** | Authentication (JWT + OIDC, Keychain) and initial synchronization with progress/resume; versioned sync service born | US2 (P1), US5 partial | M1, backend sync service |
| **M3** | Bidirectional incremental synchronization: cursors, tombstones, idempotency, conflict detection & resolution UX | US3 (P2), US5 (P2) | M2 |
| **M4** | Account linking for local-first users with merge review (duplicate detection, user-assisted resolution) | US4 (P2) | M3 |
| **M5** | Portability hardening (device change, verification) and open-science consent workflow | US6 (P3), US7 (P3) | M2/M4 |
| **M6** | REST API versioning rollout for existing endpoints: legacy aliases, deprecation signalling, multi-version OpenAPI; ADRs finalized | — (backend) | M2 (sync service defines the versioned pattern) |

M0 is the backend prerequisite for M2 (the sync service must be born on UUIDs). M1–M3 together constitute the **initial release** (offline app + sign-in/initial sync + bidirectional sync, per issue §4). M6 may proceed in parallel once the versioned pattern is established by the sync service, and must keep the webclient regression suite green at all times (SC-006).

---

## Success Criteria

### Measurable Outcomes

- **SC-001**: 100 % of core data operations (create/edit/delete for tanks, livestock, measurements, events, dosing/maintenance, plagues) succeed with the network completely disabled.
- **SC-002**: A new user can go from app install to first recorded measurement in under 5 minutes without creating an account.
- **SC-003**: Initial synchronization of a dataset up to 10,000 measurements completes in under 10 minutes on mobile broadband with visible per-category progress; an interrupted initial sync resumes without re-downloading completed parts.
- **SC-004**: In a standardized interruption test suite (random app termination, network loss, and low-battery shutdown during sync, 100 runs), zero records are lost or corrupted.
- **SC-005**: 100 % of concurrent-modification conflicts are either resolved automatically per the defined rules (C1) or explicitly resolved by the user (C2/C3); zero silent overwrites.
- **SC-006**: The existing webclient regression suite remains 100 % green after every backend change introduced for versioning and synchronization.
- **SC-007**: A user can move their complete dataset to a new device (export/import or sign-in) in under 15 minutes with 100 % record-level fidelity, verified by per-category counts.
- **SC-008**: In a usability check with 10 participants, ≥ 90 % correctly state the current synchronization situation (pending changes, last successful sync, failures) from the status surface alone, without support assistance.

---

## Assumptions

- **Distribution**: the app is free and distributed via the Apple App Store, consistent with Sabi's non-commercial open-science character.
- **Platform scope**: iOS only in this feature; Android and other clients are separate features, but the synchronization protocol is designed platform-neutrally (A10/Q6).
- **Synced data scope**: all data types the webclient manages for a user (tanks, livestock with history, measurements, events, dosing/maintenance, plague records, profile) are synchronized; reference/catalogue data (units, parameters, species catalogue) is read-only and refreshed from the server.
- **Export format**: the portable file for export/recovery uses the existing AI-JSON export format (spec 001), versioned via `sabiSchemaVersion`; the AI-JSON export must cover all core data types maintained by the app (coverage to be verified in the plan phase).
- **Data volume**: the design ceiling is 50,000 measurements per user (≈ 10 years of intensive operation); synchronization pagination, bulk sizes, and local indexing are dimensioned accordingly (Clarifications 2026-11-07).
- **Backend topology**: a single backend deployment (existing Docker Compose setup, Raspberry Pi/ARM); the sync service runs within it (A10/Q3). No multi-region or multi-instance replication is assumed.
- **Existing authentication is reusable**: the audited JWT + OIDC (Google) infrastructure can serve native sign-in without redesign (A7); only browser-specific flow aspects are not reused.
- **No real-time sync in v1**: trigger-based synchronization (startup, local change, explicit request, connectivity restoration) is sufficient; push notifications for "remote changes available" are out of scope.
- **Feature parity**: the app targets parity for core data management; catalogue administration (approve/reject) remains webclient-only (A10/Q4).
- **Data retention after logout**: local data remains on the device after logout (offline-first principle); deletion is an explicit user action (FR-048).
- **Server-side tombstone retention**: 180 days default, configurable (A10/Q2).
- **Minimum iOS version**: current major minus 2, finalized in the plan phase (A10/Q5).
- **Constitution**: no amendment required for the API versioning strategy (principle III already mandates backward-compatible evolution); ADRs are required for the major architectural decisions (A6, A10).

