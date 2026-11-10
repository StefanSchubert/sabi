import Foundation
import GRDB

/// Refreshes the local reference tables from the server (T048, FR-009).
///
/// The caller polls `GET /api/v1/sync/reference` per kind with
/// `sinceRevision = sinceRevision(for:)` (the highest locally stored
/// `server_revision`) and hands the page to `apply(_:for:)`. Rows are upserted
/// only when the incoming `server_revision` is strictly newer than the stored
/// one (`ON CONFLICT(id) DO UPDATE … WHERE`), so re-applying the same page is a
/// no-op (idempotent, FR-013). Reference tables are read-only otherwise — no
/// outbox records are ever enqueued. The `taxonomy` column is never touched by
/// a refresh (local-only detail).
struct ReferenceRefresher: Sendable {

    /// The five reference kinds; the raw value is the wire `kind` parameter
    /// (contracts/sync-api.md).
    enum Kind: String, Sendable, CaseIterable {
        case unit = "unit"
        case parameter = "parameter"
        case catalogueFish = "catalogue_fish"
        case catalogueCoral = "catalogue_coral"
        case catalogueInvertebrate = "catalogue_invertebrate"

        /// The local table backing this kind.
        var table: String {
            switch self {
            case .unit: return "unit"
            case .parameter: return "parameter"
            case .catalogueFish: return "catalogue_fish"
            case .catalogueCoral: return "catalogue_coral"
            case .catalogueInvertebrate: return "catalogue_invertebrate"
            }
        }
    }

    let db: AppDatabase

    /// The highest `server_revision` stored locally for `kind` (0 when the
    /// table is empty).
    func sinceRevision(for kind: Kind) throws -> Int64 {
        try db.dbQueue.read { d in
            let row = try Row.fetchOne(
                d, sql: "SELECT COALESCE(MAX(server_revision), 0) AS server_revision FROM \(kind.table)")
            return row?["server_revision"] as? Int64 ?? 0
        }
    }

    /// Applies one reference page: upserts the entries strictly newer than the
    /// local revision in a single write transaction. Returns the number of rows
    /// changed (inserted or updated; entries that are not newer are not counted).
    func apply(_ page: SyncReferencePage, for kind: Kind) throws -> Int {
        try db.dbQueue.write { d in
            var applied = 0
            for entry in page.entries {
                guard case .object(let fields) = entry,
                      let id = Self.string(fields["uuid"]),
                      let revision = Self.int64(fields["serverRevision"]) else {
                    // Malformed document — skip it, keep the rest of the page.
                    continue
                }
                switch kind {
                case .unit:
                    applied += try upsert(d, table: kind.table, id: id, revision: revision,
                                          columns: [
                        ("name", Self.string(fields["name"])),
                        ("symbol", Self.string(fields["symbol"]))])
                case .parameter:
                    applied += try upsert(d, table: kind.table, id: id, revision: revision,
                                          columns: [
                        ("name", Self.string(fields["name"])),
                        ("unit_ref", Self.string(fields["unitRef"]))])
                case .catalogueFish, .catalogueCoral, .catalogueInvertebrate:
                    applied += try upsert(d, table: kind.table, id: id, revision: revision,
                                          columns: [
                        ("name_de", Self.string(fields["nameDe"])),
                        ("name_en", Self.string(fields["nameEn"])),
                        ("name_es", Self.string(fields["nameEs"])),
                        ("name_fr", Self.string(fields["nameFr"])),
                        ("name_it", Self.string(fields["nameIt"])),
                        ("scientific_name", Self.string(fields["scientificName"]))])
                }
            }
            return applied
        }
    }

    /// `INSERT … ON CONFLICT(id) DO UPDATE` — the update only fires when the
    /// incoming revision is strictly newer than the stored one. Returns the
    /// number of rows changed by this statement (0 when nothing was newer).
    private func upsert(
        _ d: Database,
        table: String,
        id: String,
        revision: Int64,
        columns: [(name: String, value: String?)]
    ) throws -> Int {
        let names = ["id"] + columns.map(\.name) + ["server_revision"]
        let updates = columns.map { "\($0.name) = excluded.\($0.name)" }
            + ["server_revision = excluded.server_revision"]
        var values: [(any DatabaseValueConvertible)?] = [id]
        for column in columns { values.append(column.value) }
        values.append(revision)
        try d.execute(sql: """
            INSERT INTO \(table) (\(names.joined(separator: ", ")))
            VALUES (\(names.map { _ in "?" }.joined(separator: ", ")))
            ON CONFLICT(id) DO UPDATE SET \(updates.joined(separator: ", "))
            WHERE excluded.server_revision > \(table).server_revision
            """, arguments: StatementArguments(values))
        return d.changesCount
    }

    private static func string(_ value: JSONValue?) -> String? {
        guard case .string(let text)? = value else { return nil }
        return text
    }

    private static func int64(_ value: JSONValue?) -> Int64? {
        guard case .number(let number)? = value else { return nil }
        return Int64(number)
    }
}
