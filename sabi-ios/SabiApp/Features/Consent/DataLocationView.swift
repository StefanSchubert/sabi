import SwiftUI

/// "Where is my data?" (US7, T082) — the plain-language explanation of the
/// three strictly separated states (FR-054): local storage, account
/// synchronization, and the optional open-science contribution — and how to
/// change each state. Reachable in ANY state (toolbar entry point, AS5):
/// signed out or in, with or without a consent.
struct DataLocationView: View {

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(String(localized: "dataLocation.localDetail"))
                } header: {
                    Label(String(localized: "dataLocation.localTitle"), systemImage: "iphone")
                }

                Section {
                    Text(String(localized: "dataLocation.syncDetail"))
                    LabeledContent(String(localized: "dataLocation.accountState")) {
                        Text(env.account.isSignedIn
                             ? String(localized: "dataLocation.accountLinked")
                             : String(localized: "dataLocation.accountNotLinked"))
                        .foregroundStyle(.secondary)
                    }
                } header: {
                    Label(String(localized: "dataLocation.syncTitle"), systemImage: "person.circle")
                }

                Section {
                    Text(String(localized: "dataLocation.openScienceDetail"))
                } header: {
                    Label(String(localized: "dataLocation.openScienceTitle"), systemImage: "leaf")
                }

                Section {
                    Text(String(localized: "dataLocation.manage"))
                }
            }
            .navigationTitle(String(localized: "dataLocation.title"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "common.ok")) { dismiss() }
                }
            }
        }
    }
}
