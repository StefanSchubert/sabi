import XCTest
@testable import SabiApp

/// Unit tests for the account / sign-in feature (spec 008-native-ios-client, T042).
///
/// Pins FR-010/FR-014: email/password and Google sign-in against the existing
/// backend endpoints; a failed sign-in shows a clear typed error and stores
/// NOTHING — the app remains fully usable local-only with no partial account
/// state. A signed-in session survives a subsequent failed re-sign-in attempt.
@MainActor
final class AccountViewModelTests: XCTestCase {

    private var service: String!
    private var store: CredentialStore!
    private var transport: ScriptedAuthTransport!
    private var viewModel: AccountViewModel!

    override func setUpWithError() throws {
        try super.setUpWithError()
        service = "sabi-test-\(UUID().uuidString)"
        store = CredentialStore(service: service)
        transport = ScriptedAuthTransport()
        viewModel = AccountViewModel(
            tokenManager: TokenManager(store: store),
            authClient: AuthClient(baseURL: URL(string: "https://sabi-project.net/sabi")!,
                                   transport: transport),
            google: UnconfiguredGoogleIdTokenProvider())
    }

    override func tearDownWithError() throws {
        store?.clear()
        service = nil
        store = nil
        transport = nil
        viewModel = nil
        try super.tearDownWithError()
    }

    private func signedInBackendResponse() {
        transport.respond(with: .init(
            status: 202, data: Data(), headers: ["Authorization": "Bearer eyJ-token.abc"]))
    }

    // MARK: - Initial state

    func testFreshAccountIsSignedOut() {
        XCTAssertFalse(viewModel.isSignedIn)
        XCTAssertEqual(viewModel.state, .signedOut)
        XCTAssertNil(viewModel.email)
    }

    // MARK: - Email / password sign-in (FR-010)

    func testPasswordSignInStoresCredentialsAndUpdatesState() async throws {
        signedInBackendResponse()

        try await viewModel.signInWithPassword(email: "sabi@bluewhale.de", password: "clibanarius")

        XCTAssertTrue(viewModel.isSignedIn)
        XCTAssertEqual(viewModel.email, "sabi@bluewhale.de")
        // The credential set is in the Keychain (FR-046) with the Bearer prefix.
        let stored = try store.load()
        XCTAssertEqual(stored?.token, "Bearer eyJ-token.abc")
    }

    func testPasswordSignInInvalidCredentialsStoresNothing() async {
        transport.respond(with: .init(status: 401, data: Data()))

        do {
            try await viewModel.signInWithPassword(email: "sabi@bluewhale.de", password: "wrong")
            XCTFail("expected SignInError")
        } catch {
            XCTAssertEqual(error as? SignInError, .invalidCredentials)
        }

        // FR-014: no partial account state.
        XCTAssertFalse(viewModel.isSignedIn)
        XCTAssertNil(viewModel.email)
        XCTAssertNil(try? store.load())
    }

    func testPasswordSignInOfflineStoresNothing() async {
        struct Boom: Error {}
        let failing = FailingTransport(error: Boom())
        viewModel = AccountViewModel(
            tokenManager: TokenManager(store: store),
            authClient: AuthClient(baseURL: URL(string: "https://sabi-project.net/sabi")!,
                                   transport: failing),
            google: UnconfiguredGoogleIdTokenProvider())

        do {
            try await viewModel.signInWithPassword(email: "sabi@bluewhale.de", password: "pw")
            XCTFail("expected SignInError")
        } catch {
            XCTAssertEqual(error as? SignInError, .offline)
        }

        XCTAssertFalse(viewModel.isSignedIn)
        XCTAssertNil(try? store.load())
    }

    // MARK: - Google sign-in (FR-010)

    func testGoogleSignInStoresCredentialsFromResponseBody() async throws {
        let provider = FixedGoogleProvider(token: "g-id-token")
        viewModel = makeViewModel(google: provider)
        let payload = #"{"token":"eyJ-raw","email":"sabi@bluewhale.de"}"#
        transport.respond(with: .init(status: 200, data: Data(payload.utf8)))

        try await viewModel.signInWithGoogle()

        // The raw backend token is stored with the Bearer prefix (FR-046).
        XCTAssertEqual(try store.load()?.token, "Bearer eyJ-raw")
        XCTAssertEqual(viewModel.email, "sabi@bluewhale.de")
    }

    func testGoogleSignInWithUnconfiguredProviderIsClearError() async {
        do {
            try await viewModel.signInWithGoogle()
            XCTFail("expected SignInError")
        } catch {
            XCTAssertEqual(error as? SignInError, .googleNotAvailable)
        }
        XCTAssertFalse(viewModel.isSignedIn)
        XCTAssertNil(try? store.load())
    }

    func testGoogleSignInMapsTypedBackendErrors() async throws {
        let provider = FixedGoogleProvider(token: "g-id-token")
        viewModel = makeViewModel(google: provider)

        transport.respond(with: .init(status: 401, data: Data()))
        await assertGoogleError(.invalidCredentials)

        transport.respond(with: .init(status: 409, data: Data()))
        await assertGoogleError(.identityConflict)

        transport.respond(with: .init(status: 423, data: Data()))
        await assertGoogleError(.accountLocked)

        // Still no partial state after all attempts.
        XCTAssertNil(try? store.load())
    }

    // MARK: - Failed re-sign-in keeps the existing session (FR-014)

    func testFailedReSignInKeepsExistingSession() async throws {
        signedInBackendResponse()
        try await viewModel.signInWithPassword(email: "sabi@bluewhale.de", password: "clibanarius")

        transport.respond(with: .init(status: 401, data: Data()))
        do {
            try await viewModel.signInWithPassword(email: "sabi@bluewhale.de", password: "wrong")
            XCTFail("expected SignInError")
        } catch {
            XCTAssertEqual(error as? SignInError, .invalidCredentials)
        }

        // The previous session is untouched.
        XCTAssertTrue(viewModel.isSignedIn)
        XCTAssertEqual(viewModel.email, "sabi@bluewhale.de")
        XCTAssertEqual(try store.load()?.token, "Bearer eyJ-token.abc")
    }

    // MARK: - Sign-out (FR-048)

    func testSignOutClearsCredentialsOnly() async throws {
        signedInBackendResponse()
        try await viewModel.signInWithPassword(email: "sabi@bluewhale.de", password: "clibanarius")

        viewModel.signOut()

        XCTAssertFalse(viewModel.isSignedIn)
        XCTAssertEqual(viewModel.state, .signedOut)
        XCTAssertNil(viewModel.email)
        XCTAssertNil(try store.load())
    }

    // MARK: - Helpers

    private func makeViewModel(google: any GoogleIdTokenProvider) -> AccountViewModel {
        AccountViewModel(
            tokenManager: TokenManager(store: store),
            authClient: AuthClient(baseURL: URL(string: "https://sabi-project.net/sabi")!,
                                   transport: transport),
            google: google)
    }

    private func assertGoogleError(_ expected: SignInError) async {
        do {
            try await viewModel.signInWithGoogle()
            XCTFail("expected \(expected)")
        } catch {
            XCTAssertEqual(error as? SignInError, expected)
        }
    }

    private struct FixedGoogleProvider: GoogleIdTokenProvider {
        let token: String
        func idToken() async throws -> String { token }
    }

    private struct FailingTransport: AuthTransport {
        let error: any Error
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw error }
    }
}
