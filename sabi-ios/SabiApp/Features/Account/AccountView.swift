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
    /// The consent VM (US7, T081) — one per account-sheet episode; nil in
    /// local-only mode, where no consent UI exists at all (AS1).
    @State private var consentModel: ConsentViewModel?
    @State private var showingConsent = false

    var body: some View {
        Group {
            if env.account.isSessionUsable {
                signedIn
            } else {
                // Signed out, or the session expired while the device was
                // offline beyond the token's validity (FR-047): prompt
                // re-authentication instead of showing a stale "signed in"
                // form. Local data and pending changes are untouched —
                // sign-in re-issues the token (FR-047/FR-048).
                SignInView()
            }
        }
        // FR-047: re-evaluate the token state on every sheet appearance —
        // the VM is long-lived, so a token that expired while the app ran
        // must not keep rendering the signed-in form.
        .onAppear { env.account.refresh() }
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
                // US7 (T081): open-science consent — a separate, explicit opt-in,
                // shown ONLY with a linked account (local-only mode has no
                // consent UI at all, AS1). State visible at a glance (FR-052).
                if let consentModel {
                    Section {
                        Button {
                            showingConsent = true
                        } label: {
                            LabeledContent(String(localized: "consent.title")) {
                                Text(consentModel.active != nil
                                     ? String(localized: "consent.contributing")
                                     : String(localized: "consent.notContributing"))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("account.consent")
                    }
                }
                Section {
                    // The sheet has no other close affordance (swipe-down is
                    // hard to discover) — every other form sheet offers a
                    // cancel/close button (UI style guide: back navigation).
                    Button(String(localized: "account.close")) {
                        dismiss()
                    }
                    .accessibilityIdentifier("account.close")

                    Button(String(localized: "account.signOut"), role: .destructive) {
                        env.account.signOut()
                        dismiss()
                    }
                    .accessibilityIdentifier("account.signOut")
                }
            }
            .navigationTitle(String(localized: "account.title"))
            .onAppear {
                if consentModel == nil {
                    consentModel = env.makeConsentViewModel()
                }
            }
        }
        .sheet(isPresented: $showingConsent) {
            if let consentModel {
                ConsentView(model: consentModel)
            }
        }
    }
}
