import Foundation

/// Provides the Google ID token for OIDC sign-in (FR-010, research R7).
///
/// The production implementation wraps the Google Sign-In SDK. That requires
/// an iOS OAuth client ID registered in Google Cloud (external prerequisite —
/// the backend validates the ID token's `aud` claim against its configured
/// client ID). Until that is wired, the app ships with
/// `UnconfiguredGoogleIdTokenProvider`, which reports a clear "not available"
/// error instead of a dead button (FR-014: no partial account state).
protocol GoogleIdTokenProvider: Sendable {
    /// The Google ID token for the signed-in Google user, or throws when
    /// Google sign-in is unavailable (not configured / user cancelled).
    func idToken() async throws -> String
}

/// Google sign-in is not wired up in this build (no iOS OAuth client / SDK).
struct UnconfiguredGoogleIdTokenProvider: GoogleIdTokenProvider {

    struct NotAvailableError: Error {}

    func idToken() async throws -> String {
        throw NotAvailableError()
    }
}
