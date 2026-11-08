# Quickstart & Validation: Native iOS Client

Runnable validation scenarios that prove the feature works end-to-end. This is a **validation guide** — implementation details belong to `tasks.md` and the implementation phase.

- Data model: [data-model.md](./data-model.md)
- Sync API contract: [contracts/sync-api.md](./contracts/sync-api.md)
- Sync protocol: [contracts/sync-protocol.md](./contracts/sync-protocol.md)
- Export format: [contracts/export-format.md](./contracts/export-format.md)

## Prerequisites

| Item | Requirement |
|---|---|
| Xcode | 16+ (Swift 6), iOS 18+ simulator or device (R1) |
| Backend | Existing Docker Compose setup: `devops/sabi_docker_sdk/` (ARM or AMD64), MariaDB + `sabi-server` running with the sync component and M0 migrations applied |
| Test account A | Existing user with **≥ 10,000 measurements** (seed script for the performance scenario) |
| Test account B | Existing user with 1 tank + livestock + a few measurements (conflict/merge scenarios) |
| Test account C | **Empty** account (local-first linking, US4 AS1) |
| Network control | Ability to disable network on the device/simulator (airplane mode) and to drop connectivity mid-transfer |

**Setup** (backend, once):
```bash
cd devops/sabi_docker_sdk && bash server_redeploy.sh --boundary --flyway   # sync component + M0/sync migrations
```

**App build & run**: open `sabi-ios/` in Xcode, run the `SabiApp` scheme on an iOS 18+ simulator. Unit tests: `SabiAppTests` (sync engine ≥ 90 % coverage target); UI tests: `SabiAppUITests`.

---

## Scenario 1 — Offline CRUD without an account (US1, SC-001)

1. Fresh app install, **airplane mode ON** (no network at all).
2. Create a tank (name, volume, type); add a fish with size history and a catalogue reference; add a coral with growth + polyp entries; record measurements, an event, a dosing entry, a maintenance (water change) record, and a plague record with treatment.
3. Edit one measurement; delete the event.
4. Restart the app (and reboot the device in a second run).

**Expected**: every operation succeeds with zero network attempts (verify via the app's status surface and a network-trace tool); pending-change count reflects all changes; after restart/reboot all data is intact and unchanged (SC-001: 100 % of core operations succeed offline).

## Scenario 2 — Initial sync with resume (US2, SC-003)

1. Sign in as **account A** (≥ 10,000 measurements).
2. Watch the initial sync: per-category progress (e.g. "measurements: 4,200 / 10,000"), overall state "initial sync in progress" (FR-038).
3. **Kill the app mid-download** (force-quit), wait, restart, sign in again if prompted.

**Expected**: sync resumes from the interruption point — completed parts are **not** re-downloaded (verify via server change-log/pull counts or network trace), no duplicates locally (per-category counts stable), completion within the < 10 min budget on mobile broadband with visible progress (SC-003). Re-running a completed initial sync is idempotent (US2 AS5).

## Scenario 3 — Bidirectional round-trip (US3, SC-005)

With a linked account and completed initial sync:
1. **Offline**: create, modify, delete records in the app → go online → sync runs (trigger: connectivity restoration).
2. **Webclient**: make changes in the webclient → trigger sync in the app (explicit request).
3. **Delete propagation**: delete a tank in the webclient → sync → verify locally (tombstone path, FR-018).
4. **Mid-sync network drop**: kill the network during a sync run → verify retry from the last acknowledged point; successfully processed changes are not re-applied and not lost (FR-023, protocol §7).

**Expected**: both clients converge to the same entity set (modulo open conflicts); deletions propagate; no duplicates after re-sent batches (idempotency, FR-019).

## Scenario 4 — Interruption suite (SC-004)

Automated: 100 randomized runs, each performing initial or incremental sync with a random interruption at an arbitrary point (app termination / network loss / simulated low-battery shutdown).

**Expected**: **zero** records lost or corrupted across all runs; every run resumes safely (SC-004). This is the acceptance gate for the outbox + checkpoint design (data-model.md §1.4, protocol §6).

## Scenario 5 — Conflict handling (US3/SC-005, protocol §4)

1. **C2 — concurrent modification**: edit the same fish's fields in app and webclient simultaneously (both after the last sync) → sync.
2. **C3 — delete vs. edit**: delete a record in the webclient; add an edit to it offline in the app → sync.
3. **C1 — additive**: create two "clownfish" offline on two devices → sync both.

**Expected**: C2 and C3 are **presented to the user with both versions** (never silently resolved — no last-write-wins, FR-035/FR-036); resolution keeps a single stable UUID on both clients; C1 merges automatically with no user interaction (FR-034). Unresolved conflicts persist, are re-presented, and do **not** block unrelated sync (FR-037).

## Scenario 6 — Local-first account linking with merge review (US4)

1. Build substantial local data in local-only mode (tank + livestock + measurements).
2. Sign in as **account B** (different server data, plus one "similar" fish/tank) → merge review starts.
3. Resolve each suspected duplicate: keep local / keep remote / keep both / field merge.
4. In a second run: sign in as **account C** (empty server) → no merge review needed.
5. In a third run: **cancel** the merge review midway.

**Expected**: union combined with a summary of what was added from each side (US4 AS2); each duplicate presented with both versions and resolved per the user's decision with a single stable identity (US4 AS3/AS4); empty-server link uploads all local data without a review (US4 AS1); cancellation leaves sync disabled and all local data untouched (US4 AS6).

## Scenario 7 — Status surface (US5, FR-038/FR-039)

In each state — offline / online-not-synced / syncing / failed sync / unresolved conflict — open the status surface.

**Expected**: local persistence status, backend reachability, last successful sync time, pending change count, in-progress indicator, failed operations with human-readable reasons, and unresolved conflicts are each shown as **separate labelled facts**; reachability and sync completeness are never conflated (FR-039); on an IPv6-only or IPv4-only network, reachability reflects the actually working path (FR-040).

## Scenario 8 — Device move / export-import (US6, SC-007)

1. On device A: create data → export to file (AI-JSON, contracts/export-format.md).
2. On device B (fresh install): import the file → verify per-category counts match; edit one record on B, re-export, verify the change round-trips.
3. Interrupt an import midway → retry.
4. Account path: sign in on device B → sync restores the dataset.

**Expected**: 100 % record-level fidelity verified by per-category counts; interrupted import retries without duplication/corruption (FR-056); total under 15 minutes (SC-007).

## Scenario 9 — Consent model (US7, FR-052…FR-054)

1. Local-only: verify **no** open-science prompts exist at all (S0).
2. Link an account: sync works **without** any consent prompt (S1 ≠ S2).
3. Grant open-science consent → state visible and recorded; revoke it → revocation takes effect and is visible (S2 → S1).
4. Open "what data is where?" → plain-language explanation of local storage, account sync, and open-science usage.

## Scenario 10 — Protocol version mismatch (spec edge case, FR-032)

Run an old app build against the new server (and vice versa in a staging setup).

**Expected**: HTTP 426 `SYNC_VERSION_MISMATCH` → the app stops syncing and shows a clear "app update required" message; **no** data corruption, no partial application (protocol §2).

## Scenario 11 — Security & ownership (A9 §8, FR-049/FR-050/FR-051)

1. With a valid JWT for user A, attempt to pull/push changes addressed to user B (manipulated request).
2. Attempt sync endpoints without a token / with an invalid token.
3. Inspect server logs during all sync scenarios.

**Expected**: cross-user access → **403** (user resolved from JWT, never from payload); missing/invalid token → 401; TLS enforced in production; **no** email addresses or user names in logs at INFO+ (only `user_id=`/`aquarium_id=`, FR-051).

## Scenario 12 — Webclient regression (SC-006)

After every backend change introduced for M0/versioning/sync:

```bash
# run the existing webclient Playwright regression suite (per project test setup)
```

**Expected**: 100 % green — the legacy unversioned routes keep their numeric-ID behavior via the dual-ID alias layer (R3/R12); the webclient is untouched.

## Scenario 13 — Performance at the design ceiling (NFR, R4 §8)

Seed a dataset at the 50,000-measurement ceiling; measure: initial sync time (budget from SC-003 scaled), incremental sync of typical change volumes (< 30 s), local operation latency (< 100 ms perceived), UI responsiveness during sync (no jank on a mid-range device).

**Expected**: all budgets met; pagination/bulk parameters (protocol §8) hold without degradation.

---

## Observability check (FR-057, R8)

After any sync run: `GET /actuator/prometheus` on the backend exposes `sabi_sync_*` metrics — operation duration, success/failure rate, pending backlog per category. Grafana alerts fire on sync-failure-rate and backlog-growth thresholds. Structured logs contain no PII.
