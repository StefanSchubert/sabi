import Foundation
import GRDB

/// The privacy tier of a device (data-model.md §1.1 `device_profile.privacy_state`, A8):
/// - `s0` — local-only: no linked account. No data leaves the device, and
///   open-science consent is neither requested nor implied (FR-052/AS1).
/// - `s1` — account + cloud sync: the local store is linked to a Sabi account
///   (private backup/sync). Sync does NOT require open-science consent and
///   implies no contribution (FR-052/AS2).
/// - `s2` — open-science opt-in: in addition to s1, the user has explicitly
///   consented to contribute data to the Sabi Open Science project (FR-053).
///
/// The three states are strictly separated and independently manageable
/// (FR-052): signing in never implies a contribution, and contributing never
/// requires more than the explicit consent itself.
enum PrivacyState: String, Sendable, CaseIterable {
    case s0 = "S0"
    case s1 = "S1"
    case s2 = "S2"
}

/// A transition that is not part of the privacy state machine (T083).
enum PrivacyStateError: LocalizedError, Equatable {
    case invalidTransition(from: PrivacyState, to: PrivacyState)

    var errorDescription: String? {
        switch self {
        case let .invalidTransition(from, to):
            return "Invalid privacy state transition \(from.rawValue) → \(to.rawValue)"
        }
    }
}

/// The privacy state machine (T083) — owns `device_profile.privacy_state`.
///
/// Transitions (driven by the account lifecycle and the consent workflow):
/// - S0 → S1 on sign-in,
/// - S1 → S2 when open-science consent is granted,
/// - S2 → S1 when the consent is revoked,
/// - S* → S0 when the account is unlinked (local data remains, FR-048).
///
/// The row is read-or-create: `DeviceIdentity.deviceId(in:)` creates it on
/// first boot; the setters upsert, so a missing row never breaks a write.
/// Validation runs on a read BEFORE the write — consent and account writes
/// are serialized by the UI (main actor), so no interleaving is possible.
enum PrivacyStateManager {

    /// The transitions the state machine allows (T083).
    static func allowedTargets(from state: PrivacyState) -> Set<PrivacyState> {
        switch state {
        case .s0: [.s1]                    // sign-in
        case .s1: [.s2, .s0]               // consent granted / unlink
        case .s2: [.s1, .s0]               // consent revoked / unlink
        }
    }

    /// The current privacy tier — S0 when the row is missing (fresh device).
    static func current(deviceId: String, in db: AppDatabase) throws -> PrivacyState {
        try LocalStoreErrorMapper.map {
            try db.dbQueue.read { database in
                try currentInTransaction(database, deviceId: deviceId)
            }
        }
    }

    /// Validates and applies a transition. A no-op transition (current == target)
    /// is allowed and idempotent; an undefined transition throws
    /// `PrivacyStateError.invalidTransition` without touching the row.
    static func transition(deviceId: String, to target: PrivacyState, in db: AppDatabase) throws {
        let current = try current(deviceId: deviceId, in: db)
        guard current == target || allowedTargets(from: current).contains(target) else {
            throw PrivacyStateError.invalidTransition(from: current, to: target)
        }
        try LocalStoreErrorMapper.map {
            try db.dbQueue.write { database in
                try setInTransaction(database, deviceId: deviceId, to: target)
            }
        }
    }

    /// The tier inside an open transaction — called from `ConsentService` so
    /// the consent write and the tier change commit atomically.
    static func currentInTransaction(_ database: Database, deviceId: String) throws -> PrivacyState {
        let row = try Row.fetchOne(
            database, sql: "SELECT privacy_state FROM device_profile WHERE device_id = ?",
            arguments: [deviceId])
        let raw = row?["privacy_state"] as? String ?? "S0"
        return PrivacyState(rawValue: raw) ?? .s0
    }

    /// Sets the tier inside an open transaction (upsert — see the type docs).
    static func setInTransaction(_ database: Database, deviceId: String, to state: PrivacyState) throws {
        try database.execute(
            sql: """
                INSERT INTO device_profile (device_id, created_at, privacy_state)
                VALUES (?, ?, ?)
                ON CONFLICT(device_id) DO UPDATE SET privacy_state = excluded.privacy_state
                """,
            arguments: [deviceId, ISO8601Timestamp.now(), state.rawValue])
    }
}
