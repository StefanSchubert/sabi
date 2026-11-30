# Validation Results — 008 Native iOS Client (T095)

Full `quickstart.md` validation, all 13 scenarios. Run date: 2026-11-28.
Backend: `sabi-as` (Docker, :8080) + MariaDB + fakeSMTP. Webclient: `sabi-webclient.jar` on :8088.
Simulator: iPhone 17 (Xcode 27, UDID `13C65B5E-8394-4CD6-AFC6-43267BC966A7`).
Shared E2E account: `sabi@bluewhale.de` (user_id=1, ADMIN).

## Scenario → suite mapping & results

| # | Scenario (quickstart.md) | Validating suite(s) | Result |
|---|---|---|---|
| 1 | Offline CRUD without an account (US1, SC-001) | `SabiAppUITests/OfflineCrudTests` + unit suite | ✅ GREEN — rerun 7, 2026-11-30 (offline create/edit/delete of tank + fish without an account, outbox drains after sign-in) |
| 2 | Initial sync with resume (US2, SC-003) | `SabiAppTests/InitialSyncResumeTests` (unit) + `SabiAppUITests/US3CheckpointE2ETests` | ✅ GREEN — unit (in 239/239) + UI (US3 run 6, 2026-11-30) |
| 3 | Bidirectional round-trip (US3, SC-005) | `SabiAppUITests/US3CheckpointE2ETests` + `MultiClientConcurrencyTests` | ✅ GREEN — US3 run 6, 2026-11-30 (C1 offline edit pulled + merged, C2 keepRemote, C3 keep-local resurrection verified via the tank's fish list) + MCC run19 |
| 4 | Interruption suite (SC-004) | `SabiAppUITests/InterruptionSuite` — 100 randomized runs | ✅ GREEN — 100/100 runs, 0 failures, 8160 s (~2 h 16 min), fixed seed `0x5AB1_2026`: each run offline tank + 1–3 fish → random interruption (app-termination / battery-shutdown / network-loss) inside the sync window → recovery relaunch → outbox drained, zero loss/corruption/duplicates. No token-expiry artifact this time (the FR-047 re-sign-in recovery path was implemented but not needed). |
| 5 | Conflict handling (US3/SC-005, protocol §4) | `SabiAppUITests/MultiClientConcurrencyTests` (C1/C2/C3 E2E) + `MergeServiceTest` | ✅ GREEN — run19, EXIT=0, 156 s: Phase A C1 auto-merge, Phase B C2 keepRemote, Phase C C3 acceptDeletion (tombstone path), Phase D converged, zero silent overwrites |
| 6 | Local-first account linking / merge review (US4) | `SabiAppTests/MergeReviewTests` + `MergeServiceTest` (unit); merge-review UI path exercised by every live suite's sign-in | ✅ unit (in 239/239) |
| 7 | Status surface (US5, FR-038/FR-039) | `SabiAppUITests/SyncStatusTests` | ✅ GREEN — 4/4 (rerun 3, 2026-11-30): status surface shows last-sync time + pending count, conflict badge opens the resolution view (row tap → detail), keep-remote resolves and re-syncs |
| 8 | Device move / export-import (US6, SC-007) | `SabiAppUITests/DeviceMoveTests` + `SabiAppTests/ExportImportTests` (unit) | ✅ GREEN — unit (in 239/239) + UI rerun 7, 2026-11-30 (export → wipe → import restores tanks + fish) |
| 9 | Consent model (US7, FR-052…FR-054) | `SabiAppTests/ConsentStateTests` (unit — S0/S1/S2 state machine, no-prompt guarantees) | ✅ unit (in 239/239) |
| 10 | Protocol version mismatch (FR-032) | `SabiAppUITests/ProtocolVersionMismatchTests` | ✅ GREEN — run5, EXIT=0, 107 s: old client (0.9) → 426 + "update required", new client (2.0 vs. older protocol) → 426 + "update required", recovery syncs, data intact, failure cleared |
| 11 | Security & ownership (A9 §8, FR-049/050/051) | `/tmp/t091_security.sh` (API-level) + PII log audit | ✅ GREEN — 7/7: missing/invalid token → 401 (×4, FR-050 entry point); cross-user pull hides foreign tanks; cross-user push rejected `SYNC_UNKNOWN_ENTITY`, victim's payload intact; PII audit of the run window at INFO+: clean (FR-051) |
| 12 | Webclient regression (SC-006) | `e2e/` Playwright suite (19 specs, workers 2, retries 1) vs. `sabi-webclient` on :8088 | ✅ GREEN — full suite 2026-11-30: 83 passed, 5 skipped (conditional), 5 failed — all 5 = fixture drift (DB had lost the canonical tanks 1/2, see Findings), zero app bugs. After DB reset to the canonical fixture: re-run of the 4 affected specs (17 tests) = **16 passed, 1 flaky** (fishStockView:450 "Katalog-Vorschlag" — 120 s `waitForFishStockAjax` timeout on attempt 1, green on retry; the known PrimeFaces networkidle/no-change-event quirk from `E2E_NOTES.md`, not fixture-related). All 5 drift failures green. |
| 13 | Performance at the design ceiling (NFR, R11) | `SabiAppTests/Fixtures/seed_50k_measurements.py` + `SabiAppUITests/PerfCeilingTests` (initial/incremental sync) + `SabiAppTests/PerfCeilingLocalLatencyTests` (local latency < 100 ms) | ✅ GREEN — seed: 50,000/50,000 measurements in 92 s (8 workers, 0 failures); `PerfCeilingTests` (UI) green after the backend index fix (`V1_9_0_6`, session start 0.2 s): initial sync of the 50k ceiling within budget, incremental < 30 s; `PerfCeilingLocalLatencyTests` 3/3 (chart page 0.4 ms < 100 ms; bulk load 511 ms — see findings; store ≈ 26 MB) |

## Supporting validations (task-level)

- **T092 — OWASP Dependency Check (constitution VI)**: `dependency-check` 12.x over the SPM checkout
  (`GRDB.swift 7.12.0`, the app's only SPM dependency): 34 artifacts analyzed, **0 vulnerabilities**.
  Secret scan over `sabi-ios/` (API keys / hardcoded credentials): **clean** — the app target has no
  credentials; only the test targets reference the shared E2E account. Report: `/tmp/dvcheck-ios/`.
  Note: NVD live update unavailable (no API key) — cached CVE database; GRDB.swift has no CVE history.
- **T093 — i18n completeness**: 223 keys, all 5 languages (de/en/es/fr/it) identical key sets, no empty
  values, raw UTF-8 (no Latin-1, no U+FFFD). ✅
- **Unit suite**: 239/239 green (`SabiAppTests`) — includes sync engine, conflict resolver, outbox
  durability, initial-sync resume, merge review, consent state, export/import.
- **Sync-engine coverage (QGATE-VII, measured 2026-11-30)**: unit suite re-run with
  `-enableCodeCoverage`, reported via `xccov view --archive`: **Sync/ = 91.7 %** (988/1077
  executable lines) — ChangeApplier 95.0 %, ConflictHandler 100 %, ConflictResolver 90.3 %,
  DomainRowDocument 95.3 %, InitialSyncEngine 100 %, PushEngine 99.3 %, SyncEngine 87.8 %,
  TombstoneSweeper 100 %; only `ProductionSyncAdapters` (live wiring, 4.5 %) below the bar —
  the core Outbox/Cursor/Conflict-Detection components are all ≥ 90 % (spec target met).
  App-wide: Persistence 97.4 %, Networking 94.7 %, Export 81.9 %; Features 21.3 % (UI views,
  exercised by the UI suites instead).
- **Webclient jar (Scenario 12 precondition)**: `sabi-webclient` + `sabi-boundary` git-clean; the
  Nov-7 jar predates the last webclient commit (`9d36bbf`, Nov-9) but that commit changed only
  boundary DTOs + the pom reference — no webclient source → jar valid.

## Findings (fixed during validation)

- **FR-047 prompt was missing (exposed by the first 100-run attempt, run 50)**: a heavily loaded
  simulator stretched one run past the dev JWT TTL (600 s). The session expired mid-run; the engine
  correctly went local-only (`no token → local-only skip`), but `AccountViewModel.state` is only
  refreshed on explicit sign-in/out — the account sheet kept showing the stale "signed in" form, so
  no re-authentication prompt appeared (FR-047: "prompted to sign in again on reconnect").
  **Fix**: `AccountViewModel.isSessionUsable` (true only for a live token) + `AccountView`
  re-evaluates on sheet appearance and shows the sign-in form when the session expired. The
  `InterruptionSuite` recovery phase now mirrors the user flow: detect the expired session in the
  app log, sign in again via UI, relaunch (`.startup` trigger), drain.
- **`SyncEngine.succeed()` now logs `localMeasurements=N`** — the simulator test target cannot run
  the sqlite3 CLI (`Process` unavailable on iOS), so the engine's own log is the pull-proof source
  for `PerfCeilingTests`.
- **Session start exceeded 60 s at the 50k ceiling (exposed by `PerfCeilingTests`, backend bug)**:
  the legacy backfill's coverage anti-join (`ChangeLogBackfillService.UNCOVERED_UUIDS`) joins on
  `sync_change_log.entity_uuid`, which the existing index `(user_id, entity_type, id)` cannot
  serve — MariaDB planned a block-nested-loop join (full scan × full scan, ≈ 2.4 × 10⁹ row
  comparisons). The app's session request timed out at 60 s; its retries then hit MySQL 1205
  (lock wait, 50 s) on the still-open session transaction's `sync_device_link` X-lock — surfaced
  to the client as 401 (the documented Spring error-dispatch quirk) and mapped to `unauthorized`.
  **Fix**: Flyway migration `V1_9_0_6__addSyncChangeLogUuidIndex.sql` adds
  `idx_sync_change_log_user_type_uuid (user_id, entity_type, entity_uuid)` — the anti-join
  becomes one eq_ref lookup per domain row. Session start measured **0.2 s** after the migration
  (was > 60 s); EXPLAIN confirms `ref` on the new index, covering index.
- **Three test bugs in `PerfCeilingTests` (fixed before the green ceiling run)**:
  1. `signInViaUI` waited for "Signed in as" inside the account sheet, but `SignInView`
     dismisses the sheet on success (US4/AS6 — the convention `InterruptionSuite` follows);
     a stored valid token (state b) left the sheet open, blocking the `tankList.syncStatus`
     tap. Now follows the InterruptionSuite convention (assert the wait field) and closes a
     state-(b) sheet before touching the tank list.
  2. `waitForCleanSyncStatus` treated "in progress: No + pending 0" as clean — during the
     engine's retry backoff (R12) that is true although no cycle has completed (observed:
     the surface reported clean 1 s after a failed cycle). Now additionally requires a
     `runCycle SUCCEEDED` pair in the app log; the incremental phase requires a cycle that
     started after the relaunch instant.
  3. `parseLogDate` used the format `yyyy-MM-dd 'at' HH:mm:ss`, but `E2EDebug` writes
     `"\(Date())"` = `yyyy-MM-dd HH:mm:ss zzzz` — the parser could never match (latent: even a
     successful sync would have reported "no succeeded cycle"). It now parses the UTC offset
     from the string, which is correct even with differing simulator/host time zones.

- **Tank list was not live-observed (app bug, US3 FR-018 — exposed by `US3CheckpointE2ETests`)**:
  `TankListView` fetched its list once in `.onAppear(perform: reload)`; a sync cycle that applied
  remote tank changes *after* the view had appeared (the "Victim" tank, created on the server and
  pulled by the startup sync) was in SQLite but never rendered — the pending/conflict badges were
  live-observed, the list was not. **Fix:** `AppDatabase.tankList`
  (`ValueObservation`, same row definition as `TankRepository.fetchAll()`) + an `observeTanks()`
  task in `TankListView` — the established badge-observation pattern (US1 AS4). `Tank` gained
  `Equatable`. Known residual gap (deferred): the per-tank lists in `TankDetailView` are still
  one-shot; making them live would require parameterized observations (per `tankId`), a pattern
  the codebase does not use for the parameterless badge observations — documented, not fixed.
- **`SyncStatusTests.testConflictRowOpensResolutionView`: missing `row.tap()` (test bug)**:
  the test asserted the conflict row in the status surface, then tapped
  `conflicts.resolve.keepRemote` — but that button lives in the conflict DETAIL view, one tap
  deeper. Latent: the path had never run green (earlier stages failed first). Fixed by tapping
  the row and waiting for `keepRemote` before resolving.
- **`US3CheckpointE2ETests.deleteFish` asserted 202 (test bug)**: Sabi's REST convention is
  reads/updates → 202, deletes → 204 (`FishStockRESTController` documents `@ApiResponse 204`).
  The C3 deletion stage had never run (the test failed at the victim stage first). Fixed to 204.
- **`US3CheckpointE2ETests.typeInto` focus race (test bug, C3 stage)**: the single ⌘a + delete
  could silently no-op when focus had not fully arrived, so the new role was APPENDED to the
  old one — the persisted local payload carried `role: "c3 …appEditC3 …"` (concatenation),
  visible in the app's `sync_conflict` row. Fixed with a value-driven clear loop: re-issue
  ⌘a + delete until the field's `value` is actually empty (≤ 5 attempts), then type.
- **C3 assertion expected a bare LabeledContent value (test bug)**: `DocumentFieldsView`
  renders each field as `LabeledContent(key, value:)`, whose accessibility label is the
  COMBINED `"key, value"` string (AX dump: `label: 'role, appEditC3 …'`) — the value alone is
  not a separate static text. The exact-match assertion `staticTexts["appEditC3 …"]` could
  therefore never match. Fixed to assert `"role, appEditC3 \(suffix)"`. The C3 classification
  itself was correct all along (class `C3`, remote tombstone with `deletedAt` →
  `c3ServerDeletedSection`, "Deleted on the server" rendered).
- **C3 resurrection assertion used a stale legacy numeric id (test bug)**: keep-local
  re-pushes the document and the server accepts it as an explicit resurrection (tombstone
  removed, change-log `update` at N+1, domain row re-materialized — verified in the DB).
  But the legacy REST delete had PHYSICALLY removed the old row, so the re-materialized fish
  gets a NEW numeric id (505 → 506, same UUID). `GET /api/fish/505` therefore answers 403
  (Sabi's unknown-record convention) even though resurrection worked. The legacy REST has no
  uuid lookup, so the assertion now verifies through the tank's fish list (`fishInTank` +
  commonName) — the same data source the webclient reads. Sync identity is the UUID; the
  numeric id is a projection detail and not stable across physical delete + resurrection.
- **US3 tearDown left its tanks behind (test bug, exposed by the 403)**: `cleanupOwnTanks`
  called `DELETE /api/tank/{id}`, but the legacy `removeTank` only SOFT-deletes its fish
  (`deleted_at`) — the RESTRICT FK `fish.aquarium_id` still blocks the physical aquarium
  delete (MariaDB 1451), so every run leaked its E2E tank + fish into the shared DB (this
  is also what bloated the Playwright tank dropdown to 10 items). Cleanup now deletes the
  tank's fish first (same order as `SyncDomainApplier.deleteTankCascade`). NOTE: the legacy
  `removeTank` behavior itself (soft-delete fish → blocked physical delete) is a PRE-EXISTING
  webclient-side issue, out of scope for spec 008 — documented here for follow-up.
- **Playwright fixture drift (environment, not app bug)**: the full suite (93 tests) ran
  83 passed / 5 failed / 5 skipped. All 5 failures were the same root cause: mid-project DB
  resets had replaced the seeded tanks (Nano-Reef id 1, Freshwater id 2 — pinned in
  `e2e/E2E_NOTES.md`) with test leftovers (ids 290–305, incl. the 50k "Perf Ceiling" tank),
  so specs asserting canonical ids/pre-selection/dropdown-count failed. Fixed by a full DB
  reset to the canonical Flyway fixture (drop schema → `flyway baseline migrate`, 74
  migrations → user 1 + tanks 1/2) and a webclient restart; the 5 specs are re-run against
  the restored fixture. The 50k seed (T090 evidence) is wiped by the
  reset — `seed_50k_measurements.py` (committed with this round) so it can be re-run if needed.

## Execution plan (simulator is single-user — sequential)

1. ✅ `InterruptionSuite` 100-run (SC-004) — green, see row 4.
2. ✅ Seed the 50k ceiling (`seed_50k_measurements.py`, backend-only, JPA-persisted) — 92 s.
3. ✅ Unit suite (incl. `PerfCeilingLocalLatencyTests` 3/3) — 239/239 + 3 green.
4. ✅ `PerfCeilingTests` (UI, Sc13) — green after the backend fix
   (`V1_9_0_6__addSyncChangeLogUuidIndex.sql`, session start 0.2 s) + three test-bug fixes
   (see Findings). Initial sync of the 50k ceiling within budget; incremental < 30 s.
5. ✅ `SyncStatusTests` (Sc7) — 4/4 green (rerun 3, 2026-11-30).
6. ✅ `US3CheckpointE2ETests` (Sc2/3 UI) — runs 1–5 exposed + fixed: live tank list
   (app bug), `deleteFish` 204, `typeInto` focus race, LabeledContent AX label, C3
   resurrection numeric-id assertion, tearDown FK cleanup. Run 6 GREEN (2026-11-30).
7. ✅ Remaining UI suites: `OfflineCrudTests` (Sc1) + `DeviceMoveTests` (Sc8) — rerun 7 GREEN.
8. ✅ Playwright Sc12: full suite 83/93 (5 fixture-drift failures, see Findings); DB reset
   to the canonical fixture done; re-run of the 4 affected specs: 16 passed, 1 flaky
   (green on retry) — final green.
