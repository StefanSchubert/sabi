import XCTest
@testable import SabiApp

/// Unit tests for backend reachability monitoring (spec 008-native-ios-client,
/// T049, FR-040 / US5 AS5).
///
/// Pins: the monitor probes the ACTUAL backend host (not a generic network
/// check); state changes only when a probe COMPLETES — never on a raw path
/// change (no false "offline"); dual-stack: one working address family
/// suffices, verified against real loopback sockets (IPv4-only, IPv6-only,
/// none).
@MainActor
final class ConnectivityMonitorTests: XCTestCase {

    // MARK: - Monitor behaviour (scripted probe)

    func testInitialProbeSetsReachable() async throws {
        let monitor = makeMonitor(prober: ScriptedProber(results: [true]))
        monitor.start()
        try await waitUntil { monitor.state == .reachable }
    }

    func testInitialProbeSetsUnreachable() async throws {
        let monitor = makeMonitor(prober: ScriptedProber(results: [false]))
        monitor.start()
        try await waitUntil { monitor.state == .unreachable }
    }

    func testStateIsUnknownUntilTheFirstProbeCompletes() async throws {
        // Gated: the first probe cannot complete until released — the state
        // must stay .unknown in between (no premature "offline").
        let prober = GatedProber(result: true)
        let monitor = makeMonitor(prober: prober)
        monitor.start()
        XCTAssertEqual(monitor.state, .unknown)

        prober.release()
        try await waitUntil { monitor.state == .reachable }
    }

    func testPathChangeReprobesAndUpdatesState() async throws {
        let source = ScriptedChangeSource()
        let monitor = makeMonitor(prober: ScriptedProber(results: [true, false, true]),
                                  source: source)
        monitor.start()
        try await waitUntil { monitor.state == .reachable }

        source.emitChange()
        try await waitUntil { monitor.state == .unreachable }

        source.emitChange()
        try await waitUntil { monitor.state == .reachable }
    }

    func testNoFalseOfflineWhileProbeInFlight() async throws {
        // FR-040: a path change triggers a re-probe but must NOT flip the
        // state while the probe is still running — the previous (reachable)
        // state stays visible until the result lands.
        let source = ScriptedChangeSource()
        let prober = GatedProber(result: true)
        let monitor = makeMonitor(prober: prober, source: source)
        monitor.start()
        prober.release()
        try await waitUntil { monitor.state == .reachable }

        source.emitChange()
        // The re-probe is in flight (blocked on the gate) — state unchanged.
        try await waitUntil { prober.probeCount >= 2 }
        XCTAssertEqual(monitor.state, .reachable)

        prober.release()
        try await waitUntil { prober.probeCount >= 2 }
        XCTAssertEqual(monitor.state, .reachable)
    }

    // MARK: - Production prober against real loopback sockets (FR-040)

    func testIPv4ListenerIsReachable() async throws {
        let listener = LoopbackListener()
        try listener.startIPv4()
        defer { listener.stop() }

        let prober = TCPBackendProber(host: "127.0.0.1", port: Int(listener.port), timeout: 2)
        let reachable = await prober.probe()
        XCTAssertTrue(reachable)
    }

    func testClosedPortIsUnreachable() async {
        // Nothing listens on loopback port 1 — connection refused, fast fail.
        let prober = TCPBackendProber(host: "127.0.0.1", port: 1, timeout: 2)
        let reachable = await prober.probe()
        XCTAssertFalse(reachable)
    }

    func testDualStackIPv6OnlyPathIsReachable() async throws {
        // FR-040 / US5 AS5: "localhost" resolves to BOTH 127.0.0.1 and ::1,
        // but only the IPv6 path has a listener — the probe must still report
        // reachable (no false "offline" when one family works).
        let listener = LoopbackListener()
        try listener.startIPv6()
        defer { listener.stop() }

        let prober = TCPBackendProber(host: "localhost", port: Int(listener.port), timeout: 2)
        let reachable = await prober.probe()
        XCTAssertTrue(reachable)
    }

    func testUnresolvableHostIsUnreachable() async {
        // RFC 2606 reserves .invalid — DNS must fail, and a DNS failure means
        // no path exists by name (genuinely offline, not a false negative).
        let prober = TCPBackendProber(host: "no-such-host-sabi.invalid", port: 443, timeout: 2)
        let reachable = await prober.probe()
        XCTAssertFalse(reachable)
    }

    // MARK: - Helpers & fixtures

    private func makeMonitor(
        prober: any BackendProber,
        source: ScriptedChangeSource = ScriptedChangeSource(),
        debounce: Duration = .milliseconds(50)
    ) -> ConnectivityMonitor {
        ConnectivityMonitor(prober: prober, networkChanges: source, debounce: debounce)
    }

    private struct TestTimeout: Error {}

    private func waitUntil(_ condition: @MainActor () -> Bool,
                           timeout seconds: Double = 5) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Pops scripted results (defaults to true when exhausted).
    private final class ScriptedProber: BackendProber, @unchecked Sendable {
        private let lock = NSLock()
        private var results: [Bool]

        init(results: [Bool]) { self.results = results }

        func probe() async -> Bool { nextResult() }

        private func nextResult() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return results.isEmpty ? true : results.removeFirst()
        }
    }

    /// Blocks every probe on a one-shot gate until `release()`; counts probes.
    private final class GatedProber: BackendProber, @unchecked Sendable {
        private let lock = NSLock()
        private var gate: DispatchSemaphore?
        private var count = 0
        private let result: Bool

        init(result: Bool) { self.result = result }

        var probeCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }

        func release() {
            lock.lock()
            let gate = self.gate ?? DispatchSemaphore(value: 0)
            self.gate = gate
            lock.unlock()
            gate.signal()
        }

        func probe() async -> Bool {
            engageGate()   // sync helper: blocks a cooperative-pool thread, never the main actor
            return result
        }

        private func engageGate() {
            lock.lock()
            count += 1
            let gate = self.gate ?? DispatchSemaphore(value: 0)
            self.gate = gate
            lock.unlock()
            gate.wait()
        }
    }

    /// Manual stand-in for NWPathMonitor.
    private final class ScriptedChangeSource: NetworkChangeSource, @unchecked Sendable {
        private let (stream, continuation) = AsyncStream.makeStream(of: Void.self)

        func changes() -> AsyncStream<Void> { stream }
        func emitChange() { continuation.yield(()) }
    }

    // MARK: - Loopback listener (real sockets)

    // NOTE: the loopback TCP listener used by these tests lives in
    // Fixtures/LoopbackListener.swift (shared with StatusSeparationTests).
}
