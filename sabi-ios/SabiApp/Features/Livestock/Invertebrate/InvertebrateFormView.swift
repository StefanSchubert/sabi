import SwiftUI

/// Invertebrate stock create/edit form (US1 AS2, FR-001).
///
/// Water sensitivity is a log-style range (parameter + min/max), written
/// immediately by the Add button (own outbox record).
struct InvertebrateFormView: View {

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let tankId: String
    let invertebrate: Invertebrate?
    let onSaved: () -> Void

    @State private var catalogueRef: String?
    @State private var role: String
    @State private var sensitivities: [WaterSensitivity] = []
    @State private var sensitivityParameter: String?
    @State private var sensitivityMinText: String = ""
    @State private var sensitivityMaxText: String = ""
    @State private var errorMessage: String?
    @State private var showingDeleteConfirmation = false

    init(tankId: String, invertebrate: Invertebrate?, onSaved: @escaping () -> Void) {
        self.tankId = tankId
        self.invertebrate = invertebrate
        self.onSaved = onSaved
        _catalogueRef = State(initialValue: invertebrate?.catalogueRef)
        _role = State(initialValue: invertebrate?.ecologicalRoles.joined(separator: ", ") ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(LocalizedStringKey("invertebrateForm.catalogue"), selection: $catalogueRef) {
                        ForEach(catalogue) { entry in
                            Text(entry.displayName(locale: .current)).tag(Optional(entry.id))
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("invertebrateForm.catalogue")

                    TextField(LocalizedStringKey("invertebrateForm.role"), text: $role)
                        .accessibilityIdentifier("invertebrateForm.role")
                }

                if let invertebrate {
                    Section(LocalizedStringKey("invertebrateForm.sensitivities")) {
                        ForEach(sensitivities) { entry in
                            HStack {
                                Text(parameterName(entry.parameterRef))
                                Spacer()
                                Text(rangeText(entry))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Picker(LocalizedStringKey("invertebrateForm.sensitivityParameter"),
                               selection: $sensitivityParameter) {
                            ForEach(parameters) { parameter in
                                Text(parameter.displayName).tag(Optional(parameter.id))
                            }
                        }
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("invertebrateForm.sensitivityParameter")

                        TextField(LocalizedStringKey("invertebrateForm.sensitivityMin"), text: $sensitivityMinText)
                            .keyboardType(.decimalPad)
                            .accessibilityIdentifier("invertebrateForm.sensitivityMin")

                        TextField(LocalizedStringKey("invertebrateForm.sensitivityMax"), text: $sensitivityMaxText)
                            .keyboardType(.decimalPad)
                            .accessibilityIdentifier("invertebrateForm.sensitivityMax")

                        Button(LocalizedStringKey("common.add")) { addSensitivity() }
                            .accessibilityIdentifier("invertebrateForm.addSensitivityButton")
                    }

                    Section {
                        Button(LocalizedStringKey("common.delete"), role: .destructive) {
                            showingDeleteConfirmation = true
                        }
                        .accessibilityIdentifier("invertebrateForm.delete")
                    }
                }
            }
            .navigationTitle(invertebrate == nil ? Text(LocalizedStringKey("invertebrateForm.title.new"))
                                                 : Text(LocalizedStringKey("invertebrateForm.title.edit")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(String(localized: "common.cancel")) { dismiss() }
                        .accessibilityIdentifier("invertebrateForm.cancel")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "common.save")) { save() }
                        .accessibilityIdentifier("invertebrateForm.save")
                }
            }
            .confirmationDialog(String(localized: "confirm.deleteTitle"),
                                isPresented: $showingDeleteConfirmation,
                                titleVisibility: .visible) {
                Button(String(localized: "confirm.deleteYes"), role: .destructive) { deleteInvertebrate() }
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
            .onAppear(perform: reloadSensitivities)
        }
    }

    private var catalogue: [CatalogueEntry] {
        guard let db = env.db else { return [] }
        return (try? ReferenceRepository(db: db).invertebrateCatalogue()) ?? []
    }

    private var parameters: [ParameterRef] {
        guard let db = env.db else { return [] }
        return (try? ReferenceRepository(db: db).parameters()) ?? []
    }

    private func parameterName(_ ref: String?) -> String {
        guard let db = env.db else { return "" }
        return ReferenceRepository(db: db).parameterName(ref)
    }

    private func rangeText(_ entry: WaterSensitivity) -> String {
        let min = entry.minValue.map { String(format: "%g", $0) } ?? "?"
        let max = entry.maxValue.map { String(format: "%g", $0) } ?? "?"
        return "\(min) – \(max)"
    }

    private func save() {
        guard let db = env.db else { return }
        let roles = role
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let input = InvertebrateInput(
            catalogueRef: catalogueRef,
            ecologicalRole: roles.isEmpty ? nil : roles)
        do {
            if let invertebrate {
                _ = try InvertebrateRepository(db: db).update(id: invertebrate.id, input)
            } else {
                _ = try InvertebrateRepository(db: db).create(tankId: tankId, input)
            }
            onSaved()
            dismiss()
        } catch {
            errorMessage = LocalStoreErrorMapper.map(error).message
        }
    }

    private func addSensitivity() {
        guard let db = env.db, let invertebrate else { return }
        guard let parameterRef = sensitivityParameter else {
            errorMessage = LocalStoreError.validationFailure("invertebrate: parameter required").message
            return
        }
        guard let minValue = Double(sensitivityMinText.trimmingCharacters(in: .whitespaces)),
              let maxValue = Double(sensitivityMaxText.trimmingCharacters(in: .whitespaces)),
              minValue.isFinite, maxValue.isFinite else {
            errorMessage = LocalStoreError.validationFailure("invertebrate: min/max must be numbers").message
            return
        }
        do {
            _ = try InvertebrateRepository(db: db).addSensitivity(
                invertebrateId: invertebrate.id, parameterRef: parameterRef,
                minValue: minValue, maxValue: maxValue, unitRef: nil)
            sensitivityParameter = nil
            sensitivityMinText = ""
            sensitivityMaxText = ""
            reloadSensitivities()
            onSaved()
        } catch {
            errorMessage = LocalStoreErrorMapper.map(error).message
        }
    }

    private func deleteInvertebrate() {
        guard let db = env.db, let invertebrate else { return }
        do {
            try InvertebrateRepository(db: db).delete(id: invertebrate.id)   // cascades to sensitivities
            onSaved()
            dismiss()
        } catch {
            errorMessage = LocalStoreErrorMapper.map(error).message
        }
    }

    private func reloadSensitivities() {
        guard let db = env.db, let invertebrate else { return }
        sensitivities = (try? InvertebrateRepository(db: db).sensitivities(invertebrateId: invertebrate.id)) ?? []
    }
}
