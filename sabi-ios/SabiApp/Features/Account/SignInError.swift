import Foundation

/// Typed sign-in failures for the UI (FR-014: a clear, actionable error; no
/// partial account state). Never carries PII (FR-051).
enum SignInError: Error, Equatable, Sendable {
    /// 401 — email/password rejected, or the Google ID token is invalid.
    case invalidCredentials
    /// 409 — the email is already linked to a different Google account.
    case identityConflict
    /// 423 — the Sabi account is locked (unvalidated email).
    case accountLocked
    /// Network/transport failure — the app stays fully usable local-only.
    case offline
    /// Any other non-2xx backend status (or a 2xx without a token).
    case serverError(Int)
    /// Google sign-in is not wired up in this build (no iOS OAuth client).
    case googleNotAvailable
    /// The Keychain rejected the credential write — nothing was stored.
    case storageUnavailable

    init(_ error: AuthClient.AuthError) {
        switch error {
        case .invalidCredentials: self = .invalidCredentials
        case .identityConflict:   self = .identityConflict
        case .accountLocked:      self = .accountLocked
        case .missingToken:       self = .serverError(0)   // backend contract violation
        case .serverError(let code): self = .serverError(code)
        case .transport:          self = .offline
        }
    }

    /// The localized, user-presentable message (no PII).
    var message: String {
        switch self {
        case .invalidCredentials:
            return String(localized: "signIn.error.invalidCredentials")
        case .identityConflict:
            return String(localized: "signIn.error.identityConflict")
        case .accountLocked:
            return String(localized: "signIn.error.accountLocked")
        case .offline:
            return String(localized: "signIn.error.offline")
        case .serverError(let code):
            return String(format: String(localized: "signIn.error.server"), code)
        case .googleNotAvailable:
            return String(localized: "signIn.error.googleNotAvailable")
        case .storageUnavailable:
            return String(localized: "signIn.error.storage")
        }
    }
}
