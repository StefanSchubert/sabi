import SwiftUI

/// Initial-sync progress UI (T047, FR-012 / spec US2 AS2).
///
/// Shows the overall state ("initial sync in progress") plus one row per data
/// category with its applied/total change counts (e.g. "measurements: 4,200 /
/// 10,000"). Categories appear as the engine reports their first progress
/// event; a `total` of 0 (server count unknown) renders the plain counter.
/// The view is stateless — all state lives in `SyncProgressViewModel`.
struct SyncProgressView: View {

    let model: SyncProgressViewModel

    var body: some View {
        List {
            Section {
                stateRow
            }
            if !model.categories.isEmpty {
                Section {
                    ForEach(model.categories) { category in
                        categoryRow(category)
                    }
                }
            }
        }
        .navigationTitle(String(localized: "syncStatus.title"))
    }

    // MARK: - Rows

    @ViewBuilder
    private var stateRow: some View {
        switch model.state {
        case .idle:
            Text(String(localized: "syncStatus.idle"))
                .foregroundStyle(.secondary)
        case .inProgress:
            HStack(spacing: 8) {
                ProgressView()
                Text(String(localized: "syncStatus.initialSyncInProgress"))
            }
        case .completed:
            Label(String(localized: "syncStatus.completed"), systemImage: "checkmark.circle")
        case .failed:
            Label(String(localized: "syncStatus.failed"), systemImage: "exclamationmark.triangle")
        }
    }

    /// One category row in the spec's "measurements: 4,200 / 10,000" shape —
    /// localized label, colon, locale-grouped counts.
    @ViewBuilder
    private func categoryRow(_ progress: SyncProgressViewModel.CategoryProgress) -> some View {
        let label = categoryLabel(progress.category)
        if progress.total > 0 {
            Text("\(label): \(progress.applied, format: .number) / \(progress.total, format: .number)")
        } else {
            Text("\(label): \(progress.applied, format: .number)")
        }
    }

    /// Localized display name for a category; falls back to the raw table
    /// name for categories without a dedicated key (forward compatibility).
    private func categoryLabel(_ category: String) -> String {
        let key = "syncStatus.category.\(category)"
        let localized = Bundle.main.localizedString(forKey: key, value: key, table: nil)
        return localized == key ? category : localized
    }
}
