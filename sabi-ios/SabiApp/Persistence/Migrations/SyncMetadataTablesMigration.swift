import Foundation
import GRDB

/// Migration 003 — sync metadata + device/account tables (data-model.md §1.1, §1.4).
///
/// The durable outbox (`sync_outbox`, A1) is the heart of offline-first:
/// every local domain write enqueues a row here **in the same transaction** as
/// the domain change (FR-003/FR-004). Checkpoint cursors advance only for
/// acknowledged changes (A4), which makes resume safe (FR-012/FR-023).
enum SyncMetadataTablesMigration {

    static func register(into migrator: inout DatabaseMigrator) {
        migrator.registerMigration("003-sync-metadata-tables") { db in
            try createDeviceProfile(in: db)
            try createAccountLink(in: db)
            try createConsentRecord(in: db)
            try createSyncOutbox(in: db)
            try createSyncCheckpoint(in: db)
            try createSyncTombstone(in: db)
            try createSyncConflict(in: db)
            try createSyncSession(in: db)
        }
    }

    // MARK: - Meta & device/account (§1.1)

    private static func createDeviceProfile(in db: Database) throws {
        try db.create(table: "device_profile") { t in
            t.primaryKey("device_id", .text)                        // client-generated UUIDv7
            t.column("created_at", .text)
            t.column("privacy_state", .text).notNull().defaults(to: "S0")
            t.check(sql: "privacy_state IN ('S0','S1','S2')")          // A8 privacy tiers
        }
    }

    private static func createAccountLink(in db: Database) throws {
        try db.create(table: "account_link") { t in
            t.primaryKey("id", .text)
            t.column("user_id", .integer).notNull()                 // server user id from JWT (BIGINT)
            t.column("linked_at", .text)
            t.column("state", .text).notNull().defaults(to: "pending_merge")
            t.check(sql: "state IN ('pending_merge','active','cancelled')")
            t.column("merge_completed_at", .text)
        }
    }

    private static func createConsentRecord(in db: Database) throws {
        try db.create(table: "consent_record") { t in
            t.primaryKey("id", .text)
            t.column("scope", .text).notNull()                      // e.g. `open_science`
            t.column("granted_at", .text)
            t.column("revoked_at", .text)                           // NULL = active (FR-052/FR-053)
            t.column("metadata", .text)                             // JSON: what was consented to
        }
    }

    // MARK: - Sync metadata (§1.4)

    private static func createSyncOutbox(in db: Database) throws {
        try db.create(table: "sync_outbox") { t in
            t.primaryKey("id", .text)
            // Stable per logical change across retries (FR-029).
            t.column("idempotency_key", .text).notNull().unique()
            t.column("entity_type", .text).notNull()                // e.g. `tank`, `measurement`
            t.column("entity_id", .text).notNull()                  // UUIDv7
            t.column("op", .text).notNull()
            t.check(sql: "op IN ('create','update','delete')")
            t.column("base_revision", .integer).notNull()           // revision the change was based on (R5)
            t.column("local_revision", .integer).notNull()
            t.column("payload_ref", .text)                          // JSON payload or pointer to domain row
            t.column("status", .text).notNull().defaults(to: "pending")
            t.check(sql: "status IN ('pending','sent','acked','failed')")
            t.column("attempts", .integer).notNull().defaults(to: 0)
            t.column("error", .text)
            t.column("created_at", .text)
            t.column("acked_at", .text)
        }

        // Sync engine pulls in FIFO order; per-entity lookups for conflict handling.
        try db.create(index: "sync_outbox_status_created", on: "sync_outbox",
                      columns: ["status", "created_at"])
        try db.create(index: "sync_outbox_entity", on: "sync_outbox",
                      columns: ["entity_type", "entity_id"])
    }

    private static func createSyncCheckpoint(in db: Database) throws {
        try db.create(table: "sync_checkpoint") { t in
            t.primaryKey("category", .text)                         // data category (FR-028)
            t.column("cursor", .integer).notNull()                  // last acked server change-sequence (R4)
            t.column("local_cursor", .integer).notNull()            // last pushed/acked revision
            t.column("updated_at", .text)
        }
    }

    private static func createSyncTombstone(in db: Database) throws {
        try db.create(table: "sync_tombstone") { t in
            // Composite PK columns must be declared before the primaryKey reference.
            t.column("entity_type", .text).notNull()
            t.column("entity_id", .text).notNull()
            t.primaryKey(["entity_type", "entity_id"])
            t.column("deleted_at", .text)
            t.column("local_revision", .integer)
            t.column("expires_at", .text)                           // mirrors server retention (R6)
        }
    }

    private static func createSyncConflict(in db: Database) throws {
        try db.create(table: "sync_conflict") { t in
            t.primaryKey("id", .text)
            // C1 never stored — auto-merged (FR-035/FR-036).
            t.column("class", .text).notNull()
            t.check(sql: "class IN ('C2','C3')")
            t.column("entity_type", .text).notNull()
            t.column("entity_id", .text).notNull()
            t.column("local_payload", .text)                        // JSON
            t.column("remote_payload", .text)                       // JSON
            t.column("local_revision", .integer)
            t.column("remote_revision", .integer)
            t.column("created_at", .text)
            t.column("resolved_at", .text)                          // NULL until resolved (FR-037)
            t.column("resolution", .text)                           // e.g. keep_local / field_merge:{…}
        }

        try db.create(index: "sync_conflict_entity", on: "sync_conflict",
                      columns: ["entity_type", "entity_id"])
    }

    private static func createSyncSession(in db: Database) throws {
        try db.create(table: "sync_session") { t in
            t.primaryKey("session_id", .text)
            t.column("protocol_version", .text).notNull()           // negotiated (FR-032)
            t.column("server_time", .text)
            t.column("started_at", .text)
        }
    }
}
