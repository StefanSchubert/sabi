import XCTest
@testable import SabiApp

/// Unit tests for storage exhaustion (T023, FR-008, US1 AS7).
///
/// Simulates an exhausted/unwritable storage by making the SQLite file
/// read-only (chmod 0444) between app "restarts". SQLite then opens the
/// database read-only and every write fails with SQLITE_READONLY, which the
/// persistence layer must surface as `LocalStoreError.storageUnavailable`.
/// Existing committed data must remain intact.
final class StorageLimitTests: XCTestCase {

    private var tempDir: URL!
    private var dbFile: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sabi-storage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        dbFile = tempDir.appendingPathComponent("sabi.sqlite")
    }

    override func tearDownWithError() throws {
        // Restore permissions so removal always works, even after a failure.
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tempDir.path)
        try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dbFile.path)
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    private func makeStorageUnavailable(_ db: AppDatabase) throws {
        // Clean close (WAL checkpointed, -wal removed), then make the file read-only.
        db.close()
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: dbFile.path)
    }

    private func restoreStorage() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dbFile.path)
    }

    func testStorageExhaustionSurfacesClearErrorAndKeepsDataIntact() throws {
        // 1. Normal session: data is written and committed.
        let db = try AppDatabase(path: dbFile.path)
        let tanks = TankRepository(db: db)
        let tank = try tanks.create(.init(name: "Safe Tank", volume: 250, sizeUnit: nil,
                                          waterType: "saltwater", ecosystemType: "reef", inceptionDate: nil))
        let fish = try FishRepository(db: db).create(tankId: tank.id,
            .init(catalogueRef: nil, role: "community", size: 80, sizeUnit: nil, inceptionDate: nil))
        _ = try MeasurementRepository(db: db).create(tankId: tank.id,
            .init(parameterRef: "param-ph", value: 8.2, unitRef: nil, measuredAt: ISO8601Timestamp.now()))
        let pendingBefore = try OutboxWriter(db: db).pendingCount()
        XCTAssertEqual(pendingBefore, 3)

        // 2. Storage becomes unavailable; the app "restarts" (reopens the DB).
        try makeStorageUnavailable(db)
        let reopened = try AppDatabase(path: dbFile.path)

        // 3. A write attempt fails with the typed storage error — no crash, no corruption.
        let reopenedTanks = TankRepository(db: reopened)
        XCTAssertThrowsError(try reopenedTanks.create(.init(name: "Should Not Persist"))) { error in
            XCTAssertEqual(error as? LocalStoreError, .storageUnavailable)
        }

        // 4. Existing data is intact (readable, unchanged).
        let intactTank = try reopenedTanks.fetch(id: tank.id)
        XCTAssertEqual(intactTank?.name, "Safe Tank")
        XCTAssertEqual(intactTank?.volume, 250)
        let intactFish = try FishRepository(db: reopened).fetch(id: fish.id)
        XCTAssertEqual(intactFish?.size, 80)
        let measurements = try MeasurementRepository(db: reopened).fetchAll(tankId: tank.id)
        XCTAssertEqual(measurements.count, 1)
        XCTAssertEqual(try OutboxWriter(db: reopened).pendingCount(), pendingBefore,
                       "the outbox backlog must survive the storage failure")

        reopened.close()

        // 5. After storage is restored, writes work again on the intact data.
        try restoreStorage()
        let recovered = try AppDatabase(path: dbFile.path)
        let recoveredTanks = TankRepository(db: recovered)
        _ = try recoveredTanks.create(.init(name: "After Recovery"))
        XCTAssertEqual(try recoveredTanks.fetchAll().count, 2)
        recovered.close()
    }

    func testFailedWriteOnUnavailableStorageLeavesNoPartialState() throws {
        let db = try AppDatabase(path: dbFile.path)
        _ = try TankRepository(db: db).create(.init(name: "Existing"))
        try makeStorageUnavailable(db)

        let reopened = try AppDatabase(path: dbFile.path)
        XCTAssertThrowsError(try FishRepository(db: reopened).create(
            tankId: UuidV7.new(), .init(catalogueRef: nil, role: nil, size: nil,
                                        sizeUnit: nil, inceptionDate: nil))) { error in
            XCTAssertEqual(error as? LocalStoreError, .storageUnavailable)
        }

        // No partial state: no fish row, outbox unchanged.
        try reopened.dbQueue.read { d in
            let fishCount = try Int.fetchOne(d, sql: "SELECT COUNT(*) FROM fish_stock") ?? -1
            XCTAssertEqual(fishCount, 0)
            let outboxCount = try Int.fetchOne(d, sql: "SELECT COUNT(*) FROM sync_outbox") ?? -1
            XCTAssertEqual(outboxCount, 1, "only the original tank create may be pending")
        }
        reopened.close()
    }

    func testOpeningDatabaseOnReadOnlyFileStillAllowsReads() throws {
        let db = try AppDatabase(path: dbFile.path)
        _ = try TankRepository(db: db).create(.init(name: "Readable"))
        try makeStorageUnavailable(db)

        // The app must still boot and show existing data (read-only mode).
        let reopened = try AppDatabase(path: dbFile.path)
        let tanks = try TankRepository(db: reopened).fetchAll()
        XCTAssertEqual(tanks.count, 1)
        XCTAssertEqual(tanks.first?.name, "Readable")
        reopened.close()
    }
}
