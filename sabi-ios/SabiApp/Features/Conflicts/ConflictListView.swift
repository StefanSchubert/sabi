import SwiftUI
import Observation

/// The unresolved sync conflicts (T058, FR-037): persisted until the user
/// decides, re-presented on every appearance. Entry point: the toolbar button
/// in `TankListView` (badge shows the open-conflict count).
struct ConflictListView: View {

    @Environment(AppEnvironment.self) private var env

    @State private var conflicts: [ConflictResolver.Conflict] = []
    @State private var loadFailed = false

    var body: some View {
        Group {
            if conflicts.isEmpty && !loadFailed {
                ContentUnavailableView(
                    String(localized: "conflicts.empty"),
                    systemImage: "checkmark.shield")
            } else {
                List {
                    ForEach(conflicts) { conflict in
                        NavigationLink(value: conflict.id) {
                            row(for: conflict)
                        }
                        .accessibilityIdentifier("conflicts.row.\(conflict.id)")
                    }
                }
            }
        }
        .navigationDestination(for: String.self) { conflictId in
            ConflictDetailView(conflictId: conflictId)
        }
        .navigationTitle(String(localized: "conflicts.title"))
        .onAppear(perform: reload)
    }

    private func row(for conflict: ConflictResolver.Conflict) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(conflict.displayName)
                .font(.body.weight(.medium))
            Text("\(classLabel(conflict.conflictClass)) · \(conflict.entityType)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private func classLabel(_ cls: ConflictClass) -> String {
        switch cls {
        case .c2ConcurrentModification: return String(localized: "conflicts.class.c2")
        case .c3DeleteVsEdit: return String(localized: "conflicts.class.c3")
        case .c1Additive: return String(localized: "conflicts.class.c1")
        }
    }

    private func reload() {
        guard let db = env.db else { return }
        loadFailed = false
        do {
            conflicts = try ConflictResolver(db: db).openConflicts()
        } catch {
            loadFailed = true
            conflicts = []
        }
    }
}
