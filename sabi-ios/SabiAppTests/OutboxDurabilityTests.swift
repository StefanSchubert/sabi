import XCTest
import GRDB
@testable import SabiApp

/// Unit tests for US1 offline durability (T022).
///
/// Covers FR-003/FR-004 at the repository level:
/// - every domain write commits its outbox record atomically (correct op/revision),
/// - pending changes survive a simulated app termination/restart,
/// - a failed write leaves no partial state (no domain row, no outbox row).
final class OutboxDurabilityTests: XCTestCase {

    private var db: AppDatabase!
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sabi-durability-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        db = try AppDatabase(path: tempDir.appendingPathComponent("sabi.sqlite").path)
    }

    override func tearDownWithError() throws {
        db?.close()
        try? FileManager.default.removeItem(at: tempDir)
        db = nil
        try super.tearDownWithError()
    }

    // MARK: - Atomic commit of domain write + outbox record (FR-003)

    func testTankCreateEnqueuesOutboxRecordWithCreateOpAndRevisionOne() throws {
        let tank = try TankRepository(db: db).create(.init(name: "Durability Tank"))

        XCTAssertEqual(tank.revision, 1, "create must bump revision 0 → 1")
        try db.dbQueue.read { d in
            let record = try OutboxWriter.OutboxRecord.fetchOne(d)
            XCTAssertNotNil(record, "outbox record must be committed with the domain write")
            XCTAssertEqual(record?.entityType, "tank")
            XCTAssertEqual(record?.entityId, tank.id)
            XCTAssertEqual(record?.op, "create")
            XCTAssertEqual(record?.baseRevision, 0)
            XCTAssertEqual(record?.localRevision, 1)
            XCTAssertEqual(record?.status, "pending")
        }
    }

    func testTankUpdateEnqueuesOutboxRecordWithBumpedRevision() throws {
        let repo = TankRepository(db: db)
        let tank = try repo.create(.init(name: "Before"))
        let updated = try repo.update(id: tank.id, .init(name: "After"))

        XCTAssertEqual(updated.revision, tank.revision + 1)
        try db.dbQueue.read { d in
            let records = try OutboxWriter.OutboxRecord.fetchAll(d)
            XCTAssertEqual(records.count, 2)
            let update = records.first { $0.op == "update" }
            XCTAssertEqual(update?.baseRevision, tank.revision)
            XCTAssertEqual(update?.localRevision, updated.revision)
        }
    }

    func testTankDeleteIsSoftTombstoneWithOutboxDeleteOp() throws {
        let repo = TankRepository(db: db)
        let tank = try repo.create(.init(name: "Doomed"))

        try repo.delete(id: tank.id)

        // Row stays (tombstone), filtered out of lists, outbox carries .delete.
        try db.dbQueue.read { d in
            let row = try Row.fetchOne(d, sql: "SELECT deleted, revision FROM tank WHERE id = ?",
                                       arguments: [tank.id])
            XCTAssertEqual(row?["deleted"] as Int64?, 1, "delete must be a soft tombstone")
            XCTAssertEqual(row?["revision"] as Int64?, tank.revision + 1)
        }
        XCTAssertTrue(try repo.fetchAll().isEmpty, "tombstoned tank must not appear in lists")
        let pending = try OutboxWriter(db: db).pendingRecords()
        XCTAssertEqual(pending.last?.op, "delete")
        XCTAssertEqual(pending.last?.entityId, tank.id)
    }

    func testMeasurementCreateEnqueuesOutboxRecord() throws {
        let tank = try TankRepository(db: db).create(.init(name: "T"))
        let measurement = try MeasurementRepository(db: db).create(
            tankId: tank.id,
            .init(parameterRef: "param-ph", value: 8.2, unitRef: nil, measuredAt: ISO8601Timestamp.now()))

        XCTAssertEqual(measurement.revision, 1)
        let pending = try OutboxWriter(db: db).pendingRecords()
        XCTAssertEqual(pending.last?.entityType, "measurement")
        XCTAssertEqual(pending.last?.entityId, measurement.id)
    }

    // MARK: - Pending changes survive simulated termination/restart (FR-004, US1 AS5)

    func testPendingChangesSurviveSimulatedRestart() throws {
        let tankRepo = TankRepository(db: db)
        let fishRepo = FishRepository(db: db)
        let tank = try tankRepo.create(.init(name: "Restart Tank"))
        _ = try fishRepo.create(tankId: tank.id, .init(catalogueRef: nil, role: "community",
                                                       size: 80, sizeUnit: nil, inceptionDate: nil))

        // Simulated termination: close the database (WAL is checkpointed on clean close).
        db.close()

        // Simulated restart: reopen the same file.
        db = try AppDatabase(path: tempDir!.appendingPathComponent("sabi.sqlite").path)

        // All data intact …
        let reopenedTank = try TankRepository(db: db).fetch(id: tank.id)
        XCTAssertEqual(reopenedTank?.name, "Restart Tank")
        let fish = try FishRepository(db: db).fetchAll(tankId: tank.id)
        XCTAssertEqual(fish.count, 1)

        // … and the outbox backlog is preserved (nothing lost, nothing re-minted).
        XCTAssertEqual(try OutboxWriter(db: db).pendingCount(), 2)
    }

    // MARK: - Failed write leaves no partial state (FR-003)

    func testFishCreateForMissingTankLeavesNoPartialState() throws {
        let missingTankId = UuidV7.new()

        XCTAssertThrowsError(try FishRepository(db: db).create(
            tankId: missingTankId, .init(catalogueRef: nil, role: nil, size: nil,
                                         sizeUnit: nil, inceptionDate: nil)))

        try db.dbQueue.read { d in
            let fishCount = try Int.fetchOne(d, sql: "SELECT COUNT(*) FROM fish_stock") ?? -1
            XCTAssertEqual(fishCount, 0, "domain row must be rolled back")
            let outboxCount = try Int.fetchOne(d, sql: "SELECT COUNT(*) FROM sync_outbox") ?? -1
            XCTAssertEqual(outboxCount, 0, "outbox row must not exist")
        }
    }

    func testMeasurementWithNonFiniteValueIsRejectedWithoutWriting() throws {
        let tank = try TankRepository(db: db).create(.init(name: "T"))

        XCTAssertThrowsError(try MeasurementRepository(db: db).create(
            tankId: tank.id, .init(parameterRef: "param-ph", value: .infinity,
                                   unitRef: nil, measuredAt: ISO8601Timestamp.now()))) { error in
            XCTAssertEqual(error as? LocalStoreError, .validationFailure("measurement: value must be finite"))
        }

        try db.dbQueue.read { d in
            let count = try Int.fetchOne(d, sql: "SELECT COUNT(*) FROM measurement") ?? -1
            XCTAssertEqual(count, 0)
        }
    }

    func testTankCreateWithEmptyNameIsRejectedWithoutWriting() throws {
        XCTAssertThrowsError(try TankRepository(db: db).create(.init(name: "   "))) { error in
            XCTAssertEqual(error as? LocalStoreError, .validationFailure("tank: name required"))
        }
        try db.dbQueue.read { d in
            let count = try Int.fetchOne(d, sql: "SELECT COUNT(*) FROM tank") ?? -1
            XCTAssertEqual(count, 0)
        }
    }

    func testTankCreateWithNegativeVolumeIsRejected() throws {
        XCTAssertThrowsError(try TankRepository(db: db).create(.init(name: "T", volume: -5))) { error in
            XCTAssertEqual(error as? LocalStoreError, .validationFailure("tank: volume must be >= 0"))
        }
    }

    func testUpdateOfMissingRecordThrowsRecordNotFound() throws {
        XCTAssertThrowsError(try TankRepository(db: db).update(id: UuidV7.new(), .init(name: "Ghost"))) { error in
            XCTAssertEqual(error as? LocalStoreError, .recordNotFound("tank"))
        }
    }

    // MARK: - Cascade delete (tank + all children in one atomic transaction)

    func testTankCascadeDeleteSoftTombstonesAllChildrenAtomically() throws {
        let tankRepo = TankRepository(db: db)
        let tank = try tankRepo.create(.init(name: "Cascade"))

        let fish = try FishRepository(db: db).create(tankId: tank.id,
            .init(catalogueRef: nil, role: "community", size: 80, sizeUnit: nil, inceptionDate: nil))
        _ = try FishRepository(db: db).addSize(fishId: fish.id, size: 90, measuredAt: ISO8601Timestamp.now())
        let coral = try CoralRepository(db: db).create(tankId: tank.id,
            .init(catalogueRef: nil, growthState: nil, polypCondition: nil, departureDate: nil, departureNote: nil))
        _ = try CoralRepository(db: db).addGrowth(coralId: coral.id, growth: 12.5, recordedAt: ISO8601Timestamp.now())
        let invertebrate = try InvertebrateRepository(db: db).create(tankId: tank.id,
            .init(catalogueRef: nil, ecologicalRole: ["cleaner"], departureDate: nil, departureNote: nil))
        _ = try InvertebrateRepository(db: db).addSensitivity(invertebrateId: invertebrate.id,
            parameterRef: "param-ph", minValue: 8.0, maxValue: 8.4, unitRef: nil)
        _ = try MeasurementRepository(db: db).create(tankId: tank.id,
            .init(parameterRef: "param-ph", value: 8.1, unitRef: nil, measuredAt: ISO8601Timestamp.now()))
        _ = try EventRepository(db: db).create(tankId: tank.id,
            .init(eventType: "observation", description: nil, occurredAt: ISO8601Timestamp.now()))
        _ = try DosingMaintenanceRepository(db: db).createDosing(tankId: tank.id,
            .init(product: "Kalk", amount: 10, unit: nil, dosedAt: ISO8601Timestamp.now(),
                  intervalMode: "manual", intervalDays: nil))
        _ = try DosingMaintenanceRepository(db: db).createMaintenance(tankId: tank.id,
            .init(type: "water change", occurredAt: ISO8601Timestamp.now(), note: nil))
        let plague = try PlagueRepository(db: db).create(tankId: tank.id,
            .init(plagueType: "Ameben", status: "observed", observedAt: ISO8601Timestamp.now()))
        _ = try PlagueRepository(db: db).addTreatment(plagueId: plague.id, remedy: "Salz", appliedAt: ISO8601Timestamp.now())

        try tankRepo.delete(id: tank.id)

        // Every child row is soft-tombstoned (still present, deleted = 1).
        try db.dbQueue.read { d in
            for (table, fkColumn, fkValue) in [
                ("fish_stock", "tank_id", tank.id),
                ("coral_stock", "tank_id", tank.id),
                ("invertebrate_stock", "tank_id", tank.id),
                ("measurement", "tank_id", tank.id),
                ("aquarium_event", "tank_id", tank.id),
                ("dosing", "tank_id", tank.id),
                ("maintenance", "tank_id", tank.id),
                ("plague_record", "tank_id", tank.id),
            ] as [(String, String, String)] {
                let deleted = try Int.fetchOne(d, sql: "SELECT COUNT(*) FROM \(table) WHERE \(fkColumn) = ? AND deleted = 1",
                                               arguments: [fkValue]) ?? -1
                XCTAssertEqual(deleted, 1, "\(table) must be soft-tombstoned by the cascade")
            }
            for (table, fkColumn, fkValue) in [
                ("fish_size_history", "fish_id", fish.id),
                ("coral_growth_history", "coral_id", coral.id),
                ("invertebrate_water_sensitivity", "invertebrate_id", invertebrate.id),
                ("treatment", "plague_id", plague.id),
            ] as [(String, String, String)] {
                let deleted = try Int.fetchOne(d, sql: "SELECT COUNT(*) FROM \(table) WHERE \(fkColumn) = ? AND deleted = 1",
                                               arguments: [fkValue]) ?? -1
                XCTAssertEqual(deleted, 1, "\(table) must be soft-tombstoned by the cascade")
            }
        }

        // One outbox record per changed entity, all committed atomically.
        let pending = try OutboxWriter(db: db).pendingRecords()
        XCTAssertEqual(pending.count, 13, "tank + 8 direct children + 4 grandchildren")
        XCTAssertTrue(pending.allSatisfy { $0.op == "delete" })

        // Lists of the (now missing) tank are empty.
        XCTAssertTrue(try FishRepository(db: db).fetchAll(tankId: tank.id).isEmpty)
        XCTAssertTrue(try MeasurementRepository(db: db).fetchAll(tankId: tank.id).isEmpty)
    }
}
