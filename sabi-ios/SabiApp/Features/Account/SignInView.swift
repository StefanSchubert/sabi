import SwiftUI

/// Sign-in screen (US2, FR-010/FR-014) — a standalone sheet, never a dialog
/// over content. Email/password against the existing backend login endpoint,
/// plus the Google OIDC entry point.
///
/// FR-014: a failed sign-in shows a clear, typed error and stores nothing —
/// the app remains fully usable in local-only mode. The password is transient
/// (form state only) and never persisted or logged (FR-046/FR-051).
struct SignInView: View {

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    @State private var email = ""
    @State private var password = ""
    @State private var isSubmitting = false
    @State private var error: SignInError?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(String(localized: "signIn.email"), text: $email)
                        .textContentType(.username)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField(String(localized: "signIn.password"), text: $password)
                        .textContentType(.password)
                }

                Section {
                    Button {
                        Task { await signInWithPassword() }
                    } label: {
                        if isSubmitting {
                            ProgressView()
                        } else {
                            Text(String(localized: "signIn.submit"))
                        }
                    }
                    .disabled(isSubmitting || email.trimmed.isEmpty || password.isEmpty)
                    .accessibilityIdentifier("signIn.submit")

                    Button {
                        Task { await signInWithGoogle() }
                    } label: {
                        Text(String(localized: "signIn.google"))
                    }
                    .disabled(isSubmitting)
                    .accessibilityIdentifier("signIn.google")
                }

                if let error {
                    Section {
                        Text(error.message)
                            .accessibilityIdentifier("signIn.error")
                    }
                }
            }
            .navigationTitle(String(localized: "signIn.title"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "common.cancel")) { dismiss() }
                }
            }
        }
    }

    private func signInWithPassword() async {
        isSubmitting = true
        error = nil
        defer { isSubmitting = false }
        do {
            try await env.account.signInWithPassword(email: email, password: password)
            dismiss()
        } catch let signInError as SignInError {
            self.error = signInError
        } catch {
            self.error = .serverError(0)
        }
    }

    private func signInWithGoogle() async {
        isSubmitting = true
        error = nil
        defer { isSubmitting = false }
        do {
            try await env.account.signInWithGoogle()
            dismiss()
        } catch let signInError as SignInError {
            self.error = signInError
        } catch {
            self.error = .serverError(0)
        }
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
