import Foundation
import GRDB

/// Account link (US4, T071) — one row per device in `account_link`
/// (data-model.md §1.1). It links the local store to a signed-in account and
/// tracks the state of the account-linking merge review:
///
/// - `pendingMerge` — freshly linked; sync is BLOCKED until the review
///   completes (US4 AS6) — nothing may be silently merged or overwritten.
/// - `active` — review completed (or there was nothing to merge); the normal
///   sync cycle runs.
/// - `cancelled` — the user declined the review; sync stays blocked until the
///   link is rearmed (retry) or re-created (re-sign-in).
///
/// Devices WITHOUT a link row are legacy sessions from before the linking
/// feature — their sync must keep working (backward compatibility, SC-006);
/// see `SyncGate`.
///
/// The row stores a deterministic, PII-free 64-bit derivation of the email
/// (`userId(forEmail:)`, FNV-1a) — the JWT carries no numeric user-id claim,
/// and the email itself must not be persisted locally (FR-051).
enum AccountLink {

    /// The link state (`account_link.state`, data-model.md §1.1).
    enum State: String, Sendable, Equatable {
        case pendingMerge = "pending_merge"
        case active
        case cancelled
    }

    /// Creates the link row (state `pending_merge`) when this device has none.
    /// Idempotent — an existing row (any state) is left untouched.
    static func createIfNeeded(deviceId: String, userId: Int64, in db: AppDatabase) throws {
        try LocalStoreErrorMapper.map {
            try db.dbQueue.write { database in
                let exists = try Row.fetchOne(
                    database, sql: "SELECT 1 FROM account_link WHERE id = ?",
                    arguments: [deviceId]) != nil
                guard !exists else { return }
                try database.execute(
                    sql: "INSERT INTO account_link (id, user_id, linked_at, state) VALUES (?, ?, ?, ?)",
                    arguments: [deviceId, userId, ISO8601Timestamp.now(), State.pendingMerge.rawValue])
            }
        }
    }

    /// The current state, or nil when the device has no link row (legacy session).
    static func state(deviceId: String, in db: AppDatabase) throws -> State? {
        try LocalStoreErrorMapper.map {
            try db.dbQueue.read { database in
                guard let row = try Row.fetchOne(
                    database, sql: "SELECT state FROM account_link WHERE id = ?",
                    arguments: [deviceId]) else { return nil }
                let raw = row["state"] as? String ?? ""
                return State(rawValue: raw)
            }
        }
    }

    /// Marks the merge review as completed → sync unblocks (US4 AS1–AS4).
    static func activate(deviceId: String, in db: AppDatabase) throws {
        try setState(.active, deviceId: deviceId, in: db, mergeCompletedAt: true)
    }

    /// The user declined the review → sync stays blocked (US4 AS6).
    static func cancel(deviceId: String, in db: AppDatabase) throws {
        try setState(.cancelled, deviceId: deviceId, in: db, mergeCompletedAt: false)
    }

    /// Re-arms a cancelled link for another review round (retry).
    static func rearm(deviceId: String, in db: AppDatabase) throws {
        try setState(.pendingMerge, deviceId: deviceId, in: db, mergeCompletedAt: false)
    }

    /// Deletes the link row (sign-out = clean unlink; a re-sign-in starts the
    /// linking flow from scratch — US4).
    static func delete(deviceId: String, in db: AppDatabase) throws {
        try LocalStoreErrorMapper.map {
            try db.dbQueue.write { database in
                try database.execute(
                    sql: "DELETE FROM account_link WHERE id = ?", arguments: [deviceId])
            }
        }
    }

    /// Deterministic, PII-free 64-bit derivation of the email (FNV-1a). The
    /// JWT has no numeric user-id claim, so the link row stores this instead —
    /// same email always yields the same id (stable across sign-ins).
    static func userId(forEmail email: String) -> Int64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in email.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return Int64(bitPattern: hash)
    }

    private static func setState(
        _ state: State, deviceId: String, in db: AppDatabase, mergeCompletedAt: Bool
    ) throws {
        try LocalStoreErrorMapper.map {
            try db.dbQueue.write { database in
                if mergeCompletedAt {
                    // Only a completed review stamps the completion time.
                    try database.execute(
                        sql: "UPDATE account_link SET state = ?, merge_completed_at = ? WHERE id = ?",
                        arguments: [state.rawValue, ISO8601Timestamp.now(), deviceId])
                } else {
                    try database.execute(
                        sql: "UPDATE account_link SET state = ?, merge_completed_at = NULL WHERE id = ?",
                        arguments: [state.rawValue, deviceId])
                }
            }
        }
    }
}
