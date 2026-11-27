import SwiftUI
import Observation

/// The account-linking merge review (US4, T073) — a full page in the account
/// sheet. Both versions of every suspected duplicate are shown; the user
/// decides per pair (keep local / keep remote / keep both / merge fields) —
/// nothing is changed until the decisions are applied (FR-035).
///
/// Phases: `.loading` (pre-link push + detection) → `.reviewing` (decisions)
/// → `.done` (summary, link active) or `.failed` (retryable) / `.cancelled`
/// (AS6: sync stays disabled, local data untouched).
struct MergeReviewView: View {

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let model: MergeReviewViewModel

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(String(localized: "merge.title"))
        }
        .task {
            if model.phase == .idle {
                await model.start()
            }
        }
    }

    // MARK: - Phase content

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .idle, .loading:
            ProgressView(String(localized: "merge.preparing"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .reviewing:
            reviewingList
        case .resolving:
            ProgressView(String(localized: "merge.applying"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .done:
            doneSection
        case .cancelled:
            cancelledSection
        case .failed:
            failedSection
        }
    }

    private var reviewingList: some View {
        List {
            Section {
                Text(String(localized: "merge.intro"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            ForEach(model.candidates, id: \.localEntityUuid) { candidate in
                decisionSection(for: candidate)
                snapshotSection(titleKey: "merge.yourVersion", snapshot: candidate.localSnapshot)
                snapshotSection(titleKey: "merge.serverVersion", snapshot: candidate.serverSnapshot)
            }
            Section {
                Button(String(localized: "merge.apply")) {
                    Task { await model.confirm(model.buildResolutions()) }
                }
                .accessibilityIdentifier("merge.apply")
                Button(String(localized: "common.cancel"), role: .destructive) {
                    model.cancel()
                }
                .accessibilityIdentifier("merge.cancel")
            }
        }
    }

    // MARK: - Candidate sections

    /// The decision picker for one pair (+ per-field pickers for merge_fields).
    @ViewBuilder
    private func decisionSection(for candidate: MergeCandidate) -> some View {
        let decision = model.decision(for: candidate)
        Section {
            Picker(String(localized: "merge.decision"), selection: decisionBinding(for: candidate)) {
                Text(String(localized: "merge.keepLocal"))
                    .tag(MergeResolution.Decision.keepLocal)
                Text(String(localized: "merge.keepRemote"))
                    .tag(MergeResolution.Decision.keepRemote)
                Text(String(localized: "merge.keepBoth"))
                    .tag(MergeResolution.Decision.keepBoth)
                Text(String(localized: "merge.mergeFields"))
                    .tag(MergeResolution.Decision.mergeFields)
            }
            .pickerStyle(.menu)

            if decision == .mergeFields {
                let diffs = ConflictResolver.FieldDiff.between(
                    local: candidate.localSnapshot?.data(),
                    remote: candidate.serverSnapshot?.data())
                ForEach(diffs) { diff in
                    fieldPicker(for: candidate, diff: diff)
                }
            }
        } header: {
            Text("\(entityTypeLabel(candidate.entityType)) · \(candidate.similarity)")
        }
    }

    /// One field with different values: the user picks which side survives.
    private func fieldPicker(for candidate: MergeCandidate, diff: ConflictResolver.FieldDiff) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker(diff.field, selection: fieldBinding(for: candidate, field: diff.field)) {
                Text(String(localized: "conflicts.field.local")).tag(false)
                Text(String(localized: "conflicts.field.server")).tag(true)
            }
            .pickerStyle(.menu)
            Text("\(String(localized: "conflicts.field.local")): \(diff.localValue)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text("\(String(localized: "conflicts.field.server")): \(diff.serverValue)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    /// One version of a pair as `key: value` rows (sorted by key).
    @ViewBuilder
    private func snapshotSection(titleKey: String, snapshot: JSONValue?) -> some View {
        Section {
            if case .object(let fields) = snapshot {
                ForEach(fields.keys.sorted(), id: \.self) { key in
                    LabeledContent(key, value: Self.display(fields[key]))
                }
            } else {
                Text("—")
            }
        } header: {
            // Dynamic key (caller passes the literal) — LocalizedStringKey
            // resolves it at render time.
            Text(LocalizedStringKey(titleKey))
        }
    }

    // MARK: - Terminal phases

    private var doneSection: some View {
        let summary = model.summary ?? MergeSummary(uploaded: 0, merged: 0, openConflicts: 0)
        return VStack(spacing: 16) {
            Label(String(localized: "merge.done.title"), systemImage: "checkmark.circle")
                .font(.title2)
            Text(String(localized: "merge.done.text"))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            GroupBox {
                LabeledContent(String(localized: "merge.summary.uploaded"), value: String(summary.uploaded))
                LabeledContent(String(localized: "merge.summary.merged"), value: String(summary.merged))
                LabeledContent(String(localized: "merge.summary.openConflicts"), value: String(summary.openConflicts))
            }
            Button(String(localized: "merge.continue")) {
                // The VM stays engine-free — the first normal sync cycle after
                // the link converges the local state through the change pull.
                env.syncEngine?.requestSync(.userRequest)
                dismiss()
            }
            .accessibilityIdentifier("merge.continue")
        }
        .padding()
    }

    private var cancelledSection: some View {
        VStack(spacing: 16) {
            Label(String(localized: "merge.cancelled.title"), systemImage: "pause.circle")
                .font(.title3)
            Text(String(localized: "merge.cancelled.text"))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button(String(localized: "merge.retry")) {
                Task { await model.retry() }
            }
            .accessibilityIdentifier("merge.retry")
        }
        .padding()
    }

    private var failedSection: some View {
        VStack(spacing: 16) {
            Label(String(localized: "merge.failed.title"), systemImage: "exclamationmark.triangle")
                .font(.title3)
            Text(model.failureDescription ?? "")
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Button(String(localized: "merge.retry")) {
                Task { await model.retry() }
            }
            .accessibilityIdentifier("merge.retry")
            Button(String(localized: "common.cancel"), role: .destructive) {
                model.cancel()
            }
            .accessibilityIdentifier("merge.cancel")
        }
        .padding()
    }

    // MARK: - Bindings & helpers

    private func decisionBinding(for candidate: MergeCandidate) -> Binding<MergeResolution.Decision> {
        Binding(
            get: { model.decision(for: candidate) },
            set: { model.decisions[candidate.localEntityUuid] = $0 })
    }

    private func fieldBinding(for candidate: MergeCandidate, field: String) -> Binding<Bool> {
        Binding(
            get: { model.serverFields[candidate.localEntityUuid]?.contains(field) ?? false },
            set: { takeServer in
                var selected = model.serverFields[candidate.localEntityUuid] ?? []
                if takeServer {
                    selected.insert(field)
                } else {
                    selected.remove(field)
                }
                model.serverFields[candidate.localEntityUuid] = selected
            })
    }

    /// The entity category label (reuses the sync-status category keys).
    private func entityTypeLabel(_ type: String) -> String {
        String(localized: "syncStatus.category.\(type)")
    }

    /// A JSON value as display text (strings raw, integers without decimals,
    /// everything else compact JSON; absent → `—`).
    static func display(_ value: JSONValue?) -> String {
        guard let value else { return "—" }
        switch value {
        case .null:
            return "—"
        case .bool(let v):
            return v ? "true" : "false"
        case .number(let v):
            if let int = Int64(exactly: v) {
                return String(int)
            }
            return String(v)
        case .string(let s):
            return s
        case .array, .object:
            return String(data: value.data() ?? Data(), encoding: .utf8) ?? "—"
        }
    }
}
