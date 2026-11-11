import Foundation
import Network

// MARK: - State

/// Reachability of the ACTUAL backend host (FR-040, US5 AS5).
///
/// This is NOT a generic "is there any network" check: the backend is a
/// home-network Raspberry Pi (or sabi-project.net), and what matters is
/// whether THIS host is reachable. Dual-stack rule: the host may be reachable
/// over IPv4 OR IPv6 — one working path means "reachable", and reporting
/// offline while a working path exists is a bug (FR-040).
enum BackendConnectivity: Equatable, Sendable {
    /// No probe has completed yet (the monitor just started).
    case unknown
    case reachable
    case unreachable
}

// MARK: - Probing

/// Abstraction over a backend-reachability probe — keeps DNS/socket concerns
/// out of the monitor and lets tests script results (T049).
protocol BackendProber: Sendable {
    /// Probes the backend host. True when ANY working path exists — for a
    /// dual-stack home network, one reachable address family suffices (FR-040).
    func probe() async -> Bool
}

/// Production prober: resolves the backend host to ALL of its addresses
/// (IPv4 + IPv6, `AF_UNSPEC`) and attempts a TCP connection to each,
/// concurrently. The first successful connection wins; the probe reports
/// reachable as soon as one path works, and unreachable only when every
/// resolved address fails (or DNS itself fails — then no path exists by name).
struct TCPBackendProber: BackendProber {

    let host: String
    let port: Int
    /// Per-address connect timeout; the whole probe is bounded by this,
    /// because all addresses are probed concurrently.
    var timeout: TimeInterval = 2.0

    /// A prober for the configured backend URL (host + port).
    static func forBackend(baseURL: URL = AppConfig.backendBaseURL) -> TCPBackendProber {
        let host = baseURL.host ?? ""
        let port = baseURL.port ?? (baseURL.scheme == "http" ? 80 : 443)
        return TCPBackendProber(host: host, port: port)
    }

    func probe() async -> Bool {
        let addresses = Self.resolveAddresses(host: host, port: port)
        guard !addresses.isEmpty else { return false }   // DNS failure → no path by name

        let reached = await withTaskGroup(of: Bool.self) { group -> Bool in
            for address in addresses {
                group.addTask { Self.connect(to: address, timeout: self.timeout) }
            }
            for await result in group where result {
                group.cancelAll()
                return true
            }
            return false
        }
        return reached
    }

    // MARK: DNS (dual-stack)

    private static func resolveAddresses(host: String, port: Int) -> [(sockaddr, socklen_t)] {
        var hints = addrinfo(
            ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: Int32(SOCK_STREAM),
            ai_protocol: 0, ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &info) == 0, let first = info else {
            return []
        }
        defer { freeaddrinfo(first) }

        var addresses: [(sockaddr, socklen_t)] = []
        var current: UnsafeMutablePointer<addrinfo>? = first
        while let entry = current {
            if let rawAddr = entry.pointee.ai_addr {
                let length = entry.pointee.ai_addrlen
                let addr: sockaddr = rawAddr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    $0.pointee
                }
                addresses.append((addr, length))
            }
            current = entry.pointee.ai_next
        }
        return addresses
    }

    // MARK: TCP connect (non-blocking, bounded)

    private static func connect(to address: (sockaddr, socklen_t), timeout: TimeInterval) -> Bool {
        var sa = address.0
        let length = address.1
        let fd = socket(Int32(sa.sa_family), SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return false }

        let result = withUnsafePointer(to: &sa) { ptr in
            Darwin.connect(fd, ptr, length)
        }
        if result == 0 { return true }                    // connected (e.g. loopback)
        if errno != EINPROGRESS { return false }          // immediate failure (refused, no route)

        var pollFD = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        var remaining = Int32(max(0, timeout * 1000))
        while remaining > 0 {
            let ready = poll(&pollFD, 1, remaining)
            if ready < 0 {
                if errno == EINTR {
                    // Interrupted (e.g. a sleep/wake transition): retry the wait,
                    // but never busy-spin on repeated interruptions.
                    usleep(1_000)
                    continue
                }
                return false
            }
            if ready == 0 { break }                       // timeout
            let revents = pollFD.revents
            if revents & Int16(POLLOUT) == 0 {
                // POLLERR/POLLHUP or any unexpected event: the connect cannot
                // succeed on this address — fail closed, never loop.
                return false
            }
            var socketError: Int32 = 0
            var sockLen = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &sockLen) == 0 else {
                return false
            }
            return socketError == 0                   // 0 → connected; else ECONNREFUSED, ...
        }
        return false
    }
}

// MARK: - Network changes

/// Abstraction over network-path change notifications — production uses
/// NWPathMonitor; tests drive the stream manually (T049).
protocol NetworkChangeSource: Sendable {
    /// Emits once per network-path change (interface/family/connectivity).
    /// Ends when the observing task stops.
    func changes() -> AsyncStream<Void>
}

/// Production source: NWPathMonitor on a private queue.
struct NWPathMonitorSource: NetworkChangeSource {

    func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        let monitor = NWPathMonitor()
        let queue = DispatchQueue(label: "sabi.connectivity.nwpathmonitor")
        monitor.pathUpdateHandler = { _ in continuation.yield(()) }
        monitor.start(queue: queue)
        continuation.onTermination = { @Sendable _ in
            monitor.cancel()
        }
        return stream
    }
}

// MARK: - Monitor

/// Watches reachability of the configured backend host (FR-040, FR-038/FR-039).
///
/// The probe is the single source of truth: state only changes when a probe
/// COMPLETES — a network-path change never flips the state to "offline" on its
/// own, it only triggers a re-probe. That is what prevents false "offline"
/// states (FR-040): during a WiFi↔cellular handover or a DNS flap, the
/// previous state stays visible until a probe has actually checked every
/// address family of the backend host.
@MainActor @Observable
final class ConnectivityMonitor {

    private(set) var state: BackendConnectivity = .unknown

    @ObservationIgnored private let prober: any BackendProber
    @ObservationIgnored private let networkChanges: any NetworkChangeSource
    /// Coalesces bursts of path changes (handovers emit several updates).
    @ObservationIgnored private let debounce: Duration
    @ObservationIgnored private var task: Task<Void, Never>?

    init(
        prober: any BackendProber,
        networkChanges: any NetworkChangeSource,
        debounce: Duration = .milliseconds(250)
    ) {
        self.prober = prober
        self.networkChanges = networkChanges
        self.debounce = debounce
    }

    /// Starts probing (idempotent). The first probe runs immediately; every
    /// network-path change re-probes after the debounce.
    func start() {
        guard task == nil else { return }
        state = .unknown

        let prober = self.prober
        let source = self.networkChanges
        let debounce = self.debounce

        task = Task { [weak self] in
            // First probe immediately — the state stays .unknown until it lands.
            self?.update(with: await prober.probe())

            for await _ in source.changes() {
                guard !Task.isCancelled else { break }
                do { try await Task.sleep(for: debounce) } catch { break }
                guard !Task.isCancelled else { break }
                self?.update(with: await prober.probe())
            }
        }
    }

    /// Stops probing. The last probe result stays visible as the state.
    func stop() {
        task?.cancel()
        task = nil
    }

    deinit {
        task?.cancel()
    }

    private func update(with reachable: Bool) {
        state = reachable ? .reachable : .unreachable
    }
}
