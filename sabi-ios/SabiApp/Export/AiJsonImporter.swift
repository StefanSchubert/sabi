import Foundation
import GRDB

/// Imports an AI-JSON document (1.x or 2.0) into the local store (FR-056,
/// contracts/export-format.md §3/§4).
///
/// Guarantees:
/// - **idempotent + resumable**: one transaction per aquarium; a row whose UUID
///   already exists locally is skipped (upsert by `uuid`) — an interrupted
///   import retries without duplication or corruption;
/// - **no sync side effects**: importing never enqueues outbox records (§4.4) —
///   the data is local until the user syncs;
/// - **both formats**: 2.0 documents (canonical camelCase/UUID shape) map
///   mechanically; 1.x documents (numeric IDs, legacy field names) are mapped
///   best-effort with deterministic derived UUIDs.
struct AiJsonImporter: Sendable {

    /// Per-category import outcome — the numbers the UI shows for verification
    /// (contract §4.3: compared against the exporter's `_summary`).
    struct Result: Equatable, Sendable {
        var imported: [String: Int] = [:]
        var skippedExisting: [String: Int] = [:]

        mutating func merge(_ other: Result) {
            for (key, value) in other.imported { imported[key, default: 0] += value }
            for (key, value) in other.skippedExisting { skippedExisting[key, default: 0] += value }
        }
    }

    enum ImportError: Error, Equatable {
        case invalidDocument(String)
        case unsupportedVersion(String)
    }

    /// Imports `data` into `dbQueue`.
    /// - Parameter interrupt: test hook invoked with the 0-based aquarium index
    ///   BEFORE that aquarium's transaction; throwing aborts the import (the
    ///   previous aquariums stay committed — FR-056 retry).
    func importData(
        _ data: Data, into dbQueue: DatabaseQueue,
        interrupt: ((Int) throws -> Void)? = nil
    ) throws -> Result {
        let (version, aquariums) = try Self.parse(data)
        guard version.hasPrefix("1.") || version.hasPrefix("2.") else {
            throw ImportError.unsupportedVersion(version)
        }
        let isV1 = version.hasPrefix("1.")

        var result = Result()
        for (index, aquarium) in aquariums.enumerated() {
            try interrupt?(index)
            let partial = try dbQueue.write { db in
                try self.importAquarium(aquarium, into: db, isV1: isV1)
            }
            result.merge(partial)
        }
        return result
    }

    // MARK: - Document parsing

    /// The per-category counts declared in the document's `_summary`
    /// (contract §4.3) — the UI compares them against what the import
    /// restored. Empty when the document is malformed or has no summary.
    static func declaredSummary(from data: Data) -> [String: Int] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let summary = object["_summary"] as? [String: Int] else { return [:] }
        return summary
    }

    private static func parse(_ data: Data) throws -> (version: String, aquariums: [[String: Any]]) {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ImportError.invalidDocument("not a JSON object")
        }
        guard let meta = object["_meta"] as? [String: Any],
              let version = meta["sabiSchemaVersion"] as? String else {
            throw ImportError.invalidDocument("missing _meta.sabiSchemaVersion")
        }
        guard let aquariums = object["aquariums"] as? [[String: Any]] else {
            throw ImportError.invalidDocument("missing aquariums array")
        }
        return (version, aquariums)
    }

    // MARK: - Per-aquarium import (one transaction, FR-056)

    private func importAquarium(_ doc: [String: Any], into db: Database, isV1: Bool) throws -> Result {
        var result = Result()

        // The tank first — parent of every child row (offline FK rule).
        let (tankId, legacyValues) = Self.mapTank(doc, isV1: isV1)
        let tankValues = isV1 ? legacyValues : try Self.canonicalValues(doc, table: "tank", in: db)
        try upsert(db, table: "tank", id: tankId, values: tankValues, result: &result)

        if isV1 {
            try importLegacyChildren(doc, tankId: tankId, into: db, result: &result)
        } else {
            try importCanonicalChildren(doc, into: db, result: &result)
        }
        return result
    }

    /// 2.0 children — canonical documents, mechanical column mapping.
    private func importCanonicalChildren(_ aquarium: [String: Any], into db: Database, result: inout Result) throws {
        func array(_ key: String) -> [[String: Any]] { aquarium[key] as? [[String: Any]] ?? [] }

        for fish in array("fish") {
            let (fishId, values) = try Self.canonical(fish, table: "fish_stock", in: db)
            try upsert(db, table: "fish_stock", id: fishId, values: values, result: &result)
            for entry in (fish["sizeHistory"] as? [[String: Any]] ?? []) {
                let (id, v) = try Self.canonical(entry, table: "fish_size_history", in: db)
                try upsert(db, table: "fish_size_history", id: id, values: v, result: &result)
            }
        }

        for coral in array("corals") {
            let (coralId, values) = try Self.canonical(coral, table: "coral_stock", in: db)
            try upsert(db, table: "coral_stock", id: coralId, values: values, result: &result)
            for entry in (coral["growthHistory"] as? [[String: Any]] ?? []) {
                let (id, v) = try Self.canonical(entry, table: "coral_growth_history", in: db)
                try upsert(db, table: "coral_growth_history", id: id, values: v, result: &result)
            }
            for entry in (coral["polypConditionHistory"] as? [[String: Any]] ?? []) {
                let (id, v) = try Self.canonical(entry, table: "coral_polyp_condition", in: db)
                try upsert(db, table: "coral_polyp_condition", id: id, values: v, result: &result)
            }
        }

        for invertebrate in array("invertebrates") {
            let (invId, values) = try Self.canonical(invertebrate, table: "invertebrate_stock", in: db)
            try upsert(db, table: "invertebrate_stock", id: invId, values: values, result: &result)
            for entry in (invertebrate["waterSensitivities"] as? [[String: Any]] ?? []) {
                let (id, v) = try Self.canonical(entry, table: "invertebrate_water_sensitivity", in: db)
                try upsert(db, table: "invertebrate_water_sensitivity", id: id, values: v, result: &result)
            }
        }

        for (key, table) in [("measurements", "measurement"), ("events", "aquarium_event"),
                             ("dosings", "dosing"), ("maintenance", "maintenance")] {
            for entry in array(key) {
                let (id, v) = try Self.canonical(entry, table: table, in: db)
                try upsert(db, table: table, id: id, values: v, result: &result)
            }
        }

        for plague in array("plagueRecords") {
            let (plagueId, values) = try Self.canonical(plague, table: "plague_record", in: db)
            try upsert(db, table: "plague_record", id: plagueId, values: values, result: &result)
            for entry in (plague["treatments"] as? [[String: Any]] ?? []) {
                let (id, v) = try Self.canonical(entry, table: "treatment", in: db)
                try upsert(db, table: "treatment", id: id, values: v, result: &result)
            }
        }
    }

    // MARK: - 1.x legacy mapping (contract §3)

    /// Maps a 1.x aquarium document (numeric IDs, legacy field names) to the
    /// local schema. The 1.x format predates stable entity IDs: UUIDs are
    /// derived deterministically from the identifying content, so re-importing
    /// the same document is idempotent (same UUIDs → skipped). Fields without a
    /// local counterpart in the simplified model (data-model.md §1.2) are
    /// dropped — documented loss; SC-007 round-trip fidelity applies to 2.0.
    private func importLegacyChildren(_ aquarium: [String: Any], tankId: String, into db: Database, result: inout Result) throws {
        func array(_ key: String) -> [[String: Any]] { aquarium[key] as? [[String: Any]] ?? [] }

        for fish in array("fish") {
            let fishId = Self.legacyUUID(["fish", tankId,
                                          "\(fish["scientificName"] as? String ?? "")|\(fish["addedOn"] as? String ?? "")"])
            var values: [String: Any] = ["tank_id": tankId]
            if let addedOn = fish["addedOn"] as? String { values["inception_date"] = addedOn }
            if let roles = fish["roles"] as? [[String: Any]], let enumKey = roles.first?["enumKey"] as? String {
                values["role"] = enumKey
            }
            let sizeHistory = fish["sizeHistory"] as? [[String: Any]] ?? []
            if let lastCm = sizeHistory.last?["sizeCm"] as? Double {
                values["size"] = Int64((lastCm * 10).rounded())   // cm → mm
            }
            if let exodusOn = fish["exodusOn"] as? String {
                var departure: [String: Any] = ["departedOn": exodusOn]
                if let reason = fish["departureReason"] as? String { departure["reason"] = reason }
                values["departure_record"] = Self.jsonString(departure)
            }
            try upsert(db, table: "fish_stock", id: fishId, values: values, result: &result)

            for entry in sizeHistory {
                let entryId = Self.legacyUUID(["fish_size_history", fishId,
                                               "\(entry["measuredOn"] as? String ?? "")|\(String(describing: entry["sizeCm"]))"])
                var historyValues: [String: Any] = ["fish_id": fishId]
                if let measuredOn = entry["measuredOn"] as? String { historyValues["measured_at"] = measuredOn }
                if let sizeCm = entry["sizeCm"] as? Double { historyValues["size"] = Int64((sizeCm * 10).rounded()) }
                try upsert(db, table: "fish_size_history", id: entryId, values: historyValues, result: &result)
            }
        }

        for coral in array("corals") {
            let coralId = Self.legacyUUID(["coral", tankId,
                                           "\(coral["scientificName"] as? String ?? "")|\(coral["addedOn"] as? String ?? "")"])
            var values: [String: Any] = ["tank_id": tankId]
            if let departedOn = coral["departedOn"] as? String {
                var departure: [String: Any] = ["departedOn": departedOn]
                if let reason = coral["departureReason"] as? String { departure["reason"] = reason }
                values["departure_record"] = Self.jsonString(departure)
            }
            try upsert(db, table: "coral_stock", id: coralId, values: values, result: &result)

            for entry in (coral["growthHistory"] as? [[String: Any]] ?? []) {
                let entryId = Self.legacyUUID(["coral_growth_history", coralId,
                                               "\(entry["measuredOn"] as? String ?? "")|\(String(describing: entry["measurementValue"]))"])
                var historyValues: [String: Any] = ["coral_id": coralId]
                if let value = entry["measurementValue"] as? Double { historyValues["growth"] = value }
                if let type = entry["measurementType"] as? String { historyValues["data"] = Self.jsonString(["type": type]) }
                if let measuredOn = entry["measuredOn"] as? String { historyValues["recorded_at"] = measuredOn }
                try upsert(db, table: "coral_growth_history", id: entryId, values: historyValues, result: &result)
            }
            for entry in (coral["polypConditionHistory"] as? [[String: Any]] ?? []) {
                let entryId = Self.legacyUUID(["coral_polyp_condition", coralId,
                                               "\(entry["observedOn"] as? String ?? "")|\(entry["condition"] as? String ?? "")"])
                var conditionValues: [String: Any] = ["coral_id": coralId]
                if let condition = entry["condition"] as? String { conditionValues["condition_state"] = condition }
                if let observedOn = entry["observedOn"] as? String { conditionValues["recorded_at"] = observedOn }
                try upsert(db, table: "coral_polyp_condition", id: entryId, values: conditionValues, result: &result)
            }
        }

        for invertebrate in array("invertebrates") {
            let invId = Self.legacyUUID(["invertebrate", tankId,
                                         "\(invertebrate["scientificName"] as? String ?? "")|\(invertebrate["addedOn"] as? String ?? "")"])
            var values: [String: Any] = ["tank_id": tankId]
            if let roles = invertebrate["ecologicalRoles"] as? [String], !roles.isEmpty {
                values["ecological_role"] = Self.jsonString(roles)
            }
            try upsert(db, table: "invertebrate_stock", id: invId, values: values, result: &result)

            // 1.x carries only the sensitive unit names — one row per name,
            // resolved to a deterministic stub parameter (no local FK).
            for unitName in (invertebrate["waterSensitivityUnits"] as? [String] ?? []) {
                let parameterId = Self.legacyUUID(["parameter", "legacy-name", unitName])
                try ensureStubParameter(db, id: parameterId, name: unitName)
                let rowId = Self.legacyUUID(["invertebrate_water_sensitivity", invId, unitName])
                try upsert(db, table: "invertebrate_water_sensitivity", id: rowId,
                           values: ["invertebrate_id": invId, "parameter_ref": parameterId], result: &result)
            }
        }

        for measurement in array("measurements") {
            // The 1.x format carries no parameter identity — a deterministic
            // stub parameter per unit keeps the NOT NULL `parameter_ref` valid.
            let unitId = (measurement["unitId"] as? Int).map(String.init) ?? "none"
            let parameterId = Self.legacyUUID(["parameter", "legacy-unit", unitId])
            try ensureStubParameter(db, id: parameterId, name: measurement["unitName"] as? String ?? "Legacy measurement")

            let measuredOn = measurement["measuredOn"] as? String
            var values: [String: Any] = ["tank_id": tankId, "parameter_ref": parameterId]
            if let value = measurement["measuredValue"] as? Double { values["value"] = value }
            if let measuredOn { values["measured_at"] = measuredOn }
            let entryId = Self.legacyUUID(["measurement", tankId,
                                           "\(measuredOn ?? "")|\(String(describing: measurement["measuredValue"]))|\(unitId)"])
            try upsert(db, table: "measurement", id: entryId, values: values, result: &result)
        }

        for event in array("events") {
            let entryId = Self.legacyUUID(["aquarium_event", tankId,
                                           "\(event["eventDate"] as? String ?? "")|\(event["description"] as? String ?? "")"])
            var values: [String: Any] = ["tank_id": tankId]
            if let eventDate = event["eventDate"] as? String { values["occurred_at"] = eventDate }
            if let description = event["description"] as? String { values["description"] = description }
            try upsert(db, table: "aquarium_event", id: entryId, values: values, result: &result)
        }

        for dosing in array("dosings") {
            let entryId = Self.legacyUUID(["dosing", tankId,
                                           "\(dosing["recordedOn"] as? String ?? "")|\(dosing["productName"] as? String ?? "")"])
            var values: [String: Any] = ["tank_id": tankId]
            if let productName = dosing["productName"] as? String { values["product"] = productName }
            if let amount = dosing["amount"] as? Double { values["amount"] = amount }
            if let unit = dosing["amountUnit"] as? String { values["unit"] = unit }
            if let recordedOn = dosing["recordedOn"] as? String { values["dosed_at"] = recordedOn }
            try upsert(db, table: "dosing", id: entryId, values: values, result: &result)
        }

        // 1.x shape: an object with `events[]` (the 2.0 exporter writes a flat array).
        if let maintenance = aquarium["maintenance"] as? [String: Any],
           let events = maintenance["events"] as? [[String: Any]] {
            for event in events {
                let entryId = Self.legacyUUID(["maintenance", tankId,
                                               "\(event["date"] as? String ?? "")|\(event["type"] as? String ?? "")"])
                var values: [String: Any] = ["tank_id": tankId]
                if let type = event["type"] as? String { values["type"] = type }
                if let date = event["date"] as? String { values["occurred_at"] = date }
                var details: [String: Any] = [:]
                if let percentage = event["percentage"] as? Int { details["percentage"] = percentage }
                if let note = event["note"] as? String { details["note"] = note }
                if !details.isEmpty { values["details"] = Self.jsonString(details) }
                try upsert(db, table: "maintenance", id: entryId, values: values, result: &result)
            }
        }

        for plague in array("plagueRecords") {
            let plagueId = Self.legacyUUID(["plague_record", tankId,
                                            "\(plague["observedOn"] as? String ?? "")|\(plague["plagueName"] as? String ?? "")"])
            var values: [String: Any] = ["tank_id": tankId,
                                         "plague_type": plague["plagueName"] as? String ?? "Legacy plague"]
            if let status = plague["plagueStatusName"] as? String { values["status"] = status }
            if let observedOn = plague["observedOn"] as? String { values["observed_at"] = observedOn }
            try upsert(db, table: "plague_record", id: plagueId, values: values, result: &result)
            // NOTE: 1.x `TreatmentExportTo` carries no plague reference, so the
            // NOT NULL local `plague_id` cannot be resolved — 1.x treatments are
            // a documented loss (2.0 nests them under their plague record).
        }
    }

    // MARK: - Mappers

    /// Tank mapping for both formats. 2.0: the canonical `uuid`. 1.x: a
    /// deterministic UUID derived from the numeric legacy ID.
    private static func mapTank(_ doc: [String: Any], isV1: Bool) -> (id: String, values: [String: Any]) {
        if !isV1 {
            return ((doc["uuid"] as? String) ?? "", [:])
        }
        guard let numericId = doc["id"] as? Int else {
            return ("", [:])   // surfaces as invalidDocument in upsert (empty id)
        }
        var values: [String: Any] = [:]
        if let description = doc["description"] as? String { values["name"] = description }
        if let size = doc["size"] as? Int { values["volume"] = Int64(size) }
        if let unit = doc["sizeUnit"] as? String { values["size_unit"] = unit }
        if let waterType = doc["waterType"] as? String { values["water_type"] = waterType }
        if let ecosystem = doc["ecosystemType"] as? String { values["ecosystem_type"] = ecosystem }
        if let inception = doc["inceptionDate"] as? String { values["inception_date"] = inception }
        if let active = doc["active"] as? Bool { values["active"] = Int64(active ? 1 : 0) }
        return (legacyUUID(["tank", String(numericId)]), values)
    }

    /// 2.0 canonical document → local column values (the inverse of
    /// `DomainRowDocument.object(for:)`): camelCase keys → snake_case columns,
    /// resolved against the actual table schema (unknown keys ignored).
    private static func canonicalValues(_ doc: [String: Any], table: String, in db: Database) throws -> [String: Any] {
        var values: [String: Any] = [:]
        for column in try db.columns(in: table) where column.name != "id" && column.name != "local_updated_at" {
            guard let value = doc[camelCase(column.name)] else { continue }
            if value is NSNull { continue }   // defensive: the exporter omits nils
            values[column.name] = value
        }
        return values
    }

    private static func canonical(_ doc: [String: Any], table: String, in db: Database) throws -> (id: String, values: [String: Any]) {
        guard let id = doc["uuid"] as? String, !id.isEmpty else {
            throw ImportError.invalidDocument("missing uuid in \(table) document")
        }
        return (id, try canonicalValues(doc, table: table, in: db))
    }

    /// Inserts a row whose UUID is not present locally; skips existing rows
    /// (upsert by `uuid` — an interrupted import retries without duplication).
    private func upsert(_ db: Database, table: String, id: String, values: [String: Any], result: inout Result) throws {
        guard !id.isEmpty else { throw ImportError.invalidDocument("missing id for \(table) row") }
        let existing = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table) WHERE id = ?", arguments: [id]) ?? 0
        if existing > 0 {
            result.skippedExisting[table, default: 0] += 1
            return
        }

        var all = values
        all["id"] = id
        all["local_updated_at"] = Self.timestamp()

        let names = all.keys.sorted()
        let args: [any DatabaseValueConvertible] = names.map { Self.bindable(all[$0]!) }
        try db.execute(
            sql: "INSERT INTO \(table) (\(names.joined(separator: ", "))) VALUES (\(names.map { _ in "?" }.joined(separator: ", ")))",
            arguments: StatementArguments(args))
        result.imported[table, default: 0] += 1
    }

    /// A reference-data stub for 1.x measurements/sensitivities (the legacy
    /// format carries no parameter identity). Inserted once — deterministic ID.
    private func ensureStubParameter(_ db: Database, id: String, name: String) throws {
        let existing = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM parameter WHERE id = ?", arguments: [id]) ?? 0
        guard existing == 0 else { return }
        try db.execute(sql: "INSERT INTO parameter (id, name) VALUES (?, ?)", arguments: [id, name])
    }

    // MARK: - Value mapping (mirrors ChangeApplier.databaseValue)

    /// Maps a document value to a SQLite-bound value: whole numbers → INTEGER,
    /// fractional → REAL, booleans → 0/1 (flags are INTEGER), nested
    /// objects/arrays → sorted JSON text (the JSON columns).
    private static func bindable(_ value: Any) -> any DatabaseValueConvertible {
        switch value {
        case let bool as Bool:
            return Int64(bool ? 1 : 0)
        case let int as Int:
            return Int64(int)
        case let double as Double:
            if double.isFinite, double == double.rounded(), abs(double) < 9_007_199_254_740_992,
               let whole = Int64(exactly: double) {
                return whole   // whole number → INTEGER affinity (REAL columns re-convert)
            }
            return double
        case let string as String:
            return string
        default:
            if let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed]) {
                return String(data: data, encoding: .utf8) ?? "null"
            }
            return String(describing: value)
        }
    }

    private static func jsonString(_ object: Any) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
            return String(data: data, encoding: .utf8) ?? "null"
        }
        return "null"
    }

    private static func timestamp() -> String {
        ISO8601DateFormatter().string(from: Date())
    }

    /// Deterministic UUID for legacy (1.x) rows — FNV-1a ×2 (the derivation
    /// family of `AccountLink.userId`) over the identifying parts. No external
    /// dependency (CryptoKit does not resolve in the explicit-module build);
    /// cryptographic strength is not required — the alias mapping only needs to
    /// be deterministic and collision-resistant for practical inputs. Re-importing
    /// the same document yields the same UUIDs → idempotent (contract §3).
    private static func legacyUUID(_ parts: [String]) -> String {
        var hi: UInt64 = 0xcbf2_9ce4_8422_2325   // FNV-1a 64 offset basis
        var lo: UInt64 = 0x9ae1_6a3b_2f90_404    // second stream, different basis
        let prime: UInt64 = 0x0000_0100_0000_01b3
        for byte in Data(parts.joined(separator: "\u{1F}").utf8) {
            let v = UInt64(byte)
            hi = (hi ^ v) &* prime
            lo = (lo ^ v) &* prime
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 { bytes[i] = UInt8((hi >> (8 * i)) & 0xff) }
        for i in 0..<8 { bytes[8 + i] = UInt8((lo >> (8 * i)) & 0xff) }
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
            .uuidString
    }

    /// snake_case column → camelCase document key (`measured_at` → `measuredAt`).
    private static func camelCase(_ column: String) -> String {
        var result = ""
        var capitalizeNext = false
        for character in column {
            if character == "_" {
                capitalizeNext = true
            } else if capitalizeNext {
                result.append(character.uppercased())
                capitalizeNext = false
            } else {
                result.append(character)
            }
        }
        return result
    }
}
