import Foundation

/// Obtains a fresh token for an already-linked account without the user
/// re-entering credentials (e.g. Google's silent sign-in restore). Accounts
/// without a silent path (email/password) simply re-authenticate via the
/// sign-in screen — there is no stored password to reuse (FR-046).
protocol TokenRenewer: Sendable {
    func renew(email: String) async throws -> AuthClient.AuthResult
}

/// Manages the sign-in token lifecycle (FR-047, research R7).
///
/// The backend issues a short-lived, stateless Bearer JWT (TTL 600s dev /
/// 2715s prod) and exposes **no refresh endpoint**. Renewal therefore means
/// re-issuing the token while online; if the device was offline beyond the
/// token's validity, the user signs in again on reconnect.
///
/// **FR-047 guarantee — local data is never touched:** this type only reads and
/// writes the Keychain (via `CredentialStore`). It holds no reference to the
/// local store or outbox, so an expired token can never corrupt local data or
/// lose pending changes — the app simply stays in local-only mode until the
/// user re-authenticates.
struct TokenManager: Sendable {

    /// The token's lifecycle state.
    enum State: Equatable, Sendable {
        case signedOut
        case valid(expiresAt: Date)
        case expired(expiresAt: Date)
    }

    /// How far before `exp` we start renewing, so a sync round never starts
    /// with a token that would die mid-flight.
    let renewalWindow: TimeInterval

    private let store: CredentialStore
    private let clock: @Sendable () -> Date
    private let renewer: (any TokenRenewer)?

    init(
        store: CredentialStore,
        clock: @escaping @Sendable () -> Date = { Date() },
        renewer: (any TokenRenewer)? = nil,
        renewalWindow: TimeInterval = 120
    ) {
        self.store = store
        self.clock = clock
        self.renewer = renewer
        self.renewalWindow = renewalWindow
    }

    /// The stored credential set, if any.
    var credentials: CredentialStore.StoredCredentials? { store.load() }

    /// The current lifecycle state (computed from the Keychain + clock).
    var state: State {
        guard let creds = store.load() else { return .signedOut }
        // Unparseable exp: trust the server — it 401s on real expiry, and the
        // sync client's error handling then triggers re-authentication.
        let exp = JWTExpiry.expiry(of: creds.token) ?? .distantFuture
        return clock() < exp ? .valid(expiresAt: exp) : .expired(expiresAt: exp)
    }

    /// Whether the stored session is no longer valid — signed out, or the token
    /// has expired. An expired session triggers the re-authentication flow
    /// (FR-047): `ensureToken` tries a silent renewal first when a path exists;
    /// if that is impossible or fails, the UI shows the sign-in screen (FR-014).
    var needsSignIn: Bool {
        switch state {
        case .signedOut, .expired: return true
        case .valid:               return false
        }
    }

    /// Returns a usable Bearer token, transparently renewing if the stored one
    /// is within the renewal window or already expired (FR-047). Returns nil —
    /// the app stays local-only, **local data untouched** — when signed out,
    /// offline, or re-authentication is required.
    func ensureToken(online: Bool = true) async -> String? {
        guard let creds = store.load() else { return nil }
        if let exp = JWTExpiry.expiry(of: creds.token), clock() >= exp - renewalWindow {
            // Within the window or expired → renew.
            guard online else { return nil }          // offline: stay local-only, no data loss
            guard let renewer else { return nil }     // no silent path: UI reads needsSignIn
            do {
                let fresh = try await renewer.renew(email: creds.email)
                // Persist the renewed credential set (replaces the old token).
                try store.save(.init(email: fresh.email, token: fresh.token))
                return fresh.token
            } catch {
                return nil                            // renewal failed: retry on a later trigger
            }
        }
        return creds.token                            // comfortably valid (or unparseable exp)
    }

    /// Stores a freshly obtained credential set (successful sign-in). The
    /// `Bearer ` prefix contract is already guaranteed by `AuthClient`.
    func storeCredentials(_ result: AuthClient.AuthResult) throws {
        try store.save(.init(email: result.email, token: result.token))
    }

    /// Applies a token re-issued by the backend (sliding TTL, FR-047): keeps
    /// the stored email and replaces only the token. The `sentWith` guard makes
    /// late responses safe — if the stored credential changed in the meantime
    /// (sign-out, re-sign-in as another account), the renewal is dropped
    /// instead of overwriting the current session's token.
    func applyRenewedToken(_ renewed: String, sentWith sent: String) {
        guard let creds = store.load(), creds.token == sent else { return }
        try? store.save(.init(email: creds.email, token: renewed))
    }

    /// Signs out: clears the Keychain credential only. Local data and pending
    /// changes are untouched (FR-048).
    func signOut() { store.clear() }
}

/// Best-effort parse of a Bearer JWT's `exp` claim (unix seconds). The
/// signature is NOT verified — the server is the source of truth for validity;
/// this only drives client-side renewal scheduling.
enum JWTExpiry {

    /// The `exp` claim as a Date, or nil for malformed tokens / missing claim.
    static func expiry(of token: String) -> Date? {
        let compact = token.hasPrefix("Bearer ") ? String(token.dropFirst(7)) : token
        let segments = compact.split(separator: ".")
        guard segments.count == 3 else { return nil }
        var payload = segments[1]
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        guard let data = Data(base64Encoded: payload),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = json["exp"] as? Double else { return nil }
        return Date(timeIntervalSince1970: exp)
    }
}
