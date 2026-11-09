import Foundation

/// Seeds the local reference tables with a deterministic offline snapshot (T032, FR-009).
///
/// The seed is the minimal catalogue that makes offline CRUD usable without a
/// server: measurement units, parameters and a small community-catalogue
/// snapshot (fish / coral / invertebrates). The server refresh (US2/T048)
/// replaces these rows via `server_revision` comparison.
///
/// Idempotent: every row is inserted with `INSERT OR IGNORE`, so re-seeding an
/// already-populated database is a no-op. IDs are fixed UUIDv7 constants so the
/// snapshot is stable across installs (offline FK refs stay valid).
enum ReferenceSeeder {

    /// Seeds units, parameters and catalogue entries. Throws when the database
    /// cannot be written (e.g. read-only storage — the caller treats seeding as
    /// best-effort so the app still boots, AS7).
    static func seed(_ db: AppDatabase) throws {
        try db.dbQueue.write { d in
            for unit in units {
                try d.execute(sql: """
                    INSERT OR IGNORE INTO unit (id, name, symbol, server_revision)
                    VALUES (?, ?, ?, 1)
                    """, arguments: [unit.id, unit.name, unit.symbol])
            }
            for parameter in parameters {
                try d.execute(sql: """
                    INSERT OR IGNORE INTO parameter (id, name, unit_ref, server_revision)
                    VALUES (?, ?, ?, 1)
                    """, arguments: [parameter.id, parameter.name, parameter.unitRef])
            }
            for entry in catalogue {
                try d.execute(sql: """
                    INSERT OR IGNORE INTO \(entry.table) (id, name_de, name_en, name_es, name_fr, name_it,
                                                          scientific_name, server_revision)
                    VALUES (?, ?, ?, ?, ?, ?, ?, 1)
                    """, arguments: [entry.id, entry.nameDe, entry.nameEn, entry.nameEs,
                                     entry.nameFr, entry.nameIt, entry.scientificName])
            }
        }
    }

    // MARK: - Snapshot data

    private struct UnitSeed { let id: String; let name: String; let symbol: String? }
    private struct ParameterSeed { let id: String; let name: String; let unitRef: String }
    private struct CatalogueSeed {
        let id: String
        let table: String
        let nameDe: String, nameEn: String, nameEs: String, nameFr: String, nameIt: String
        let scientificName: String?
    }

    /// Nine measurement units (names are the English canonical labels; display
    /// localization of reference data arrives with the server refresh, FR-009).
    private static let units: [UnitSeed] = [
        UnitSeed(id: "019b76da-a800-7a3b-8019-9c6b41c80317", name: "Unitless", symbol: nil),
        UnitSeed(id: "019b76da-a800-7bdd-80fa-c4ee44668525", name: "Litre", symbol: "l"),
        UnitSeed(id: "019b76da-a800-7392-82f2-2582a23b8c1e", name: "Millilitre", symbol: "ml"),
        UnitSeed(id: "019b76da-a800-71a3-82f6-719acad3c2d6", name: "Gram", symbol: "g"),
        UnitSeed(id: "019b76da-a800-7e46-8059-067e08b9d243", name: "Millimetre", symbol: "mm"),
        UnitSeed(id: "019b76da-a800-7972-8020-8ba3c6c03119", name: "Centimetre", symbol: "cm"),
        UnitSeed(id: "019b76da-a800-707a-80df-e2a2217fc695", name: "Celsius", symbol: "°C"),
        UnitSeed(id: "019b76da-a800-73b8-8268-77991815ef6d", name: "Milligram per litre", symbol: "mg/l"),
        UnitSeed(id: "019b76da-a800-706c-80cb-9c18a8fadc1a", name: "Percent", symbol: "%"),
    ]

    /// Five parameters; `name` is language-neutral (single column), "pH" exact.
    private static let parameters: [ParameterSeed] = [
        ParameterSeed(id: "019b76da-a800-7b74-82ce-28223a65ed38", name: "pH", unitRef: "019b76da-a800-7a3b-8019-9c6b41c80317"),
        ParameterSeed(id: "019b76da-a800-78b8-80e1-bb2f86b65a6a", name: "Nitrate (NO3)", unitRef: "019b76da-a800-73b8-8268-77991815ef6d"),
        ParameterSeed(id: "019b76da-a800-772f-811c-de06496da1da", name: "Phosphate (PO4)", unitRef: "019b76da-a800-73b8-8268-77991815ef6d"),
        ParameterSeed(id: "019b76da-a800-7cf3-8006-a79c7de8a774", name: "Temperature", unitRef: "019b76da-a800-707a-80df-e2a2217fc695"),
        ParameterSeed(id: "019b76da-a800-7c24-80a3-7dbb1ce4a2bb", name: "Salinity", unitRef: "019b76da-a800-7a3b-8019-9c6b41c80317"),
    ]

    /// Six catalogue entries across the three community-catalogue tables.
    private static let catalogue: [CatalogueSeed] = [
        CatalogueSeed(
            id: "019b76da-a800-7b2b-815c-6aa1d6c30751", table: "catalogue_fish",
            nameDe: "Clownfisch", nameEn: "Clownfish", nameEs: "Pez payaso",
            nameFr: "Poisson-clown", nameIt: "Pesciolino pagliaccio",
            scientificName: "Amphiprion ocellaris"),
        CatalogueSeed(
            id: "019b76da-a800-7472-80dc-7b35e27cd813", table: "catalogue_fish",
            nameDe: "Blauer Tang", nameEn: "Blue Tang", nameEs: "Cirujano azul",
            nameFr: "Chirurgien bleu", nameIt: "Chirurgo blu",
            scientificName: "Paracanthurus hepatus"),
        CatalogueSeed(
            id: "019b76da-a800-7f50-8158-ac3dec37459e", table: "catalogue_coral",
            nameDe: "Steinkoralle", nameEn: "Stony Coral", nameEs: "Coral dura",
            nameFr: "Corail dur", nameIt: "Corallo duro",
            scientificName: "Acropora sp."),
        CatalogueSeed(
            id: "019b76da-a800-71a2-8185-0ba9f17be311", table: "catalogue_coral",
            nameDe: "Pilzkoralle", nameEn: "Mushroom Coral", nameEs: "Coral hongo",
            nameFr: "Corail champignon", nameIt: "Corallo fungo",
            scientificName: "Fungia sp."),
        CatalogueSeed(
            id: "019b76da-a800-718c-8363-d59045be6128", table: "catalogue_invertebrate",
            nameDe: "Putergarnele", nameEn: "Cleaner Shrimp", nameEs: "Camarón limpiador",
            nameFr: "Crevette nettoyeuse", nameIt: "Gambero pulitore",
            scientificName: "Lysmata amboinensis"),
        CatalogueSeed(
            id: "019b76da-a800-7580-810e-de8e99a8dca0", table: "catalogue_invertebrate",
            nameDe: "Porzellankrebs", nameEn: "Porcelain Crab", nameEs: "Cangrejo de porcelana",
            nameFr: "Crabe de porcelaine", nameIt: "Granchio di porcellana",
            scientificName: "Petrolisthes sp."),
    ]
}
