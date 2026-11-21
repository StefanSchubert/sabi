import Foundation

/// UUIDv7 generator (RFC 9562) — client-generated, time-ordered identity.
///
/// Layout (128 bits):
/// - 48-bit unix millisecond timestamp (big-endian)
/// - 4-bit version `0b0111` + 12 random bits
/// - 2-bit variant `0b10` + 62 random bits
///
/// Time-ordered: UUIDs minted later sort after earlier ones via the timestamp
/// prefix, which gives B-tree index locality for history and change tables
/// (research R3). Offline-created records are valid from creation — no ID
/// reassignment on upload (FR-025).
enum UuidV7 {

    /// Mints a new UUIDv7 in canonical 8-4-4-4-12 lowercase form.
    static func new() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let ms = UInt64(Date().timeIntervalSince1970 * 1_000)
        for i in 0..<6 {
            bytes[i] = UInt8((ms >> (8 * (5 - i))) & 0xFF)
        }
        // Version 7 in the high nibble of byte 6.
        bytes[6] = 0x70 | (UInt8.random(in: 0...255) & 0x0F)
        // Variant `10` in the high bits of byte 8.
        bytes[8] = 0x80 | (UInt8.random(in: 0...255) & 0x3F)
        for i in 9..<16 {
            bytes[i] = UInt8.random(in: 0...255)
        }
        return canonical(bytes)
    }

    /// Parses a UUIDv7 string back into its 48-bit unix millisecond timestamp.
    /// Returns nil for non-UUIDv7 input (wrong version nibble).
    static func timestamp(from string: String) -> UInt64? {
        guard let uuid = UUID(uuidString: string) else { return nil }
        let bytes = withUnsafeBytes(of: uuid.uuid) { Array($0) }
        guard (bytes[6] >> 4) == 7 else { return nil }   // version nibble must be 7
        var ms: UInt64 = 0
        for i in 0..<6 {
            ms = (ms << 8) | UInt64(bytes[i])
        }
        return ms
    }

    /// The version nibble of a canonical UUID string (4, 7, …), or nil if not a valid UUID.
    static func version(from string: String) -> Int? {
        guard let uuid = UUID(uuidString: string) else { return nil }
        let bytes = withUnsafeBytes(of: uuid.uuid) { Array($0) }
        return Int(bytes[6] >> 4)
    }

    private static func canonical(_ bytes: [UInt8]) -> String {
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let chunks = [hex.prefix(8),
                      hex.dropFirst(8).prefix(4),
                      hex.dropFirst(12).prefix(4),
                      hex.dropFirst(16).prefix(4),
                      hex.dropFirst(20)]
        return chunks.map(String.init).joined(separator: "-")
    }
}

/// ISO-8601 UTC timestamps for the local store (TEXT columns, `yyyy-MM-dd'T'HH:mm:ss.SSS'Z'`).
/// Wall-clock values are informational only — conflict detection uses revisions (R5).
enum ISO8601Timestamp {
    // DateFormatter is immutable once configured and Sendable in this SDK.
    static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        f.timeZone = TimeZone(identifier: "UTC")
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// Wire timestamps may omit fractional seconds (e.g. `2026-11-07T11:58:00Z`) —
    /// a second formatter covers that shape (FR-027 tombstone metadata).
    static let plainFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        f.timeZone = TimeZone(identifier: "UTC")
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    static func now() -> String {
        formatter.string(from: Date())
    }

    /// Parses a UTC ISO-8601 timestamp (with or without fractional seconds).
    static func date(from value: String) -> Date? {
        formatter.date(from: value) ?? plainFormatter.date(from: value)
    }

    /// Normalizes a wire timestamp to the local format; `nil` when missing or unparseable.
    static func normalized(_ value: String?) -> String? {
        guard let value, let date = Self.date(from: value) else { return nil }
        return formatter.string(from: date)
    }

    /// `value` (UTC ISO-8601) shifted by whole days — tombstone retention (R6).
    /// Falls back to `now()` when the value is missing or unparseable.
    static func adding(days: Int, to value: String?) -> String {
        guard let date = value.flatMap(Self.date(from:)) else { return now() }
        return formatter.string(from: date.addingTimeInterval(TimeInterval(days) * 86_400))
    }
}
