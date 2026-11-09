import SwiftUI

/// Maintenance entry create/edit form (US1 AS3, FR-001).
///
/// The type is a menu picker (optional selection; the trigger shows "Type",
/// which never collides with an option label). The note is free text and is
/// packed into the JSON `details` column.
struct MaintenanceFormView: View {

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let tankId: String
    let maintenance: Maintenance?
    let onSaved: () -> Void

    @State private var type: String?
    @State private var note: String
    @State private var errorMessage: String?
    @State private var showingDeleteConfirmation = false

    init(tankId: String, maintenance: Maintenance?, onSaved: @escaping () -> Void) {
        self.tankId = tankId
        self.maintenance = maintenance
        self.onSaved = onSaved
        _type = State(initialValue: maintenance?.type)
        _note = State(initialValue: maintenance?.note ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(LocalizedStringKey("maintenanceForm.type"), selection: $type) {
                        Text(LocalizedStringKey("maintenanceType.waterChange")).tag(Optional("water_change"))
                        Text(LocalizedStringKey("maintenanceType.filterMaintenance")).tag(Optional("filter_maintenance"))
                        Text(LocalizedStringKey("maintenanceType.equipmentCheck")).tag(Optional("equipment_check"))
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("maintenanceForm.type")

                    TextField(LocalizedStringKey("maintenanceForm.note"), text: $note, axis: .vertical)
                        .accessibilityIdentifier("maintenanceForm.note")
                }

                if let maintenance {
                    Section {
                        Button(LocalizedStringKey("common.delete"), role: .destructive) {
                            showingDeleteConfirmation = true
                        }
                        .accessibilityIdentifier("maintenanceForm.delete")
                    }
                }
            }
            .navigationTitle(maintenance == nil ? Text(LocalizedStringKey("maintenanceForm.title.new"))
                                                : Text(LocalizedStringKey("maintenanceForm.title.edit")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(String(localized: "common.cancel")) { dismiss() }
                        .accessibilityIdentifier("maintenanceForm.cancel")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "common.save")) { save() }
                        .accessibilityIdentifier("maintenanceForm.save")
                }
            }
            .confirmationDialog(String(localized: "confirm.deleteTitle"),
                                isPresented: $showingDeleteConfirmation,
                                titleVisibility: .visible) {
                Button(String(localized: "confirm.deleteYes"), role: .destructive) { deleteMaintenance() }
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
        let input = MaintenanceInput(
            type: type,
            occurredAt: maintenance?.occurredAt ?? ISO8601Timestamp.now(),
            note: FormSupport.trimmedOrNil(note))
        do {
            if let maintenance {
                _ = try DosingMaintenanceRepository(db: db).updateMaintenance(id: maintenance.id, input)
            } else {
                _ = try DosingMaintenanceRepository(db: db).createMaintenance(tankId: tankId, input)
            }
            onSaved()
            dismiss()
        } catch {
            errorMessage = LocalStoreErrorMapper.map(error).message
        }
    }

    private func deleteMaintenance() {
        guard let db = env.db, let maintenance else { return }
        do {
            try DosingMaintenanceRepository(db: db).deleteMaintenance(id: maintenance.id)
            onSaved()
            dismiss()
        } catch {
            errorMessage = LocalStoreErrorMapper.map(error).message
        }
    }
}
