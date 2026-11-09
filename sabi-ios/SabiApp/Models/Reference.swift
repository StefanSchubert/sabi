import Foundation
import GRDB

/// Reference data (data-model.md §1.3) — read-only locally, refreshed from the
/// server via `/api/v1/sync/reference` (FR-009). No outbox records are ever
/// enqueued for reference data.

/// A measurement unit (e.g. °C, ml).
struct UnitRef: Identifiable, Sendable {
    let id: String
    var name: String?
    var symbol: String?

    init(row: Row) {
        id = row["id"] as String
        name = row["name"] as String?
        symbol = row["symbol"] as String?
    }

    /// The display label (name, falling back to symbol, then id).
    var displayName: String {
        name ?? symbol ?? id
    }

    static let databaseTableName = "unit"
}

/// A measurable parameter (e.g. pH, nitrate). `unit_ref` is a logical
/// reference only — no enforced FK (FR-009).
struct ParameterRef: Identifiable, Sendable {
    let id: String
    var name: String?
    var unitRef: String?

    init(row: Row) {
        id = row["id"] as String
        name = row["name"] as String?
        unitRef = row["unit_ref"] as String?
    }

    /// The display label (name, falling back to id).
    var displayName: String {
        name ?? id
    }

    static let databaseTableName = "parameter"
}

/// A community-catalogue entry (fish / coral / invertebrate) with localized
/// names for the five supported languages.
struct CatalogueEntry: Identifiable, Sendable {
    let id: String
    var nameDe: String?
    var nameEn: String?
    var nameEs: String?
    var nameFr: String?
    var nameIt: String?
    var scientificName: String?

    init(row: Row) {
        id = row["id"] as String
        nameDe = row["name_de"] as String?
        nameEn = row["name_en"] as String?
        nameEs = row["name_es"] as String?
        nameFr = row["name_fr"] as String?
        nameIt = row["name_it"] as String?
        scientificName = row["scientific_name"] as String?
    }

    /// The localized display name with a fallback chain:
    /// current language → English → first available → id.
    func displayName(locale: Locale = .current) -> String {
        let language = locale.language.languageCode?.identifier.lowercased() ?? "en"
        let names: [String?] = [name(for: language), nameEn, nameDe, nameEs, nameFr, nameIt]
        return names.compactMap { $0 }.first ?? id
    }

    private func name(for language: String) -> String? {
        switch language {
        case "de": return nameDe
        case "es": return nameEs
        case "fr": return nameFr
        case "it": return nameIt
        default:   return nameEn
        }
    }
}
