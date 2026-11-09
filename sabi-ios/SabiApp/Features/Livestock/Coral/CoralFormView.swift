import SwiftUI

/// Coral stock create/edit form (US1 AS2, FR-001).
///
/// Growth state and polyp condition are free text (not pickers). Growth and
/// polyp history entries are log-style: each Add button writes immediately
/// (own outbox record).
struct CoralFormView: View {

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let tankId: String
    let coral: Coral?
    let onSaved: () -> Void

    @State private var catalogueRef: String?
    @State private var growthState: String
    @State private var polypCondition: String
    @State private var growthHistory: [CoralGrowthEntry] = []
    @State private var polypHistory: [CoralPolypEntry] = []
    @State private var newGrowthText: String = ""
    @State private var newPolypText: String = ""
    @State private var errorMessage: String?
    @State private var showingDeleteConfirmation = false

    init(tankId: String, coral: Coral?, onSaved: @escaping () -> Void) {
        self.tankId = tankId
        self.coral = coral
        self.onSaved = onSaved
        _catalogueRef = State(initialValue: coral?.catalogueRef)
        _growthState = State(initialValue: coral?.growthState ?? "")
        _polypCondition = State(initialValue: coral?.polypCondition ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(LocalizedStringKey("coralForm.catalogue"), selection: $catalogueRef) {
                        ForEach(catalogue) { entry in
                            Text(entry.displayName(locale: .current)).tag(Optional(entry.id))
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("coralForm.catalogue")

                    TextField(LocalizedStringKey("coralForm.growthState"), text: $growthState)
                        .accessibilityIdentifier("coralForm.growthState")

                    TextField(LocalizedStringKey("coralForm.polypCondition"), text: $polypCondition)
                        .accessibilityIdentifier("coralForm.polypCondition")
                }

                if let coral {
                    Section(LocalizedStringKey("coralForm.growthHistory")) {
                        ForEach(growthHistory) { entry in
                            HStack {
                                Text(entry.growth.map { String(format: "%g", $0) } ?? "")
                                Spacer()
                                Text(FormSupport.displayDate(entry.recordedAt))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        HStack {
                            TextField(LocalizedStringKey("coralForm.addGrowth"), text: $newGrowthText)
                                .keyboardType(.decimalPad)
                                .accessibilityIdentifier("coralForm.addGrowth")
                            Button(LocalizedStringKey("common.add")) { addGrowth() }
                                .accessibilityIdentifier("coralForm.addGrowthButton")
                        }
                    }

                    Section(LocalizedStringKey("coralForm.polypHistory")) {
                        ForEach(polypHistory) { entry in
                            HStack {
                                Text(entry.conditionState ?? "")
                                Spacer()
                                Text(FormSupport.displayDate(entry.recordedAt))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        HStack {
                            TextField(LocalizedStringKey("coralForm.addPolyp"), text: $newPolypText)
                                .accessibilityIdentifier("coralForm.addPolyp")
                            Button(LocalizedStringKey("common.add")) { addPolyp() }
                                .accessibilityIdentifier("coralForm.addPolypButton")
                        }
                    }

                    Section {
                        Button(LocalizedStringKey("common.delete"), role: .destructive) {
                            showingDeleteConfirmation = true
                        }
                        .accessibilityIdentifier("coralForm.delete")
                    }
                }
            }
            .navigationTitle(coral == nil ? Text(LocalizedStringKey("coralForm.title.new"))
                                          : Text(LocalizedStringKey("coralForm.title.edit")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(String(localized: "common.cancel")) { dismiss() }
                        .accessibilityIdentifier("coralForm.cancel")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "common.save")) { save() }
                        .accessibilityIdentifier("coralForm.save")
                }
            }
            .confirmationDialog(String(localized: "confirm.deleteTitle"),
                                isPresented: $showingDeleteConfirmation,
                                titleVisibility: .visible) {
                Button(String(localized: "confirm.deleteYes"), role: .destructive) { deleteCoral() }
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
            .onAppear(perform: reloadHistory)
        }
    }

    private var catalogue: [CatalogueEntry] {
        guard let db = env.db else { return [] }
        return (try? ReferenceRepository(db: db).coralCatalogue()) ?? []
    }

    private func save() {
        guard let db = env.db else { return }
        let input = CoralInput(
            catalogueRef: catalogueRef,
            growthState: FormSupport.trimmedOrNil(growthState),
            polypCondition: FormSupport.trimmedOrNil(polypCondition))
        do {
            if let coral {
                _ = try CoralRepository(db: db).update(id: coral.id, input)
            } else {
                _ = try CoralRepository(db: db).create(tankId: tankId, input)
            }
            onSaved()
            dismiss()
        } catch {
            errorMessage = LocalStoreErrorMapper.map(error).message
        }
    }

    private func addGrowth() {
        guard let db = env.db, let coral else { return }
        guard let growth = Double(newGrowthText.trimmingCharacters(in: .whitespaces)),
              growth.isFinite else {
            errorMessage = LocalStoreError.validationFailure("coral: growth must be a number").message
            return
        }
        do {
            _ = try CoralRepository(db: db).addGrowth(coralId: coral.id, growth: growth,
                                                      recordedAt: ISO8601Timestamp.now())
            newGrowthText = ""
            reloadHistory()
            onSaved()
        } catch {
            errorMessage = LocalStoreErrorMapper.map(error).message
        }
    }

    private func addPolyp() {
        guard let db = env.db, let coral else { return }
        guard let conditionState = FormSupport.trimmedOrNil(newPolypText) else {
            errorMessage = LocalStoreError.validationFailure("coral: polyp condition required").message
            return
        }
        do {
            _ = try CoralRepository(db: db).addPolyp(coralId: coral.id, conditionState: conditionState,
                                                     recordedAt: ISO8601Timestamp.now())
            newPolypText = ""
            reloadHistory()
            onSaved()
        } catch {
            errorMessage = LocalStoreErrorMapper.map(error).message
        }
    }

    private func deleteCoral() {
        guard let db = env.db, let coral else { return }
        do {
            try CoralRepository(db: db).delete(id: coral.id)   // cascades to growth + polyp history
            onSaved()
            dismiss()
        } catch {
            errorMessage = LocalStoreErrorMapper.map(error).message
        }
    }

    private func reloadHistory() {
        guard let db = env.db, let coral else { return }
        growthHistory = (try? CoralRepository(db: db).growthHistory(coralId: coral.id)) ?? []
        polypHistory = (try? CoralRepository(db: db).polypHistory(coralId: coral.id)) ?? []
    }
}
