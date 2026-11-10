import Foundation

/// App-level configuration.
enum AppConfig {

    /// Backend base URL including the `/sabi` context path — endpoints are
    /// appended to it (e.g. `api/auth/login`). TLS-only by construction (FR-050).
    ///
    /// Overridable in DEBUG builds via the `sabi.backendBaseURL` UserDefaults
    /// key so US2 can be verified against the local Docker stack.
    static var backendBaseURL: URL {
        #if DEBUG
        if let override = UserDefaults.standard.string(forKey: "sabi.backendBaseURL"),
           let url = URL(string: override) {
            return url
        }
        #endif
        return URL(string: "https://sabi-project.net/sabi")!
    }
}
