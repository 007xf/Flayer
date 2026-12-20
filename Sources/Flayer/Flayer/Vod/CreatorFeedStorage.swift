import Foundation
import CryptoKit
import Darwin

protocol CreatorShelfBacking: Sendable {
    func load() throws -> Data?
    func save(_ data: Data) throws
}
protocol CreatorShelfKey: Sendable {
    func read() throws -> Data?
    func write(_ data: Data) throws
}
struct CreatorKeychainKey: CreatorShelfKey {
    private let keys = TranslationCredentialStore(service: "org.flayer.creator-subscriptions.v1")
    func read() throws -> Data? {
        guard let value = try keys.token(for: "local-catalog") else { return nil }
        guard let key = Data(base64Encoded: value), key.count == 32 else { throw CreatorFeedError.storage }
        return key
    }
    func write(_ data: Data) throws { try keys.setToken(data.base64EncodedString(), for: "local-catalog") }
}

/// The content, identifiers, private feed/entry/homepage URLs AND validators are encrypted. Nothing is added to
/// preferences, exports, logs or public defaults. Only a random 256-bit key lives in the local Keychain.
struct EncryptedCreatorShelf: CreatorShelfBacking {
    let directory: URL
    let key: any CreatorShelfKey
    static let limit = 12 * 1024 * 1024
    private var file: URL { directory.appendingPathComponent("catalog.sealed") }
    private let domain = Data("Flayer:creator-subscriptions:1".utf8)
    init(directory: URL, key: any CreatorShelfKey = CreatorKeychainKey()) { self.directory = directory; self.key = key }
    private func directoryExists() throws -> Bool {
        var info = stat()
        guard lstat(directory.path, &info) == 0 else { if errno == ENOENT { return false }; throw CreatorFeedError.storage }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { throw CreatorFeedError.storage }
        return true
    }
    func load() throws -> Data? {
        do {
            guard try directoryExists() else { return nil }
            let fd = open(file.path, O_RDONLY|O_NOFOLLOW|O_CLOEXEC|O_NONBLOCK)
            guard fd >= 0 else { if errno == ENOENT { return nil }; throw CreatorFeedError.storage }
            let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true); defer { try? h.close() }
            var st = stat()
            guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= Self.limit + 28,
                  let sealed = try h.read(upToCount: Self.limit + 29), sealed.count == st.st_size,
                  let k = try key.read(), k.count == 32 else { throw CreatorFeedError.storage }
            return try AES.GCM.open(.init(combined: sealed), using: .init(data:k), authenticating:domain)
        } catch { throw CreatorFeedError.storage }
    }
    func save(_ data: Data) throws {
        guard data.count <= Self.limit else { throw CreatorFeedError.limit }
        do {
            if try !directoryExists() {
                try FileManager.default.createDirectory(at:directory, withIntermediateDirectories:true, attributes:[.posixPermissions:0o700])
            }
            var st = stat()
            let has = lstat(file.path,&st) == 0
            guard (has && (st.st_mode & S_IFMT) == S_IFREG) || (!has && errno == ENOENT) else { throw CreatorFeedError.storage }
            let k: Data
            if let existing = try key.read() { guard existing.count == 32 else { throw CreatorFeedError.storage }; k = existing }
            else {
                guard !has else { throw CreatorFeedError.storage } // Never silently replace a catalog whose key was lost.
                k = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }; try key.write(k)
            }
            guard let sealed = try AES.GCM.seal(data, using:.init(data:k), authenticating:domain).combined else { throw CreatorFeedError.storage }
            // Stage in the same private directory. A failed encryption/write/rename cannot replace a known-good catalog.
            let tmp = directory.appendingPathComponent(UUID().uuidString + ".tmp")
            let fd = open(tmp.path,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0o600)
            guard fd >= 0 else { throw CreatorFeedError.storage }
            defer { _ = unlink(tmp.path) }
            let h = FileHandle(fileDescriptor:fd, closeOnDealloc:true)
            do { try h.write(contentsOf:sealed); try h.synchronize(); try h.close() }
            catch { try? h.close(); throw CreatorFeedError.storage }
            guard rename(tmp.path,file.path) == 0 else { throw CreatorFeedError.storage }
        } catch { throw CreatorFeedError.storage }
    }
}

struct CreatorFeedHTTPReply: Sendable {
    let status: Int, data: Data, finalURL: URL
    var etag: String?, modified: String?, mime: String?, retryAfter: String?, robots: String?
    var authRequired = false
}
protocol CreatorFeedFetching: Sendable {
    func fetch(_ request: URLRequest) async throws -> CreatorFeedHTTPReply
}
struct CreatorFeedHTTP: CreatorFeedFetching {
    var configuration: @Sendable () -> URLSessionConfiguration = { .ephemeral }
    func fetch(_ request: URLRequest) async throws -> CreatorFeedHTTPReply {
        guard let original = request.url else { throw CreatorFeedError.invalidURL }
        let config = BoundedHTTPTransfer.hardenedConfiguration(configuration(), timeout:15)
        config.timeoutIntervalForResource = 30
        do {
            let v = try await BoundedHTTPTransfer(configuration:config, maximumBytes:CreatorFeedInput.maxBody,
                    redirects:.sameOrigin(maximum:3), preserveURLErrorCode:true, prepareRedirect:{ n in
                        guard let url = n.url, CreatorFeedInput.url(url.absoluteString, isFeed:true) != nil else { throw CreatorFeedError.redirect }
                        return n
                    }).run(request)
            return .init(status:v.http.statusCode, data:v.data, finalURL:v.http.url ?? original,
                         etag:CreatorFeedInput.validator(v.http.value(forHTTPHeaderField:"ETag")),
                         modified:CreatorFeedInput.validator(v.http.value(forHTTPHeaderField:"Last-Modified")), mime:v.http.mimeType,
                         retryAfter:v.http.value(forHTTPHeaderField:"Retry-After"), robots:v.http.value(forHTTPHeaderField:"X-Robots-Tag"),
                         authRequired:v.http.value(forHTTPHeaderField:"WWW-Authenticate") != nil || v.http.value(forHTTPHeaderField:"Proxy-Authenticate") != nil)
        } catch is CancellationError { throw CancellationError() }
        catch let error as URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost: throw CreatorFeedError.offline
            case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired, .appTransportSecurityRequiresSecureConnection: throw CreatorFeedError.tls
            case .userAuthenticationRequired, .userCancelledAuthentication: throw CreatorFeedError.accessDenied
            case .timedOut: throw CreatorFeedError.timeout
            default: throw CreatorFeedError.network
            }
        } catch let error as BoundedHTTPTransfer.TransferError {
            switch error {
            case .tooLarge: throw CreatorFeedError.tooLarge
            case .redirectRefused: throw CreatorFeedError.redirect
            case .timeout: throw CreatorFeedError.timeout
            case .invalidResponse: throw CreatorFeedError.invalidResponse
            default: throw CreatorFeedError.network
            }
        } catch let e as CreatorFeedError { throw e } catch { throw CreatorFeedError.network }
    }
}
