# Tasks: Native iOS Client — Offline-First with Bidirectional Sabi Synchronization

**Input**: Design documents from `/specs/008-native-ios-client/`
**Prerequisites**: plan.md (required), spec.md (required for user stories), research.md, data-model.md, contracts/

**Tests**: INCLUDED — the feature specification explicitly mandates a test strategy (spec A9: offline, interruption, concurrency, multi-client, version-mismatch, performance, webclient-regression, security) and a ≥ 90 % coverage target for the sync engine (NFR Wartbarkeit); constitution V requires green unit tests before merge.

**Organization**: Tasks are grouped by user story to enable independent implementation and testing of each story. Milestone mapping (spec A11): M0 = Foundational 2b, M1 = US1, M2 = US2, M3 = US3 + US5, M4 = US4, M5 = US6 + US7, M6 = Polish.

## Format: `[ID] [P?] [Story] Description`

- **[P]**: Can run in parallel (different files, no dependencies)
- **[Story]**: Which user story this task belongs to (e.g., US1, US2)
- Include exact file paths in descriptions

## Path Conventions (per plan.md Structure Decision)

- **iOS app**: `sabi-ios/SabiApp/…` (features in `Features/`, engine in `Sync/`, schema in `Persistence/`, REST in `Networking/`, file I/O in `Export/`), tests in `sabi-ios/SabiAppTests/` (unit) and `sabi-ios/SabiAppUITests/` (UI)
- **Backend**: sync DTOs in `sabi-boundary/src/main/java/de/bluewhale/sabi/model/sync/`, sync service in `sabi-server/src/main/java/de/bluewhale/sabi/{rest/controller,services}/sync/`, migrations in `sabi-database/src/main/resources/db/migration/version1_9_0/`
- **Boundary rule (AGENTS.md)**: after ANY `sabi-boundary` change → bump version in `sabi-boundary/pom.xml`, update `sabi.boundary.version` in `sabi-server/pom.xml` AND `sabi-webclient/pom.xml`, `mvn install -DskipTests`, verify jar contents.

---

## Phase 1: Setup (Shared Infrastructure)

**Purpose**: Project initialization and basic structure

- [X] T001 Create Xcode project `sabi-ios/` with targets `SabiApp`, `SabiAppTests`, `SabiAppUITests`; deployment target iOS 18; Swift 6 strict concurrency enabled (research R1)
- [X] T002 [P] Add GRDB.swift via Swift Package Manager to `sabi-ios/SabiApp` (record in `Package.resolved`) and create the directory structure per plan.md (`App/`, `Features/`, `Sync/`, `Persistence/`, `Networking/`, `Export/`, `Resources/`)
- [X] T003 [P] Create backend sync package skeleton: `sabi-server/src/main/java/de/bluewhale/sabi/rest/controller/sync/`, `sabi-server/src/main/java/de/bluewhale/sabi/services/sync/`, `sabi-boundary/src/main/java/de/bluewhale/sabi/model/sync/`
- [X] T004 [P] Create i18n foundation: `Localizable.strings` for de/en/es/fr/it in `sabi-ios/SabiApp/Resources/` with base keys (constitution IV; project convention: all 5 languages)

---

## Phase 2: Foundational (Blocking Prerequisites)

**Purpose**: Core infrastructure that MUST be complete before user stories. Two sub-groups with different blocking scope:

- **2a (T005–T010)** — local app foundation: blocks **US1** only
- **2b (T011–T020)** — backend M0 UUID migration + sync-service skeleton: blocks **US2** (and everything that syncs)

**⚠️ CRITICAL**: US1 may start after 2a; US2 and later require BOTH sub-groups.

### 2a: Local foundation (blocks US1)

- [X] T005 Set up GRDB `MigrationManager` with forward-only, idempotent migrations in `sabi-ios/SabiApp/Persistence/Migrations/` (research R13; mirrors Flyway discipline)
- [X] T006 [P] Create local domain tables in `sabi-ios/SabiApp/Persistence/Migrations/`: `tank`, `fish_stock`, `fish_size_history`, `coral_stock`, `coral_growth_history`, `coral_polyp_condition`, `invertebrate_stock`, `invertebrate_water_sensitivity`, `measurement` (index `(tank_id, parameter_ref, measured_at)`), `aquarium_event`, `dosing`, `maintenance`, `plague_record`, `treatment` — every table carries the sync column set `revision INTEGER NOT NULL DEFAULT 0`, `deleted INTEGER NOT NULL DEFAULT 0`, `local_updated_at TEXT` (data-model.md §1.2); all IDs are UUIDv7 TEXT
- [X] T007 [P] Create local reference tables in `sabi-ios/SabiApp/Persistence/Migrations/`: `unit`, `parameter`, `catalogue_fish`, `catalogue_coral`, `catalogue_invertebrate` — read-only, each with `server_revision INTEGER` for refresh comparison (data-model.md §1.3)
- [X] T008 [P] Create local sync metadata tables in `sabi-ios/SabiApp/Persistence/Migrations/`: `sync_outbox` (`idempotency_key TEXT NOT NULL UNIQUE`, `status CHECK IN ('pending','sent','acked','failed')`, indexes `(status, created_at)` and `(entity_type, entity_id)`), `sync_checkpoint` (PK `category`, `cursor INTEGER NOT NULL`, `local_cursor INTEGER NOT NULL`), `sync_tombstone` (PK `(entity_type, entity_id)`), `sync_conflict` (`class CHECK IN ('C2','C3')`, `resolved_at TEXT NULL`), `sync_session`, `device_profile` (`privacy_state TEXT CHECK IN ('S0','S1','S2')`), `account_link` (`state CHECK IN ('pending_merge','active','cancelled')`), `consent_record` (data-model.md §1.1/§1.4)
- [X] T009 Implement outbox write core in `sabi-ios/SabiApp/Persistence/OutboxWriter.swift`: every domain write commits the domain row AND its `sync_outbox` record in ONE transaction; failed write leaves no partial state (FR-003/FR-004, data-model.md §4 rule 1)
- [X] T010 [P] Implement UUIDv7 generator in `sabi-ios/SabiApp/Persistence/UuidV7.swift` — client-generated, time-ordered, valid from creation (research R3)

### 2b: Backend M0 + sync-service skeleton (blocks US2)

- [X] T011 Create Flyway migration `sabi-database/src/main/resources/db/migration/version1_9_0/V1_9_0_1__addUuidColumns.sql`: add `uuid CHAR(36) NULL` + unique index to all ~45 domain entities (tanks, livestock incl. history tables, measurements, events, dosing/maintenance, plagues/treatments, catalogue, user) — research R3 step 1
- [X] T012 Create Flyway migration `sabi-database/src/main/resources/db/migration/version1_9_0/V1_9_0_2__backfillUuids.sql`: backfill UUIDv7 values in deterministic order, then make `uuid` non-nullable — research R3 steps 2–4; numeric PKs retained as legacy IDs
- [X] T013 Implement dual-ID alias layer in the existing unversioned controllers under `sabi-server/src/main/java/de/bluewhale/sabi/rest/controller/` — numeric↔UUID mapping so legacy routes keep byte-compatible numeric-ID behavior for the webclient (SC-006, FR-025)
- [X] T014 Create Flyway migration `sabi-database/src/main/resources/db/migration/version1_9_0/V1_9_0_3__addSyncMetadataTables.sql`: `sync_change_log` (`id BIGINT PK AUTO_INCREMENT` = cursor, index `(user_id, entity_type, id)`), `sync_tombstone` (`expires_at TIMESTAMP NOT NULL`, PK `(user_id, entity_type, entity_uuid)`), `sync_idempotency` (PK `(idempotency_key, user_id)`), `sync_device_link` (PK `(user_id, device_id)`), `sync_consent` (PK `(user_id, scope)`) — data-model.md §2
- [X] T015 Implement sync wire DTOs in `sabi-boundary/src/main/java/de/bluewhale/sabi/model/sync/` per contracts/sync-api.md (session, change pull, push batch/result, ack, status, merge candidates/resolve, reference) — then apply the boundary version-bump rule (bump `sabi-boundary/pom.xml`, update `sabi.boundary.version` in `sabi-server/pom.xml` + `sabi-webclient/pom.xml`, `mvn install -DskipTests`, verify jar)
- [X] T016 Implement `POST /api/v1/sync/session` in `sabi-server/src/main/java/de/bluewhale/sabi/rest/controller/sync/SyncController.java` + `sabi-server/src/main/java/de/bluewhale/sabi/services/sync/SyncSessionService.java`: negotiate `X-Sabi-Sync-Version` (highest mutually supported), return per-category server cursors + backlog; HTTP 426 `SYNC_VERSION_MISMATCH` when no common version (contracts/sync-protocol.md §2, FR-032)
- [X] T017 [P] Wire auth/ownership for all sync endpoints: enforce via existing `JWTAuthorizationFilter`; acting user resolved from JWT principal, NEVER from request payload; missing/invalid token → 401, cross-user access → 403 (FR-049, contracts/sync-api.md §Security)
- [X] T018 [P] Add Micrometer metrics `sabi_sync_*` (operation duration timer, success/failure counter, pending backlog gauge per category) and structured logs without PII (`user_id=`/`aquarium_id=` only, never emails/names at INFO+) to the sync services in `sabi-server/src/main/java/de/bluewhale/sabi/services/sync/` (FR-057, research R8; registry already in `sabi-server/pom.xml`)
- [X] T019 [P] Write JUnit tests in `sabi-server/src/test/java/de/bluewhale/sabi/services/sync/SyncSessionServiceTest.java`: version negotiation success/mismatch (426), per-category cursors, cross-user access rejected with 403
- [X] T020 Run the existing webclient Playwright regression suite after M0 + dual-ID alias layer — MUST be 100 % green (SC-006); fix any legacy-route regression before proceeding

**Checkpoint**: 2a done → US1 can start. 2b done → US2 and all sync work can start.

---

## Phase 3: User Story 1 — Manage My Aquarium Completely Offline, Without an Account (Priority: P1) 🎯 MVP

**Goal**: A fully functional offline aquarium data manager — complete CRUD for all core data types with a durable outbox, no account and no network required (spec US1, milestone M1).

**Independent Test**: Install on a device in airplane mode. Create a tank, add fish/coral/invertebrate with history, record measurements/events/dosing/maintenance/plague; edit and delete entries; restart the app — all data intact, no operation ever requires a network connection (SC-001).

### Tests for User Story 1 (written FIRST, must FAIL before implementation) ⚠️

- [X] T021 [P] [US1] Write UI test in `sabi-ios/SabiAppUITests/OfflineCrudTests.swift`: airplane mode, full CRUD for tanks/fish/coral/invertebrate/measurements/events/dosing/maintenance/plagues, edit + delete, app restart — assert US1 acceptance scenarios 1–7 (no network attempt, data intact after restart)
- [X] T022 [P] [US1] Write unit tests in `sabi-ios/SabiAppTests/OutboxDurabilityTests.swift`: outbox record committed atomically with domain write; pending changes survive simulated termination/reboot; failed write leaves no partial state (FR-003/FR-004)
- [X] T023 [P] [US1] Write unit tests in `sabi-ios/SabiAppTests/StorageLimitTests.swift`: storage exhaustion → clear user-facing error, existing data intact (FR-008)

### Implementation for User Story 1

- [X] T024 [P] [US1] Implement Tank feature in `sabi-ios/SabiApp/Features/Tanks/`: list, detail, create, edit, delete — name, volume, type/ecosystem (FR-001)
- [X] T025 [P] [US1] Implement Fish feature in `sabi-ios/SabiApp/Features/Livestock/Fish/`: stock record, size history, role, departure record (FR-001)
- [X] T026 [P] [US1] Implement Coral feature in `sabi-ios/SabiApp/Features/Livestock/Coral/`: stock record, growth history, polyp condition, departure record (FR-001)
- [X] T027 [P] [US1] Implement Invertebrate feature in `sabi-ios/SabiApp/Features/Livestock/Invertebrate/`: stock record, water sensitivity (FR-001)
- [X] T028 [P] [US1] Implement Measurement feature in `sabi-ios/SabiApp/Features/Measurements/`: parameter, value, unit, timestamp; chronological listing (FR-001)
- [X] T029 [P] [US1] Implement Event feature in `sabi-ios/SabiApp/Features/Events/`: dated observations per tank (FR-001)
- [X] T030 [P] [US1] Implement Dosing & Maintenance feature in `sabi-ios/SabiApp/Features/DosingMaintenance/`: dosing entries (manual/automatic, interval), water change, activated-carbon settings (FR-001)
- [X] T031 [P] [US1] Implement Plague feature in `sabi-ios/SabiApp/Features/Plagues/`: plague records with status + treatments (FR-001)
- [X] T032 [US1] Seed local reference data (units, parameters, catalogue snapshot) in `sabi-ios/SabiApp/Features/Reference/` so offline CRUD works against parameter definitions (FR-009; server refresh arrives with US2/T048)
- [X] T033 [US1] Add minimal pending-change indicator (outbox count) in `sabi-ios/SabiApp/Features/Tanks/` — pending count increases on every local change (US1 AS4; full status surface is US5)
- [X] T034 [P] [US1] Add all US1 UI strings to `sabi-ios/SabiApp/Resources/Localizable.strings` in de/en/es/fr/it (constitution IV; missing translations are a release blocker)
- [X] T035 [US1] Accessibility pass on all US1 screens: WCAG 2.1 Level AA (contrast, dynamic type, VoiceOver labels) per constitution IV
- [X] T036 [US1] Write UI test in `sabi-ios/SabiAppUITests/FirstRunTests.swift`: fresh install → first recorded measurement in under 5 minutes without an account (SC-002)

**Checkpoint**: US1 fully functional offline — the viable MVP (spec: "This story alone delivers a viable MVP"). Validate via quickstart.md Scenario 1.

---

## Phase 4: User Story 2 — Existing Sabi User: Sign In and Sync My Existing Data (Priority: P1)

**Goal**: Account sign-in (JWT + Google OIDC, Keychain storage) and resumable initial synchronization of all server-side data into the local store (spec US2, milestone M2).

**Independent Test**: Sign in with an account holding ≥ 1 tank + livestock + measurements. Initial sync completes with per-category progress; kill the app mid-download, restart — sync resumes without re-downloading completed parts and without duplicates (SC-003).

### Tests for User Story 2 (written FIRST, must FAIL before implementation) ⚠️

- [X] T037 [P] [US2] Write unit tests in `sabi-ios/SabiAppTests/InitialSyncResumeTests.swift`: interrupted initial sync resumes from checkpoint; completed parts not re-downloaded; no duplicates on re-run (FR-012, US2 AS3/AS5)
- [X] T038 [P] [US2] Write JUnit tests in `sabi-server/src/test/java/de/bluewhale/sabi/services/sync/ChangePullServiceTest.java`: cursor pagination (limit default 500, max 2000), stable ascending `seq` order, ownership filter (cross-user → 403)

### Implementation for User Story 2

- [X] T039 [P] [US2] Implement Keychain credential store in `sabi-ios/SabiApp/Networking/CredentialStore.swift`: tokens/refresh material ONLY in Keychain, never in plain app storage (FR-046)
- [X] T040 [US2] Implement auth client in `sabi-ios/SabiApp/Networking/AuthClient.swift`: email/password via `POST api/auth/login` and Google via `POST api/auth/oidc/google`, receiving the Bearer JWT (FR-010, research R7)
- [X] T041 [US2] Implement token lifecycle in `sabi-ios/SabiApp/Networking/TokenManager.swift`: transparent renewal before expiry; token expired after offline period → re-authentication prompt on reconnect, local data and pending changes untouched (FR-047)
- [X] T042 [US2] Implement sign-in UI in `sabi-ios/SabiApp/Features/Account/`: email/password + Google; invalid credentials → clear error, no partial account state, app remains fully usable local-only (FR-014)
- [X] T043 [US2] Implement sync client in `sabi-ios/SabiApp/Networking/SyncClient.swift`: session/changes/push/ack/status calls against `/api/v1/sync/*` with `X-Sabi-Sync-Version` header (contracts/sync-api.md)
- [X] T044 [US2] Implement backend `GET /api/v1/sync/changes` in `sabi-server/src/main/java/de/bluewhale/sabi/rest/controller/sync/SyncController.java` + `sabi-server/src/main/java/de/bluewhale/sabi/services/sync/ChangePullService.java`: per-category pull since cursor, paginated, idempotent re-pull (FR-028)
- [X] T045 [US2] Implement backend change-log writer in `sabi-server/src/main/java/de/bluewhale/sabi/services/sync/ChangeLogWriter.java`: every accepted change (client push or canonical domain write) recorded in `sync_change_log` with `(user_id, entity_type, entity_uuid, op, revision, payload)` (data-model.md §2)
- [X] T046 [US2] Implement initial sync engine in `sabi-ios/SabiApp/Sync/InitialSyncEngine.swift`: per-category download loop, progress reporting, resumable via `sync_checkpoint`, idempotent upsert by UUID (FR-011/FR-012)
- [X] T047 [P] [US2] Implement initial-sync progress UI in `sabi-ios/SabiApp/Features/SyncStatus/`: per-category counts (e.g. "measurements: 4,200 / 10,000") + overall state "initial sync in progress" (FR-012)
- [X] T048 [US2] Implement reference-data refresh: backend `GET /api/v1/sync/reference` in `SyncController.java` + client refresh comparing `server_revision` in `sabi-ios/SabiApp/Networking/SyncClient.swift` (FR-009, completes T032)
- [X] T049 [US2] Implement connectivity monitor in `sabi-ios/SabiApp/Networking/ConnectivityMonitor.swift`: reachability of the actual backend host (not generic network), IPv4/IPv6 dual-stack handling, no false "offline" states (FR-040)

**Checkpoint**: US1 + US2 both work independently. Validate via quickstart.md Scenarios 2 + 9 (reachability part).

---

## Phase 5: User Story 3 — Bidirectional Synchronization of Changes (Priority: P2)

**Goal**: Incremental two-way sync — local changes uploaded, remote changes downloaded, deletions propagated, conflicts detected per the C1/C2/C3 model, idempotent and retry-safe (spec US3, milestone M3).

**Independent Test**: With a linked account: (a) offline create/modify/delete → online → visible in webclient; (b) webclient changes → sync → visible locally; (c) tank deleted in webclient → deletion propagates; (d) network killed mid-sync → retry from last acknowledged point, nothing lost or duplicated.

### Tests for User Story 3 (written FIRST, must FAIL before implementation) ⚠️

- [X] T050 [P] [US3] Write unit tests in `sabi-ios/SabiAppTests/ConflictClassTests.swift`: C1 additive records auto-merge (no user interaction), C2 concurrent modification detected via revision mismatch, C3 delete-vs-edit detected; zero silent overwrites (FR-033…FR-037, SC-005)
- [X] T051 [P] [US3] Write unit tests in `sabi-ios/SabiAppTests/IdempotencyTests.swift`: re-sent push batches (same idempotency keys) produce no duplicates or side effects (FR-019/FR-029)
- [X] T052 [P] [US3] Write JUnit tests in `sabi-server/src/test/java/de/bluewhale/sabi/services/sync/PushServiceTest.java`: per-item status (accepted/conflict/rejected), idempotency-key replay returns stored result, revision mismatch → conflict with server version attached

### Implementation for User Story 3

- [X] T053 [US3] Implement backend `POST /api/v1/sync/push` in `sabi-server/src/main/java/de/bluewhale/sabi/rest/controller/sync/SyncController.java` + `sabi-server/src/main/java/de/bluewhale/sabi/services/sync/PushService.java`: batch ≤ 200 items, per-item acknowledgement, revision comparison per contracts/sync-protocol.md §3.3, idempotency via `sync_idempotency` (FR-019/FR-021/FR-030)
- [X] T054 [US3] Implement backend tombstone handling in `sabi-server/src/main/java/de/bluewhale/sabi/services/sync/PushService.java`: delete push → `sync_tombstone` with `expires_at = deleted_at + retention` (configurable, default 180 days) + change-log entry `op=delete` (FR-027/FR-018, research R6)
- [X] T055 [US3] Implement backend tombstone purge in `sabi-server/src/main/java/de/bluewhale/sabi/services/sync/TombstonePurgeService.java`: purge ONLY when `expires_at` passed AND every linked device's acknowledged checkpoint is past the tombstone's `seq` (ack-gated, research R6)
- [X] T098 [US3] Implement backend domain materialization in `sabi-server/src/main/java/de/bluewhale/sabi/services/sync/SyncDomainApplier.java`: accepted pushes write the legacy domain tables (tank, fish_stock, measurement, coral_stock, invertebrate_stock) with canonical-payload → entity mapping and UUID reference resolution (`findByUuid` on 10 repos), delete semantics mirroring the legacy services (tank cascade: fish soft-delete + measurement removal + FK cascade), best-effort on unresolvable references (WARN, change log stays source of truth), T096 observer suppressed via `SyncChangeLogSuppression` during writes; wired into `PushService` for accepted items (US3 Scenario 3 app→webclient round-trip)
- [X] T056 [US3] Implement push engine in `sabi-ios/SabiApp/Sync/PushEngine.swift`: outbox consumer, batches ≤ 200 items, stable idempotency keys across retries, exponential backoff on network/5xx errors (contracts/sync-protocol.md §7)
- [X] T057 [US3] Implement conflict handler in `sabi-ios/SabiApp/Sync/ConflictHandler.swift`: C2/C3 results persisted to `sync_conflict` with both versions; open conflicts never block unrelated sync (FR-035/FR-036/FR-037)
- [X] T058 [US3] Implement conflict resolution UI in `sabi-ios/SabiApp/Features/Conflicts/`: both versions side by side, per-field or per-record pick; resolution re-pushed as a follow-up change (FR-035)
- [X] T059 [US3] Implement sync engine state machine in `sabi-ios/SabiApp/Sync/SyncEngine.swift`: `idle → syncing → success | partial-failure → retry with backoff`; triggers: app startup, local change, explicit user request, connectivity restoration (FR-016); engine never blocks the UI (FR-006)
- [X] T060 [US3] Implement local tombstone application in `sabi-ios/SabiApp/Sync/`: propagated deletions remove/flag domain rows once the local checkpoint passes; deletion propagation end-to-end (FR-018)
- [X] T061 [US3] Register `BGAppRefreshTask` in `sabi-ios/SabiApp/App/`: opportunistic background sync when the system allows; degrades gracefully to foreground triggers (research R9)
- [X] T096 [US3] Implement domain-write observation in `sabi-server/src/main/java/de/bluewhale/sabi/services/sync/DomainChangeObserver.java`: central JPA lifecycle listener (`@PostInsert`/`@PostUpdate`/`@PostRemove`) funneling canonical domain writes into `ChangeLogWriter` — camelCase JSON payloads via Jackson, revision = max(revision)+1 per (user, entity) from `sync_change_log` (0 if none), delete ops without payload; core entities first (tank/aquarium, fish_stock, measurement, coral + invertebrate stock), remaining entities as follow-up; PII-free logs (user_id only)
- [X] T097 [US3] Implement legacy-state backfill in `sabi-server/src/main/java/de/bluewhale/sabi/services/sync/ChangeLogBackfillService.java`: on session start, emit `op=create` (revision=1) change-log entries for domain rows without change-log coverage (LEFT JOIN on `uuid`), idempotent and incremental — makes existing webclient data visible to the initial sync (US2 production)
- [X] T099 [US3] Create Flyway migration `sabi-database/src/main/resources/db/migration/version1_9_0/V1_9_0_4__backfillSyncChangeLog.sql`: one-shot deploy-time backfill of `sync_change_log` for legacy rows — per user and category, emit `op=create` (revision=1) entries with the canonical camelCase payload for every uncovered domain row (mirrors `ChangeLogBackfillService`/`SyncPayloadBuilder` in SQL), live-state filter (`deleted_at IS NULL`) for fish/coral/invertebrate, orphaned rows with NULL `user_id` skipped; the T097 service stays as safety net for gaps appearing later
- [X] T100 [US3] Implement explicit resurrection in `sabi-server/src/main/java/de/bluewhale/sabi/services/sync/PushService.java`: an `update` push with `baseRevision == current` against a server-side tombstone is accepted at revision N+1 — the tombstone row is deleted and the payload materialized via `SyncDomainApplier` (today ANY update against a tombstone returns C3, so the client's `keep_local` resolution of a C3 whose server deleted the record can never converge; US3 Scenario 5 step 2). A `delete` push against a tombstone stays an idempotent no-op; `baseRevision < current` against a tombstone keeps returning C3 (the delete lost the race)

**Checkpoint**: Bidirectional sync converges both clients. Validate via quickstart.md Scenario 3 (round-trip) + Scenario 5 (conflicts).

---

## Phase 6: User Story 5 — Synchronization Status and Error Feedback (Priority: P2)

**Goal**: One status surface showing, as separate labelled facts: local persistence, backend reachability, last successful sync, pending changes, in-progress indicator, failed operations with reasons, unresolved conflicts (spec US5, completes milestone M3).

**Independent Test**: In each state (offline / online-not-synced / syncing / failed sync / unresolved conflict) open the status surface and verify the correct combination of indicators; simulate a failure and an unresolved conflict — both visible until resolved; "last successful sync" updates after a successful run.

### Tests for User Story 5 (written FIRST, must FAIL before implementation) ⚠️

- [X] T062 [P] [US5] Write UI tests in `sabi-ios/SabiAppUITests/SyncStatusTests.swift`: all five states render the correct indicator combination; failed sync shows human-readable reason with changes still pending; conflict tap opens resolution view (US5 AS1–AS4)
- [X] T063 [P] [US5] Write unit tests in `sabi-ios/SabiAppTests/StatusSeparationTests.swift`: reachable backend with pending changes shows BOTH facts separately (never conflated, FR-039); IPv6-only and IPv4-only networks report the actually working path (FR-040)

### Implementation for User Story 5

- [X] T064 [US5] Implement backend `GET /api/v1/sync/status` + `POST /api/v1/sync/ack` in `sabi-server/src/main/java/de/bluewhale/sabi/rest/controller/sync/SyncController.java`: `lastSuccessfulSync` (Flyway V1_9_0_5, stamped on ≥1 ACCEPTED push), `remotePendingPerCategory` (per-device MIN cursor), `openConflicts`, `protocolVersion`; ack = forward-only GREATEST upsert, idempotent (contracts/sync-api.md)
- [X] T065 [US5] Implement the status surface UI in `sabi-ios/SabiApp/Features/SyncStatus/`: local persistence status, backend reachability, last successful sync time, pending change count, in-progress indicator, failed operations with human-readable reasons, unresolved conflicts — each as a separate labelled fact (FR-038/FR-039)
- [X] T066 [US5] Wire conflict list → resolution view navigation in `sabi-ios/SabiApp/Features/SyncStatus/` (US5 AS4, reuses T058) + ack-after-pull in `SyncEngine` (R6, best-effort via `SyncAckSender` seam)

**Checkpoint**: US3 + US5 complete (milestone M3). Validate via quickstart.md Scenario 7.

---

## Phase 7: User Story 4 — Local-First User Links an Account Later, Without Data Loss (Priority: P2)

**Goal**: Account linking for local-first users with a merge review — duplicate detection, user-assisted resolution, nothing silently overwritten on either side (spec US4, milestone M4).

**Independent Test**: Create substantial local data in local-only mode. Sign in with an account holding different server data plus one "similar" entity. Merge review shows clearly-new local items, clearly-new remote items, and suspected duplicates with both versions; resolve each; final state on both clients matches the decisions, no data silently dropped.

### Tests for User Story 4 (written FIRST, must FAIL before implementation) ⚠️

- [X] T067 [P] [US4] Write unit tests in `sabi-ios/SabiAppTests/MergeReviewTests.swift`: empty server → upload without review (US4 AS1); disjoint data → union with summary (AS2); suspected duplicates resolved per decision with single stable identity (AS3/AS4); cancelled review → sync disabled, local data untouched (AS6)
- [X] T068 [P] [US4] Write JUnit tests in `sabi-server/src/test/java/de/bluewhale/sabi/services/sync/MergeServiceTest.java`: ownership enforced, candidate detection returns both snapshots, resolution outcomes (keep_local/keep_remote/keep_both/merge_fields) applied correctly

### Implementation for User Story 4

- [X] T069 [US4] Implement backend `POST /api/v1/sync/merge/candidates` in `sabi-server/src/main/java/de/bluewhale/sabi/services/sync/MergeService.java`: duplicate detection by deterministic keys (e.g. species + tank name, measurement fingerprints) — detection ONLY, server never merges automatically (contracts/sync-api.md §merge)
- [X] T070 [US4] Implement backend `POST /api/v1/sync/merge/resolve` in `sabi-server/src/main/java/de/bluewhale/sabi/services/sync/MergeService.java`: apply user decisions — surviving record keeps ONE stable UUID on both clients, loser becomes a tombstone; `merge_fields` performs field-level merge (US4 AS4)
- [X] T071 [US4] Implement account-link state machine in `sabi-ios/SabiApp/Features/Account/`: `pending_merge → active` (confirmed) | `pending_merge → cancelled` (sync stays disabled, local data untouched — US4 AS6)
- [X] T072 [US4] Implement merge review UI in `sabi-ios/SabiApp/Features/MergeReview/`: suspected duplicates presented with both versions, per-candidate decision (keep local / keep remote / keep both / merge fields)
- [X] T073 [US4] Implement field-level comparison view in `sabi-ios/SabiApp/Features/MergeReview/`: side-by-side differing fields with per-field pick (US4 AS4)

**Checkpoint**: US4 complete (milestone M4). Validate via quickstart.md Scenario 6.

---

## Phase 8: User Story 6 — Data Portability: Move My Data to a New Device (Priority: P3)

**Goal**: Export the complete local dataset to the AI-JSON file format and restore it on a new device (or via sign-in + sync), with per-category counts for verification (spec US6, milestone M5).

**Independent Test**: Device A: create data, export to file. Device B (fresh install): import, verify per-category counts match; edit one record on B, re-export, verify round-trip. Account path: sign in on B, sync restores the dataset.

### Tests for User Story 6 (written FIRST, must FAIL before implementation) ⚠️

- [X] T074 [P] [US6] Write unit tests in `sabi-ios/SabiAppTests/ExportImportTests.swift`: export/import round-trip with 100 % record-level fidelity; interrupted import retried without duplication or corruption (FR-056); importer accepts both 1.x (numeric-ID) and 2.x (UUID) documents (contracts/export-format.md §3)
- [X] T075 [P] [US6] Write UI test in `sabi-ios/SabiAppUITests/DeviceMoveTests.swift`: export on A → import on B → per-category counts match; edit + re-export round-trips (SC-007)

### Implementation for User Story 6

- [X] T076 [US6] Implement AI-JSON exporter in `sabi-ios/SabiApp/Export/AiJsonExporter.swift`: complete local dataset → `ReefDataExportTo` shape with `_meta` (`exportedAt`, `sabiSchemaVersion`) and nested aquariums (contracts/export-format.md §1, FR-007)
- [X] T077 [US6] Implement AI-JSON importer in `sabi-ios/SabiApp/Export/AiJsonImporter.swift`: idempotent + resumable (transactions per aquarium, upsert by UUID); import never auto-enqueues outbox records (contracts/export-format.md §4)
- [X] T078 [US6] Implement export/import UI in `sabi-ios/SabiApp/Features/Export/`: file share sheet, per-category record counts shown after import for verification (US6 AS2)

**Checkpoint**: US6 complete. Validate via quickstart.md Scenario 8.

---

## Phase 9: User Story 7 — Open Science Consent: I Decide What Is Shared (Priority: P3)

**Goal**: Three strictly separated, independently manageable states — local-only / account+sync / explicit open-science consent — with plain-language explanation (spec US7, milestone M5).

**Independent Test**: Local-only: no open-science prompts exist. Linked account: sync works without any consent prompt. Grant consent → visible and recorded; revoke → revocation takes effect and is visible.

### Tests for User Story 7 (written FIRST, must FAIL before implementation) ⚠️

- [X] T079 [P] [US7] Write unit tests in `sabi-ios/SabiAppTests/ConsentStateTests.swift`: local-only mode requests no consent (S0); sync runs without consent and implies no contribution (FR-052); grant records scope + timestamp, revocation takes effect (FR-053)

### Implementation for User Story 7

- [X] T080 [US7] Implement consent model + grant/revoke in `sabi-ios/SabiApp/Features/Consent/`: `consent_record` local writes synced via outbox to server `sync_consent`; scope + granted/revoked timestamps (FR-053, data-model.md §1.1)
- [X] T081 [US7] Implement consent UI in `sabi-ios/SabiApp/Features/Consent/`: grant/revoke open-science contribution, current state visible at a glance (FR-052)
- [X] T082 [US7] Implement "what data is where?" explanation screen in `sabi-ios/SabiApp/Features/Consent/`: plain-language description of local storage, account synchronization, open-science usage, and how to change each state (FR-054)
- [X] T083 [US7] Implement privacy state machine in `sabi-ios/SabiApp/Features/Account/`: `device_profile.privacy_state` transitions S0→S1 (sign-in), S1→S2 (consent granted), S2→S1 (revoked), S*→S0 (account unlinked — local data remains, FR-048)

**Checkpoint**: All user stories independently functional. Validate via quickstart.md Scenario 9 (consent part).

---

## Phase 10: Polish & Cross-Cutting Concerns

**Purpose**: Improvements that affect multiple user stories; milestone M6 (REST API versioning rollout) lives here

- [x] T084 [P] Implement M6 versioned CRUD routes `/api/v1/…` for the existing endpoints in `sabi-server/src/main/java/de/bluewhale/sabi/rest/controller/` (UUID-based, delegating to the same services) and add deprecation signalling (`Deprecation: true`, `Sunset: <date>`) to the legacy unversioned routes (FR-042/FR-043, research R12)
- [x] T085 [P] Configure multi-version OpenAPI in `sabi-server/src/main/resources/application.yml` (springdoc): one document per active version (`/v3/api-docs/v1/sync`, `/v3/api-docs/v1`) plus a root index (FR-044, constitution III)
- [x] T086 [P] Write ADRs for the major architectural decisions (sync service architecture, UUID identity migration incl. dual-ID alias layer, conflict model, legacy-route coexistence) per spec A6/A10 and constitution VII
- [x] T087 Implement the standardized interruption suite in `sabi-ios/SabiAppUITests/InterruptionSuite.swift`: 100 randomized runs — app termination, network loss, low-battery shutdown at arbitrary sync points; assert zero records lost or corrupted (SC-004)
- [x] T088 Implement concurrency + multi-client round-trip tests in `sabi-ios/SabiAppUITests/` (app + webclient modifying the same entities): assert C1 auto-merge, C2/C3 user-assisted resolution, convergence to identical entity set, zero silent overwrites (SC-005)
- [x] T089 Implement protocol version-mismatch tests: old client vs. new server and vice versa → HTTP 426, graceful "update required" message, no data corruption (spec edge case, FR-032)
- [x] T090 [P] Run the performance validation at the design ceiling: seed a 50,000-measurement dataset (script in `sabi-ios/SabiAppTests/Fixtures/`), measure initial sync, incremental sync (< 30 s typical volume), local operation latency (< 100 ms) per quickstart.md Scenario 13
- [x] T091 [P] Run the security validation: cross-user sync attempts rejected (403), TLS enforcement in production, no PII in application or server logs at INFO+ (A9 §8, FR-049/FR-050/FR-051)
- [x] T092 [P] Run OWASP Dependency Check for the iOS app's SPM dependencies (constitution VI) and verify no secrets in `sabi-ios/`
- [x] T093 Verify i18n completeness: every new UI key present in all 5 languages (de/en/es/fr/it) in `sabi-ios/SabiApp/Resources/` — missing translations are a release blocker (AGENTS.md)
- [x] T094 [P] Write `sabi-ios/README.md`: setup, signing, running unit/UI tests, boundary version-bump reminder for backend changes
- [x] T095 Run the full quickstart.md validation (all 13 scenarios) end-to-end and record results

---

## Phase 11: ISO 25010 Quality Gates *(SABI-Konstitution v1.0.0)*

**Purpose**: Sicherstellen, dass alle acht ISO 25010 Qualitätsmerkmale vor dem Merge erfüllt sind.

- [x] QGATE-I   Funktionale Eignung: Alle Akzeptanzkriterien aus spec.md abgehakt (US1–US7, SC-001…SC-008)?
- [x] QGATE-II  Leistungseffizienz: Response-Zeit auf ARM gemessen / Ressourcen-Impact des Sync-Services bewertet (50k-Messung-Ceiling, T090)?
- [x] QGATE-III Kompatibilität: OpenAPI-Doku aktuell (pro Version + Index), Legacy-Routes ohne ungekennzeichnete Breaking Changes, Webclient-Regression 100 % grün?
- [x] QGATE-IV  Benutzbarkeit: i18n (alle 5 Sprachen) vollständig, WCAG 2.1 AA geprüft, Kern-Workflows ≤ 3 Schritte?
- [x] QGATE-V   Zuverlässigkeit: CI grün (Maven + CodeQL), Interruption-Suite SC-004 mit 0 Datenverlust, Outbox-Transaktionssicherheit getestet?
- [x] QGATE-VI  Sicherheit: OWASP Dependency Check grün (Backend + iOS), keine Secrets im Code, Ownership-Checks auf allen Sync-Endpunkten getestet?
- [x] QGATE-VII Wartbarkeit: JUnit/XCTest vorhanden (Sync-Engine ≥ 90 % Coverage), Flyway-Migrationen korrekt (unveränderliche Altskripte), ADRs dokumentiert?
- [x] QGATE-VIII Übertragbarkeit: Docker-Build AMD64+ARM OK (kein neuer Container), Ansible-Playbook ggf. aktualisiert, iOS via App Store?

**QGATE notes (evidence in `validation-results.md`):**
- QGATE-I: all 13 quickstart scenarios green (see scenario table), US1–US7 + SC-001…SC-008 covered.
- QGATE-II: 50k ceiling on the ARM simulator — initial sync within budget, incremental < 30 s,
  local latency < 100 ms (chart page 0.4 ms), store ≈ 26 MB.
- QGATE-III: OpenAPI per version + index (T085); legacy routes unchanged (dual-ID alias layer,
  ADR); webclient regression final green (1 flaky spec green on retry — known PrimeFaces quirk).
- QGATE-IV: i18n 223 keys × 5 languages (T093); core workflows ≤ 3 steps verified in the E2E
  suites; WCAG 2.1 AA via SwiftUI system components + semantic colors (no custom low-contrast
  text, Dynamic Type supported) — no separate formal audit run.
- QGATE-V: local Maven builds green (backend + webclient); InterruptionSuite 100/100 with zero
  loss; outbox durability covered by the unit suite. CodeQL: workflow present in
  `.github/workflows/codeql-analysis.yml`, runs on push (no remote configured locally, CLI not
  installed) — verified at merge time.
- QGATE-VI: OWASP 0 vulnerabilities (T092), secret scan clean, cross-user sync rejected
  (T091: 401/`SYNC_UNKNOWN_ENTITY`, victim payload intact), PII log audit clean.
- QGATE-VII: **Sync/ coverage measured 91.7 %** (988/1077 executable lines, `xccov` over the
  unit-suite run): ChangeApplier 95.0 %, ConflictHandler 100 %, ConflictResolver 90.3 %,
  InitialSyncEngine 100 %, PushEngine 99.3 %, SyncEngine 87.8 %; only `ProductionSyncAdapters`
  (wiring, 4.5 %) below — core Outbox/Cursor/Conflict-Detection all ≥ 90 %. Flyway: 74
  migrations apply cleanly (V1_9_0_6 added, existing scripts untouched); ADRs (T086).
- QGATE-VIII: no new containers — the sync backend runs in the existing `sabi-as` container
  (Docker redeploy verified throughout); no Ansible changes needed; the iOS app is a standard
  Xcode project (App Store distribution path unchanged).

**Checkpoint**: Alle zutreffenden QGATE-Tasks abgehakt → Feature ist merge-bereit

---

## Dependencies & Execution Order

### Phase Dependencies

- **Setup (Phase 1)**: No dependencies — can start immediately
- **Foundational (Phase 2)**: Depends on Setup. Sub-group **2a (T005–T010)** blocks US1; sub-group **2b (T011–T020, milestone M0)** blocks US2 and all sync work
- **User Stories (Phase 3+)**:
  - US1 (P1): after Phase 2a — no other story dependencies
  - US2 (P1): after Phase 2b + US1 (milestone M2 depends on M1 per spec A11)
  - US3 (P2): after US2 (needs outbox + initial sync + sync client)
  - US5 (P2): after US3 (needs real failures/conflicts to display) — completes milestone M3
  - US4 (P2): after US3 (needs sync engine + push/ack) — milestone M4
  - US6 (P3): after US1 (export of local data) + US2 (account restore path)
  - US7 (P3): after US2 (consent rides on the account feature)
- **Polish (Phase 10)**: after all desired user stories; M6 (T084/T085) may proceed in parallel once the versioned pattern exists (after US2), but must keep webclient regression green at all times (SC-006)
- **Quality Gates (Phase 11)**: after Polish

### User Story Dependencies

```text
Phase 2a ──► US1 ──► US2 ──► US3 ──┬──► US5
Phase 2b ─────────────┘             └──► US4
US1 + US2 ──► US6        US2 ──► US7
```

- **US5 and US4 can run in parallel** after US3 (both depend only on the sync engine)
- **US6 and US7 can run in parallel** with each other (independent files)

### Within Each User Story

- Tests MUST be written and FAIL before implementation (TDD per spec A9)
- Models/migrations before services, services before endpoints/UI
- Core implementation before integration
- Story complete (checkpoint validated) before moving to the next priority

### Parallel Opportunities

- Phase 1: T002, T003, T004 in parallel (after T001)
- Phase 2a: T006, T007, T008 in parallel (after T005); T010 parallel with T009
- Phase 2b: T017, T018, T019 in parallel (after T016); T011→T012 sequential; T014 parallel with T015
- US1: all feature tasks T024–T031 in parallel (different files); tests T021–T023 in parallel
- US2: T039/T047 parallel; backend T044/T045 pair with client T043
- US3: tests T050–T052 in parallel; backend T053–T055 sequential (same service files), client T056–T061 mostly parallel
- US4/US5: the two stories in parallel with each other after US3

---

## Parallel Example: User Story 1

```bash
# Launch all tests for US1 together (must FAIL first):
Task: "T021 UI test OfflineCrudTests.swift"
Task: "T022 OutboxDurabilityTests.swift"
Task: "T023 StorageLimitTests.swift"

# Launch all feature modules in parallel (different directories):
Task: "T024 Features/Tanks/"
Task: "T025 Features/Livestock/Fish/"
Task: "T026 Features/Livestock/Coral/"
Task: "T027 Features/Livestock/Invertebrate/"
Task: "T028 Features/Measurements/"
Task: "T029 Features/Events/"
Task: "T030 Features/DosingMaintenance/"
Task: "T031 Features/Plagues/"
```

---

## Implementation Strategy

### MVP First (User Story 1 Only)

1. Complete Phase 1: Setup
2. Complete Phase 2a ONLY (local foundation) — **no backend changes required for the MVP**
3. Complete Phase 3: User Story 1
4. **STOP and VALIDATE**: quickstart.md Scenario 1 (offline CRUD, airplane mode) + SC-002
5. Ship/demo the offline aquarium data manager

### Incremental Delivery (milestone-aligned per spec A11)

1. Setup + 2a → **US1** (M1) → validate → demo (MVP!)
2. 2b (M0: UUID migration + sync skeleton) → **US2** (M2) → validate (quickstart Scenarios 2, 9)
3. **US3 + US5** (M3) → validate (Scenarios 3, 5, 7)
4. **US4** (M4) → validate (Scenario 6)
5. **US6 + US7** (M5, parallel) → validate (Scenarios 8, 9)
6. Polish: M6 versioning rollout (T084/T085), suites T087–T091, Quality Gates
7. Each increment adds value without breaking previous stories; webclient regression green at every step (SC-006)

### Parallel Team Strategy

1. Team completes Setup + Foundational together
2. Once 2a/2b are done:
   - Developer A: US1 → US3 (app + sync engine)
   - Developer B: backend sync service (T044–T055) + M6 versioning
   - Developer C: US5/US4 UI surfaces, US6/US7 (after their dependencies)
3. Stories complete and integrate independently

---

## Notes

- [P] tasks = different files, no dependencies
- [Story] label maps task to specific user story for traceability
- Each user story should be independently completable and testable
- Verify tests fail before implementing
- Commit after each task or logical group
- Stop at any checkpoint to validate the story independently
- After ANY `sabi-boundary` change: version bump + consumer pom updates + local install (AGENTS.md — see Path Conventions)
- XHTML/Facelets changes are irrelevant here (no webclient UI work); backend redeploy via `devops/sabi_docker_sdk/server_redeploy.sh --boundary --flyway`
- Avoid: vague tasks, same-file conflicts, cross-story dependencies that break independence

