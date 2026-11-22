import SwiftUI

/// Tank create/edit form (US1 AS1/AS4, FR-001).
///
/// Shared form: `tank == nil` creates, otherwise edits. Water type and
/// ecosystem are segmented pickers; the first segments are valid defaults so a
/// tank can be created with name + volume only (SC-002).
struct TankFormView: View {

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let tank: Tank?
    let onSaved: () -> Void

    @State private var name: String
    @State private var volumeText: String
    @State private var waterType: String
    @State private var ecosystem: String
    @State private var errorMessage: String?

    init(tank: Tank?, onSaved: @escaping () -> Void) {
        self.tank = tank
        self.onSaved = onSaved
        _name = State(initialValue: tank?.name ?? "")
        _volumeText = State(initialValue: tank?.volume.map(String.init) ?? "")
        _waterType = State(initialValue: tank?.waterType ?? "saltwater")
        _ecosystem = State(initialValue: tank?.ecosystemType ?? "reef")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(String(localized: "tankForm.name"), text: $name)
                        .accessibilityIdentifier("tankForm.name")
                    TextField(String(localized: "tankForm.volume"), text: $volumeText)
                        .keyboardType(.numberPad)
                        .accessibilityIdentifier("tankForm.volume")
                }
                Section {
                    Picker(String(localized: "tankForm.waterType"), selection: $waterType) {
                        Text(LocalizedStringKey("waterType.saltwater")).tag("saltwater")
                        Text(LocalizedStringKey("waterType.freshwater")).tag("freshwater")
                    }
                    .pickerStyle(.segmented)
                    Picker(String(localized: "tankForm.ecosystem"), selection: $ecosystem) {
                        Text(LocalizedStringKey("ecosystem.reef")).tag("reef")
                        Text(LocalizedStringKey("ecosystem.planted")).tag("planted")
                        Text(LocalizedStringKey("ecosystem.other")).tag("other")
                    }
                    .pickerStyle(.segmented)
                }
            }
            .navigationTitle(tank == nil ? Text(LocalizedStringKey("tankForm.title.new"))
                                         : Text(LocalizedStringKey("tankForm.title.edit")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(String(localized: "common.cancel")) { dismiss() }
                        .accessibilityIdentifier("tankForm.cancel")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "common.save")) { save() }
                        .accessibilityIdentifier("tankForm.save")
                }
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
        E2EDebug.log("save() entered: db=\(env.db != nil) name=\"\(name)\" volumeText=\"\(volumeText)\" waterType=\(waterType) ecosystem=\(ecosystem)")
        guard let db = env.db else {
            E2EDebug.log("save() ABORT: env.db is nil")
            return
        }
        let input = TankInput(
            name: name,
            volume: Int64(volumeText.trimmingCharacters(in: .whitespaces)),
            sizeUnit: tank?.sizeUnit,
            waterType: waterType,
            ecosystemType: ecosystem)
        do {
            if let tank {
                _ = try TankRepository(db: db).update(id: tank.id, input)
            } else {
                _ = try TankRepository(db: db).create(input)
            }
            E2EDebug.log("save() OK: tank persisted")
            onSaved()
            dismiss()
        } catch {
            E2EDebug.log("save() THREW: \(error)")
            errorMessage = LocalStoreErrorMapper.map(error).message
        }
    }
}
