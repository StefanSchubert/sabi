import Foundation

/// Minimal JSON helpers for the TEXT-JSON columns of the local schema.
///
/// The domain tables store structured side-data as JSON strings
/// (`departure_record`, `ecological_role`, `details`, …). These helpers keep
/// the encoding compact, deterministic and null-safe.
enum LocalJSON {

    /// Encodes a non-empty string dictionary as compact JSON, or nil when empty.
    static func encodeObject(_ values: [String: String?]) -> String? {
        let filtered = values.filter { $0.value != nil }
        guard !filtered.isEmpty else { return nil }
        let object = filtered.reduce(into: [String: String]()) { result, pair in
            result[pair.key] = pair.value!
        }
        return encode(object)
    }

    /// Encodes a string array as compact JSON, or nil when empty.
    static func encodeArray(_ values: [String]) -> String? {
        guard !values.isEmpty else { return nil }
        return encode(values)
    }

    private static func encode(_ value: Encodable) -> String? {
        guard let data = try? JSONEncoder().encode(value),
              let string = String(data: data, encoding: .utf8) else { return nil }
        return string
    }

    /// Decodes a JSON array of strings (as stored in `ecological_role`).
    static func decodeStringArray(_ json: String?) -> [String] {
        guard let json,
              let data = json.data(using: .utf8),
              let values = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return values
    }

    /// Decodes a JSON object of strings (as stored in `departure_record` / `details`).
    static func decodeObject(_ json: String?) -> [String: String] {
        guard let json,
              let data = json.data(using: .utf8),
              let object = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return object
    }
}
