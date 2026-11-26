import SwiftUI

/// The sync status surface (US5, T065 / FR-038): one screen with every sync
/// fact as a separate, clearly labelled row.
///
/// **Reachability and synchronization completeness are separate dimensions
/// (FR-039):** the rows are never conflated — a reachable backend with pending
/// changes shows BOTH facts, and offline the pending count is still reported.
/// The "Unresolved conflicts" row opens the resolution view (US5 AS4).
struct SyncStatusView: View {

    /// Navigation targets of the status surface.
    enum Route: Hashable {
        case conflicts
    }

    @Environment(AppEnvironment.self) private var env
    /// Built on first appearance from the shared environment (engine, store,
    /// connectivity monitor). Nil only in the degraded read-only boot where no
    /// engine exists — then the static fallback below is shown.
    @State private var model: SyncStatusViewModel?

    var body: some View {
        Group {
            if let model {
                statusList(model)
            } else {
                degradedList()
            }
        }
        .navigationTitle(String(localized: "syncStatus.title"))
        .navigationDestination(for: Route.self) { route in
            switch route {
            case .conflicts:
                ConflictListView()
            }
        }
        .task {
            // Build the model once, then keep it current while the screen is up.
            if model == nil { buildModel() }
            await model?.refresh()
        }
    }

    // MARK: - The seven labelled facts (FR-038)

    private func statusList(_ model: SyncStatusViewModel) -> some View {
        List {
            Section {
                factRow(
                    String(localized: "syncStatus.localPersistence"),
                    value: persistenceValue(model.localPersistence))

                factRow(
                    String(localized: "syncStatus.reachability"),
                    value: reachabilityValue(model.reachability))

                factRow(
                    String(localized: "syncStatus.lastSync"),
                    value: model.lastSuccessfulSync.map {
                        $0.formatted(date: .abbreviated, time: .shortened)
                    } ?? String(localized: "syncStatus.lastSync.never"))

                // Raw count — no custom label, so VoiceOver and UI tests read
                // the number itself (same convention as SyncPendingBadge).
                factRow(String(localized: "syncStatus.pending"), value: "\(model.pendingLocalChanges)")

                factRow(
                    String(localized: "syncStatus.inProgress"),
                    value: model.syncInProgress
                        ? String(localized: "syncStatus.inProgress.yes")
                        : String(localized: "syncStatus.inProgress.no"))

                failedOperationsSection(model)

                // Tappable row (US5 AS4): opens the resolution view.
                NavigationLink(value: Route.conflicts) {
                    HStack {
                        Text(String(localized: "syncStatus.conflicts"))
                        Spacer()
                        // Raw count — the row itself is the tap target.
                        Text("\(model.openConflicts.count)")
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("syncStatus.conflictsRow")
            }
        }
    }

    /// FR-038: failed operations with human-readable reasons. Rejected outbox
    /// rows are listed individually; a transport-level cycle failure (the batch
    /// is still `pending`) shows the engine's last error instead. "None" when
    /// everything is clean — a successful cycle clears it (US5 AS3).
    @ViewBuilder
    private func failedOperationsSection(_ model: SyncStatusViewModel) -> some View {
        if !model.failedOperations.isEmpty {
            ForEach(model.failedOperations) { operation in
                factRow(
                    String(localized: "syncStatus.failedOps"),
                    value: "\(operation.entityType) \(operation.op): \(operation.reason)")
                    .accessibilityIdentifier("syncStatus.failedOps.reason")
            }
        } else if let reason = model.lastFailureReason {
            factRow(String(localized: "syncStatus.failedOps"), value: reason)
                .accessibilityIdentifier("syncStatus.failedOps.reason")
        } else {
            factRow(
                String(localized: "syncStatus.failedOps"),
                value: String(localized: "syncStatus.failedOps.none"))
        }
    }

    /// One label/value row of the surface. Callers pass already-localized
    /// strings (`String(localized:)`) — a `LocalizedStringKey` parameter would
    /// not accept them.
    private func factRow(_ label: String, value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }

    // MARK: - Value formatting

    private func persistenceValue(_ persistence: LocalPersistence) -> String {
        switch persistence {
        case .available:
            return String(localized: "syncStatus.localPersistence.available")
        case let .unavailable(reason):
            return reason
        }
    }

    private func reachabilityValue(_ state: BackendConnectivity) -> String {
        switch state {
        case .unknown:
            return String(localized: "syncStatus.reachability.unknown")
        case .reachable:
            return String(localized: "syncStatus.reachability.reachable")
        case .unreachable:
            return String(localized: "syncStatus.reachability.unreachable")
        }
    }

    /// Degraded read-only boot (AS7): no engine exists, so only the store
    /// health and reachability are reported. Local data stays fully usable.
    private func degradedList() -> some View {
        List {
            Section {
                factRow(
                    String(localized: "syncStatus.localPersistence"),
                    value: String(localized: "syncStatus.localPersistence.unavailable"))
                factRow(
                    String(localized: "syncStatus.reachability"),
                    value: env.connectivityMonitor.map { reachabilityValue($0.state) }
                        ?? String(localized: "syncStatus.reachability.unknown"))
            }
        }
    }

    private func buildModel() {
        guard let db = env.db, let engine = env.syncEngine else { return }
        // The shared monitor is started at app boot; the fallback (only in the
        // degraded path) starts here — the VM keeps it alive.
        let connectivity = env.connectivityMonitor ?? ConnectivityMonitor(
            prober: TCPBackendProber.forBackend(), networkChanges: NWPathMonitorSource())
        connectivity.start()
        model = SyncStatusViewModel(
            database: db,
            engine: engine,
            connectivity: connectivity,
            serverLastSync: env.serverLastSync ?? { nil })
    }
}
