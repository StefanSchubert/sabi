import Foundation
import GRDB

/// Exports the complete local dataset as an AI-JSON document (FR-055,
/// contracts/export-format.md §1/§4.1).
///
/// Document shape (format version 2.0, contract §3): `_meta` + `_summary`
/// + `aquariums[]`. Each aquarium is the canonical sync-wire document of its
/// tank row (camelCase keys, UUID identity — the `DomainRowDocument` mapping)
/// with the nested sub-data in the 1.x-compatible array keys, so consumers of
/// the legacy shape recognize the file. `revision` and `deleted` are carried
/// in every document — the export is the complete local dataset, tombstones
/// included (100 % round-trip fidelity, SC-007).
struct AiJsonExporter: Sendable {

    /// The current format version — the only version marker of the file (§1).
    static let schemaVersion = "2.0"

    /// The fixed English file description (contract §1).
    static let description = "Sabi reef data export for AI context"

    /// Exports every row of every domain table (data-model.md §1.2).
    func export(from dbQueue: DatabaseQueue) throws -> Data {
        let rows = try dbQueue.read { db in
            var all: [String: [Row]] = [:]
            for table in SyncCategories.all {
                all[table] = try Row.fetchAll(db, sql: "SELECT * FROM \(table)")
            }
            return all
        }

        let documents: [String: [[String: Any]]] = try rows.reduce(into: [:]) { result, pair in
            result[pair.key] = try pair.value.map { try DomainRowDocument.object(for: $0) }
        }

        let document: [String: Any] = [
            "_meta": [
                "exportedAt": ISO8601DateFormatter().string(from: Date()),
                "sabiSchemaVersion": Self.schemaVersion,
                "description": Self.description,
            ],
            "_summary": summaryCounts(documents: documents),
            "aquariums": buildAquariums(documents: documents),
        ]
        // Sorted keys: deterministic file output (the document is human/AI-readable).
        return try JSONSerialization.data(withJSONObject: document,
                                         options: [.prettyPrinted, .sortedKeys])
    }

    // MARK: - Document assembly

    /// One document per tank row — the tank's canonical fields plus the nested
    /// sub-data, children grouped under their parent by the camelCase FK keys.
    private func buildAquariums(documents: [String: [[String: Any]]]) -> [[String: Any]] {
        (documents["tank"] ?? []).map { tank in
            var aquarium = tank
            let tankId = tank["uuid"] as? String

            func children(_ table: String, parentKey: String) -> [[String: Any]] {
                (documents[table] ?? []).filter { ($0[parentKey] as? String) == tankId }
            }

            aquarium["measurements"] = children("measurement", parentKey: "tankId")
            aquarium["events"] = children("aquarium_event", parentKey: "tankId")
            aquarium["dosings"] = children("dosing", parentKey: "tankId")
            // 2.0 shape: the flat local maintenance rows (the 1.x object shape
            // with `events[]` is accepted on import, not produced).
            aquarium["maintenance"] = children("maintenance", parentKey: "tankId")

            // fish + nested size history
            let sizeHistory = documents["fish_size_history"] ?? []
            aquarium["fish"] = children("fish_stock", parentKey: "tankId").map { fish in
                var document = fish
                let fishId = fish["uuid"] as? String
                document["sizeHistory"] = sizeHistory.filter { $0["fishId"] as? String == fishId }
                return document
            }

            // corals + nested growth / polyp-condition history
            let growth = documents["coral_growth_history"] ?? []
            let polyp = documents["coral_polyp_condition"] ?? []
            aquarium["corals"] = children("coral_stock", parentKey: "tankId").map { coral in
                var document = coral
                let coralId = coral["uuid"] as? String
                document["growthHistory"] = growth.filter { $0["coralId"] as? String == coralId }
                document["polypConditionHistory"] = polyp.filter { $0["coralId"] as? String == coralId }
                return document
            }

            // invertebrates + nested water sensitivities
            let sensitivity = documents["invertebrate_water_sensitivity"] ?? []
            aquarium["invertebrates"] = children("invertebrate_stock", parentKey: "tankId").map { invertebrate in
                var document = invertebrate
                let invertebrateId = invertebrate["uuid"] as? String
                document["waterSensitivities"] = sensitivity.filter {
                    $0["invertebrateId"] as? String == invertebrateId
                }
                return document
            }

            // plague records + nested treatments
            let treatments = documents["treatment"] ?? []
            aquarium["plagueRecords"] = children("plague_record", parentKey: "tankId").map { plague in
                var document = plague
                let plagueId = plague["uuid"] as? String
                document["treatments"] = treatments.filter { $0["plagueId"] as? String == plagueId }
                return document
            }

            return aquarium
        }
    }

    /// The per-category record counts (all rows, tombstones included) — the
    /// numbers the UI verifies after import (contract §4.3). Keys are the 14
    /// wire category names (= local table names, FR-013).
    private func summaryCounts(documents: [String: [[String: Any]]]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for table in SyncCategories.all {
            counts[table] = documents[table]?.count ?? 0
        }
        return counts
    }
}
