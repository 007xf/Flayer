import Foundation

/// The two cloud services. Nothing of a service is registered or reachable unless its client identifier is configured
/// (`CloudClientConfiguration`).
enum CloudService: String, CaseIterable, Sendable, Codable {
    case oneDrive, googleDrive

    /// The part of the Keychain account name (`<providerKey>/<accountKey>`) and of the stable address scheme.
    var providerKey: String {
        switch self {
        case .oneDrive: return "onedrive"
        case .googleDrive: return "gdrive"
        }
    }

    /// `flayer-onedrive` / `flayer-gdrive`.
    var urlScheme: String { "flayer-" + providerKey }

    /// Product names are never translated.
    var productName: String {
        switch self {
        case .oneDrive: return "OneDrive"
        case .googleDrive: return "Google Drive"
        }
    }
}

/// How a sign-in ended when it did not succeed. These are the only reasons the views are shown.
enum CloudSignInFailure: Error, Equatable, Sendable, LocalizedError {
    case cancelled, timedOut, denied, network

    var errorDescription: String? {
        switch self {
        case .cancelled: return FL("登录已取消")
        case .timedOut: return FL("登录超时，请重新登录")
        case .denied: return FL("登录没有被允许，请重试")
        case .network: return FL("登录时网络出错，请检查网络后重试")
        }
    }
}

/// A failed cloud request. It carries a category, the HTTP status when there was one and a localized message. It never carries an
/// address, a header, a body, a token or an account name.
struct CloudError: Error, Equatable, Sendable, LocalizedError, CustomStringConvertible {
    enum Category: String, Sendable {
        case network, timeout, tooLarge, redirectRefused, invalidResponse
        /// The service answered 401 and a refreshed token did not help.
        case unauthorized
        /// The refresh token is no longer accepted (`invalid_grant`) or the item is gone: the user has to sign in again.
        case needsSignIn
        case forbidden, notFound, rateLimited, server
        /// Any other 4xx answer.
        case rejected
        case keychain
        case notConfigured
    }

    let category: Category
    let status: Int?
    let service: CloudService?
    /// The server's retry interval, when present.
    let retryAfter: TimeInterval?
    /// True only for an explicit file-specific permission failure, never for an arbitrary 403.
    let filePermissionDenied: Bool

    init(_ category: Category, status: Int? = nil, service: CloudService? = nil, retryAfter: TimeInterval? = nil,
         filePermissionDenied: Bool = false) {
        self.category = category; self.status = status; self.service = service; self.retryAfter = retryAfter
        self.filePermissionDenied = filePermissionDenied
    }

    var errorDescription: String? {
        let name = service?.productName ?? "Cloud"
        switch category {
        case .network: return FL("网络连接失败")
        case .timeout: return FL("网络请求超时")
        case .tooLarge: return FL("下载内容超过允许的大小")
        case .redirectRefused: return FL("服务器把请求转到了不被允许的地址")
        case .invalidResponse: return FL("服务器返回了无法识别的响应")
        case .unauthorized, .needsSignIn: return FL("\(verbatim: name) 的登录已失效，请重新登录")
        case .forbidden: return FL("没有权限访问这个网盘文件")
        case .notFound: return FL("网盘里找不到这个文件，它可能已被移动或删除")
        case .rateLimited: return FL("网盘请求过于频繁，请稍后再试")
        case .server: return FL("网盘服务暂时不可用，请稍后再试")
        case .rejected: return FL("网盘拒绝了这个请求")
        case .keychain: return FL("无法读写钥匙串中的网盘登录信息")
        case .notConfigured: return FL("网盘登录还没有配置")
        }
    }

    var description: String { "CloudError(\(category.rawValue)\(status.map { ", \($0)" } ?? ""))" }
}

/// Time as the cloud code sees it, so tests can run backoff and expiry without waiting.
struct CloudClock: Sendable {
    var now: @Sendable () -> Date
    var sleep: @Sendable (TimeInterval) async throws -> Void

    static let system = CloudClock(
        now: { Date() },
        sleep: { seconds in
            var remaining = seconds
            while remaining > 0 {
                let interval = min(remaining, 3600)
                try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                remaining -= interval
            }
        })
}
