import Foundation
import Observation

/// One suspected duplicate pair reported by the server (US4 AS3,
/// contracts/sync-api.md §merge). BOTH versions are presented — the client
/// never decides silently (FR-035). The `serverEntityUuid` is the entity that
/// existed longer on the server (lower first change-sequence); the client
/// resolves which side is its own from the UUIDs it knows locally.
struct MergeCandidate: Sendable, Equatable {
    let localEntityUuid: String
    let serverEntityUuid: String
    /// Wire category, e.g. `tank`, `fish_stock`, `measurement`.
    let entityType: String
    /// Deterministic similarity label, e.g. `tankName`, `species+tankName`.
    let similarity: String
    /// Opaque entity documents (FR-013); nil when the server could not attach them.
    let localSnapshot: JSONValue?
    let serverSnapshot: JSONValue?
}

/// The user's decision for one pair — sent verbatim to `POST /merge/resolve`
/// (US4 AS3/AS4). Wire shape: snake_case decision, `fieldMerges` maps field →
/// side selector (`local`/`remote`).
struct MergeResolution: Sendable, Equatable {
    /// The four decisions (contracts/sync-api.md §merge).
    enum Decision: String, Sendable, Equatable {
        case keepLocal = "keep_local"
        case keepRemote = "keep_remote"
        case keepBoth = "keep_both"
        case mergeFields = "merge_fields"
    }

    let localEntityUuid: String
    let serverEntityUuid: String
    let decision: Decision
    /// Field → side selector for `.mergeFields`; unlisted fields keep the local
    /// value. Empty for the other decisions (omitted on the wire).
    var fieldMerges: [String: String] = [:]
}

/// What the review accomplished (the summary surface, US4 AS1/AS2).
struct MergeSummary: Sendable, Equatable {
    /// Local changes uploaded before the detection ran.
    let uploaded: Int
    /// Resolutions the server applied.
    let merged: Int
    /// Conflicts still open after this round (server recount).
    let openConflicts: Int
}

/// `POST /merge/candidates` response (wire shape, contracts/sync-api.md §merge).
struct MergeCandidatesResponse: Sendable, Equatable {
    let candidates: [MergeCandidate]
}

/// One per-resolution outcome from `POST /merge/resolve`.
struct MergeResolutionResult: Sendable, Equatable {
    let localEntityUuid: String?
    let serverEntityUuid: String?
    /// Wire decision (snake_case).
    let decision: String?
    /// False when the server could not apply this resolution (non-live entity,
    /// invalid field selector) — reported per resolution, no rollback of the rest.
    let applied: Bool
    /// PII-free rejection detail (absent when applied).
    let detail: String?
}

/// `POST /merge/resolve` response (wire shape, contracts/sync-api.md §merge).
struct MergeResolveResponse: Sendable, Equatable {
    let results: [MergeResolutionResult]
    /// Conflicts still open after applying (server recount).
    let openConflicts: Int64
}

/// The account-linking merge review (US4, T072) — the local-first user links an
/// account with existing server data; nothing may be silently overwritten on
/// either side (FR-035).
///
/// Flow (`start` → `confirm`, or `cancel`):
/// 1. **Pre-link push** — all pending local changes are uploaded FIRST, so the
///    detection never runs against a stale server state. A transport failure
///    aborts the review (retryable — the link stays `pending_merge`, FR-029).
/// 2. **Detection** — `POST /merge/candidates` groups the user's live entities
///    by deterministic similarity keys. Empty → the link activates directly
///    (AS1/AS2, no review); non-empty → `.reviewing` with both versions per pair.
/// 3. **Resolve** — the user's decisions are sent verbatim to `POST /merge/resolve`;
///    only a successful response activates the link (AS4). Failures keep the
///    link `pending_merge` — retryable.
/// 4. **Cancel** (AS6) — the link becomes `cancelled`, sync stays disabled, and
///    NO resolve request is sent; local data is untouched.
///
/// The VM is engine-free: when the link becomes `active` (either directly in
/// `start()` with no candidates, or after a successful resolve in `confirm()`)
/// the VM invokes its `onLinkActivated` hook. The app wires that hook to
/// `SyncEngine.requestSync(.userRequest)`, which converges the local state
/// through the existing change pull.
@MainActor @Observable
final class MergeReviewViewModel {

    /// The review state machine.
    enum Phase: Equatable, Sendable {
        case idle
        case loading
        case reviewing
        case resolving
        case done
        case cancelled
        case failed
    }

    private let client: SyncClient
    private let pushEngine: PushEngine
    private let database: AppDatabase
    private let deviceId: String
    /// Invoked exactly when the link becomes `active` (no-candidates path of
    /// `start()`, or after a successful resolve in `confirm()`). The app wires
    /// it to the first normal sync cycle; unit tests may observe it directly.
    private let onLinkActivated: () -> Void

    private(set) var phase: Phase = .idle
    /// The suspected duplicates (both versions each), shown in `.reviewing`.
    private(set) var candidates: [MergeCandidate] = []
    /// The outcome summary, set in `.done`.
    private(set) var summary: MergeSummary?
    /// PII-free failure description, set in `.failed` (FR-051).
    private(set) var failureDescription: String?

    /// The user's per-candidate decision (keyed by `localEntityUuid`).
    /// Default: `.keepBoth` — the additive, non-destructive choice (C1 semantics).
    var decisions: [String: MergeResolution.Decision] = [:]
    /// For `.mergeFields`: the fields where the user selected the SERVER value
    /// (keyed by `localEntityUuid`); unselected fields keep the local value.
    var serverFields: [String: Set<String>] = [:]

    init(
        client: SyncClient,
        pushEngine: PushEngine,
        database: AppDatabase,
        deviceId: String,
        onLinkActivated: @escaping () -> Void = {}
    ) {
        self.client = client
        self.pushEngine = pushEngine
        self.database = database
        self.deviceId = deviceId
        self.onLinkActivated = onLinkActivated
    }

    /// Runs the pre-link push + detection (US4 AS1–AS3). Never throws —
    /// failures land in `.failed` with a PII-free description (retryable).
    func start() async {
        phase = .loading
        failureDescription = nil
        candidates = []

        // 1. Upload all local changes BEFORE the detection — otherwise the
        //    server would compare against a stale state (US4, mandatory order).
        let push: PushRoundResult
        do {
            push = try await pushEngine.pushPending(deviceId: deviceId)
        } catch {
            // Local storage failure — the outbox is intact, retry later.
            fail(error)
            return
        }
        // A transport failure reverted the batch to `pending` — detection must
        // NOT run against a stale server state (the local changes are still queued).
        if push.transportFailures > 0 {
            fail(SyncError.transport("pre-link push failed"))
            return
        }
        let uploaded = push.accepted + push.conflicts + push.rejected

        // 2. Detection (server-side, read-only — FR-035: the user decides).
        let response: MergeCandidatesResponse
        do {
            response = try await client.mergeCandidates(deviceId: deviceId)
        } catch {
            fail(error)
            return
        }

        candidates = response.candidates
        if candidates.isEmpty {
            // Nothing to merge — activate the link directly (AS1/AS2).
            do {
                try AccountLink.activate(deviceId: deviceId, in: database)
            } catch {
                fail(error)
                return
            }
            summary = MergeSummary(uploaded: uploaded, merged: 0, openConflicts: 0)
            phase = .done
            // The link is active — kick off the first normal sync cycle so the
            // local state converges through the change pull (US4 AS2/AS5).
            onLinkActivated()
        } else {
            phase = .reviewing
        }
    }

    /// Sends the user's decisions verbatim to `POST /merge/resolve` and
    /// activates the link on success (US4 AS3/AS4).
    func confirm(_ resolutions: [MergeResolution]) async {
        phase = .resolving
        failureDescription = nil

        let response: MergeResolveResponse
        do {
            response = try await client.mergeResolve(deviceId: deviceId, resolutions: resolutions)
        } catch {
            // The activation only happens after a successful resolve (AS4) —
            // the link stays pending_merge, retryable.
            fail(error)
            return
        }

        do {
            try AccountLink.activate(deviceId: deviceId, in: database)
        } catch {
            fail(error)
            return
        }

        let applied = response.results.filter(\.applied).count
        summary = MergeSummary(
            uploaded: summary?.uploaded ?? 0,
            merged: applied,
            openConflicts: Int(response.openConflicts))
        phase = .done
        // The link is active — kick off the first normal sync cycle so the
        // local state converges through the change pull (US4 AS2/AS5).
        onLinkActivated()
    }

    /// Cancels the review (US4 AS6): the link becomes `cancelled`, sync stays
    /// disabled, and NO resolve request is sent — local data is untouched.
    /// The changes uploaded during this review round are re-queued as
    /// `pending`: the merge did not complete, so they count as unsynced again
    /// (re-pushing later is idempotent — same keys, the server accepts them).
    func cancel() {
        do {
            try AccountLink.cancel(deviceId: deviceId, in: database)
            try requeueAckedOutboxEntries()
        } catch {
            // The gate stays closed either way (state unchanged or unreadable) —
            // the failure is not user-actionable here.
        }
        phase = .cancelled
    }

    /// Reverts the outbox entries acked during this linking episode to `pending`
    /// (the review was cancelled before it could resolve — the changes must stay
    /// queued, not lost; AS6).
    private func requeueAckedOutboxEntries() throws {
        try LocalStoreErrorMapper.map {
            try database.dbQueue.write { db in
                try db.execute(sql: """
                    UPDATE sync_outbox
                    SET status = 'pending', error = NULL, acked_at = NULL
                    WHERE status = 'acked'
                    """)
            }
        }
    }

    /// The current decision for one candidate (default: keep both — additive).
    func decision(for candidate: MergeCandidate) -> MergeResolution.Decision {
        decisions[candidate.localEntityUuid] ?? .keepBoth
    }

    /// Builds the wire resolutions from the current selections, in candidate
    /// order. For `.mergeFields` only the DIFFERING fields are listed (with the
    /// selected side) — unlisted fields keep their local values on the server.
    func buildResolutions() -> [MergeResolution] {
        candidates.map { candidate in
            let decision = decision(for: candidate)
            var fieldMerges: [String: String] = [:]
            if decision == .mergeFields {
                let diffs = ConflictResolver.FieldDiff.between(
                    local: candidate.localSnapshot?.data(),
                    remote: candidate.serverSnapshot?.data())
                let selected = serverFields[candidate.localEntityUuid] ?? []
                for diff in diffs {
                    fieldMerges[diff.field] = selected.contains(diff.field) ? "remote" : "local"
                }
            }
            return MergeResolution(
                localEntityUuid: candidate.localEntityUuid,
                serverEntityUuid: candidate.serverEntityUuid,
                decision: decision,
                fieldMerges: fieldMerges)
        }
    }

    /// Retries after a failure or cancellation: rearms a cancelled link and
    /// runs the flow again (the link stays `pending_merge` until success).
    func retry() async {
        if (try? AccountLink.state(deviceId: deviceId, in: database)) == .cancelled {
            try? AccountLink.rearm(deviceId: deviceId, in: database)
        }
        await start()
    }

    private func fail(_ error: Error) {
        // PII-free: SyncError descriptions never carry user data (FR-051).
        failureDescription = String(describing: error)
        phase = .failed
    }
}
