import Foundation

/// Abstraction over HTTP — lets tests script the backend's responses (T040).
protocol AuthTransport: Sendable {
    /// Sends the request and returns the raw response (data + HTTP response).
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// Production transport on the shared URLSession. TLS-only by construction:
/// `baseURL` is always `https` (FR-050).
struct URLSessionTransport: AuthTransport {
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AuthClient.AuthError.transport("non-HTTP response")
        }
        return (data, http)
    }
}

/// Sign-in client (FR-010, research R7) — reuses the existing backend
/// authentication infrastructure:
/// - email/password via `POST api/auth/login` (JWTLoginFilter): 202 with the
///   Bearer JWT in the `Authorization` **response header**, empty body;
/// - Google via `POST api/auth/oidc/google`: 200 with `{token, email,
///   username, provisioned}` — the token there is a raw JWT (no prefix).
///
/// The client is stateless: it returns the credential set, persistence (Keychain)
/// and lifecycle (renewal) are owned by the caller (T041). No PII in errors
/// (FR-051) — typed failure classes only.
struct AuthClient: Sendable {

    /// The result of a successful sign-in. `token` ALWAYS carries the
    /// `Bearer ` prefix — the storage and API-call contract (FR-046).
    struct AuthResult: Sendable, Equatable {
        let email: String
        let token: String
    }

    /// Typed sign-in failures (FR-014: the UI shows a clear error, no partial
    /// account state). Never carries PII (FR-051).
    enum AuthError: Error, Equatable {
        /// 401 — email/password rejected, or the Google ID token is invalid /
        /// unverified. The UI prompts to retry; nothing is stored.
        case invalidCredentials
        /// 409 — the email is already linked to a different Google account.
        case identityConflict
        /// 423 — the Sabi account is locked (unvalidated email).
        case accountLocked
        /// 2xx without a token — the backend violated its own contract.
        case missingToken
        /// Any other non-2xx status.
        case serverError(Int)
        /// Network/transport failure (offline, TLS, timeout).
        case transport(String)
    }

    /// Backend base URL including the `/sabi` context path, e.g.
    /// `https://sabi-project.net/sabi`. Endpoints are appended to it.
    let baseURL: URL
    let transport: any AuthTransport

    init(baseURL: URL, transport: any AuthTransport) {
        self.baseURL = baseURL
        self.transport = transport
    }

    // MARK: - Email / password (FR-010)

    /// Signs in with the existing Sabi account. The backend uses the email as
    /// username (`AccountCredentialsTo.username`).
    func login(email: String, password: String) async throws -> AuthResult {
        var request = try jsonRequest(
            path: "api/auth/login",
            body: ["username": email, "password": password])
        request.httpMethod = "POST"

        let (data, response) = try await send(request)
        switch response.statusCode {
        case 202:
            // JWTLoginFilter puts the token in the Authorization header; the body
            // is empty. The value already carries the `Bearer ` prefix.
            guard let token = response.value(forHTTPHeaderField: "Authorization"),
                  !token.isEmpty else {
                throw AuthError.missingToken
            }
            return AuthResult(email: email, token: token)
        case 401:
            throw AuthError.invalidCredentials
        default:
            _ = data
            throw AuthError.serverError(response.statusCode)
        }
    }

    // MARK: - Google OIDC (FR-010)

    /// Signs in with a Google ID token (from the Google Sign-In SDK). The
    /// backend validates it and returns a Sabi JWT in the JSON body (raw —
    /// the `Bearer ` prefix is added here to honor the storage contract).
    func loginWithGoogle(idToken: String) async throws -> AuthResult {
        var request = try jsonRequest(
            path: "api/auth/oidc/google",
            body: ["idToken": idToken, "provider": "google"])
        request.httpMethod = "POST"

        let (data, response) = try await send(request)
        switch response.statusCode {
        case 200:
            struct OidcResponse: Decodable {
                let token: String
                let email: String
            }
            do {
                let decoded = try JSONDecoder().decode(OidcResponse.self, from: data)
                return AuthResult(email: decoded.email, token: Self.bearerPrefix + decoded.token)
            } catch {
                throw AuthError.missingToken   // 200 without a decodable token body
            }
        case 401:
            throw AuthError.invalidCredentials   // INVALID_ID_TOKEN / EMAIL_NOT_VERIFIED
        case 409:
            throw AuthError.identityConflict     // IDENTITY_CONFLICT
        case 423:
            throw AuthError.accountLocked        // ACCOUNT_LOCKED
        default:
            throw AuthError.serverError(response.statusCode)
        }
    }

    // MARK: - Plumbing

    static let bearerPrefix = "Bearer "

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport.send(request)
        } catch let error as AuthError {
            throw error
        } catch {
            // URLError & co. — description is PII-free (host, code, reason).
            throw AuthError.transport(String(describing: error))
        }
    }

    private func jsonRequest(path: String, body: [String: String]) throws -> URLRequest {
        let url = baseURL.appendingPathComponent(path)
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let data = try JSONSerialization.data(withJSONObject: body)
        request.httpBody = data
        return request
    }
}
