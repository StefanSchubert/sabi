import Foundation
import GRDB

/// Stable client-generated device identity (data-model.md §1.1 `device_profile`).
///
/// Read-or-create: the UUIDv7 is minted ONCE, on first boot, and reused for
/// every sync session and push afterwards — the server links device ↔ user via
/// this id (per-device checkpoints, R6). Time-ordered UUIDv7 gives stable,
/// sortable identity across reinstalls of the app on the same device profile.
enum DeviceIdentity {

    /// The device id, creating the `device_profile` row on first use.
    /// - Throws: a typed local-store error when the row cannot be read or written.
    static func deviceId(in db: AppDatabase) throws -> String {
        try LocalStoreErrorMapper.map {
            try db.dbQueue.write { database in
                if let existing = try Row.fetchOne(
                    database, sql: "SELECT device_id FROM device_profile LIMIT 1") {
                    return existing["device_id"] as! String
                }
                let id = UuidV7.new()
                try database.execute(
                    sql: "INSERT INTO device_profile (device_id, created_at) VALUES (?, ?)",
                    arguments: [id, ISO8601Timestamp.now()])
                return id
            }
        }
    }
}
