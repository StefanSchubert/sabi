import Foundation

/// Shared loopback TCP listener for reachability tests (FR-040, US5 AS5).
///
/// A socket in LISTEN state completes the handshake without `accept()`, which
/// is all a reachability probe needs. Used by `ConnectivityMonitorTests` (the
/// prober itself) and `StatusSeparationTests` (the status surface reporting
/// the actually working path on dual-stack networks).
enum LoopbackSocketError: Error { case failed(Int32) }

final class LoopbackListener: @unchecked Sendable {
    private var fd: Int32 = -1
    private(set) var port: UInt16 = 0

    /// Starts a listener bound to 127.0.0.1 (IPv4-only path).
    func startIPv4() throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LoopbackSocketError.failed(errno) }
        var v4 = sockaddr_in()
        v4.sin_family = sa_family_t(AF_INET)
        v4.sin_port = 0
        // NOTE: `INADDR_LOOPBACK` is the raw integer 0x7F000001 — assigning it
        // directly to s_addr yields 1.0.0.127 on little-endian (bind fails with
        // EADDRNOTAVAIL). UInt32(bigEndian:) gives 127.0.0.1 in network byte
        // order on any endianness.
        v4.sin_addr = in_addr(s_addr: UInt32(bigEndian: 0x7F_00_00_01))
        let bound = withUnsafePointer(to: &v4) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { throw LoopbackSocketError.failed(errno) }
        try readPort(asIPv4: true)
        guard listen(fd, 8) == 0 else { throw LoopbackSocketError.failed(errno) }
    }

    /// Starts a listener bound to ::1 (IPv6-only path).
    func startIPv6() throws {
        fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LoopbackSocketError.failed(errno) }
        var v6 = sockaddr_in6()
        v6.sin6_family = sa_family_t(AF_INET6)
        v6.sin6_port = 0
        v6.sin6_addr = in6addr_loopback
        let bound = withUnsafePointer(to: &v6) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard bound == 0 else { throw LoopbackSocketError.failed(errno) }
        try readPort(asIPv4: false)
        guard listen(fd, 8) == 0 else { throw LoopbackSocketError.failed(errno) }
    }

    private func readPort(asIPv4: Bool) throws {
        if asIPv4 {
            var v4 = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let result = withUnsafeMutablePointer(to: &v4) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    getsockname(fd, sa, &length)
                }
            }
            guard result == 0 else { throw LoopbackSocketError.failed(errno) }
            port = UInt16(bigEndian: v4.sin_port)
        } else {
            var v6 = sockaddr_in6()
            var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
            let result = withUnsafeMutablePointer(to: &v6) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    getsockname(fd, sa, &length)
                }
            }
            guard result == 0 else { throw LoopbackSocketError.failed(errno) }
            port = UInt16(bigEndian: v6.sin6_port)
        }
    }

    func stop() {
        if fd >= 0 { close(fd); fd = -1 }
    }

    deinit { stop() }
}
