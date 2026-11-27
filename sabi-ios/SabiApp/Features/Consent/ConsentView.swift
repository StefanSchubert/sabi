import Foundation
import SwiftUI

/// Open-science consent state (US7, T081) — the grant/revoke actions and the
/// current state, readable at a glance (FR-052). One instance per account
/// sheet episode (rebuilt when the sheet opens), like `MergeReviewViewModel`.
///
/// The VM is main-actor bound: consent writes are UI-driven and serialized,
/// which is what the `PrivacyStateManager`/`ConsentService` read-then-write
/// validation relies on.
@MainActor @Observable
final class ConsentViewModel {

    private let service: ConsentService

    /// The active (unrevoked) open-science consent, if any.
    private(set) var active: ConsentRecord?
    /// The last workflow failure (a storage error) — surfaced in the UI.
    private(set) var lastError: String?

    init(service: ConsentService) {
        self.service = service
        refresh()
    }

    /// Whether the open-science contribution is active.
    var isActive: Bool { active != nil }

    /// Grants the open-science consent (S1 → S2, T083). Only reachable with a
    /// linked account — the UI is not offered in local-only mode (AS1).
    func grant() {
        do {
            try service.grant()
            lastError = nil
            refresh()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Revokes the open-science consent (S2 → S1) — takes effect immediately
    /// locally and is enqueued for the server (FR-053/AS4).
    func revoke() {
        do {
            try service.revoke()
            lastError = nil
            refresh()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Re-reads the active consent (e.g. after a grant/revoke).
    func refresh() {
        active = try? service.activeConsent(for: .openScience)
    }
}

/// The consent screen (US7, T081) — grant/revoke the open-science
/// contribution, current state visible at a glance (FR-052/FR-053).
/// Presented as a sheet from the account view — only reachable with a linked
/// account (local-only mode shows no consent UI at all, AS1).
struct ConsentView: View {

    let model: ConsentViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingRevoke = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let record = model.active {
                        LabeledContent(String(localized: "consent.contributing")) {
                            Text(Self.dateText(for: record.grantedAt))
                        }
                        .accessibilityIdentifier("consent.stateActive")
                    } else {
                        LabeledContent(String(localized: "consent.notContributing")) {
                            Text("—")
                        }
                        .accessibilityIdentifier("consent.stateNone")
                    }
                }

                Section {
                    Text(String(localized: "consent.explanation"))
                }

                Section {
                    if model.active != nil {
                        Button(String(localized: "consent.revoke"), role: .destructive) {
                            confirmingRevoke = true
                        }
                        .accessibilityIdentifier("consent.revoke")
                    } else {
                        Button(String(localized: "consent.grant")) {
                            model.grant()
                        }
                        .accessibilityIdentifier("consent.grant")
                    }
                }

                if let error = model.lastError {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(String(localized: "consent.title"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "common.ok")) { dismiss() }
                }
            }
            .confirmationDialog(
                String(localized: "consent.confirmRevokeTitle"),
                isPresented: $confirmingRevoke,
                titleVisibility: .visible) {
                Button(String(localized: "consent.revoke"), role: .destructive) {
                    model.revoke()
                }
                Button(String(localized: "common.cancel"), role: .cancel) { }
            } message: {
                Text(String(localized: "consent.confirmRevokeMessage"))
            }
        }
    }

    /// The grant timestamp as a localized date (falls back to the raw value).
    static func dateText(for iso8601: String) -> String {
        guard let date = ISO8601Timestamp.date(from: iso8601) else { return iso8601 }
        return date.formatted(.dateTime.day().month().year())
    }
}
