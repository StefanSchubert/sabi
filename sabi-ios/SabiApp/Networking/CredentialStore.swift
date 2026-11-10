import Foundation
import Security

/// Secure credential store (FR-046, research R7).
///
/// Authentication material — the Bearer JWT and the signed-in email — lives
/// **exclusively** in the iOS Keychain. Nothing credential-related is written to
/// plain app storage, UserDefaults, or logs (FR-046/FR-051).
///
/// The app holds a single credential set (one linked account at a time — US2).
/// Accessibility is `AfterFirstUnlockThisDeviceOnly`: the token is only needed
/// while the app runs, and the credential never leaves this device (no backup,
/// no migration to another device).
struct CredentialStore: Sendable {

    /// The stored credential set. `token` already carries the `Bearer ` prefix —
    /// the backend issues it that way, and every API call sends it verbatim.
    struct StoredCredentials: Sendable, Equatable, Codable {
        let email: String
        let token: String
    }

    /// Keychain failure (item write/update/delete rejected by the system).
    enum CredentialError: Error, Equatable {
        case keychain(OSStatus)
    }

    /// Keychain service tag — the app's single credential slot. Tests pass a
    /// unique service to isolate their items (the simulator Keychain persists).
    let service: String

    private static let account = "sabi-auth"

    init(service: String = "de.bluewhale.sabi.credentials") {
        self.service = service
    }

    /// The stored credentials, or `nil` when not signed in. Keychain read
    /// failures are reported as "not signed in" — a broken credential store must
    /// not crash the app, and re-sign-in is always possible (FR-014).
    func load() -> StoredCredentials? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let credentials = try? JSONDecoder().decode(StoredCredentials.self, from: data) else {
            return nil
        }
        return credentials
    }

    /// Whether a credential set is stored.
    var hasCredentials: Bool {
        load() != nil
    }

    /// Replaces the stored credential set (sign-in or transparent token renewal,
    /// FR-047). Throws `CredentialError.keychain` when the Keychain rejects the
    /// write — the caller then keeps the previous credentials.
    func save(_ credentials: StoredCredentials) throws {
        let data = (try? JSONEncoder().encode(credentials)) ?? Data()
        let updateStatus = SecItemUpdate(
            baseQuery as CFDictionary,
            [kSecValueData as String: data, kSecAttrAccessible as String: Self.accessibility] as CFDictionary)
        switch updateStatus {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = Self.accessibility
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw CredentialError.keychain(addStatus) }
        default:
            throw CredentialError.keychain(updateStatus)
        }
    }

    /// Removes the credential set (sign-out, FR-048): local data and pending
    /// changes stay untouched — only the Keychain item is deleted. Best-effort:
    /// a missing item is not an error.
    func clear() {
        SecItemDelete(baseQuery as CFDictionary)
    }

    // MARK: - Keychain plumbing

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.account,
        ]
    }

    /// Token material is only needed while the app runs; `ThisDeviceOnly` keeps
    /// it out of device backups and off-device migration (FR-046).
    private static let accessibility = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
}
