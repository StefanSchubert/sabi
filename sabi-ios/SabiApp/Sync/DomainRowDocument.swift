import Foundation
import GRDB

/// Serializes a local domain row into its canonical JSON document (FR-013,
/// sync-protocol.md §3.1) — the shape both sync directions use:
/// - `PushEngine` builds the push payload from the CURRENT row state (the wire
///   carries the entity snapshot, not the enqueue-time state).
/// - `ConflictHandler` stores the same document as `local_payload` of a
///   persisted conflict, so the UI can show both versions side by side.
///
/// Mapping rules (mirror `SyncPayloadBuilder` on the server):
/// - `id` → `uuid` (stable identity, UUIDv7)
/// - snake_case columns → camelCase keys (`tank_id` → `tankId`)
/// - `local_updated_at` is omitted — informational only (R5), not canonical
/// - `nil` values are omitted — absent references stay absent (forward
///   compatibility: receivers treat absent as null)
/// - JSON text columns (`departure_record`, `ecological_role`, …) are embedded
///   as real objects/arrays, not escaped strings — the server reads them with
///   `path(...).isArray()` / object access.
enum DomainRowDocument {

    /// Encodes the row of table `table` (fetched with `SELECT *`) to compact JSON.
    static func encode(table: String, row: Row) throws -> Data {
        let document = try object(for: row)
        return try JSONSerialization.data(withJSONObject: document)
    }

    /// The canonical document of a row as a nested object — for embedding in
    /// composite documents (the AI-JSON export nests entity documents under
    /// their aquarium, contracts/export-format.md §1). Same mapping rules as
    /// `encode`.
    static func object(for row: Row) throws -> [String: Any] {
        var document: [String: Any] = [:]
        for column in row.columnNames {
            let value = row[column]
            switch column {
            case "id":
                document["uuid"] = (value as? String) ?? ""
            case "local_updated_at":
                continue   // informational only (R5) — never part of the canonical document
            default:
                if let value, let json = Self.jsonValue(for: value) {
                    document[camelCase(column)] = json
                }
            }
        }
        return document
    }

    /// The canonical document of the entity's current row, or nil when the row
    /// is absent (a conflict without a local row stores a NULL `local_payload`).
    static func currentDocument(
        of entityType: String, entityId: String, in database: Database
    ) throws -> Data? {
        guard let row = try Row.fetchOne(
            database, sql: "SELECT * FROM \(entityType) WHERE id = ?",
            arguments: [entityId]) else { return nil }
        return try encode(table: entityType, row: row)
    }

    // MARK: - Value mapping

    /// Maps a SQLite storage value to its JSON representation. String values
    /// that parse as a JSON object/array are embedded parsed (JSON text columns);
    /// everything else passes through. Returns nil for unknown storage types —
    /// the key is omitted rather than corrupting the document.
    private static func jsonValue(for value: any DatabaseValueConvertible) -> Any? {
        if let string = value as? String,
           (string.hasPrefix("{") || string.hasPrefix("[")),
           let data = string.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) {
            return parsed
        }
        if let blob = value as? Data {
            // Defensive: no BLOB columns in the domain schema — never lose data silently.
            return blob.base64EncodedString()
        }
        if let int = value as? Int64 {
            return int
        }
        if let double = value as? Double {
            return double
        }
        if let string = value as? String {
            return string
        }
        return nil
    }

    /// Maps a snake_case column to its camelCase document key
    /// (`measured_at` → `measuredAt`, `size_unit` → `sizeUnit`).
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
