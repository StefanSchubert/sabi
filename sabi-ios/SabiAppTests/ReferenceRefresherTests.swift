import XCTest
import GRDB
@testable import SabiApp

/// Unit tests for the reference-data refresh (spec 008-native-ios-client, T048, FR-009).
///
/// Pins the client-side refresh semantics against a real (temporary) database:
/// - `sinceRevision(for:)` = highest locally stored `server_revision`, 0 when empty;
/// - upsert only when the incoming revision is strictly newer (idempotent re-apply);
/// - document mapping for all five kinds (unit symbol, parameter unitRef,
///   catalogue per-language names);
/// - the `taxonomy` column is never touched by a refresh;
/// - malformed entries are skipped without aborting the page.
final class ReferenceRefresherTests: XCTestCase {

    private var db: AppDatabase!
    private var tempDir: URL!
    private var refresher: ReferenceRefresher!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sabi-reference-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        db = try AppDatabase(path: tempDir.appendingPathComponent("sabi.sqlite").path)
        refresher = ReferenceRefresher(db: db)
    }

    override func tearDownWithError() throws {
        db?.close()
        try? FileManager.default.removeItem(at: tempDir)
        db = nil
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func page(_ json: String) throws -> SyncReferencePage {
        try JSONDecoder().decode(SyncReferencePage.self, from: Data(json.utf8))
    }

    private func row(_ table: String, id: String) throws -> Row {
        try db.dbQueue.read { d in
            try Row.fetchOne(d, sql: "SELECT * FROM \(table) WHERE id = ?", arguments: [id])!
        }
    }

    // MARK: - sinceRevision (FR-009)

    func testSinceRevisionIsZeroForEmptyTables() throws {
        for kind in ReferenceRefresher.Kind.allCases {
            XCTAssertEqual(try refresher.sinceRevision(for: kind), 0)
        }
    }

    func testSinceRevisionTracksTheHighestStoredRevision() throws {
        let applied = try refresher.apply(try page(#"""
            { "entries": [
                { "uuid": "a", "name": "A", "symbol": null, "serverRevision": 10 },
                { "uuid": "b", "name": "B", "symbol": null, "serverRevision": 42 }
            ], "complete": true }
        """#), for: .unit)

        XCTAssertEqual(applied, 2)
        XCTAssertEqual(try refresher.sinceRevision(for: .unit), 42)
    }

    // MARK: - upsert semantics (idempotent, strictly newer)

    func testApplyInsertsNewEntries() throws {
        let applied = try refresher.apply(try page(#"""
            { "entries": [
                { "uuid": "u-1", "name": "Celsius", "symbol": "°C", "serverRevision": 100 }
            ], "complete": true }
        """#), for: .unit)

        XCTAssertEqual(applied, 1)
        let r = try row("unit", id: "u-1")
        XCTAssertEqual(r["name"] as String?, "Celsius")
        XCTAssertEqual(r["symbol"] as String?, "°C")
        XCTAssertEqual(r["server_revision"] as Int64?, 100)
    }

    func testApplyUpdatesExistingRowOnlyWhenRevisionIsNewer() throws {
        // Seed the database (all rows carry server_revision = 1).
        try ReferenceSeeder.seed(db)
        let seededId = "019b76da-a800-7a3b-8019-9c6b41c80317"   // "Unitless"

        // Equal revision → no change, not counted.
        let same = try refresher.apply(try page("""
            { "entries": [
                { "uuid": "\(seededId)", "name": "Unitless (old)", "symbol": null, "serverRevision": 1 }
            ], "complete": true }
            """), for: .unit)
        XCTAssertEqual(same, 0)

        // Older revision → no change either.
        let older = try refresher.apply(try page("""
            { "entries": [
                { "uuid": "\(seededId)", "name": "Unitless (older)", "symbol": null, "serverRevision": 0 }
            ], "complete": true }
            """), for: .unit)
        XCTAssertEqual(older, 0)

        // Newer revision → the row is updated.
        let newer = try refresher.apply(try page("""
            { "entries": [
                { "uuid": "\(seededId)", "name": "Unitless (new)", "symbol": null, "serverRevision": 2 }
            ], "complete": true }
            """), for: .unit)
        XCTAssertEqual(newer, 1)
        let r = try row("unit", id: seededId)
        XCTAssertEqual(r["name"] as String?, "Unitless (new)")
        XCTAssertEqual(r["server_revision"] as Int64?, 2)
    }

    func testReapplyingTheSamePageIsANoOp() throws {
        let json = #"""
            { "entries": [
                { "uuid": "u-1", "name": "Celsius", "symbol": "°C", "serverRevision": 100 }
            ], "complete": true }
        """#
        XCTAssertEqual(try refresher.apply(try page(json), for: .unit), 1)
        XCTAssertEqual(try refresher.apply(try page(json), for: .unit), 0)
    }

    // MARK: - document mapping (all five kinds)

    func testApplyMapsParameterUnitRef() throws {
        _ = try refresher.apply(try page(#"""
            { "entries": [
                { "uuid": "p-1", "name": "pH", "unitRef": "u-0", "serverRevision": 7 }
            ], "complete": true }
        """#), for: .parameter)

        let r = try row("parameter", id: "p-1")
        XCTAssertEqual(r["name"] as String?, "pH")
        XCTAssertEqual(r["unit_ref"] as String?, "u-0")
    }

    func testApplyMapsCataloguePerLanguageNamesAndScientificName() throws {
        _ = try refresher.apply(try page(#"""
            { "entries": [
                { "uuid": "f-1", "nameDe": "Kleiner Seebär", "nameEn": "Clown Goby",
                  "nameEs": null, "nameFr": null, "nameIt": null,
                  "scientificName": "Pomacentrus moluccensis", "serverRevision": 9 }
            ], "complete": true }
        """#), for: .catalogueFish)

        let r = try row("catalogue_fish", id: "f-1")
        XCTAssertEqual(r["name_de"] as String?, "Kleiner Seebär")
        XCTAssertEqual(r["name_en"] as String?, "Clown Goby")
        XCTAssertNil(r["name_es"] as String?)
        XCTAssertEqual(r["scientific_name"] as String?, "Pomacentrus moluccensis")
    }

    func testApplyNeverTouchesTheTaxonomyColumn() throws {
        // A local-only taxonomy detail must survive a refresh of the same entry.
        try db.dbQueue.write { d in
            try d.execute(sql: """
                INSERT INTO catalogue_coral (id, name_en, scientific_name, taxonomy, server_revision)
                VALUES ('c-1', 'Torch', 'Euphyllia paradixels', '{"order":"Scleractinia"}', 5)
                """)
        }

        _ = try refresher.apply(try page(#"""
            { "entries": [
                { "uuid": "c-1", "nameEn": "Paradise Torch Coral",
                  "scientificName": "Euphyllia paradixels", "serverRevision": 6 }
            ], "complete": true }
        """#), for: .catalogueCoral)

        let r = try row("catalogue_coral", id: "c-1")
        XCTAssertEqual(r["name_en"] as String?, "Paradise Torch Coral")
        XCTAssertEqual(r["taxonomy"] as String?, #"{"order":"Scleractinia"}"#)
        XCTAssertEqual(r["server_revision"] as Int64?, 6)
    }

    // MARK: - malformed entries

    func testApplySkipsMalformedEntriesAndKeepsTheRest() throws {
        let applied = try refresher.apply(try page(#"""
            { "entries": [
              { "name": "no uuid", "serverRevision": 1 },
              { "uuid": "u-ok" },
              { "uuid": "u-1", "name": "Celsius", "symbol": "°C", "serverRevision": 10 }
            ], "complete": true }
        """#), for: .unit)

        XCTAssertEqual(applied, 1)   // only the well-formed entry
        _ = try row("unit", id: "u-1")
    }
}
