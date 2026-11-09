import SwiftUI

/// Plague / disease record create/edit form (US1, FR-001).
///
/// The status is a menu picker with an optional selection (no default — the
/// trigger shows "Status", which never collides with an option label).
/// Canonical keys are stored ("observed" / "treated" / "resolved"); the row
/// display maps them to localized labels. Treatments are log-style entries:
/// the Add button writes immediately (own outbox record).
struct PlagueFormView: View {

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let tankId: String
    let plague: PlagueRecord?
    let onSaved: () -> Void

    @State private var plagueType: String
    @State private var status: String?
    @State private var treatments: [Treatment] = []
    @State private var newRemedyText: String = ""
    @State private var errorMessage: String?
    @State private var showingDeleteConfirmation = false

    init(tankId: String, plague: PlagueRecord?, onSaved: @escaping () -> Void) {
        self.tankId = tankId
        self.plague = plague
        self.onSaved = onSaved
        _plagueType = State(initialValue: plague?.plagueType ?? "")
        _status = State(initialValue: plague?.status)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(LocalizedStringKey("plagueForm.type"), text: $plagueType)
                        .accessibilityIdentifier("plagueForm.type")

                    Picker(LocalizedStringKey("plagueForm.status"), selection: $status) {
                        Text(LocalizedStringKey("plagueStatus.observed")).tag(Optional("observed"))
                        Text(LocalizedStringKey("plagueStatus.treated")).tag(Optional("treated"))
                        Text(LocalizedStringKey("plagueStatus.resolved")).tag(Optional("resolved"))
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("plagueForm.status")
                }

                if let plague {
                    Section(LocalizedStringKey("plagueForm.treatments")) {
                        ForEach(treatments) { entry in
                            HStack {
                                Text(entry.remedy ?? "")
                                Spacer()
                                Text(FormSupport.displayDate(entry.appliedAt))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        HStack {
                            TextField(LocalizedStringKey("plagueForm.addTreatment"), text: $newRemedyText)
                                .accessibilityIdentifier("plagueForm.addTreatment")
                            Button(LocalizedStringKey("common.add")) { addTreatment() }
                                .accessibilityIdentifier("plagueForm.addTreatmentButton")
                        }
                    }

                    Section {
                        Button(LocalizedStringKey("common.delete"), role: .destructive) {
                            showingDeleteConfirmation = true
                        }
                        .accessibilityIdentifier("plagueForm.delete")
                    }
                }
            }
            .navigationTitle(plague == nil ? Text(LocalizedStringKey("plagueForm.title.new"))
                                           : Text(LocalizedStringKey("plagueForm.title.edit")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(String(localized: "common.cancel")) { dismiss() }
                        .accessibilityIdentifier("plagueForm.cancel")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "common.save")) { save() }
                        .accessibilityIdentifier("plagueForm.save")
                }
            }
            .confirmationDialog(String(localized: "confirm.deleteTitle"),
                                isPresented: $showingDeleteConfirmation,
                                titleVisibility: .visible) {
                Button(String(localized: "confirm.deleteYes"), role: .destructive) { deletePlague() }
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
            .onAppear(perform: reloadTreatments)
        }
    }

    private func save() {
        guard let db = env.db else { return }
        let input = PlagueInput(
            plagueType: FormSupport.trimmedOrNil(plagueType) ?? "",
            status: status,
            observedAt: plague?.observedAt ?? ISO8601Timestamp.now())
        do {
            if let plague {
                _ = try PlagueRepository(db: db).update(id: plague.id, input)
            } else {
                _ = try PlagueRepository(db: db).create(tankId: tankId, input)
            }
            onSaved()
            dismiss()
        } catch {
            errorMessage = LocalStoreErrorMapper.map(error).message
        }
    }

    /// Appends a treatment — written immediately, like a log (US1 AS2/AS3).
    private func addTreatment() {
        guard let db = env.db, let plague else { return }
        guard let remedy = FormSupport.trimmedOrNil(newRemedyText) else {
            errorMessage = LocalStoreError.validationFailure("plague: treatment required").message
            return
        }
        do {
            _ = try PlagueRepository(db: db).addTreatment(
                plagueId: plague.id, remedy: remedy, appliedAt: ISO8601Timestamp.now())
            newRemedyText = ""
            reloadTreatments()
            onSaved()   // parent updates the pending badge
        } catch {
            errorMessage = LocalStoreErrorMapper.map(error).message
        }
    }

    private func deletePlague() {
        guard let db = env.db, let plague else { return }
        do {
            try PlagueRepository(db: db).delete(id: plague.id)   // cascades to treatments
            onSaved()
            dismiss()
        } catch {
            errorMessage = LocalStoreErrorMapper.map(error).message
        }
    }

    private func reloadTreatments() {
        guard let db = env.db, let plague else { return }
        treatments = (try? PlagueRepository(db: db).treatments(plagueId: plague.id)) ?? []
    }
}
