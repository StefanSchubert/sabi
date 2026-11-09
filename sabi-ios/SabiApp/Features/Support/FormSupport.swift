import SwiftUI

/// Shared helpers for the US1 form sheets.
enum FormSupport {

    /// Localized short display of an ISO-8601 UTC timestamp ("" when absent).
    static func displayDate(_ iso8601: String?) -> String {
        guard let iso8601,
              let date = ISO8601Timestamp.formatter.date(from: iso8601) else { return "" }
        return displayFormatter.string(from: date)
    }

    private static let displayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()

    /// Trims the text; nil when empty (optional fields stay NULL in the store).
    static func trimmedOrNil(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
