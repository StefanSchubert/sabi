import SwiftUI

/// Measurement create/edit form (US1 AS3, FR-001).
///
/// The unit is derived from the selected parameter's `unit_ref` (display only —
/// stored as a logical reference, FR-009). The timestamp defaults to now.
struct MeasurementFormView: View {

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let tankId: String
    let measurement: Measurement?
    let onSaved: () -> Void

    @State private var parameterRef: String?
    @State private var valueText: String
    @State private var errorMessage: String?
    @State private var showingDeleteConfirmation = false

    init(tankId: String, measurement: Measurement?, onSaved: @escaping () -> Void) {
        self.tankId = tankId
        self.measurement = measurement
        self.onSaved = onSaved
        _parameterRef = State(initialValue: measurement?.parameterRef)
        _valueText = State(initialValue: measurement.map { String(format: "%g", $0.value) } ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(LocalizedStringKey("measurementForm.parameter"), selection: $parameterRef) {
                        ForEach(parameters) { parameter in
                            Text(parameter.displayName).tag(Optional(parameter.id))
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("measurementForm.parameter")

                    TextField(LocalizedStringKey("measurementForm.value"), text: $valueText)
                        .keyboardType(.decimalPad)
                        .accessibilityIdentifier("measurementForm.value")

                    if let unit = selectedUnit {
                        LabeledContent(LocalizedStringKey("measurementForm.unit"), value: unit)
                    }
                }

                if let measurement {
                    Section {
                        Button(LocalizedStringKey("common.delete"), role: .destructive) {
                            showingDeleteConfirmation = true
                        }
                        .accessibilityIdentifier("measurementForm.delete")
                    }
                }
            }
            .navigationTitle(measurement == nil ? Text(LocalizedStringKey("measurementForm.title.new"))
                                                : Text(LocalizedStringKey("measurementForm.title.edit")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(String(localized: "common.cancel")) { dismiss() }
                        .accessibilityIdentifier("measurementForm.cancel")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "common.save")) { save() }
                        .accessibilityIdentifier("measurementForm.save")
                }
            }
            .confirmationDialog(String(localized: "confirm.deleteTitle"),
                                isPresented: $showingDeleteConfirmation,
                                titleVisibility: .visible) {
                Button(String(localized: "confirm.deleteYes"), role: .destructive) { deleteMeasurement() }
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
        }
    }

    private var parameters: [ParameterRef] {
        guard let db = env.db else { return [] }
        return (try? ReferenceRepository(db: db).parameters()) ?? []
    }

    /// The unit_ref of the selected parameter (logical reference, FR-009).
    private var selectedUnitRef: String? {
        guard let db = env.db, let parameterRef else { return nil }
        let reference = ReferenceRepository(db: db)
        return (try? reference.parameters())?.first { $0.id == parameterRef }?.unitRef
    }

    /// The display name of the selected parameter's unit ("" when unknown).
    private var selectedUnit: String? {
        guard let db = env.db, let unitRef = selectedUnitRef else { return nil }
        let name = (try? ReferenceRepository(db: db).units())?.first { $0.id == unitRef }?.displayName
        return (name?.isEmpty == false) ? name : nil
    }

    private func save() {
        guard let db = env.db else { return }
        guard let parameterRef else {
            errorMessage = LocalStoreError.validationFailure("measurement: parameter required").message
            return
        }
        guard let value = Double(valueText.trimmingCharacters(in: .whitespaces)), value.isFinite else {
            errorMessage = LocalStoreError.validationFailure("measurement: value must be finite").message
            return
        }
        let input = MeasurementInput(
            parameterRef: parameterRef,
            value: value,
            unitRef: selectedUnitRef,   // logical reference (FR-009)
            measuredAt: measurement?.measuredAt ?? ISO8601Timestamp.now())
        do {
            if let measurement {
                _ = try MeasurementRepository(db: db).update(id: measurement.id, input)
            } else {
                _ = try MeasurementRepository(db: db).create(tankId: tankId, input)
            }
            onSaved()
            dismiss()
        } catch {
            errorMessage = LocalStoreErrorMapper.map(error).message
        }
    }

    private func deleteMeasurement() {
        guard let db = env.db, let measurement else { return }
        do {
            try MeasurementRepository(db: db).delete(id: measurement.id)
            onSaved()
            dismiss()
        } catch {
            errorMessage = LocalStoreErrorMapper.map(error).message
        }
    }
}
