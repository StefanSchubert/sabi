import SwiftUI

/// Account screen (US2): the sign-in entry point when signed out, and the
/// account state + sign-out action when signed in. Presented as a sheet from
/// the toolbar — the app is local-only by default, so this is an opt-in flow
/// (FR-014), never a gate.
struct AccountView: View {

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if env.account.isSignedIn {
            signedIn
        } else {
            SignInView()
        }
    }

    private var signedIn: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent(String(localized: "account.signedInAs")) {
                        Text(env.account.email ?? "")
                            .accessibilityIdentifier("account.email")
                    }
                }
                Section {
                    Button(String(localized: "account.signOut"), role: .destructive) {
                        env.account.signOut()
                        dismiss()
                    }
                    .accessibilityIdentifier("account.signOut")
                }
            }
            .navigationTitle(String(localized: "account.title"))
        }
    }
}
