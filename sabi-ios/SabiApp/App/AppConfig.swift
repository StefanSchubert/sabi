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

    /// Protocol versions this client advertises during sync-session negotiation
    /// (FR-032, sync-protocol.md §2). The server negotiates the highest
    /// mutually supported version; NO common version → HTTP 426 and the app
    /// must stop syncing with "app update required".
    ///
    /// Overridable in DEBUG builds via the `sabi.syncProtocolVersions`
    /// UserDefaults key (comma-separated, e.g. `-sabi.syncProtocolVersions 0.9`)
    /// so the version-mismatch behaviour can be exercised against the live
    /// server (T089).
    static var syncProtocolVersions: [String] {
        #if DEBUG
        if let override = UserDefaults.standard.string(forKey: "sabi.syncProtocolVersions") {
            let versions = override
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if !versions.isEmpty { return versions }
        }
        #endif
        return ["1.0"]
    }
}
