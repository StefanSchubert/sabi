import XCTest
@testable import SabiApp

/// Unit tests for the sign-in client (spec 008-native-ios-client, T040).
///
/// Pins the backend auth contract (research R7):
/// - email/password: `POST api/auth/login`, body `{"username": <email>, "password"}`,
///   success = 202 with the Bearer JWT in the `Authorization` response header, empty body;
/// - Google: `POST api/auth/oidc/google`, success = 200 JSON `{token, email, ...}`
///   where the token is RAW — the client must add the `Bearer ` prefix so the storage
///   contract (FR-046) holds for both flows.
///
/// A scripted `AuthTransport` plays the backend; no network involved.
final class AuthClientTests: XCTestCase {

    private let baseURL = URL(string: "https://sabi-project.net/sabi")!

    /// Records the last request and replays a canned response. Tests run
    /// serially on one thread, so no synchronization is needed.
    private final class ScriptedTransport: AuthTransport, @unchecked Sendable {
        struct Canned {
            let status: Int
            let data: Data
            var headers: [String: String] = [:]
        }

        var lastRequest: URLRequest?
        var canned = Canned(status: 200, data: Data())

        func respond(with canned: Canned) { self.canned = canned }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            lastRequest = request
            let http = HTTPURLResponse(
                url: request.url!,
                statusCode: canned.status,
                httpVersion: nil,
                headerFields: canned.headers)!
            return (canned.data, http)
        }
    }

    private var transport: ScriptedTransport!
    private var client: AuthClient!

    override func setUpWithError() throws {
        try super.setUpWithError()
        transport = ScriptedTransport()
        client = AuthClient(baseURL: baseURL, transport: transport)
    }

    // MARK: - Email / password

    func testLoginSuccessExtractsTokenFromHeader() async throws {
        transport.respond(with: .init(
            status: 202,
            data: Data(),
            headers: ["Authorization": "Bearer eyJ0eXAiOiJKV1Qi.abc.def"]))

        let result = try await client.login(email: "sabi@bluewhale.de", password: "clibanarius")

        XCTAssertEqual(result.email, "sabi@bluewhale.de")
        // The header value is used verbatim — it already carries the prefix.
        XCTAssertEqual(result.token, "Bearer eyJ0eXAiOiJKV1Qi.abc.def")
    }

    func testLoginSendsEmailAsUsernameToCorrectPath() async throws {
        transport.respond(with: .init(
            status: 202, data: Data(), headers: ["Authorization": "Bearer t"]))

        _ = try await client.login(email: "sabi@bluewhale.de", password: "pw")

        let request = transport.lastRequest
        XCTAssertEqual(request?.url?.absoluteString, "https://sabi-project.net/sabi/api/auth/login")
        XCTAssertEqual(request?.httpMethod, "POST")
        let body = try XCTUnwrap(
            request?.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] })
        // The backend's JWTLoginFilter reads AccountCredentialsTo.username — the email.
        XCTAssertEqual(body["username"], "sabi@bluewhale.de")
        XCTAssertEqual(body["password"], "pw")
    }

    func testLoginRejectsInvalidCredentials() async throws {
        transport.respond(with: .init(status: 401, data: Data("invalid".utf8)))
        do {
            _ = try await client.login(email: "sabi@bluewhale.de", password: "wrong")
            XCTFail("expected AuthError")
        } catch {
            XCTAssertEqual(error as? AuthClient.AuthError, .invalidCredentials)
        }
    }

    func testLogin202WithoutTokenHeaderIsMissingToken() async throws {
        transport.respond(with: .init(status: 202, data: Data()))
        do {
            _ = try await client.login(email: "sabi@bluewhale.de", password: "pw")
            XCTFail("expected AuthError")
        } catch {
            XCTAssertEqual(error as? AuthClient.AuthError, .missingToken)
        }
    }

    func testLoginMapsOtherStatusesToServerError() async throws {
        transport.respond(with: .init(status: 503, data: Data()))
        do {
            _ = try await client.login(email: "sabi@bluewhale.de", password: "pw")
            XCTFail("expected AuthError")
        } catch {
            XCTAssertEqual(error as? AuthClient.AuthError, .serverError(503))
        }
    }

    // MARK: - Google OIDC

    func testGoogleLoginAddsBearerPrefixToRawToken() async throws {
        let payload = #"{"token":"eyJ-raw","email":"sabi@bluewhale.de","username":"sabi","provisioned":true}"#
        transport.respond(with: .init(status: 200, data: Data(payload.utf8)))

        let result = try await client.loginWithGoogle(idToken: "g-id-token")

        // Raw token from the body, prefix added by the client (FR-046 contract).
        XCTAssertEqual(result.token, "Bearer eyJ-raw")
        XCTAssertEqual(result.email, "sabi@bluewhale.de")
    }

    func testGoogleLoginSendsIdTokenAndProvider() async throws {
        let payload = #"{"token":"t","email":"e@x.de"}"#
        transport.respond(with: .init(status: 200, data: Data(payload.utf8)))

        _ = try await client.loginWithGoogle(idToken: "g-id-token")

        let request = transport.lastRequest
        XCTAssertEqual(request?.url?.absoluteString, "https://sabi-project.net/sabi/api/auth/oidc/google")
        let body = try XCTUnwrap(
            request?.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] })
        XCTAssertEqual(body["idToken"], "g-id-token")
        XCTAssertEqual(body["provider"], "google")
    }

    func testGoogleLoginMapsTypedErrors() async throws {
        transport.respond(with: .init(status: 401, data: Data()))
        try await assertGoogleError(.invalidCredentials)

        transport.respond(with: .init(status: 409, data: Data()))
        try await assertGoogleError(.identityConflict)

        transport.respond(with: .init(status: 423, data: Data()))
        try await assertGoogleError(.accountLocked)

        transport.respond(with: .init(status: 500, data: Data()))
        try await assertGoogleError(.serverError(500))
    }

    func testGoogleLogin200WithoutDecodableTokenIsMissingToken() async throws {
        transport.respond(with: .init(status: 200, data: Data("not-json".utf8)))
        do {
            _ = try await client.loginWithGoogle(idToken: "g")
            XCTFail("expected AuthError")
        } catch {
            XCTAssertEqual(error as? AuthClient.AuthError, .missingToken)
        }
    }

    // MARK: - Transport failures

    func testTransportFailureIsMappedToTransportError() async throws {
        struct Boom: Error {}
        let failing = FailingTransport(error: Boom())
        let client = AuthClient(baseURL: baseURL, transport: failing)

        do {
            _ = try await client.login(email: "sabi@bluewhale.de", password: "pw")
            XCTFail("expected AuthError")
        } catch {
            guard case .transport = error as? AuthClient.AuthError else {
                return XCTFail("expected .transport, got \(error)")
            }
        }

        do {
            _ = try await client.loginWithGoogle(idToken: "g")
            XCTFail("expected AuthError")
        } catch {
            guard case .transport = error as? AuthClient.AuthError else {
                return XCTFail("expected .transport, got \(error)")
            }
        }
    }

    private func assertGoogleError(_ expected: AuthClient.AuthError) async throws {
        do {
            _ = try await client.loginWithGoogle(idToken: "g")
            XCTFail("expected \(expected)")
        } catch {
            XCTAssertEqual(error as? AuthClient.AuthError, expected)
        }
    }

    private struct FailingTransport: AuthTransport {
        let error: any Error
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw error }
    }
}
