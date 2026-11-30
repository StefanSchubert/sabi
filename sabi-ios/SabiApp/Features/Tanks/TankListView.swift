import SwiftUI

/// The pending-change badge (T033, US1 AS4): the number of outbox records
/// awaiting a sync round. Shown on the list AND detail screens; hidden at 0.
///
/// The label is EXACTLY the count string (e.g. "19") — no custom
/// accessibilityLabel, so VoiceOver and UI tests read the raw number.
///
/// Background is the theme primary #0369a1 (UI style guide), NOT Color.teal:
/// white on #0369a1 is 5.7:1 (WCAG AA for normal text); white on Color.teal
/// is only ~2.4:1 (T035 accessibility pass).
struct SyncPendingBadge: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Text("\(count)")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color(red: 3/255, green: 105/255, blue: 161/255)))
                .accessibilityIdentifier("sync.pendingBadge")
        }
    }
}

/// Tank list (US1 AS1/AS4): all local tanks, create entry point, pending badge.
struct TankListView: View {

    /// Navigation targets of the tank list (US1 + T058 conflicts entry point
    /// + US5 status surface).
    enum Route: Hashable {
        case tank(String)
        case conflicts
        case syncStatus
    }

    @Environment(AppEnvironment.self) private var env

    @State private var tanks: [Tank] = []
    @State private var pendingCount: Int = 0
    @State private var conflictCount: Int = 0
    @State private var showingCreateForm = false
    @State private var showingAccount = false
    @State private var showingExport = false
    @State private var showingDataLocation = false

    var body: some View {
        List {
            ForEach(tanks) { tank in
                NavigationLink(value: Route.tank(tank.id)) {
                    Text(tank.name)
                }
                .accessibilityIdentifier("tankList.row.\(tank.id)")
            }
        }
        .navigationDestination(for: Route.self) { route in
            switch route {
            case .tank(let tankId):
                TankDetailView(tankId: tankId)
            case .conflicts:
                ConflictListView()
            case .syncStatus:
                SyncStatusView()
            }
        }
        .navigationTitle(String(localized: "tanks.title"))
        .toolbar {
            // ToolbarItemGroup, NOT a single ToolbarItem with an HStack: on iOS 26+
            // an HStack inside one ToolbarItem collapses its children into a single
            // overlapping slot (badge and button cover each other, one of them
            // disappears from the accessibility tree).
            ToolbarItemGroup(placement: .topBarTrailing) {
                SyncPendingBadge(count: pendingCount)
                ConflictCountBadge(count: conflictCount)
                NavigationLink(value: Route.conflicts) {
                    Label(
                        String(localized: "conflicts.title"),
                        systemImage: "exclamationmark.bubble")
                }
                .accessibilityIdentifier("tankList.conflicts")
                NavigationLink(value: Route.syncStatus) {
                    Label(
                        String(localized: "syncStatus.title"),
                        systemImage: "arrow.triangle.2.circlepath")
                }
                .accessibilityIdentifier("tankList.syncStatus")
                Button {
                    showingExport = true
                } label: {
                    Label(
                        String(localized: "tankList.export"),
                        systemImage: "square.and.arrow.up")
                }
                .accessibilityIdentifier("tankList.export")
                // US7 (T082): "Where is my data?" — reachable in ANY state
                // (signed out or in), explains the three separated states.
                Button {
                    showingDataLocation = true
                } label: {
                    Label(
                        String(localized: "tankList.dataLocation"),
                        systemImage: "questionmark.circle")
                }
                .accessibilityIdentifier("tankList.dataLocation")
                Button {
                    showingAccount = true
                } label: {
                    Label(
                        String(localized: "tankList.account"),
                        systemImage: env.account.isSignedIn ? "person.circle.fill" : "person.circle")
                }
                .accessibilityIdentifier("tankList.account")
                Button {
                    showingCreateForm = true
                } label: {
                    Label(String(localized: "tankList.add"), systemImage: "plus")
                }
                .accessibilityIdentifier("tankList.add")
            }
        }
        .sheet(isPresented: $showingCreateForm) {
            TankFormView(tank: nil, onSaved: reload)
        }
        .sheet(isPresented: $showingAccount) {
            AccountView()
        }
        .sheet(isPresented: $showingExport) {
            ExportView()
        }
        .sheet(isPresented: $showingDataLocation) {
            DataLocationView()
        }
        .onAppear(perform: reload)
        .task { await observeTanks() }
        .task { await observePendingCount() }
        .task { await observeConflictCount() }
    }

    /// Keeps the tank list live (US3 FR-018): a sync cycle can apply remote
    /// tank changes (create / update / tombstone) at any moment — the list must
    /// follow without a view re-appearance (same reasoning as the pending badge,
    /// US1 AS4). The task cancels with the view.
    private func observeTanks() async {
        guard let db = env.db else { return }
        do {
            for try await rows in db.tankList.values(in: db.dbQueue) {
                tanks = rows
            }
        } catch {
            // Storage failure — the list keeps its last value; the next view
            // appearance reloads it. Nothing is lost (the store is durable).
        }
    }

    /// Keeps the pending badge live (US1 AS4): a background sync cycle can
    /// drain the outbox at any moment — the badge must follow, not just
    /// refresh on appear. The task cancels with the view.
    private func observePendingCount() async {
        guard let db = env.db else { return }
        do {
            for try await count in db.pendingOutboxCount.values(in: db.dbQueue) {
                pendingCount = count
            }
        } catch {
            // Storage failure — the badge keeps its last value; the next view
            // appearance reloads it. Nothing is lost (the outbox is durable).
        }
    }

    /// Keeps the conflict badge live (T058): a background sync cycle can
    /// persist a new conflict at any moment (C2/C3 on push) — the badge must
    /// follow, not just refresh on appear. Same reasoning as the pending
    /// badge; the task cancels with the view.
    private func observeConflictCount() async {
        guard let db = env.db else { return }
        do {
            for try await count in db.openConflictCount.values(in: db.dbQueue) {
                conflictCount = count
            }
        } catch {
            // Storage failure — the badge keeps its last value; the next view
            // appearance reloads it. Nothing is lost (conflicts are durable).
        }
    }

    private func reload() {
        guard let db = env.db else { return }
        tanks = (try? TankRepository(db: db).fetchAll()) ?? []
        pendingCount = (try? OutboxWriter(db: db).pendingCount()) ?? 0
        conflictCount = (try? ConflictResolver(db: db).openConflicts().count) ?? 0
    }
}

/// The open-conflict badge on the toolbar entry point (T058): hidden at 0.
/// White on #b91c1c (red-700) is 5.9:1 — WCAG AA for normal text; the red
/// signals "needs attention" (unlike the blue pending badge).
struct ConflictCountBadge: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Text("\(count)")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color(red: 185/255, green: 28/255, blue: 28/255)))
                .accessibilityIdentifier("conflicts.badge")
        }
    }
}
