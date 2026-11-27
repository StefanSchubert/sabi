import SwiftUI

/// Account screen (US2): the sign-in entry point when signed out, and the
/// account state + sign-out action when signed in. Presented as a sheet from
/// the toolbar — the app is local-only by default, so this is an opt-in flow
/// (FR-014), never a gate.
///
/// US4: when the account link is in `pending_merge`, the merge review takes
/// over the sheet — sync stays blocked (gate) until it completes or is
/// cancelled. A fresh view model is built per linking episode (sign-in).
struct AccountView: View {

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    /// The merge review VM (US4) — one per `pendingMerge` episode.
    @State private var mergeModel: MergeReviewViewModel?

    var body: some View {
        Group {
            if env.account.isSignedIn {
                signedIn
            } else {
                SignInView()
            }
        }
        .onChange(of: env.account.linkState) { _, newState in
            if newState == .pendingMerge {
                // A new linking episode (sign-in) — a FRESH VM, so no stale
                // phase from a previous episode can leak into the review.
                mergeModel = env.makeMergeReviewViewModel()
            } else {
                mergeModel = nil
            }
        }
    }

    @ViewBuilder
    private var signedIn: some View {
        if env.account.linkState == .pendingMerge, let mergeModel {
            MergeReviewView(model: mergeModel)
        } else if env.account.linkState == .pendingMerge {
            // First render of a pending link (e.g. app restart with an open
            // review): build the VM; the re-render picks it up. If the factory
            // cannot build one (no store), the gate blocks sync regardless.
            Color.clear
                .onAppear { mergeModel = env.makeMergeReviewViewModel() }
        } else {
            accountForm
        }
    }

    private var accountForm: some View {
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
