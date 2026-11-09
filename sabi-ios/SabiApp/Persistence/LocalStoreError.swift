import Foundation
import GRDB

/// Typed errors of the local store (US1, FR-008 / AS7).
///
/// The UI distinguishes exactly these failure classes so it can show a clear,
/// actionable message instead of crashing or corrupting state:
/// - `storageUnavailable`: the database could not be written (exhausted or
///   read-only storage) — existing data stays intact.
/// - `validationFailure`: the input violates a domain rule (FR-001) — nothing
///   was written.
/// - `recordNotFound`: the addressed record does not exist (or is tombstoned).
/// - `unknown`: anything else — surfaced verbatim for diagnostics.
enum LocalStoreError: Error, Equatable {
    case storageUnavailable
    case validationFailure(String)
    case recordNotFound(String)
    case unknown(String)

    /// A user-presentable description (i18n happens in the UI layer).
    var message: String {
        switch self {
        case .storageUnavailable:
            return "Storage unavailable"
        case .validationFailure(let detail):
            return detail
        case .recordNotFound(let entity):
            return "Record not found: \(entity)"
        case .unknown(let underlying):
            return underlying
        }
    }
}

/// Maps GRDB/SQLite failures to `LocalStoreError` (data-model.md §4, rule 6).
///
/// - Full / cannot-open / read-only / I/O → `storageUnavailable` (AS7: the
///   write is rejected with a clear error, existing data stays intact).
/// - Constraint violations → `validationFailure` (the domain write is rolled
///   back atomically by the surrounding transaction).
/// - `LocalStoreError` passes through unchanged.
enum LocalStoreErrorMapper {

    static func map(_ error: Error) -> LocalStoreError {
        if let typed = error as? LocalStoreError {
            return typed
        }
        if let dbError = error as? DatabaseError {
            // Primary-code patterns match their extended variants via `~=`.
            switch dbError.extendedResultCode {
            case .SQLITE_FULL,      // 13 — no more disk space
                 .SQLITE_CANTOPEN,  // 14 — cannot open/create the file
                 .SQLITE_READONLY,  //  8 — read-only database (chmod 0444)
                 .SQLITE_IOERR:     // 10 — disk I/O failure (disk full, …)
                return .storageUnavailable
            case .SQLITE_CONSTRAINT:  // 19 — FK / unique / not-null violation
                return .validationFailure("database constraint violated")
            default:
                let code = dbError.extendedResultCode.rawValue
                return .unknown(dbError.message ?? "SQLite error (\(code))")
            }
        }
        return .unknown(String(describing: error))
    }

    /// Runs `body` and converts any non-typed failure into a `LocalStoreError`.
    /// Typed errors (validation, recordNotFound, …) pass through unchanged.
    static func map<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as LocalStoreError {
            throw error
        } catch {
            throw map(error)
        }
    }
}
