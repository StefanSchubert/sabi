import XCTest
import GRDB
@testable import SabiApp

/// Unit tests for the AI-JSON export/import (spec 008-native-ios-client,
/// T074 / US6). Pins the portability contract (contracts/export-format.md):
/// - Export writes the complete local dataset as a 2.0 document (`_meta` +
///   `_summary` + nested aquariums) — FR-007;
/// - round-trip (export → import into a fresh store) restores every row exactly —
///   100 % record-level fidelity (SC-007);
/// - an interrupted import retries without duplication or corruption (FR-056):
///   one transaction per aquarium, upsert by UUID;
/// - the importer accepts BOTH 1.x (numeric-ID) and 2.0 (UUID) documents (§3);
/// - import never enqueues outbox records (§4): the data stays local until the
///   user syncs.
@MainActor
final class ExportImportTests: XCTestCase {

    // Deterministic fixture UUIDs (readable in failure output).
    private static let tankA = "0192f3c1-7a2b-7000-8000-0000000000a1"
    private static let tankB = "0192f3c1-7a2b-7000-8000-0000000000a2"

    private var tempDir: URL!
    /// "Device A" — the source with local data.
    private var sourceDB: AppDatabase!
    /// "Device B" — the fresh install that imports.
    private var targetDB: AppDatabase!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("export-import-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        sourceDB = try AppDatabase(path: tempDir.appendingPathComponent("source.sqlite").path)
        targetDB = try AppDatabase(path: tempDir.appendingPathComponent("target.sqlite").path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        sourceDB = nil
        targetDB = nil
        try super.tearDownWithError()
    }

    // MARK: - Fixtures

    /// Seeds the complete dataset on device A: two tanks and ALL 14 domain
    /// tables, including JSON text columns and a tombstoned row.
    private func seedFullDataset() throws {
        try sourceDB.dbQueue.write { db in
            // tank (2)
            try insertRow(db, table: "tank", values: [
                "id": Self.tankA, "name": "Reef Tank", "volume": 350, "size_unit": "l",
                "water_type": "salt", "ecosystem_type": "reef",
                "inception_date": "2024-05-01", "active": 1, "revision": 3, "deleted": 0])
            try insertRow(db, table: "tank", values: [
                "id": Self.tankB, "name": "FOWLR", "volume": 100, "size_unit": "l",
                "water_type": "fresh", "ecosystem_type": "fowlr",
                "inception_date": "2023-01-15", "active": 1, "revision": 1, "deleted": 0])

            // fish_stock (2 — one tombstoned) + fish_size_history (2)
            try insertRow(db, table: "fish_stock", values: [
                "id": "0192f3c1-7a2b-7000-8000-0000000000b1", "tank_id": Self.tankA,
                "catalogue_ref": "cat-fish-1", "role": "community", "size": 80,
                "size_unit": "mm", "inception_date": "2024-06-01",
                "revision": 2, "deleted": 0])
            try insertRow(db, table: "fish_stock", values: [
                "id": "0192f3c1-7a2b-7000-8000-0000000000b2", "tank_id": Self.tankB,
                "role": "display", "size": 50, "inception_date": "2024-01-01",
                "revision": 4, "deleted": 1])   // tombstone must round-trip
            try insertRow(db, table: "fish_size_history", values: [
                "id": "0192f3c1-7a2b-7000-8000-0000000000b3", "fish_id": "0192f3c1-7a2b-7000-8000-0000000000b1",
                "size": 70, "measured_at": "2024-06-01", "revision": 1, "deleted": 0])
            try insertRow(db, table: "fish_size_history", values: [
                "id": "0192f3c1-7a2b-7000-8000-0000000000b4", "fish_id": "0192f3c1-7a2b-7000-8000-0000000000b1",
                "size": 80, "measured_at": "2024-07-01", "revision": 2, "deleted": 0])

            // coral_stock (1, JSON departure_record) + growth + polyp history
            try insertRow(db, table: "coral_stock", values: [
                "id": "0192f3c1-7a2b-7000-8000-0000000000c1", "tank_id": Self.tankA,
                "catalogue_ref": "cat-coral-1", "growth_state": "good",
                "polyp_condition": "extended",
                "departure_record": #"{"departedOn":"2024-08-01","reason":"relocated"}"#,
                "revision": 1, "deleted": 0])
            try insertRow(db, table: "coral_growth_history", values: [
                "id": "0192f3c1-7a2b-7000-8000-0000000000c2", "coral_id": "0192f3c1-7a2b-7000-8000-0000000000c1",
                "growth": 5.5, "data": #"{"type":"diameter"}"#,
                "recorded_at": "2024-07-15", "revision": 1, "deleted": 0])
            try insertRow(db, table: "coral_polyp_condition", values: [
                "id": "0192f3c1-7a2b-7000-8000-0000000000c3", "coral_id": "0192f3c1-7a2b-7000-8000-0000000000c1",
                "condition_state": "retracted", "data": #"{"note":"low light"}"#,
                "recorded_at": "2024-07-20", "revision": 1, "deleted": 0])

            // invertebrate_stock (1, JSON ecological_role) + water sensitivity
            try insertRow(db, table: "invertebrate_stock", values: [
                "id": "0192f3c1-7a2b-7000-8000-0000000000d1", "tank_id": Self.tankB,
                "catalogue_ref": "cat-inv-1", "ecological_role": #"["cleaner"]"#,
                "revision": 1, "deleted": 0])
            try insertRow(db, table: "invertebrate_water_sensitivity", values: [
                "id": "0192f3c1-7a2b-7000-8000-0000000000d2",
                "invertebrate_id": "0192f3c1-7a2b-7000-8000-0000000000d1",
                "parameter_ref": "param-ph", "min_value": 8.0, "max_value": 8.4,
                "unit_ref": "unit-none", "revision": 1, "deleted": 0])

            // measurement (3)
            try insertRow(db, table: "measurement", values: [
                "id": "0192f3c1-7a2b-7000-8000-0000000000e1", "tank_id": Self.tankA,
                "parameter_ref": "param-ph", "value": 8.2, "unit_ref": "unit-none",
                "measured_at": "2024-07-01T10:00:00Z", "revision": 1, "deleted": 0])
            try insertRow(db, table: "measurement", values: [
                "id": "0192f3c1-7a2b-7000-8000-0000000000e2", "tank_id": Self.tankA,
                "parameter_ref": "param-no3", "value": 5.0, "unit_ref": "unit-mgl",
                "measured_at": "2024-07-02T10:00:00Z", "revision": 2, "deleted": 0])
            try insertRow(db, table: "measurement", values: [
                "id": "0192f3c1-7a2b-7000-8000-0000000000e3", "tank_id": Self.tankB,
                "parameter_ref": "param-ph", "value": 7.1, "unit_ref": "unit-none",
                "measured_at": "2024-07-03T10:00:00Z", "revision": 1, "deleted": 0])

            // aquarium_event (1)
            try insertRow(db, table: "aquarium_event", values: [
                "id": "0192f3c1-7a2b-7000-8000-0000000000f1", "tank_id": Self.tankB,
                "event_type": "water_change", "description": "5% change",
                "occurred_at": "2024-07-10", "revision": 1, "deleted": 0])

            // dosing (1)
            try insertRow(db, table: "dosing", values: [
                "id": "0192f3c1-7a2b-7000-8000-0000000000g1", "tank_id": Self.tankA,
                "product": "Calcium", "amount": 10.0, "unit": "ml",
                "dosed_at": "2024-07-12", "interval_mode": "automatic",
                "interval_days": 3, "revision": 1, "deleted": 0])

            // maintenance (1, JSON details)
            try insertRow(db, table: "maintenance", values: [
                "id": "0192f3c1-7a2b-7000-8000-0000000000h1", "tank_id": Self.tankB,
                "type": "water_change", "occurred_at": "2024-07-10",
                "details": #"{"percentage":5}"#, "revision": 1, "deleted": 0])

            // plague_record (1) + treatment (1)
            try insertRow(db, table: "plague_record", values: [
                "id": "0192f3c1-7a2b-7000-8000-0000000000i1", "tank_id": Self.tankB,
                "plague_type": "Ammannia", "status": "resolved",
                "observed_at": "2024-06-20", "revision": 2, "deleted": 0])
            try insertRow(db, table: "treatment", values: [
                "id": "0192f3c1-7a2b-7000-8000-0000000000i2",
                "plague_id": "0192f3c1-7a2b-7000-8000-0000000000i1",
                "remedy": "Copper", "applied_at": "2024-06-21",
                "revision": 1, "deleted": 0])
        }
    }

    // MARK: - US6 AS1/AS2 — export shape (FR-007, contract §1)

    func testExportProducesV2DocumentWithMetaAndSummary() throws {
        try seedFullDataset()

        let data = try AiJsonExporter().export(from: sourceDB.dbQueue)
        let doc = try Self.jsonObject(data)

        // _meta — the ONLY version marker of the file (contract §1).
        let meta = try doc.meta()
        XCTAssertEqual(meta["sabiSchemaVersion"] as? String, "2.0")
        XCTAssertEqual(meta["description"] as? String,
                       "Sabi reef data export for AI context")
        XCTAssertFalse((meta["exportedAt"] as? String ?? "").isEmpty)

        // _summary — the per-category counts the UI verifies after import (§4.3).
        let summary = try doc.summary()
        XCTAssertEqual(summary["tank"], 2)
        XCTAssertEqual(summary["measurement"], 3)
        XCTAssertEqual(summary["fish_size_history"], 2)
        XCTAssertEqual(summary["treatment"], 1)

        // Nested aquariums — children under their tank, in the 1.x-compatible
        // array keys (contract §1).
        let aquariums = try doc.aquariums()
        XCTAssertEqual(aquariums.count, 2)
        let reef = try aquariums.first(where: { ($0["uuid"] as? String) == Self.tankA })
        XCTAssertNotNil(reef, "tank A must be in the document")
        XCTAssertEqual((reef?["fish"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual((reef?["measurements"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual((reef?["plagueRecords"] as? [[String: Any]])?.count ?? 0, 0)
        let fowlr = try aquariums.first(where: { ($0["uuid"] as? String) == Self.tankB })
        XCTAssertNotNil(fowlr, "tank B must be in the document")
        XCTAssertEqual((fowlr?["invertebrates"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual((fowlr?["plagueRecords"] as? [[String: Any]])?.count, 1)
        // Nested history under its parent entity.
        let fish = (reef?["fish"] as? [[String: Any]])?.first
        XCTAssertEqual((fish?["sizeHistory"] as? [[String: Any]])?.count, 2)
    }

    // MARK: - US6 AS1/AS2 — round-trip fidelity (SC-007)

    func testRoundTripRestoresEveryRowExactly() throws {
        try seedFullDataset()

        let data = try AiJsonExporter().export(from: sourceDB.dbQueue)
        _ = try AiJsonImporter().importData(data, into: targetDB.dbQueue)

        // 100 % record-level fidelity: every row of every table, all columns
        // (local_updated_at excluded — informational only, never canonical, R5).
        for table in SyncCategories.all {
            let source = try dump(table, in: sourceDB)
            let target = try dump(table, in: targetDB)
            XCTAssertEqual(target, source, "table \(table) differs after round-trip")
        }
    }

    // MARK: - US6 AS4 — interrupted import retries (FR-056)

    func testInterruptedImportRetriesWithoutDuplication() throws {
        try seedFullDataset()
        let data = try AiJsonExporter().export(from: sourceDB.dbQueue)

        struct Interruption: Error {}
        // First attempt dies BEFORE the second aquarium's transaction.
        do {
            try AiJsonImporter().importData(data, into: targetDB.dbQueue) { index in
                if index == 1 { throw Interruption() }
            }
            XCTFail("an interrupted import must throw")
        } catch is Interruption {
            // expected — the first aquarium's transaction already committed.
        }
        XCTAssertEqual(try count("tank", in: targetDB), 1, "aquarium 0 must be committed")
        XCTAssertEqual(try count("tank", in: sourceDB), 2)

        // Retry: completes, and the retry does NOT duplicate the first aquarium.
        _ = try AiJsonImporter().importData(data, into: targetDB.dbQueue)
        for table in SyncCategories.all {
            XCTAssertEqual(try dump(table, in: targetDB), try dump(table, in: sourceDB),
                           "table \(table) differs after retried import")
        }
    }

    // MARK: - US6 — importer accepts 1.x (numeric-ID) documents (contract §3)

    func testImportAcceptsV1NumericIdDocument() throws {
        // A hand-crafted 1.1 document: numeric IDs, legacy field names.
        let v1 = """
        {
          "_meta": { "exportedAt": "2025-01-01T00:00:00Z", "sabiSchemaVersion": "1.1",
                     "description": "Sabi reef data export for AI context" },
          "aquariums": [
            {
              "id": 7, "description": "Legacy Reef", "waterType": "salt",
              "size": 200, "sizeUnit": "l", "active": true,
              "inceptionDate": "2020-03-01", "ecosystemType": "reef",
              "measurements": [
                { "measuredOn": "2021-05-05", "measuredValue": 8.1,
                  "unitId": 3, "unitSign": "", "unitName": null, "unitNameResolved": false }
              ],
              "fish": [
                { "fishCatalogueId": 42, "scientificName": "Amphiprion ocellaris",
                  "commonName": "Clownfish", "nickname": null,
                  "addedOn": "2020-04-01", "exodusOn": null,
                  "departureReason": null, "observedBehavior": "peaceful",
                  "sizeHistory": [ { "measuredOn": "2020-04-01", "sizeCm": 5.0 },
                                    { "measuredOn": "2021-01-01", "sizeCm": 8.0 } ],
                  "roles": [ { "enumKey": "community", "name": "Community",
                               "description": null } ] }
              ],
              "corals": [], "invertebrates": [], "events": [], "dosings": [],
              "maintenance": { "events": [ { "type": "water_change",
                                             "date": "2021-06-01", "percentage": 10,
                                             "note": null } ] },
              "plagueRecords": []
            }
          ]
        }
        """

        let result = try AiJsonImporter().importData(Data(v1.utf8), into: targetDB.dbQueue)

        // Tank mapped (description → name, size → volume), numeric ID 7 → a
        // deterministic UUID (dual-ID alias mapping, contract §3).
        let tank = try oneRow("tank", in: targetDB)
        XCTAssertEqual(tank["name"] as? String, "Legacy Reef")
        XCTAssertEqual(tank["volume"] as? Int64, 200)
        XCTAssertEqual(tank["water_type"] as? String, "salt")
        let tankId = tank["id"] as? String
        XCTAssertNotNil(UUID(uuidString: tankId ?? ""), "legacy ID must map to a UUID: \(String(describing: tankId))")

        // Fish mapped: addedOn → inception_date, first role → role, last size
        // entry → current size (cm → mm), full history preserved.
        let fish = try oneRow("fish_stock", in: targetDB)
        XCTAssertEqual(fish["inception_date"] as? String, "2020-04-01")
        XCTAssertEqual(fish["role"] as? String, "community")
        XCTAssertEqual(fish["size"] as? Int64, 80)   // 8.0 cm → 80 mm
        XCTAssertEqual(try count("fish_size_history", in: targetDB), 2)

        // Measurement mapped; the 1.x format carries no parameter identity, so
        // a deterministic stub parameter is created (documented alias mapping).
        XCTAssertEqual(try count("measurement", in: targetDB), 1)
        let measurement = try oneRow("measurement", in: targetDB)
        XCTAssertEqual(measurement["value"] as? Double, 8.1)
        XCTAssertEqual(measurement["measured_at"] as? String, "2021-05-05")
        XCTAssertFalse((measurement["parameter_ref"] as? String ?? "").isEmpty)

        // Maintenance event mapped.
        XCTAssertEqual(try count("maintenance", in: targetDB), 1)

        // Re-import of the SAME document: idempotent — same derived UUIDs,
        // nothing duplicated.
        let again = try AiJsonImporter().importData(Data(v1.utf8), into: targetDB.dbQueue)
        XCTAssertEqual(try count("tank", in: targetDB), 1)
        XCTAssertEqual(again.imported["tank"] ?? 0, 0)
        XCTAssertEqual(again.skippedExisting["tank"] ?? 0, 1)
        XCTAssertEqual(result.imported["tank"] ?? 0, 1)
    }

    // MARK: - Contract §4 — import has no sync side effects

    func testImportNeverEnqueuesOutboxRecords() throws {
        try seedFullDataset()
        let data = try AiJsonExporter().export(from: sourceDB.dbQueue)
        _ = try AiJsonImporter().importData(data, into: targetDB.dbQueue)

        // The data is local until the user syncs — no outbox rows (contract §4).
        XCTAssertEqual(try count("sync_outbox", in: targetDB), 0)
    }

    // MARK: - FR-056 — already-imported UUIDs are skipped (upsert by uuid)

    func testImportSkipsExistingUuidsAndKeepsLocalEdits() throws {
        try seedFullDataset()
        let data = try AiJsonExporter().export(from: sourceDB.dbQueue)
        _ = try AiJsonImporter().importData(data, into: targetDB.dbQueue)

        // A local edit on device B AFTER the import.
        try targetDB.dbQueue.write { db in
            try db.execute(sql: "UPDATE tank SET name = 'Renamed' WHERE id = ?",
                           arguments: [Self.tankA])
        }

        let result = try AiJsonImporter().importData(data, into: targetDB.dbQueue)

        // Existing UUIDs are skipped — the local edit survives (no silent
        // overwrite, SC-005).
        let tank = try oneRow("tank", in: targetDB, id: Self.tankA)
        XCTAssertEqual(tank["name"] as? String, "Renamed")
        XCTAssertEqual(result.imported["tank"] ?? 0, 0)
        XCTAssertEqual(result.skippedExisting["tank"] ?? 0, 2)
    }

    // MARK: - Version negotiation — unknown versions are rejected

    func testUnsupportedVersionIsRejected() throws {
        try seedFullDataset()
        let doc = try Self.jsonObject(try AiJsonExporter().export(from: sourceDB.dbQueue))

        var meta = try doc.meta()
        meta["sabiSchemaVersion"] = "3.0"
        let v3 = Self.document(meta: meta, aquariums: try doc.aquariums())
        XCTAssertThrowsError(
            try AiJsonImporter().importData(Self.data(v3), into: targetDB.dbQueue)) { error in
            guard case AiJsonImporter.ImportError.unsupportedVersion(let version) = error else {
                return XCTFail("expected unsupportedVersion, got \(error)")
            }
            XCTAssertEqual(version, "3.0")
        }

        // A document without _meta is not an AI-JSON export — rejected too.
        let noMeta = ["aquariums": [[String: Any]]()]
        XCTAssertThrowsError(
            try AiJsonImporter().importData(Self.data(noMeta), into: targetDB.dbQueue))
    }

    // MARK: - Helpers

    /// Full row dump of a table (sorted by id) as stringified column values —
    /// `local_updated_at` excluded (informational only, R5). JSON text columns
    /// are normalized (sorted keys) so serialization order never breaks the
    /// comparison.
    private func dump(_ table: String, in db: AppDatabase) throws -> [[String: String]] {
        try db.dbQueue.read { d in
            try Row.fetchAll(d, sql: "SELECT * FROM \(table) ORDER BY id").map { row in
                var dict: [String: String] = [:]
                for column in row.columnNames where column != "local_updated_at" {
                    let value = row[column]
                    if let string = value as? String,
                       string.hasPrefix("{") || string.hasPrefix("["),
                       let normalized = Self.normalizedJson(string) {
                        dict[column] = normalized
                    } else {
                        dict[column] = value.map { String(describing: $0) } ?? "NULL"
                    }
                }
                return dict
            }
        }
    }

    private func count(_ table: String, in db: AppDatabase) throws -> Int {
        try db.dbQueue.read { d in
            try Int.fetchOne(d, sql: "SELECT COUNT(*) FROM \(table)") ?? 0
        }
    }

    private func oneRow(_ table: String, in db: AppDatabase, id: String? = nil) throws -> [String: Any] {
        let rows: [Row] = try db.dbQueue.read { d in
            if let id {
                return try Row.fetchAll(d, sql: "SELECT * FROM \(table) WHERE id = ?", arguments: [id])
            } else {
                return try Row.fetchAll(d, sql: "SELECT * FROM \(table)")
            }
        }
        XCTAssertEqual(rows.count, 1, "expected exactly one row in \(table)")
        var dict: [String: Any] = [:]
        for column in rows[0].columnNames { dict[column] = rows[0][column] }
        return dict
    }

    private func insertRow(_ db: Database, table: String, values: [String: Any]) throws {
        let names = values.keys.sorted()
        let placeholders = names.map { _ in "?" }.joined(separator: ", ")
        let args: [any DatabaseValueConvertible] = names.map { values[$0] as! any DatabaseValueConvertible }
        try db.execute(
            sql: "INSERT INTO \(table) (\(names.joined(separator: ", "))) VALUES (\(placeholders))",
            arguments: StatementArguments(args))
    }

    private static func normalizedJson(_ string: String) -> String? {
        guard let data = string.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        guard let out = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        else { return nil }
        return String(data: out, encoding: .utf8)
    }

    private static func jsonObject(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ExportTestImportError("not a JSON object")
        }
        return object
    }

    private static func data(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private static func document(meta: [String: Any], aquariums: [[String: Any]]) -> [String: Any] {
        ["_meta": meta, "aquariums": aquariums]
    }
}

/// A test-only error for malformed documents in the helper accessors below.
private struct ExportTestImportError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

/// Document accessors for the exported shape.
private extension [String: Any] {
    func meta() throws -> [String: Any] {
        guard let meta = self["_meta"] as? [String: Any] else { throw ExportTestImportError("missing _meta") }
        return meta
    }
    func summary() throws -> [String: Int] {
        guard let summary = self["_summary"] as? [String: Int] else { throw ExportTestImportError("missing _summary") }
        return summary
    }
    func aquariums() throws -> [[String: Any]] {
        guard let aquariums = self["aquariums"] as? [[String: Any]] else { throw ExportTestImportError("missing aquariums") }
        return aquariums
    }
}
