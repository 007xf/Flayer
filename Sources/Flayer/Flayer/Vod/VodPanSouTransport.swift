import CryptoKit
import Foundation

/// One independent Keychain item per configured service (including reverse proxy prefix).
/// Passwords are login input only. Load/save is synchronous so the owning actor can serialize logout/401.
struct VodPanSouToken: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let bearer: String
    let expiresAt: Int64
    var description: String { "VodPanSouToken(redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
    var headerSafe: Bool {
        !bearer.isEmpty && bearer.utf8.count <= 8192 &&
        bearer.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45,46,95].contains($0) }
    }
}

protocol VodPanSouTokenStoring: Sendable {
    func read(for endpoint: VodPanSouEndpoint) throws -> VodPanSouToken?
    func set(_ token: VodPanSouToken?, for endpoint: VodPanSouEndpoint) throws
    func remove(_ rejected: VodPanSouToken, for endpoint: VodPanSouEndpoint) throws
}

struct VodPanSouKeychain: VodPanSouTokenStoring {
    private let storage: TranslationCredentialStore
    init(storage: TranslationCredentialStore = .init(service: "org.flayer.vod.pansou")) { self.storage = storage }
    private static let lock = NSLock()
    private struct Record: Codable { let bearer: String; let expiresAt: Int64 }
    private func key(_ endpoint: VodPanSouEndpoint) -> String {
        SHA256.hash(data: Data(endpoint.baseURL.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private func load(_ endpoint: VodPanSouEndpoint) throws -> VodPanSouToken? {
        guard let text = try storage.token(for: key(endpoint)) else { return nil }
        guard text.utf8.count <= 12_288, let r = try? JSONDecoder().decode(Record.self, from: Data(text.utf8)) else {
            throw VodPanSouError.credentialUnavailable
        }
        let result = VodPanSouToken(bearer: r.bearer, expiresAt: r.expiresAt)
        guard result.headerSafe else { throw VodPanSouError.credentialUnavailable }
        return result
    }
    func read(for endpoint: VodPanSouEndpoint) throws -> VodPanSouToken? {
        do { return try Self.lock.withLock { try load(endpoint) } }
        catch { throw VodPanSouError.credentialUnavailable }
    }
    func set(_ token: VodPanSouToken?, for endpoint: VodPanSouEndpoint) throws {
        do {
            try Self.lock.withLock {
                let text = try token.map { String(decoding: try JSONEncoder().encode(Record(bearer: $0.bearer, expiresAt: $0.expiresAt)), as: UTF8.self) }
                try storage.setToken(text, for: key(endpoint))
            }
        } catch { throw VodPanSouError.credentialUnavailable }
    }
    func remove(_ rejected: VodPanSouToken, for endpoint: VodPanSouEndpoint) throws {
        do {
            try Self.lock.withLock {
                if try load(endpoint) == rejected { try storage.setToken(nil, for: key(endpoint)) }
            }
        } catch { throw VodPanSouError.credentialUnavailable }
    }
}

struct VodPanSouReply: Sendable {
    let status: Int
    let data: Data
}

protocol VodPanSouTransporting: Sendable {
    func exchange(_ request: URLRequest, limit: Int) async throws -> VodPanSouReply
}

struct VodPanSouHTTP: VodPanSouTransporting {
    func exchange(_ request: URLRequest, limit: Int) async throws -> VodPanSouReply {
        let config = BoundedHTTPTransfer.hardenedConfiguration(timeout: 15)
        config.timeoutIntervalForResource = 30
        // All redirects (including same-host 307/password replay) are refused. No ambient cookies, auth store or URLCache.
        do {
            let reply = try await BoundedHTTPTransfer(configuration: config, maximumBytes: limit, redirects: .refuse).run(request)
            return .init(status: reply.http.statusCode, data: reply.data)
        } catch let e as BoundedHTTPTransfer.TransferError {
            switch e {
            case .tooLarge: throw VodPanSouError.responseTooLarge
            case .redirectRefused: throw VodPanSouError.redirectRefused
            case .timeout: throw VodPanSouError.timeout
            case .invalidResponse: throw VodPanSouError.invalidResponse
            case .network, .file: throw VodPanSouError.network
            }
        } catch is CancellationError { throw CancellationError() }
        catch { throw VodPanSouError.network }
    }
}
