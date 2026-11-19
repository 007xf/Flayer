import Foundation

/// Lets `localizedDescription` show the Chinese message instead of
/// "FlayerError error N" wherever a FlayerError is caught as a plain Error.
extension FlayerError: LocalizedError {
    public var errorDescription: String? { message }
    public var failureReason: String? { detail }
}

extension FlayerError {
    /// Plain-text report for the "复制详情" action: category, message and redacted detail only.
    public var copyableReport: String {
        var lines = [FL("Flayer 错误：\(message)"), FL("类别：\(category.rawValue)")]
        if let detail, !detail.isEmpty { lines.append(FL("详情：\(detail)")) }
        return lines.joined(separator: "\n")
    }
}
