import Foundation
import GRDB

/// Read-only repository for reference data (US1, FR-009).
///
/// Reference tables carry `server_revision` (not the sync column set) and are
/// never written by the app — no outbox records, ever. Seeded locally (T032)
/// and refreshed from the server with US2/T048.
struct ReferenceRepository: Sendable {

    let db: AppDatabase

    func units() throws -> [UnitRef] {
        try db.dbQueue.read { d in
            try Row.fetchAll(d, sql: "SELECT * FROM unit ORDER BY name")
                .map(UnitRef.init(row:))
        }
    }

    func parameters() throws -> [ParameterRef] {
        try db.dbQueue.read { d in
            try Row.fetchAll(d, sql: "SELECT * FROM parameter ORDER BY name")
                .map(ParameterRef.init(row:))
        }
    }

    func fishCatalogue() throws -> [CatalogueEntry] {
        try db.dbQueue.read { d in
            try Row.fetchAll(d, sql: "SELECT * FROM catalogue_fish ORDER BY name_en")
                .map(CatalogueEntry.init(row:))
        }
    }

    func coralCatalogue() throws -> [CatalogueEntry] {
        try db.dbQueue.read { d in
            try Row.fetchAll(d, sql: "SELECT * FROM catalogue_coral ORDER BY name_en")
                .map(CatalogueEntry.init(row:))
        }
    }

    func invertebrateCatalogue() throws -> [CatalogueEntry] {
        try db.dbQueue.read { d in
            try Row.fetchAll(d, sql: "SELECT * FROM catalogue_invertebrate ORDER BY name_en")
                .map(CatalogueEntry.init(row:))
        }
    }

    /// The parameter's display name for a stored `parameter_ref`, falling back
    /// to the raw ref when the reference is missing (offline-first, FR-009).
    func parameterName(_ ref: String?) -> String {
        guard let ref else { return "" }
        return (try? parameters())?.first { $0.id == ref }?.displayName ?? ref
    }

    /// The catalogue entry's localized name for a stored `catalogue_ref`,
    /// falling back to the raw ref when the reference is missing (FR-009).
    func catalogueName(_ ref: String?, table: String, locale: Locale = .current) -> String {
        guard let ref else { return "" }
        let entries: [CatalogueEntry]
        switch table {
        case "catalogue_fish": entries = (try? fishCatalogue()) ?? []
        case "catalogue_coral": entries = (try? coralCatalogue()) ?? []
        default: entries = (try? invertebrateCatalogue()) ?? []
        }
        return entries.first { $0.id == ref }?.displayName(locale: locale) ?? ref
    }
}
