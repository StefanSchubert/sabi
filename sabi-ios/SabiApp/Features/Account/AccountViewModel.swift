import Foundation
import SwiftUI

/// Account + sign-in state (US2, FR-010/FR-014).
///
/// Owns the `TokenManager` (Keychain credential lifecycle) and the `AuthClient`
/// (sign-in transport). The app is **local-only by default**: signing in is
/// optional, and a failed sign-in leaves the app fully usable with no partial
/// account state (FR-014) — credentials are written to the Keychain only after
/// a successful sign-in.
@MainActor @Observable
final class AccountViewModel {

    private let tokenManager: TokenManager
    private let authClient: AuthClient
    private let google: any GoogleIdTokenProvider

    /// The signed-in email (nil when signed out).
    private(set) var email: String?
    /// The current token lifecycle state.
    private(set) var state: TokenManager.State

    init(tokenManager: TokenManager, authClient: AuthClient, google: any GoogleIdTokenProvider) {
        self.tokenManager = tokenManager
        self.authClient = authClient
        self.google = google
        self.email = tokenManager.credentials?.email
        self.state = tokenManager.state
    }

    /// Whether a credential set is stored (signed in).
    var isSignedIn: Bool { state != .signedOut }

    /// The token manager as a Sendable value (T059) — the sync engine's token
    /// provider captures it so each cycle resolves/renews the Bearer token
    /// (FR-047). A struct copy shares the same Keychain-backed store, so it
    /// always sees sign-ins and renewals made through this view model.
    var tokenManagerValue: TokenManager { tokenManager }

    /// Signs in with the existing Sabi account (FR-010). On success the
    /// credential set is persisted to the Keychain and state refreshed; on
    /// failure nothing is stored (FR-014). Throws `SignInError`.
    func signInWithPassword(email: String, password: String) async throws {
        let result: AuthClient.AuthResult
        do {
            result = try await authClient.login(email: email, password: password)
        } catch let error as AuthClient.AuthError {
            throw SignInError(error)
        }
        try store(result)
    }

    /// Signs in with Google (FR-010). The ID token comes from the
    /// `GoogleIdTokenProvider`; an unconfigured provider surfaces a clear
    /// "not available" error (no partial state). Throws `SignInError`.
    func signInWithGoogle() async throws {
        let idToken: String
        do {
            idToken = try await google.idToken()
        } catch {
            throw SignInError.googleNotAvailable
        }
        let result: AuthClient.AuthResult
        do {
            result = try await authClient.loginWithGoogle(idToken: idToken)
        } catch let error as AuthClient.AuthError {
            throw SignInError(error)
        }
        try store(result)
    }

    /// Signs out: clears the Keychain credential only. Local data and pending
    /// changes are untouched (FR-048).
    func signOut() {
        tokenManager.signOut()
        refresh()
    }

    /// Re-evaluates the stored credential + token state (e.g. on foreground).
    func refresh() {
        email = tokenManager.credentials?.email
        state = tokenManager.state
    }

    /// Persists a successful sign-in result and refreshes observed state.
    private func store(_ result: AuthClient.AuthResult) throws {
        do {
            try tokenManager.storeCredentials(result)
        } catch {
            E2EDebug.log("sign-in store FAILED: \(error)")
            throw SignInError.storageUnavailable
        }
        E2EDebug.log("sign-in OK: credentials stored for \(result.email)")
        refresh()
    }
}
