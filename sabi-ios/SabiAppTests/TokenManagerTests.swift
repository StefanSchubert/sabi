import XCTest
@testable import SabiApp

/// Unit tests for the token lifecycle (spec 008-native-ios-client, T041).
///
/// Pins FR-047 / research R7: the backend issues a short-lived stateless Bearer
/// JWT with **no refresh endpoint**, so renewal means re-issuing while online;
/// an expired token after an offline period must never corrupt local data or
/// lose pending changes — the app stays local-only until re-authentication.
final class TokenManagerTests: XCTestCase {

    /// A fixed "now" so exp windows are deterministic.
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private var service: String!
    private var store: CredentialStore!
    private var manager: TokenManager!

    override func setUpWithError() throws {
        try super.setUpWithError()
        service = "sabi-test-\(UUID().uuidString)"
        store = CredentialStore(service: service)
        manager = TokenManager(store: store, clock: { [now] in now })
    }

    override func tearDownWithError() throws {
        store?.clear()
        service = nil
        store = nil
        manager = nil
        try super.tearDownWithError()
    }

    // MARK: - Fixtures

    /// A syntactically valid Bearer JWT whose `exp` claim is `exp`.
    private func jwt(exp: TimeInterval) -> String {
        let header = Data(#"{"alg":"HS512","typ":"JWT"}"#.utf8).base64URLString()
        let payload = Data(#"{"sub":"sabi@bluewhale.de","exp":\#(Int(exp))}"#.utf8).base64URLString()
        return "Bearer \(header).\(payload).c2lnbmF0dXJl"
    }

    private final class FakeRenewer: TokenRenewer, @unchecked Sendable {
        let newToken: String
        let error: (any Error)?
        private(set) var calls = 0

        init(newToken: String, error: (any Error)? = nil) {
            self.newToken = newToken
            self.error = error
        }

        func renew(email: String) async throws -> AuthClient.AuthResult {
            calls += 1
            if let error { throw error }
            return AuthClient.AuthResult(email: email, token: newToken)
        }
    }

    private struct Boom: Error {}

    // MARK: - Signed out

    func testSignedOutStateAndNoToken() async {
        XCTAssertEqual(manager.state, .signedOut)
        XCTAssertTrue(manager.needsSignIn)
        let token = await manager.ensureToken()
        XCTAssertNil(token)
    }

    // MARK: - Valid token

    func testValidTokenIsReturnedWithoutRenewal() async {
        let renewer = FakeRenewer(newToken: jwt(exp: now.timeIntervalSince1970 + 7200))
        manager = TokenManager(store: store, clock: { [now] in now }, renewer: renewer)
        try? store.save(.init(email: "sabi@bluewhale.de", token: jwt(exp: now.timeIntervalSince1970 + 3600)))

        // exp is beyond the renewal window → returned verbatim, no renewal.
        let token = await manager.ensureToken()
        XCTAssertEqual(token?.hasPrefix("Bearer "), true)
        XCTAssertEqual(renewer.calls, 0)
        XCTAssertEqual(manager.state, .valid(expiresAt: Date(timeIntervalSince1970: now.timeIntervalSince1970 + 3600)))
    }

    // MARK: - Transparent renewal before expiry (FR-047)

    func testRenewsTransparentlyWhenWithinWindow() async throws {
        let fresh = jwt(exp: now.timeIntervalSince1970 + 3600)
        let renewer = FakeRenewer(newToken: fresh)
        manager = TokenManager(store: store, clock: { [now] in now }, renewer: renewer)
        // exp in 60s — inside the 120s renewal window.
        try store.save(.init(email: "sabi@bluewhale.de", token: jwt(exp: now.timeIntervalSince1970 + 60)))

        let token = await manager.ensureToken()

        XCTAssertEqual(token, fresh)
        XCTAssertEqual(renewer.calls, 1)
        // The renewed token is persisted — the next read sees it.
        XCTAssertEqual(try store.load()?.token, fresh)
    }

    func testRenewsAfterOfflineExpiryOnReconnect() async throws {
        // The device was offline beyond token validity; back online → the
        // silent path re-issues transparently (R7).
        let fresh = jwt(exp: now.timeIntervalSince1970 + 3600)
        let renewer = FakeRenewer(newToken: fresh)
        manager = TokenManager(store: store, clock: { [now] in now }, renewer: renewer)
        try store.save(.init(email: "sabi@bluewhale.de", token: jwt(exp: now.timeIntervalSince1970 - 3600)))

        XCTAssertEqual(manager.state, .expired(expiresAt: Date(timeIntervalSince1970: now.timeIntervalSince1970 - 3600)))
        let token = await manager.ensureToken(online: true)
        XCTAssertEqual(token, fresh)
    }

    // MARK: - Offline expiry → local-only, nothing lost (FR-047)

    func testOfflineExpiryStaysLocalOnly() async throws {
        let renewer = FakeRenewer(newToken: jwt(exp: now.timeIntervalSince1970 + 3600))
        manager = TokenManager(store: store, clock: { [now] in now }, renewer: renewer)
        let expired = jwt(exp: now.timeIntervalSince1970 - 3600)
        try store.save(.init(email: "sabi@bluewhale.de", token: expired))

        let token = await manager.ensureToken(online: false)
        XCTAssertNil(token)
        XCTAssertEqual(renewer.calls, 0, "offline: no renewal attempt")
        // The credential slot is untouched — re-auth or reconnect can pick up.
        XCTAssertEqual(try store.load()?.token, expired)
    }

    func testExpiredWithoutRenewerRequiresSignIn() async throws {
        manager = TokenManager(store: store, clock: { [now] in now })   // no renewer
        try store.save(.init(email: "sabi@bluewhale.de", token: jwt(exp: now.timeIntervalSince1970 - 3600)))

        let token = await manager.ensureToken(online: true)
        XCTAssertNil(token)
        XCTAssertTrue(manager.needsSignIn, "expired + no silent path → sign-in prompt (FR-014)")
    }

    func testRenewalFailureStaysLocalOnly() async throws {
        let renewer = FakeRenewer(newToken: jwt(exp: now.timeIntervalSince1970 + 3600), error: Boom())
        manager = TokenManager(store: store, clock: { [now] in now }, renewer: renewer)
        let expired = jwt(exp: now.timeIntervalSince1970 - 3600)
        try store.save(.init(email: "sabi@bluewhale.de", token: expired))

        let token = await manager.ensureToken(online: true)
        XCTAssertNil(token)
        XCTAssertEqual(renewer.calls, 1)
        // Failed renewal keeps the previous credential — nothing is wiped.
        XCTAssertEqual(try store.load()?.token, expired)
        XCTAssertTrue(manager.needsSignIn)
    }

    // MARK: - Defensive exp handling

    func testUnparseableTokenIsTrustedUntilServer401() async {
        manager = TokenManager(store: store, clock: { [now] in now })
        try? store.save(.init(email: "sabi@bluewhale.de", token: "Bearer not.a.jwt"))

        // No exp claim → the server is the source of truth; use it as-is.
        let token = await manager.ensureToken()
        XCTAssertEqual(token, "Bearer not.a.jwt")
        XCTAssertEqual(manager.state, .valid(expiresAt: .distantFuture))
    }

    // MARK: - Sign-out (FR-048)

    func testSignOutClearsOnlyCredentials() async throws {
        try store.save(.init(email: "sabi@bluewhale.de", token: jwt(exp: now.timeIntervalSince1970 + 3600)))
        manager.signOut()
        XCTAssertEqual(manager.state, .signedOut)
        XCTAssertNil(try store.load())
    }

    // MARK: - Backend re-issued tokens (sliding TTL, FR-047)

    /// The backend re-issues the JWT on every authenticated response; the sync
    /// client forwards it here. The stored email is kept, only the token changes.
    func testApplyRenewedTokenReplacesTokenAndKeepsEmail() throws {
        let old = jwt(exp: now.timeIntervalSince1970 + 3600)
        let renewed = jwt(exp: now.timeIntervalSince1970 + 7200)
        try store.save(.init(email: "sabi@bluewhale.de", token: old))

        manager.applyRenewedToken(renewed, sentWith: old)

        let creds = try XCTUnwrap(store.load())
        XCTAssertEqual(creds.email, "sabi@bluewhale.de")
        XCTAssertEqual(JWTExpiry.expiry(of: creds.token),
                       Date(timeIntervalSince1970: now.timeIntervalSince1970 + 7200))
    }

    /// Signed out: a late response must not resurrect a cleared session.
    func testApplyRenewedTokenIsNoOpWhenSignedOut() {
        manager.applyRenewedToken(jwt(exp: now.timeIntervalSince1970 + 7200), sentWith: jwt(exp: 0))
        XCTAssertNil(try store.load())
    }

    /// The user signed out and re-signed in (as another account) while a
    /// request was in flight: the stored token no longer matches `sentWith` →
    /// the late renewal is dropped instead of overwriting the current session.
    func testApplyRenewedTokenIsNoOpWhenStoredTokenChanged() throws {
        let sent = jwt(exp: now.timeIntervalSince1970 + 3600)
        let current = jwt(exp: now.timeIntervalSince1970 + 4000)
        try store.save(.init(email: "sabi@bluewhale.de", token: current))

        manager.applyRenewedToken(jwt(exp: now.timeIntervalSince1970 + 7200), sentWith: sent)

        XCTAssertEqual(try store.load()?.token, current)
    }

    // MARK: - FR-047: local data and pending changes are untouched

    func testExpiredTokenCycleNeverTouchesLocalData() async throws {
        // A real local store with a pending change — the offline-expiry +
        // sign-out cycle must leave it exactly as it was.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sabi-token-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let db = try AppDatabase(path: tempDir.appendingPathComponent("sabi.sqlite").path)
        defer { db.close() }

        let writer = OutboxWriter(db: db)
        try writer.apply(op: .create) { _ in
            .init(entityType: "tank", entityId: UuidV7.new(), baseRevision: 0, localRevision: 1)
        }
        let pendingBefore = try writer.pendingCount()

        // Expired token, offline: no renewal, credential slot untouched.
        let expired = jwt(exp: now.timeIntervalSince1970 - 3600)
        try store.save(.init(email: "sabi@bluewhale.de", token: expired))
        _ = await manager.ensureToken(online: false)
        // Then the user signs out — local data must survive.
        manager.signOut()

        XCTAssertEqual(try writer.pendingCount(), pendingBefore)
        try await db.dbQueue.read { d in
            let record = try OutboxWriter.OutboxRecord.fetchOne(d)
            XCTAssertEqual(record?.status, "pending")
        }
    }

    // MARK: - JWTExpiry parsing

    func testJWTExpiryParsesClaimWithAndWithoutPrefix() {
        let exp = Date(timeIntervalSince1970: 1_800_000_123)
        let token = jwt(exp: 1_800_000_123)
        XCTAssertEqual(JWTExpiry.expiry(of: token), exp)
        XCTAssertEqual(JWTExpiry.expiry(of: String(token.dropFirst("Bearer ".count))), exp)
    }

    func testJWTExpiryReturnsNilForMalformedTokens() {
        XCTAssertNil(JWTExpiry.expiry(of: ""))
        XCTAssertNil(JWTExpiry.expiry(of: "garbage"))
        XCTAssertNil(JWTExpiry.expiry(of: "a.b"))                       // two segments
        XCTAssertNil(JWTExpiry.expiry(of: "a.!!!not-base64.c"))         // bad payload
        XCTAssertNil(JWTExpiry.expiry(of: "a.\(Data("{}".utf8).base64URLString()).c"))  // no exp claim
    }
}

private extension Data {
    func base64URLString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
