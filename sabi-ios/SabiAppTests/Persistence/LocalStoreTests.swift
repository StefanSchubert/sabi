import XCTest
import GRDB
@testable import SabiApp

/// Unit tests for the local persistence layer (Phase 2a, T005–T010).
///
/// Covers: migration application, sync column set on domain tables,
/// measurement indexes, and the durable outbox atomicity guarantee (A1):
/// domain write + outbox row in ONE transaction, no partial state on failure.
final class LocalStoreTests: XCTestCase {

    private var db: AppDatabase!
    private var writer: OutboxWriter!
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Temp file (not :memory:) — WAL mode cannot be activated on in-memory DBs.
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sabi-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        db = try AppDatabase(path: tempDir.appendingPathComponent("sabi.sqlite").path)
        writer = OutboxWriter(db: db)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        db = nil
        writer = nil
        try super.tearDownWithError()
    }

    // MARK: - Migrations (T005–T008)

    func testMigrationsApplyAndCreateAllTables() throws {
        let expected = [
            // domain (T006)
            "tank", "fish_stock", "fish_size_history", "coral_stock",
            "coral_growth_history", "coral_polyp_condition",
            "invertebrate_stock", "invertebrate_water_sensitivity",
            "measurement", "aquarium_event", "dosing", "maintenance",
            "plague_record", "treatment",
            // reference (T007)
            "unit", "parameter", "catalogue_fish", "catalogue_coral", "catalogue_invertebrate",
            // sync metadata + meta (T008)
            "sync_outbox", "sync_checkpoint", "sync_tombstone", "sync_conflict",
            "sync_session", "device_profile", "account_link", "consent_record",
        ]
        let tables = try db.dbQueue.read { db in
            Set(try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master
                WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
                """))
        }
        for name in expected {
            XCTAssertTrue(tables.contains(name), "missing table: \(name)")
        }
    }

    func testDomainTablesCarrySyncColumnSet() throws {
        try db.dbQueue.read { db in
            for table in ["tank", "fish_stock", "measurement", "plague_record", "treatment"] {
                let columns = Set(try db.columns(in: table).map(\.name))
                XCTAssertTrue(columns.contains("revision"), "\(table) missing revision")
                XCTAssertTrue(columns.contains("deleted"), "\(table) missing deleted")
                XCTAssertTrue(columns.contains("local_updated_at"), "\(table) missing local_updated_at")
            }
        }
    }

    func testSyncColumnDefaults() throws {
        // A row inserted without sync columns gets revision=0, deleted=0.
        let tankId = UuidV7.new()
        try db.dbQueue.write { db in
            try db.execute(sql: "INSERT INTO tank (id, name) VALUES (?, ?)", arguments: [tankId, "Defaults"])
        }
        let row = try db.dbQueue.read { db in
            try Row.fetchOne(db, sql: "SELECT revision, deleted FROM tank WHERE id = ?", arguments: [tankId])
        }
        XCTAssertEqual(row?["revision"] as? Int64, 0)
        XCTAssertEqual(row?["deleted"] as? Int64, 0)
    }

    func testMeasurementIndexesExist() throws {
        let indexes = try db.dbQueue.read { db in
            Set(try db.indexes(on: "measurement").map(\.name))
        }
        XCTAssertTrue(indexes.contains("measurement_tank_param_time"), "missing (tank_id, parameter_ref, measured_at) index")
        XCTAssertTrue(indexes.contains("measurement_revision"), "missing (revision) index")
    }

    func testReferenceTablesCarryServerRevision() throws {
        try db.dbQueue.read { db in
            for table in ["unit", "parameter", "catalogue_fish", "catalogue_coral", "catalogue_invertebrate"] {
                let columns = Set(try db.columns(in: table).map(\.name))
                XCTAssertTrue(columns.contains("server_revision"), "\(table) missing server_revision")
            }
        }
    }

    func testCatalogueRefsAreNotEnforcedForeignKeys() throws {
        // Offline-first (FR-009): a fish may reference a catalogue entry that is
        // not downloaded yet — the insert must succeed.
        let tankId = UuidV7.new()
        let fishId = UuidV7.new()
        try db.dbQueue.write { db in
            try db.execute(sql: "INSERT INTO tank (id, name) VALUES (?, ?)", arguments: [tankId, "T"])
            try db.execute(sql: """
                INSERT INTO fish_stock (id, tank_id, catalogue_ref) VALUES (?, ?, 'not-yet-downloaded')
                """, arguments: [fishId, tankId])
        }
    }

    func testTankForeignKeyIsEnforced() throws {
        // Offline FK rule: tank references ARE enforced locally.
        let fishId = UuidV7.new()
        XCTAssertThrowsError(try db.dbQueue.write { db in
            try db.execute(sql: "INSERT INTO fish_stock (id, tank_id) VALUES (?, ?)",
                           arguments: [fishId, UuidV7.new()])   // tank does not exist
        })
    }

    // MARK: - Outbox (T009)

    func testDomainWriteAndOutboxRowCommitAtomically() throws {
        let tankId = UuidV7.new()
        try writer.apply(op: .create, idempotencyKey: "test-key-1") { db in
            try db.execute(sql: "INSERT INTO tank (id, name) VALUES (?, ?)", arguments: [tankId, "Test Tank"])
            return .init(entityType: "tank", entityId: tankId, baseRevision: 0, localRevision: 1)
        }

        try db.dbQueue.read { db in
            let tankCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tank WHERE id = ?",
                                             arguments: [tankId]) ?? -1
            XCTAssertEqual(tankCount, 1)
            let outbox = try OutboxWriter.OutboxRecord
                .filter(Column("idempotency_key") == "test-key-1")
                .fetchOne(db)
            XCTAssertNotNil(outbox, "outbox row must be enqueued")
            XCTAssertEqual(outbox?.entityType, "tank")
            XCTAssertEqual(outbox?.entityId, tankId)
            XCTAssertEqual(outbox?.op, "create")
            XCTAssertEqual(outbox?.baseRevision, 0)
            XCTAssertEqual(outbox?.localRevision, 1)
            XCTAssertEqual(outbox?.status, "pending")
            XCTAssertEqual(outbox?.attempts, 0)
        }
    }

    func testFailedWriteLeavesNoPartialState() throws {
        struct SimulatedFailure: Error {}

        let tankId = UuidV7.new()
        XCTAssertThrowsError(try writer.apply(op: .create) { db in
            try db.execute(sql: "INSERT INTO tank (id, name) VALUES (?, ?)", arguments: [tankId, "Doomed"])
            throw SimulatedFailure()   // outbox insert never happens; whole tx rolls back
        })

        try db.dbQueue.read { db in
            let tankCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tank WHERE id = ?",
                                             arguments: [tankId]) ?? -1
            XCTAssertEqual(tankCount, 0, "domain row must be rolled back")
            let outboxCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sync_outbox") ?? -1
            XCTAssertEqual(outboxCount, 0, "outbox row must not exist")
        }
    }

    func testPendingCountAndFifoOrder() throws {
        for i in 0..<3 {
            let tankId = UuidV7.new()
            try writer.apply(op: .create, idempotencyKey: "fifo-\(i)") { db in
                try db.execute(sql: "INSERT INTO tank (id, name) VALUES (?, ?)", arguments: [tankId, "T\(i)"])
                return .init(entityType: "tank", entityId: tankId, baseRevision: 0, localRevision: 1)
            }
        }

        XCTAssertEqual(try writer.pendingCount(), 3)
        let records = try writer.pendingRecords()
        XCTAssertEqual(records.count, 3)
        // FIFO by (created_at, id); UUIDv7 breaks timestamp ties.
        for i in 0..<2 {
            let earlier = records[i]
            let later = records[i + 1]
            let ordered = (earlier.createdAt, earlier.id) < (later.createdAt, later.id)
            XCTAssertTrue(ordered, "outbox must be served in FIFO order")
        }
    }

    func testPendingRespectsLimit() throws {
        for i in 0..<5 {
            let tankId = UuidV7.new()
            try writer.apply(op: .create, idempotencyKey: "limit-\(i)") { db in
                try db.execute(sql: "INSERT INTO tank (id, name) VALUES (?, ?)", arguments: [tankId, "T\(i)"])
                return .init(entityType: "tank", entityId: tankId, baseRevision: 0, localRevision: 1)
            }
        }

        let batch = try writer.pendingRecords(limit: 2)
        XCTAssertEqual(batch.count, 2)
        XCTAssertEqual(try writer.pendingCount(), 5)   // limit caps the batch, not the queue
    }

    func testIdempotencyKeyIsStableWhenProvided() throws {
        let tankId = UuidV7.new()
        try writer.apply(op: .create, idempotencyKey: "stable-key") { db in
            try db.execute(sql: "INSERT INTO tank (id, name) VALUES (?, ?)", arguments: [tankId, "T"])
            return .init(entityType: "tank", entityId: tankId, baseRevision: 0, localRevision: 1)
        }

        let records = try writer.pendingRecords()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.idempotencyKey, "stable-key")
    }

    func testAutoMintedIdempotencyKeysAreUnique() throws {
        for i in 0..<2 {
            let tankId = UuidV7.new()
            try writer.apply(op: .create) { db in
                try db.execute(sql: "INSERT INTO tank (id, name) VALUES (?, ?)", arguments: [tankId, "T\(i)"])
                return .init(entityType: "tank", entityId: tankId, baseRevision: 0, localRevision: 1)
            }
        }

        let records = try writer.pendingRecords()
        let keys = Set(records.map(\.idempotencyKey))
        XCTAssertEqual(keys.count, 2, "auto-minted keys must be unique per logical change")
    }

    // MARK: - UUIDv7 (T010)

    func testUuidV7IsVersion7AndTimeOrdered() throws {
        let first = UuidV7.new()
        let second = UuidV7.new()

        XCTAssertEqual(UuidV7.version(from: first), 7)
        XCTAssertEqual(UuidV7.version(from: second), 7)

        // 48-bit unix millisecond prefix parses back and is ~now.
        let ms = UuidV7.timestamp(from: first)
        XCTAssertNotNil(ms)
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1_000)
        XCTAssertLessThan(abs(Int64(ms!) - Int64(nowMs)), 5_000, "timestamp must be within 5 s of now")

        // Time-ordered: earlier UUID sorts before the later one (same-millisecond
        // ties are possible, so allow equality of the timestamp prefix).
        XCTAssertLessThanOrEqual(ms!, UuidV7.timestamp(from: second) ?? 0)
    }

    func testUuidV7RejectsNonVersion7() {
        let v4 = UUID().uuidString   // version 4
        XCTAssertNil(UuidV7.timestamp(from: v4))
    }
}
