import Foundation
@testable import SabiApp

/// Shared test fixture: a scripted `AuthTransport` that records the last
/// request and replays canned backend responses (no network). Tests run
/// serially on one thread, so no synchronization is needed.
final class ScriptedAuthTransport: AuthTransport, @unchecked Sendable {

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
