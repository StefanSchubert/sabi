import SwiftUI
import Observation

/// Resolves one persisted conflict (T058, FR-035/FR-036): BOTH versions are
/// shown, the user decides — no last-write-wins (spec A5).
///
/// - **C2** (concurrent modification, both sides live): per-field pickers for
///   the differing fields + Keep my version / Keep server version / Apply selection.
/// - **C3, server deleted** (remote payload is tombstone metadata): Keep my
///   version (re-push, resurrection) / Accept deletion.
/// - **C3, delete lost the race** (remote payload is a live document): Keep my
///   deletion (re-push delete) / Use server version.
struct ConflictDetailView: View {

    @Environment(AppEnvironment.self) private var env
    let conflictId: String

    @State private var model = ConflictDetailViewModel()

    var body: some View {
        Group {
            if let conflict = model.conflict {
                content(for: conflict)
            } else {
                ContentUnavailableView(
                    String(localized: "conflicts.notFound"),
                    systemImage: "questionmark.circle")
            }
        }
        .navigationTitle(model.conflict?.displayName ?? String(localized: "conflicts.title"))
        .onAppear {
            if let db = env.db {
                model.load(db: db, id: conflictId)
            }
        }
        .alert(
            String(localized: "common.error"),
            isPresented: Binding(
                get: { model.errorMessage != nil },
                set: { if !$0 { model.errorMessage = nil } })
        ) {
            Button(String(localized: "common.ok"), role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    // MARK: - Content per conflict shape

    @ViewBuilder
    private func content(for conflict: ConflictResolver.Conflict) -> some View {
        List {
            switch (conflict.conflictClass, conflict.remoteIsTombstone) {
            case (.c2ConcurrentModification, false):
                c2Section(conflict)
            case (_, true):
                // C3 with a server-side tombstone (C2 never carries one).
                c3ServerDeletedSection(conflict)
            case (_, false):
                // C3 whose delete lost the race: the server holds a live document.
                c3DeleteLostRaceSection(conflict)
            }
        }
    }

    @ViewBuilder
    private func c2Section(_ conflict: ConflictResolver.Conflict) -> some View {
        Section {
            if model.differingFields.isEmpty {
                Text(String(localized: "conflicts.c2.identical"))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.differingFields) { field in
                    VStack(alignment: .leading, spacing: 4) {
                        Picker(field.field, selection: selectionBinding(for: field)) {
                            Text(String(localized: "conflicts.field.local")).tag(false)
                            Text(String(localized: "conflicts.field.server")).tag(true)
                        }
                        .pickerStyle(.menu)
                        Text("You: \(field.localValue)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text("Server: \(field.serverValue)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text(String(localized: "conflicts.class.c2"))
        }

        Section {
            Button(String(localized: "conflicts.keepLocal")) {
                model.resolveKeepLocal(db: env.db)
            }
            .accessibilityIdentifier("conflicts.resolve.keepLocal")
            Button(String(localized: "conflicts.keepRemote")) {
                model.resolveKeepRemote(db: env.db)
            }
            .accessibilityIdentifier("conflicts.resolve.keepRemote")
            if model.hasCustomSelection {
                Button(String(localized: "conflicts.applySelection")) {
                    model.resolveMergeFields(db: env.db)
                }
                .accessibilityIdentifier("conflicts.resolve.mergeFields")
            }
        } header: {
            Text(String(localized: "conflicts.resolve"))
        }
    }

    @ViewBuilder
    private func c3ServerDeletedSection(_ conflict: ConflictResolver.Conflict) -> some View {
        Section {
            DocumentFieldsView(payload: conflict.localPayload)
        } header: {
            Text(String(localized: "conflicts.localVersion"))
        }

        Section {
            Label(String(localized: "conflicts.deletedOnServer"), systemImage: "trash")
            if let deletedAt = Self.tombstoneDeletedAt(conflict.remotePayload) {
                LabeledContent(String(localized: "conflicts.deletedAt"), value: deletedAt)
            }
        }

        Section {
            Button(String(localized: "conflicts.keepLocal")) {
                model.resolveKeepLocal(db: env.db)
            }
            .accessibilityIdentifier("conflicts.resolve.keepLocal")
            Button(String(localized: "conflicts.acceptDeletion"), role: .destructive) {
                model.resolveKeepRemote(db: env.db)
            }
            .accessibilityIdentifier("conflicts.resolve.acceptDeletion")
        } header: {
            Text(String(localized: "conflicts.resolve"))
        }
    }

    @ViewBuilder
    private func c3DeleteLostRaceSection(_ conflict: ConflictResolver.Conflict) -> some View {
        Section {
            Text(String(localized: "conflicts.deletedLocally"))
                .foregroundStyle(.secondary)
        } header: {
            Text(String(localized: "conflicts.localVersion"))
        }

        Section {
            DocumentFieldsView(payload: conflict.remotePayload)
        } header: {
            Text(String(localized: "conflicts.serverVersion"))
        }

        Section {
            Button(String(localized: "conflicts.keepDeletion"), role: .destructive) {
                model.resolveKeepLocal(db: env.db)
            }
            .accessibilityIdentifier("conflicts.resolve.keepDeletion")
            Button(String(localized: "conflicts.useServerVersion")) {
                model.resolveKeepRemote(db: env.db)
            }
            .accessibilityIdentifier("conflicts.resolve.useServerVersion")
        } header: {
            Text(String(localized: "conflicts.resolve"))
        }
    }

    // MARK: - Helpers

    private func selectionBinding(for field: ConflictResolver.FieldDiff) -> Binding<Bool> {
        Binding(
            get: { model.serverSelectedFields.contains(field.field) },
            set: { takeServer in
                if takeServer {
                    model.serverSelectedFields.insert(field.field)
                } else {
                    model.serverSelectedFields.remove(field.field)
                }
            })
    }

    /// The `deletedAt` value of the tombstone metadata, for display.
    static func tombstoneDeletedAt(_ payload: Data?) -> String? {
        ConflictResolver.Conflict.jsonObject(payload)?["deletedAt"] as? String
    }
}

/// Renders a canonical document as `key: value` rows (sorted by key).
private struct DocumentFieldsView: View {
    let payload: Data?

    var body: some View {
        if let object = ConflictResolver.Conflict.jsonObject(payload) {
            ForEach(object.keys.sorted(), id: \.self) { key in
                LabeledContent(key, value: ConflictResolver.FieldDiff.displayValue(object[key]))
            }
        } else {
            Text("—")
        }
    }
}

/// UI state + resolution actions for one conflict (T058).
@MainActor @Observable
final class ConflictDetailViewModel {

    private(set) var conflict: ConflictResolver.Conflict?
    /// C2 only: fields with different local/server values.
    private(set) var differingFields: [ConflictResolver.FieldDiff] = []
    /// C2 only: fields where the user selected the SERVER value (default: none).
    var serverSelectedFields: Set<String> = []
    var errorMessage: String?

    /// True when the per-field selection is not "all local" (merge enabled).
    var hasCustomSelection: Bool { !serverSelectedFields.isEmpty }

    func load(db: AppDatabase?, id: String) {
        guard let db, let conflict = try? ConflictResolver(db: db).conflict(id: id) else { return }
        self.conflict = conflict
        if conflict.conflictClass == .c2ConcurrentModification, !conflict.remoteIsTombstone {
            differingFields = ConflictResolver.FieldDiff.between(
                local: conflict.localPayload, remote: conflict.remotePayload)
        } else {
            differingFields = []
        }
    }

    func resolveKeepLocal(db: AppDatabase?) {
        resolve(db, kind: .keepLocal)
    }

    func resolveKeepRemote(db: AppDatabase?) {
        resolve(db, kind: .keepRemote)
    }

    func resolveMergeFields(db: AppDatabase?) {
        guard let conflict,
              let local = conflict.localPayload,
              let remote = conflict.remotePayload,
              let merged = ConflictResolver.mergedDocument(
                local: local, remote: remote, takeRemote: serverSelectedFields)
        else { return }
        resolve(db, kind: .mergeFields, mergedDocument: merged)
    }

    private func resolve(
        _ db: AppDatabase?, kind: ConflictResolver.ResolutionKind, mergedDocument: Data? = nil
    ) {
        guard let db, let conflict else { return }
        do {
            try ConflictResolver(db: db).resolve(
                conflictId: conflict.id, kind: kind, mergedDocument: mergedDocument)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
