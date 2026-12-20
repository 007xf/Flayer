import Foundation

/// Validation failures for VOD source list cardinality and serialized payload bounds.
public enum VodExportValidationError: String, Error, Equatable, Hashable, Sendable {
    case negativeSiteCount
    case tooManySources
    case negativeByteCount
    case tooLarge
}

/// Pure cardinality and payload-size rules for VOD source list import and export.
public enum VodExportRules {
    /// Maximum number of sites allowed in a single imported or exported VOD list.
    public static let siteLimit = 256

    /// Maximum serialized JSON payload size in bytes (1 MiB).
    public static let byteLimit = 1_048_576

    /// Validates that `count` lies in `0...max(0, limit)`.
    public static func validateSiteCount(_ count: Int, limit: Int = siteLimit) throws {
        guard count >= 0 else { throw VodExportValidationError.negativeSiteCount }
        let effectiveLimit = max(0, limit)
        guard count <= effectiveLimit else { throw VodExportValidationError.tooManySources }
    }

    /// Validates that `byteCount` lies in `0...max(0, limit)`.
    public static func validateSerializedByteCount(_ byteCount: Int, limit: Int = byteLimit) throws {
        guard byteCount >= 0 else { throw VodExportValidationError.negativeByteCount }
        let effectiveLimit = max(0, limit)
        guard byteCount <= effectiveLimit else { throw VodExportValidationError.tooLarge }
    }

    /// Non-throwing predicate equivalent to `validateSiteCount(_:limit:)`.
    public static func isValidSiteCount(_ count: Int, limit: Int = siteLimit) -> Bool {
        count >= 0 && count <= max(0, limit)
    }

    /// Non-throwing predicate equivalent to `validateSerializedByteCount(_:limit:)`.
    public static func isValidSerializedByteCount(_ byteCount: Int, limit: Int = byteLimit) -> Bool {
        byteCount >= 0 && byteCount <= max(0, limit)
    }
}
