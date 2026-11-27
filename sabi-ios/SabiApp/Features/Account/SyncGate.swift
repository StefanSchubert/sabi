import Foundation
import GRDB

/// The sync gate (US4 AS6 + backward compatibility, T071).
///
/// Sync is allowed iff the device has **no** `account_link` row (legacy session
/// from before the linking feature — its sync must keep working, SC-006) or its
/// state is `active`. A `pending_merge` or `cancelled` link BLOCKS the sync
/// engine: local data stays untouched and nothing may be merged or overwritten
/// until the user completes (or rearms) the merge review.
///
/// Wired into the sync engine's token provider: a closed gate yields no token,
/// so the engine stays local-only (FR-014/FR-047). A database failure is
/// treated as closed — the local data must never sync against an unknown state.
enum SyncGate {

    /// - Returns: true when the sync engine may run for this device.
    static func isOpen(deviceId: String, in db: AppDatabase) throws -> Bool {
        guard let state = try AccountLink.state(deviceId: deviceId, in: db) else {
            return true   // no link row → legacy session — keep working (SC-006)
        }
        return state == .active
    }
}
