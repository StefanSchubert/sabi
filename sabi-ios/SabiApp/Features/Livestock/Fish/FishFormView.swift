import SwiftUI

/// Fish stock create/edit form (US1 AS2, FR-001).
///
/// Shared form: `fish == nil` creates, otherwise edits. The catalogue picker is
/// a menu with an optional selection (no default — the trigger shows the
/// "Species" label, which never collides with an option label). Size-history
/// entries are log-style: the Add button writes immediately (own outbox record).
struct FishFormView: View {

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let tankId: String
    let fish: Fish?
    let onSaved: () -> Void

    @State private var catalogueRef: String?
    @State private var role: String
    @State private var sizeText: String
    @State private var history: [FishSizeEntry] = []
    @State private var newSizeText: String = ""
    @State private var errorMessage: String?
    @State private var showingDeleteConfirmation = false

    init(tankId: String, fish: Fish?, onSaved: @escaping () -> Void) {
        self.tankId = tankId
        self.fish = fish
        self.onSaved = onSaved
        _catalogueRef = State(initialValue: fish?.catalogueRef)
        _role = State(initialValue: fish?.role ?? "")
        _sizeText = State(initialValue: fish?.size.map(String.init) ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(LocalizedStringKey("fishForm.catalogue"), selection: $catalogueRef) {
                        ForEach(catalogue) { entry in
                            Text(entry.displayName(locale: .current)).tag(Optional(entry.id))
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("fishForm.catalogue")

                    TextField(LocalizedStringKey("fishForm.role"), text: $role)
                        .accessibilityIdentifier("fishForm.role")

                    TextField(LocalizedStringKey("fishForm.size"), text: $sizeText)
                        .keyboardType(.numberPad)
                        .accessibilityIdentifier("fishForm.size")
                }

                if let fish {
                    Section(LocalizedStringKey("fishForm.sizeHistory")) {
                        ForEach(history) { entry in
                            HStack {
                                Text("\(entry.size)")
                                Spacer()
                                Text(FormSupport.displayDate(entry.measuredAt))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        HStack {
                            TextField(LocalizedStringKey("fishForm.addSize"), text: $newSizeText)
                                .keyboardType(.numberPad)
                                .accessibilityIdentifier("fishForm.addSize")
                            Button(LocalizedStringKey("common.add")) { addSize() }
                                .accessibilityIdentifier("fishForm.addSizeButton")
                        }
                    }

                    Section {
                        Button(LocalizedStringKey("common.delete"), role: .destructive) {
                            showingDeleteConfirmation = true
                        }
                        .accessibilityIdentifier("fishForm.delete")
                    }
                }
            }
            .navigationTitle(fish == nil ? Text(LocalizedStringKey("fishForm.title.new"))
                                         : Text(LocalizedStringKey("fishForm.title.edit")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(String(localized: "common.cancel")) { dismiss() }
                        .accessibilityIdentifier("fishForm.cancel")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "common.save")) { save() }
                        .accessibilityIdentifier("fishForm.save")
                }
            }
            .confirmationDialog(String(localized: "confirm.deleteTitle"),
                                isPresented: $showingDeleteConfirmation,
                                titleVisibility: .visible) {
                Button(String(localized: "confirm.deleteYes"), role: .destructive) { deleteFish() }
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
        return (try? ReferenceRepository(db: db).fishCatalogue()) ?? []
    }

    private func save() {
        guard let db = env.db else { return }
        let input = FishInput(
            catalogueRef: catalogueRef,
            role: FormSupport.trimmedOrNil(role),
            size: Int64(sizeText.trimmingCharacters(in: .whitespaces)),
            sizeUnit: fish?.sizeUnit)
        do {
            if let fish {
                _ = try FishRepository(db: db).update(id: fish.id, input)
            } else {
                _ = try FishRepository(db: db).create(tankId: tankId, input)
            }
            onSaved()
            dismiss()
        } catch {
            errorMessage = LocalStoreErrorMapper.map(error).message
        }
    }

    /// Appends a size-history entry — written immediately, like a log (AS2).
    private func addSize() {
        guard let db = env.db, let fish else { return }
        guard let size = Int64(newSizeText.trimmingCharacters(in: .whitespaces)), size >= 0 else {
            errorMessage = LocalStoreError.validationFailure("fish: size must be >= 0").message
            return
        }
        do {
            _ = try FishRepository(db: db).addSize(fishId: fish.id, size: size,
                                                   measuredAt: ISO8601Timestamp.now())
            newSizeText = ""
            reloadHistory()
            onSaved()   // parent updates the pending badge
        } catch {
            errorMessage = LocalStoreErrorMapper.map(error).message
        }
    }

    private func deleteFish() {
        guard let db = env.db, let fish else { return }
        do {
            try FishRepository(db: db).delete(id: fish.id)   // cascades to size history
            onSaved()
            dismiss()
        } catch {
            errorMessage = LocalStoreErrorMapper.map(error).message
        }
    }

    private func reloadHistory() {
        guard let db = env.db, let fish else { return }
        history = (try? FishRepository(db: db).sizeHistory(fishId: fish.id)) ?? []
    }
}
