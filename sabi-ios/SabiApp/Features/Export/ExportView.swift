import SwiftUI
import UniformTypeIdentifiers

/// Export & import screen (US6, T078 / FR-055): the data-portability surface.
///
/// - **Export**: the complete local dataset as an AI-JSON file (v2.0),
///   presented through the system share sheet — the user moves it to the new
///   device (US6 AS1).
/// - **Import**: a file is imported idempotently (FR-056) and the per-category
///   record counts are shown for verification against the file's own
///   `_summary` (US6 AS2, contract §4.3). Importing never enqueues outbox
///   records (contract §4.4) — the data is local until the user syncs.
///
/// Presented as a sheet from the tank toolbar; the app stays fully usable
/// without it (local-first, FR-014).
struct ExportView: View {

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    /// The exported file, ready to share (nil until the first export).
    @State private var exportedURL: URL?
    @State private var exportError: String?

    /// The last import outcome (US6 AS2) — persisted, so a boot-time test
    /// import (`-ImportFrom`) is still verifiable in the UI.
    @State private var lastImport: ImportSummary?
    @State private var importError: String?
    @State private var showingFileImporter = false

    init() {
        _lastImport = State(initialValue: ImportSummary.lastStored)
    }

    var body: some View {
        NavigationStack {
            Form {
                exportSection
                importSection
            }
            .navigationTitle(String(localized: "export.title"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "common.cancel")) { dismiss() }
                }
            }
        }
    }

    // MARK: - Export

    private var exportSection: some View {
        Section(String(localized: "export.section")) {
            Button(String(localized: "export.button")) {
                export()
            }
            .accessibilityIdentifier("export.export.button")

            if let url = exportedURL {
                LabeledContent(String(localized: "export.fileReady")) {
                    Text(url.lastPathComponent)
                        .accessibilityIdentifier("export.fileName")
                }
                ShareLink(item: url) {
                    Label(String(localized: "export.share"), systemImage: "square.and.arrow.up")
                }
                .accessibilityIdentifier("export.share.button")
            }
            if let exportError {
                Text(exportError)
                    .accessibilityIdentifier("export.error")
            }
        }
    }

    /// Exports the complete local dataset to a file in the temp directory and
    /// offers it through the share sheet (US6 AS1).
    private func export() {
        guard let db = env.db else { return }
        do {
            let data = try AiJsonExporter().export(from: db.dbQueue)
            let name = "sabi-export-\(Int(Date().timeIntervalSince1970)).json"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            try data.write(to: url)
            exportedURL = url
            exportError = nil
        } catch {
            exportError = String(localized: "export.failed") + ": " + error.localizedDescription
        }
    }

    // MARK: - Import

    private var importSection: some View {
        Section {
            Button(String(localized: "import.button")) {
                showingFileImporter = true
            }
            .accessibilityIdentifier("import.import.button")
            .fileImporter(
                    isPresented: $showingFileImporter,
                    allowedContentTypes: [.json],
                    allowsMultipleSelection: false) { result in
                // The callback always yields [URL], even single-selective.
                if case let .success(urls) = result, let url = urls.first {
                    importFile(at: url)
                }
            }

            if let lastImport {
                importView(lastImport)
            }
            if let importError {
                Text(importError)
                    .accessibilityIdentifier("import.error")
            }
        } header: {
            Text(String(localized: "import.section"))
        } footer: {
            if lastImport != nil {
                Text(String(localized: "importCounts.header"))
            }
        }
    }

    /// The per-category verification list (US6 AS2, contract §4.3): for every
    /// category the local count (imported + already present) vs. the count
    /// declared in the file's `_summary`.
    private func importView(_ summary: ImportSummary) -> some View {
        Group {
            // The verdict first (US6 AS2: the user sees at a glance whether
            // everything arrived), then the per-category detail.
            // Plain Text (not Label): a single, deterministic AX element the
            // UI test can address by identifier.
            if summary.fullyRestored {
                Text(String(localized: "import.status.all"))
                    .accessibilityIdentifier("import.status.all")
            } else {
                Text(String(localized: "import.status.partial"))
                    .accessibilityIdentifier("import.status.partial")
            }
            ForEach(SyncCategories.all, id: \.self) { table in
                countRow(table, summary)
            }
        }
    }

    /// One verification row: the localized category name + "local / in file".
    private func countRow(_ table: String, _ summary: ImportSummary) -> some View {
        LabeledContent(categoryLabel(table)) {
            Text("\(summary.localTotal(table)) / \(summary.fileCounts[table] ?? 0)")
                .accessibilityIdentifier("import.count.\(table)")
        }
    }

    /// Localized display name for a category (same pattern as SyncProgressView);
    /// falls back to the raw table name for categories without a dedicated key.
    private func categoryLabel(_ category: String) -> String {
        let key = "syncStatus.category.\(category)"
        let localized = Bundle.main.localizedString(forKey: key, value: key, table: nil)
        return localized == key ? category : localized
    }

    /// Imports the selected file (idempotent, FR-056) and records the
    /// per-category outcome for verification (US6 AS2).
    private func importFile(at url: URL) {
        guard let db = env.db else { return }
        let scopedAccess = url.startAccessingSecurityScopedResource()
        defer { if scopedAccess { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            let result = try AiJsonImporter().importData(data, into: db.dbQueue)
            let summary = ImportSummary(
                    fileCounts: AiJsonImporter.declaredSummary(from: data),
                    imported: result.imported,
                    skippedExisting: result.skippedExisting)
            ImportSummary.persist(summary)
            lastImport = summary
            importError = nil
        } catch {
            lastImport = nil
            importError = String(localized: "import.failed") + ": " + error.localizedDescription
        }
    }
}

/// The per-category import outcome shown for verification (US6 AS2).
///
/// `fileCounts` are the counts declared in the imported document's `_summary`;
/// `imported` + `skippedExisting` are what the import actually did. A fresh
/// device shows `localTotal == fileCount` for every category — the data
/// arrived completely (SC-007 round-trip verification).
struct ImportSummary: Codable, Equatable {
    var fileCounts: [String: Int]
    var imported: [String: Int]
    var skippedExisting: [String: Int]

    /// UserDefaults key — the boot-time test import (T075) stores its outcome
    /// here so the sheet can display it after launch.
    static let storageKey = "sabi.lastImportSummary"

    /// Local rows for the category after the import (new + pre-existing).
    func localTotal(_ table: String) -> Int {
        (imported[table] ?? 0) + (skippedExisting[table] ?? 0)
    }

    /// Every category the file declared is present locally at the same count.
    var fullyRestored: Bool {
        fileCounts.allSatisfy { table, count in localTotal(table) == count }
    }

    static func persist(_ summary: ImportSummary) {
        guard let data = try? JSONEncoder().encode(summary) else { return }
        UserDefaults.standard.set(data, forKey: storageKey)
    }

    static var lastStored: ImportSummary? {
        guard let data = UserDefaults.standard.data(forKey: storageKey) else { return nil }
        return try? JSONDecoder().decode(ImportSummary.self, from: data)
    }
}
