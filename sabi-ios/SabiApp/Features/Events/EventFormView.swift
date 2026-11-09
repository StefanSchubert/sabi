import SwiftUI

/// Aquarium event create/edit form (US1 AS3, FR-001).
///
/// Type and description are free text; the timestamp defaults to now.
struct EventFormView: View {

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let tankId: String
    let event: AquariumEvent?
    let onSaved: () -> Void

    @State private var eventType: String
    @State private var descriptionText: String
    @State private var errorMessage: String?
    @State private var showingDeleteConfirmation = false

    init(tankId: String, event: AquariumEvent?, onSaved: @escaping () -> Void) {
        self.tankId = tankId
        self.event = event
        self.onSaved = onSaved
        _eventType = State(initialValue: event?.eventType ?? "")
        _descriptionText = State(initialValue: event?.description ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(LocalizedStringKey("eventForm.type"), text: $eventType)
                        .accessibilityIdentifier("eventForm.type")
                    TextField(LocalizedStringKey("eventForm.description"), text: $descriptionText, axis: .vertical)
                        .accessibilityIdentifier("eventForm.description")
                }

                if let event {
                    Section {
                        Button(LocalizedStringKey("common.delete"), role: .destructive) {
                            showingDeleteConfirmation = true
                        }
                        .accessibilityIdentifier("eventForm.delete")
                    }
                }
            }
            .navigationTitle(event == nil ? Text(LocalizedStringKey("eventForm.title.new"))
                                          : Text(LocalizedStringKey("eventForm.title.edit")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(String(localized: "common.cancel")) { dismiss() }
                        .accessibilityIdentifier("eventForm.cancel")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "common.save")) { save() }
                        .accessibilityIdentifier("eventForm.save")
                }
            }
            .confirmationDialog(String(localized: "confirm.deleteTitle"),
                                isPresented: $showingDeleteConfirmation,
                                titleVisibility: .visible) {
                Button(String(localized: "confirm.deleteYes"), role: .destructive) { deleteEvent() }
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
        let input = EventInput(
            eventType: FormSupport.trimmedOrNil(eventType),
            description: FormSupport.trimmedOrNil(descriptionText),
            occurredAt: event?.occurredAt ?? ISO8601Timestamp.now())
        do {
            if let event {
                _ = try EventRepository(db: db).update(id: event.id, input)
            } else {
                _ = try EventRepository(db: db).create(tankId: tankId, input)
            }
            onSaved()
            dismiss()
        } catch {
            errorMessage = LocalStoreErrorMapper.map(error).message
        }
    }

    private func deleteEvent() {
        guard let db = env.db, let event else { return }
        do {
            try EventRepository(db: db).delete(id: event.id)
            onSaved()
            dismiss()
        } catch {
            errorMessage = LocalStoreErrorMapper.map(error).message
        }
    }
}
