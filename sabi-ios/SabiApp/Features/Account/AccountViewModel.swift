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
    /// The local store for the account link (US4, T071) — nil in tests that
    /// only exercise the credential lifecycle (source-compatible default).
    private let database: AppDatabase?
    /// The device id for the link row (read-or-create on first sign-in).
    private let deviceId: String?

    /// The signed-in email (nil when signed out).
    private(set) var email: String?
    /// The current token lifecycle state.
    private(set) var state: TokenManager.State

    init(
        tokenManager: TokenManager,
        authClient: AuthClient,
        google: any GoogleIdTokenProvider,
        database: AppDatabase? = nil
    ) {
        self.tokenManager = tokenManager
        self.authClient = authClient
        self.google = google
        self.database = database
        self.deviceId = database.flatMap { try? DeviceIdentity.deviceId(in: $0) }
        self.email = tokenManager.credentials?.email
        self.state = tokenManager.state
    }

    /// Whether a credential set is stored (signed in).
    var isSignedIn: Bool { state != .signedOut }

    /// Whether the stored session is currently USABLE — `false` when signed
    /// out or the token has expired (FR-047: the UI then offers sign-in
    /// again — an expired session must not masquerade as a live one).
    var isSessionUsable: Bool {
        if case .valid = state { return true }
        return false
    }

    /// The account link state (US4) — nil when signed out or the store is
    /// unavailable. `pendingMerge` means the merge review must run before sync
    /// is allowed (AS6); read fresh per render (cheap single-row lookup).
    var linkState: AccountLink.State? {
        guard let database, let deviceId else { return nil }
        return try? AccountLink.state(deviceId: deviceId, in: database)
    }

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

    /// Signs out: clears the Keychain credential and UNLINKS the account
    /// (the `account_link` row is deleted — a re-sign-in starts the linking
    /// flow from scratch, US4). Local data and pending changes are untouched
    /// (FR-048).
    func signOut() {
        tokenManager.signOut()
        if let database, let deviceId {
            try? AccountLink.delete(deviceId: deviceId, in: database)
            // US7 (T083): unlink → S*→S0. The active open-science consent is
            // revoked first, so a re-link starts WITHOUT an implicit
            // contribution — the user grants again explicitly (FR-053). Local
            // domain data stays on the device (FR-048).
            do {
                try ConsentService.revokeActiveOnUnlink(in: database)
                try PrivacyStateManager.transition(deviceId: deviceId, to: .s0, in: database)
            } catch {
                E2EDebug.log("unlink privacy reset FAILED: \(error)")
            }
        }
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
        // US4 (T071): a successful sign-in starts the account linking — the
        // link lands in `pending_merge`, and the merge review runs before sync
        // is allowed (AS6). Best-effort: a storage failure must not undo the
        // sign-in itself (the gate then treats the device as legacy — open).
        if let database, let deviceId {
            do {
                try AccountLink.createIfNeeded(
                    deviceId: deviceId,
                    userId: AccountLink.userId(forEmail: result.email),
                    in: database)
                // US7 (T083): sign-in moves the privacy tier S0 → S1
                // (account + sync). Best-effort: a storage failure must not
                // undo the sign-in itself. Sync needs no consent (FR-052).
                try PrivacyStateManager.transition(deviceId: deviceId, to: .s1, in: database)
            } catch {
                E2EDebug.log("account link create FAILED: \(error)")
            }
        }
        refresh()
    }
}
