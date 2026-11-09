import SwiftUI

/// Dosing entry create/edit form (US1 AS3, FR-001).
///
/// Interval mode defaults to manual (no interval) — the automatic/interval
/// surface is a later story detail.
struct DosingFormView: View {

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let tankId: String
    let dosing: Dosing?
    let onSaved: () -> Void

    @State private var product: String
    @State private var amountText: String
    @State private var errorMessage: String?
    @State private var showingDeleteConfirmation = false

    init(tankId: String, dosing: Dosing?, onSaved: @escaping () -> Void) {
        self.tankId = tankId
        self.dosing = dosing
        self.onSaved = onSaved
        _product = State(initialValue: dosing?.product ?? "")
        _amountText = State(initialValue: dosing?.amount.map { String(format: "%g", $0) } ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(LocalizedStringKey("dosingForm.product"), text: $product)
                        .accessibilityIdentifier("dosingForm.product")
                    TextField(LocalizedStringKey("dosingForm.amount"), text: $amountText)
                        .keyboardType(.decimalPad)
                        .accessibilityIdentifier("dosingForm.amount")
                }

                if let dosing {
                    Section {
                        Button(LocalizedStringKey("common.delete"), role: .destructive) {
                            showingDeleteConfirmation = true
                        }
                        .accessibilityIdentifier("dosingForm.delete")
                    }
                }
            }
            .navigationTitle(dosing == nil ? Text(LocalizedStringKey("dosingForm.title.new"))
                                           : Text(LocalizedStringKey("dosingForm.title.edit")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(String(localized: "common.cancel")) { dismiss() }
                        .accessibilityIdentifier("dosingForm.cancel")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "common.save")) { save() }
                        .accessibilityIdentifier("dosingForm.save")
                }
            }
            .confirmationDialog(String(localized: "confirm.deleteTitle"),
                                isPresented: $showingDeleteConfirmation,
                                titleVisibility: .visible) {
                Button(String(localized: "confirm.deleteYes"), role: .destructive) { deleteDosing() }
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

    private func save() {
        guard let db = env.db else { return }
        let input = DosingInput(
            product: FormSupport.trimmedOrNil(product),
            amount: Double(amountText.trimmingCharacters(in: .whitespaces)),
            unit: dosing?.unit,
            dosedAt: dosing?.dosedAt ?? ISO8601Timestamp.now(),
            intervalMode: dosing?.intervalMode ?? "manual",
            intervalDays: dosing?.intervalDays)
        do {
            if let dosing {
                _ = try DosingMaintenanceRepository(db: db).updateDosing(id: dosing.id, input)
            } else {
                _ = try DosingMaintenanceRepository(db: db).createDosing(tankId: tankId, input)
            }
            onSaved()
            dismiss()
        } catch {
            errorMessage = LocalStoreErrorMapper.map(error).message
        }
    }

    private func deleteDosing() {
        guard let db = env.db, let dosing else { return }
        do {
            try DosingMaintenanceRepository(db: db).deleteDosing(id: dosing.id)
            onSaved()
            dismiss()
        } catch {
            errorMessage = LocalStoreErrorMapper.map(error).message
        }
    }
}
