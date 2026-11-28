import SwiftUI

/// Tank detail (US1 AS2–AS4): every child entity of the tank, grouped by type.
///
/// Section order is deliberate: **measurements first** (chronological, oldest
/// first) so the recent measurements are visible without scrolling; then the
/// livestock sections, then events / dosing / maintenance / plagues.
///
/// Quick actions for all eight child entity types sit in a 2-column grid at the
/// top. Every row is tappable and opens the shared create/edit form as a sheet.
struct TankDetailView: View {

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let tankId: String

    @State private var tank: Tank?
    @State private var measurements: [Measurement] = []
    @State private var fish: [Fish] = []
    @State private var corals: [Coral] = []
    @State private var invertebrates: [Invertebrate] = []
    @State private var events: [AquariumEvent] = []
    @State private var dosings: [Dosing] = []
    @State private var maintenances: [Maintenance] = []
    @State private var plagues: [PlagueRecord] = []
    @State private var pendingCount: Int = 0
    @State private var activeSheet: DetailSheet?
    @State private var showingDeleteConfirmation = false
    @State private var errorMessage: String?

    /// Which form sheet is open. `edit*` cases carry the entity id.
    enum DetailSheet: Identifiable, Hashable {
        case editTank
        case addFish, editFish(String)
        case addCoral, editCoral(String)
        case addInvertebrate, editInvertebrate(String)
        case addMeasurement, editMeasurement(String)
        case addEvent, editEvent(String)
        case addDosing, editDosing(String)
        case addMaintenance, editMaintenance(String)
        case addPlague, editPlague(String)

        var id: String {
            switch self {
            case .editTank: return "editTank"
            case .addFish: return "addFish"
            case .editFish(let id): return "editFish-\(id)"
            case .addCoral: return "addCoral"
            case .editCoral(let id): return "editCoral-\(id)"
            case .addInvertebrate: return "addInvertebrate"
            case .editInvertebrate(let id): return "editInvertebrate-\(id)"
            case .addMeasurement: return "addMeasurement"
            case .editMeasurement(let id): return "editMeasurement-\(id)"
            case .addEvent: return "addEvent"
            case .editEvent(let id): return "editEvent-\(id)"
            case .addDosing: return "addDosing"
            case .editDosing(let id): return "editDosing-\(id)"
            case .addMaintenance: return "addMaintenance"
            case .editMaintenance(let id): return "editMaintenance-\(id)"
            case .addPlague: return "addPlague"
            case .editPlague(let id): return "editPlague-\(id)"
            }
        }
    }

    var body: some View {
        content
            .navigationTitle(tank?.name ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarContent }
            .sheet(item: $activeSheet) { sheet in
                sheetContent(for: sheet)
            }
            .confirmationDialog(String(localized: "confirm.deleteTitle"),
                                isPresented: $showingDeleteConfirmation,
                                titleVisibility: .visible) {
                Button(String(localized: "confirm.deleteYes"), role: .destructive) { deleteTank() }
                    .accessibilityIdentifier("confirm.deleteYes")
                Button(String(localized: "common.cancel"), role: .cancel) {}
            }
            .alert(String(localized: "common.error"), isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } })
            ) {
                Button(String(localized: "common.ok"), role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .onAppear(perform: reload)
            .task { await observePendingCount() }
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

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                quickActions
                measurementsSection
                fishSection
                coralSection
                invertebratesSection
                eventsSection
                dosingSection
                maintenanceSection
                plaguesSection
                deleteTankButton
            }
            .padding()
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        // ToolbarItemGroup, NOT a single ToolbarItem with an HStack: on iOS 26+
        // an HStack inside one ToolbarItem collapses its children into a single
        // overlapping slot (badge and button cover each other, one of them
        // disappears from the accessibility tree).
        ToolbarItemGroup(placement: .topBarTrailing) {
            SyncPendingBadge(count: pendingCount)
            Button {
                activeSheet = .editTank
            } label: {
                Label(String(localized: "tankDetail.editTank"), systemImage: "pencil")
            }
            .accessibilityIdentifier("tankDetail.editTank")
        }
    }

    private var measurementsSection: some View {
        section("tankDetail.measurements") {
            ForEach(measurements) { m in
                rowButton(action: { activeSheet = .editMeasurement(m.id) }) {
                    Text(parameterName(m.parameterRef))
                    Spacer()
                    Text(String(format: "%g", m.value))   // value as its own Text (e.g. "8.2")
                        .monospacedDigit()
                }
            }
        }
    }

    private var fishSection: some View {
        section("tankDetail.fish") {
            ForEach(fish) { f in
                rowButton(action: { activeSheet = .editFish(f.id) }) {
                    Text(catalogueName(f.catalogueRef, table: "catalogue_fish"))
                    Spacer()
                    Text(subtitle([f.role, f.size.map(String.init)]))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var coralSection: some View {
        section("tankDetail.coral") {
            ForEach(corals) { c in
                rowButton(action: { activeSheet = .editCoral(c.id) }) {
                    Text(catalogueName(c.catalogueRef, table: "catalogue_coral"))
                    Spacer()
                    Text(c.growthState ?? "")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var invertebratesSection: some View {
        section("tankDetail.invertebrates") {
            ForEach(invertebrates) { i in
                rowButton(action: { activeSheet = .editInvertebrate(i.id) }) {
                    Text(catalogueName(i.catalogueRef, table: "catalogue_invertebrate"))
                    Spacer()
                    Text(i.ecologicalRoles.joined(separator: ", "))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var eventsSection: some View {
        section("tankDetail.events") {
            ForEach(events) { e in
                rowButton(action: { activeSheet = .editEvent(e.id) }) {
                    Text(e.eventType ?? "")
                    Spacer()
                    Text(e.description ?? "")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var dosingSection: some View {
        section("tankDetail.dosing") {
            ForEach(dosings) { d in
                rowButton(action: { activeSheet = .editDosing(d.id) }) {
                    Text(d.product ?? "")
                    Spacer()
                    Text(subtitle([d.amount.map { String(format: "%g", $0) }, d.unit]))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var maintenanceSection: some View {
        section("tankDetail.maintenance") {
            ForEach(maintenances) { m in
                rowButton(action: { activeSheet = .editMaintenance(m.id) }) {
                    Text(maintenanceTypeLabel(m.type))
                    Spacer()
                    Text(m.note)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var plaguesSection: some View {
        section("tankDetail.plagues") {
            ForEach(plagues) { p in
                rowButton(action: { activeSheet = .editPlague(p.id) }) {
                    Text(p.plagueType)
                    Spacer()
                    Text(plagueStatusLabel(p.status))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var deleteTankButton: some View {
        Button(String(localized: "tankDetail.delete"), role: .destructive) {
            showingDeleteConfirmation = true
        }
        .accessibilityIdentifier("tankDetail.delete")
    }

    // MARK: - Quick actions (8 entity types, 2-column grid)

    private var quickActions: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible())], spacing: 8) {
            quickAction("tankDetail.addFish", "add.fish", "fish.fill") { activeSheet = .addFish }
            quickAction("tankDetail.addCoral", "add.coral", "leaf.fill") { activeSheet = .addCoral }
            quickAction("tankDetail.addInvertebrate", "add.invertebrate", "shrimp.fill") { activeSheet = .addInvertebrate }
            quickAction("tankDetail.addMeasurement", "add.measurement", "gauge.with.dots.needle.bottom.50percent") { activeSheet = .addMeasurement }
            quickAction("tankDetail.addEvent", "add.event", "text.bubble") { activeSheet = .addEvent }
            quickAction("tankDetail.addDosing", "add.dosing", "pills.fill") { activeSheet = .addDosing }
            quickAction("tankDetail.addMaintenance", "add.maintenance", "wrench.and.screwdriver.fill") { activeSheet = .addMaintenance }
            quickAction("tankDetail.addPlague", "add.plague", "cross.vial") { activeSheet = .addPlague }
        }
    }

    private func quickAction(_ identifier: String, _ labelKey: LocalizedStringKey,
                             _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(labelKey, systemImage: icon)
                .font(.footnote)
                .lineLimit(2)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier(identifier)
    }

    // MARK: - Sheet content

    @ViewBuilder
    private func sheetContent(for sheet: DetailSheet) -> some View {
        switch sheet {
        case .editTank:
            if let tank {
                TankFormView(tank: tank, onSaved: reload)
            }
        case .addFish:
            FishFormView(tankId: tankId, fish: nil, onSaved: reload)
        case .editFish(let id):
            FishFormView(tankId: tankId, fish: fetchFish(id), onSaved: reload)
        case .addCoral:
            CoralFormView(tankId: tankId, coral: nil, onSaved: reload)
        case .editCoral(let id):
            CoralFormView(tankId: tankId, coral: fetchCoral(id), onSaved: reload)
        case .addInvertebrate:
            InvertebrateFormView(tankId: tankId, invertebrate: nil, onSaved: reload)
        case .editInvertebrate(let id):
            InvertebrateFormView(tankId: tankId, invertebrate: fetchInvertebrate(id), onSaved: reload)
        case .addMeasurement:
            MeasurementFormView(tankId: tankId, measurement: nil, onSaved: reload)
        case .editMeasurement(let id):
            MeasurementFormView(tankId: tankId, measurement: fetchMeasurement(id), onSaved: reload)
        case .addEvent:
            EventFormView(tankId: tankId, event: nil, onSaved: reload)
        case .editEvent(let id):
            EventFormView(tankId: tankId, event: fetchEvent(id), onSaved: reload)
        case .addDosing:
            DosingFormView(tankId: tankId, dosing: nil, onSaved: reload)
        case .editDosing(let id):
            DosingFormView(tankId: tankId, dosing: fetchDosing(id), onSaved: reload)
        case .addMaintenance:
            MaintenanceFormView(tankId: tankId, maintenance: nil, onSaved: reload)
        case .editMaintenance(let id):
            MaintenanceFormView(tankId: tankId, maintenance: fetchMaintenance(id), onSaved: reload)
        case .addPlague:
            PlagueFormView(tankId: tankId, plague: nil, onSaved: reload)
        case .editPlague(let id):
            PlagueFormView(tankId: tankId, plague: fetchPlague(id), onSaved: reload)
        }
    }

    // MARK: - Helpers

    private var reference: ReferenceRepository {
        guard let db = env.db else { fatalError("db") }
        return ReferenceRepository(db: db)
    }

    private func catalogueName(_ ref: String?, table: String) -> String {
        guard let db = env.db else { return "" }
        return ReferenceRepository(db: db).catalogueName(ref, table: table)
    }

    private func parameterName(_ ref: String?) -> String {
        guard let db = env.db else { return "" }
        return ReferenceRepository(db: db).parameterName(ref)
    }

    /// Joins the non-empty subtitle parts; "—" when all are empty.
    private func subtitle(_ parts: [String?]) -> String {
        let joined = parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return joined.isEmpty ? "—" : joined
    }

    /// Localized label for a maintenance type key ("water_change", …).
    private func maintenanceTypeLabel(_ key: String?) -> String {
        guard let key else { return "" }
        switch key {
        case "water_change": return String(localized: "maintenanceType.waterChange")
        case "filter_maintenance": return String(localized: "maintenanceType.filterMaintenance")
        case "equipment_check": return String(localized: "maintenanceType.equipmentCheck")
        default: return key
        }
    }

    /// Localized label for a plague status key ("observed", …).
    private func plagueStatusLabel(_ key: String?) -> String {
        guard let key else { return "" }
        switch key {
        case "observed": return String(localized: "plagueStatus.observed")
        case "treated": return String(localized: "plagueStatus.treated")
        case "resolved": return String(localized: "plagueStatus.resolved")
        default: return key
        }
    }

    private func rowButton(action: @escaping () -> Void,
                           @ViewBuilder label: () -> some View) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                label()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func section(_ titleKey: LocalizedStringKey,
                         @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(titleKey).font(.headline)
            content()
        }
    }

    private func fetchFish(_ id: String) -> Fish? { guard let db = env.db else { return nil }; return try? FishRepository(db: db).fetch(id: id) }
    private func fetchCoral(_ id: String) -> Coral? { guard let db = env.db else { return nil }; return try? CoralRepository(db: db).fetch(id: id) }
    private func fetchInvertebrate(_ id: String) -> Invertebrate? { guard let db = env.db else { return nil }; return try? InvertebrateRepository(db: db).fetch(id: id) }
    private func fetchMeasurement(_ id: String) -> Measurement? { guard let db = env.db else { return nil }; return try? MeasurementRepository(db: db).fetch(id: id) }
    private func fetchEvent(_ id: String) -> AquariumEvent? { guard let db = env.db else { return nil }; return try? EventRepository(db: db).fetch(id: id) }
    private func fetchDosing(_ id: String) -> Dosing? { guard let db = env.db else { return nil }; return try? DosingMaintenanceRepository(db: db).fetchDosing(id: id) }
    private func fetchMaintenance(_ id: String) -> Maintenance? { guard let db = env.db else { return nil }; return try? DosingMaintenanceRepository(db: db).fetchMaintenance(id: id) }
    private func fetchPlague(_ id: String) -> PlagueRecord? { guard let db = env.db else { return nil }; return try? PlagueRepository(db: db).fetch(id: id) }

    private func reload() {
        guard let db = env.db else { return }
        tank = try? TankRepository(db: db).fetch(id: tankId)
        measurements = (try? MeasurementRepository(db: db).fetchAll(tankId: tankId)) ?? []
        fish = (try? FishRepository(db: db).fetchAll(tankId: tankId)) ?? []
        corals = (try? CoralRepository(db: db).fetchAll(tankId: tankId)) ?? []
        invertebrates = (try? InvertebrateRepository(db: db).fetchAll(tankId: tankId)) ?? []
        events = (try? EventRepository(db: db).fetchAll(tankId: tankId)) ?? []
        dosings = (try? DosingMaintenanceRepository(db: db).fetchAllDosing(tankId: tankId)) ?? []
        maintenances = (try? DosingMaintenanceRepository(db: db).fetchAllMaintenance(tankId: tankId)) ?? []
        plagues = (try? PlagueRepository(db: db).fetchAll(tankId: tankId)) ?? []
        pendingCount = (try? OutboxWriter(db: db).pendingCount()) ?? 0
    }

    private func deleteTank() {
        guard let db = env.db else { return }
        do {
            try TankRepository(db: db).delete(id: tankId)
            dismiss()   // pop back to the list; it reloads on appear
        } catch {
            errorMessage = LocalStoreErrorMapper.map(error).message
        }
    }
}
