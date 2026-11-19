import Foundation
import CryptoKit
import Darwin

/// A developer-owned application credential, never a shared third-party key.
/// Debug descriptions and reflection deliberately omit both credential values.
public struct DandanplayCredentials: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let appID: String
    fileprivate let secret: String
    public init(appID: String, appSecret: String) throws {
        guard Self.valid(appID), Self.valid(appSecret) else { throw DandanplayError.invalidInput }
        self.appID = appID; self.secret = appSecret
    }
    private static func valid(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 1024 && !value.unicodeScalars.contains { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }
    }
    public var description: String { "DandanplayCredentials(configured)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["configured": true]) }
}

public protocol DandanplayCredentialStoring: Sendable {
    func loadCredentials() async throws -> DandanplayCredentials?
}

/// Reads only Flayer's explicitly named Keychain item. No browser or personal
/// settings are inspected. Existing Keychain code disables authentication UI.
public struct DandanplayKeychainStore: DandanplayCredentialStoring {
    public let service: String
    public let account: String
    public init(service: String = "org.flayer.dandanplay", account: String = "open-api") { self.service = service; self.account = account }
    private struct Payload: Codable { let appID: String; let appSecret: String }
    public func loadCredentials() async throws -> DandanplayCredentials? {
        do {
            guard let token = try TranslationCredentialStore(service: service).token(for: account) else { return nil }
            guard token.utf8.count <= 8192, let data = token.data(using: .utf8) else { throw DandanplayError.credentialsUnavailable }
            let value = try JSONDecoder().decode(Payload.self, from: data)
            return try DandanplayCredentials(appID: value.appID, appSecret: value.appSecret)
        } catch { throw DandanplayError.credentialsUnavailable }
    }
    /// Called only by an explicit credential-setting action; no credentials are
    /// embedded in the application, command arguments, preferences or documents.
    public func save(_ credentials: DandanplayCredentials?) throws {
        do {
            let text: String?
            if let credentials {
                let data = try JSONEncoder().encode(Payload(appID: credentials.appID, appSecret: credentials.secret))
                guard let encoded = String(data: data, encoding: .utf8) else { throw DandanplayError.credentialsUnavailable }
                text = encoded
            } else { text = nil }
            try TranslationCredentialStore(service: service).setToken(text, for: account)
        } catch { throw DandanplayError.credentialsUnavailable }
    }
}

public enum DandanplayError: Error, Equatable, Sendable, LocalizedError {
    case credentialsMissing, credentialsUnavailable, invalidInput, fileUnavailable, fileChanged
    case authentication, rateLimited, server(Int), apiRejected(Int), invalidResponse, responseTooLarge, redirectRejected, network, timeout
    public var errorDescription: String? {
        switch self {
        case .credentialsMissing: return FL("尚未配置弹弹play应用凭据，请先申请并保存自己的 AppID 与 AppSecret")
        case .credentialsUnavailable: return FL("无法读取或保存弹弹play应用凭据，请检查 Flayer 的钥匙串项目")
        case .invalidInput: return FL("弹弹play请求参数无效，请检查文件、时长或搜索条件")
        case .fileUnavailable: return FL("无法读取用于匹配的本地普通文件")
        case .fileChanged: return FL("视频文件在读取期间已改变，请重新匹配")
        case .authentication: return FL("弹弹play应用认证失败，请检查凭据、应用权限与系统时间")
        case .rateLimited: return FL("弹弹play请求额度或频率受限，请稍后重试")
        case .server(let status): return FL("弹弹play服务暂不可用（HTTP \(status)）")
        case .apiRejected: return FL("弹弹play未接受请求，请检查应用权限和请求条件")
        case .invalidResponse: return FL("弹弹play响应格式无效，请稍后重试")
        case .responseTooLarge: return FL("弹弹play响应超过大小或条数限制，请缩小查询范围")
        case .redirectRejected: return FL("弹弹play返回了不允许的跳转，已停止请求")
        case .network: return FL("无法连接弹弹play服务，请检查网络后重试")
        case .timeout: return FL("弹弹play请求超时，请稍后重试")
        }
    }
}

public enum DandanplayMatchMode: String, Sendable { case hashAndFileName, fileNameOnly, hashOnly }
public struct DandanplayFileFingerprint: Equatable, Sendable {
    /// Basename without extension; this value is sent only on explicit matching.
    public let fileName: String
    public let fileHash: String
    public let fileSize: Int64
    public let videoDuration: Int32
}
public struct DandanplayMatchCandidate: Equatable, Sendable, Identifiable {
    public var id: Int64 { episodeID }
    public let episodeID: Int64
    public let animeID: Int64?
    public let animeTitle: String
    public let episodeTitle: String
    public let type: String?
    /// Signed seconds: a negative value means earlier danmaku arrival.
    public let shift: Double
}
public struct DandanplayMatchResult: Equatable, Sendable {
    public let isMatched: Bool
    /// Preserve the provider's ranking. A fuzzy candidate is never auto-selected.
    public let candidates: [DandanplayMatchCandidate]
}
public struct DandanplaySearchResult: Equatable, Sendable {
    public let hasMore: Bool
    public let candidates: [DandanplayMatchCandidate]
}
public struct DandanplayCommentResult: Sendable {
    public let items: [FlayerDanmakuItem]
    public let reportedCount: Int
    /// Includes malformed, unsupported, duplicate and shifted-before-zero items.
    public let rejectedCount: Int
}

/// Uses the official signed v2 API. Results remain in memory, and no response,
/// credential, request body or complete local source path is logged or persisted.
public actor DandanplayService {
    public static let apiURL = URL(string: "https://api.dandanplay.net")!
    public static let hashPrefixBytes = 16 * 1024 * 1024
    private let credentials: any DandanplayCredentialStoring
    private let configuration: URLSessionConfiguration
    private let now: @Sendable () -> Date
    private let timeout: TimeInterval
    private let maximumBytes: Int
    public init(credentials: any DandanplayCredentialStoring = DandanplayKeychainStore(), session: URLSession? = nil,
                timeout: TimeInterval = 20, maximumResponseBytes: Int = 16 * 1024 * 1024,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.credentials = credentials; self.now = now
        self.timeout = timeout.isFinite ? min(60, max(0.1, timeout)) : 20
        self.maximumBytes = min(32 * 1024 * 1024, max(1, maximumResponseBytes))
        // Copy injectable protocol configuration, then enforce privacy and own
        // redirect handling even when a caller supplied a default/shared session.
        let config = session?.configuration ?? .ephemeral
        config.httpCookieStorage = nil; config.httpShouldSetCookies = false
        config.urlCache = nil; config.urlCredentialStorage = nil; config.httpAdditionalHeaders = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.configuration = config
    }

    public func match(file: URL, duration: Double, mode: DandanplayMatchMode = .hashAndFileName) async throws -> DandanplayMatchResult {
        let credential = try await configuredCredentials()
        let fingerprint = try await Self.fingerprint(file: file, duration: duration)
        let request = MatchRequest(fileName: fingerprint.fileName, fileHash: fingerprint.fileHash,
                                   fileSize: fingerprint.fileSize, videoDuration: fingerprint.videoDuration, matchMode: mode.rawValue)
        let data = try await call(path: "/api/v2/match", body: JSONEncoder().encode(request), credentials: credential)
        let response: MatchResponse = try Self.decode(data, requiresSuccess: true)
        let values = response.matches ?? []
        guard values.count <= 4096 else { throw DandanplayError.responseTooLarge }
        let candidates = try values.map(Self.candidate)
        guard !response.isMatched || candidates.count == 1 else { throw DandanplayError.invalidResponse }
        return .init(isMatched: response.isMatched, candidates: candidates)
    }

    public func search(anime: String, episode: String? = nil) async throws -> DandanplaySearchResult {
        let anime = anime.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (2...200).contains(anime.count), Self.safeText(anime, maximum: 800) else { throw DandanplayError.invalidInput }
        if let episode { guard episode.count <= 20, Self.safeText(episode, maximum: 80) else { throw DandanplayError.invalidInput } }
        let credential = try await configuredCredentials()
        var query = [URLQueryItem(name: "anime", value: anime), URLQueryItem(name: "v2", value: "true")]
        if let episode, !episode.isEmpty { query.append(.init(name: "episode", value: episode)) }
        let data = try await call(path: "/api/v2/search/episodes", query: query, credentials: credential)
        let response: SearchResponse = try Self.decode(data, requiresSuccess: true)
        let animes = response.animes ?? []
        guard animes.count <= 512 else { throw DandanplayError.responseTooLarge }
        var candidates: [DandanplayMatchCandidate] = []
        for anime in animes {
            for episode in anime.episodes ?? [] {
                guard candidates.count < 4096 else { throw DandanplayError.responseTooLarge }
                candidates.append(try Self.candidate(.init(episodeId: episode.episodeId, animeId: anime.animeId,
                    animeTitle: anime.animeTitle, episodeTitle: episode.episodeTitle, type: anime.type, shift: 0)))
            }
        }
        return .init(hasMore: response.hasMore, candidates: candidates)
    }

    public func comments(episodeID: Int64, withRelated: Bool = true, shift: Double = 0) async throws -> DandanplayCommentResult {
        guard episodeID > 0, shift.isFinite, abs(shift) <= 86400 else { throw DandanplayError.invalidInput }
        let credential = try await configuredCredentials()
        let data = try await call(path: "/api/v2/comment/\(episodeID)",
            query: [.init(name: "withRelated", value: withRelated ? "true" : "false"), .init(name: "chConvert", value: "0")],
            credentials: credential, allowCommentRedirects: true)
        let response: CommentResponse = try Self.decode(data)
        guard response.count <= 100_000, response.comments?.count ?? 0 <= 100_000 else { throw DandanplayError.responseTooLarge }
        guard response.count >= 0, response.comments != nil || response.count == 0 else { throw DandanplayError.invalidResponse }
        let comments = response.comments ?? []
        var items: [FlayerDanmakuItem] = [], seen: Set<Int64> = []
        for comment in comments {
            guard let item = Self.item(comment, episodeID: episodeID, shift: shift), seen.insert(comment.cid).inserted else { continue }
            items.append(item)
        }
        items.sort { $0.time == $1.time ? $0.id < $1.id : $0.time < $1.time }
        return .init(items: items, reportedCount: response.count, rejectedCount: comments.count - items.count)
    }

    /// Hash only the first 16 MiB in 64 KiB chunks. File-descriptor metadata is
    /// checked before and after so a path replacement cannot pair old/new bytes.
    public nonisolated static func fingerprint(file: URL, duration: Double) async throws -> DandanplayFileFingerprint {
        guard file.isFileURL, duration.isFinite, duration >= 0, duration < Double(Int32.max),
              safeText(file.deletingPathExtension().lastPathComponent, maximum: 2048),
              !file.deletingPathExtension().lastPathComponent.isEmpty else { throw DandanplayError.invalidInput }
        // A caller that is already cancelled starts no work: the detached hash below begins running at once
        // and a small file can be finished before its cancellation arrives.
        try Task.checkCancellation()
        let task = Task.detached(priority: .utility) { () throws -> DandanplayFileFingerprint in
            try Task.checkCancellation()
            let descriptor = file.path.withCString { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC) }
            guard descriptor >= 0 else { throw DandanplayError.fileUnavailable }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            var before = stat(), after = stat(), pathAfter = stat()
            guard fstat(handle.fileDescriptor, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG, before.st_size > 0 else { throw DandanplayError.fileUnavailable }
            var hasher = Insecure.MD5(), remaining = min(Int64(hashPrefixBytes), before.st_size)
            while remaining > 0 {
                try Task.checkCancellation()
                let bytes: Data
                do { bytes = try handle.read(upToCount: Int(min(65536, remaining))) ?? Data() } catch { throw DandanplayError.fileUnavailable }
                guard !bytes.isEmpty else { throw DandanplayError.fileChanged }
                hasher.update(data: bytes); remaining -= Int64(bytes.count)
            }
            try Task.checkCancellation()
            guard fstat(handle.fileDescriptor, &after) == 0, stat(file.path, &pathAfter) == 0,
                  sameFile(before, after), sameFile(before, pathAfter) else { throw DandanplayError.fileChanged }
            return .init(fileName: file.deletingPathExtension().lastPathComponent,
                fileHash: hasher.finalize().map { String(format: "%02x", $0) }.joined(),
                fileSize: before.st_size, videoDuration: Int32(duration.rounded(.down)))
        }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }
    private nonisolated static func sameFile(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
        a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
        a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }
    private func configuredCredentials() async throws -> DandanplayCredentials {
        try Task.checkCancellation()
        do {
            guard let credential = try await credentials.loadCredentials() else { throw DandanplayError.credentialsMissing }
            return credential
        } catch is CancellationError { throw CancellationError() }
        catch let error as DandanplayError { throw error }
        catch { throw DandanplayError.credentialsUnavailable }
    }
    private func call(path: String, query: [URLQueryItem] = [], body: Data? = nil, credentials: DandanplayCredentials,
                      allowCommentRedirects: Bool = false) async throws -> Data {
        var parts = URLComponents(url: Self.apiURL, resolvingAgainstBaseURL: false)!
        parts.path = path; parts.queryItems = query.isEmpty ? nil : query
        guard let first = parts.url else { throw DandanplayError.invalidInput }
        var current = first
        let deadline = Date().addingTimeInterval(timeout)
        for hop in 0..<4 {
            try Task.checkCancellation()
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw DandanplayError.timeout }
            var request = URLRequest(url: current, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: remaining)
            request.httpMethod = body == nil ? "GET" : "POST"; request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
            if hop == 0 {
                let seconds = now().timeIntervalSince1970
                guard seconds.isFinite, seconds >= 0, seconds < Double(Int64.max) else { throw DandanplayError.invalidInput }
                let timestamp = String(Int64(seconds.rounded(.down)))
                let signature = Data(SHA256.hash(data: Data((credentials.appID + timestamp + path + credentials.secret).utf8))).base64EncodedString()
                request.setValue(credentials.appID, forHTTPHeaderField: "X-AppId")
                request.setValue(timestamp, forHTTPHeaderField: "X-Timestamp")
                request.setValue(signature, forHTTPHeaderField: "X-Signature")
            }
            let config = configuration.copy() as! URLSessionConfiguration
            config.timeoutIntervalForRequest = remaining; config.timeoutIntervalForResource = remaining
            let response = try await DandanplayHTTPJob(configuration: config, maximumBytes: maximumBytes).run(request)
            try Task.checkCancellation()
            guard Date() < deadline else { throw DandanplayError.timeout }
            switch response.http.statusCode {
            case 200...299: return response.data
            case 301, 302, 303, 307, 308:
                guard allowCommentRedirects, body == nil, hop < 3,
                      let location = response.http.value(forHTTPHeaderField: "Location"),
                      let next = URL(string: location, relativeTo: current)?.absoluteURL,
                      Self.allowedRedirect(next) else { throw DandanplayError.redirectRejected }
                current = next // Every hop after the first has no authentication.
            case 401, 403: throw DandanplayError.authentication
            case 429: throw DandanplayError.rateLimited
            default: throw DandanplayError.server(response.http.statusCode)
            }
        }
        throw DandanplayError.redirectRejected
    }
    private nonisolated static func allowedRedirect(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.port == nil || url.port == 443,
              url.fragment == nil, (try? LiveURLPolicy.validatedURL(url.absoluteString)) != nil,
              let host = url.host?.lowercased() else { return false }
        return ["dandanplay.net", "dandanplay.com", "acplay.net"].contains { host == $0 || host.hasSuffix("." + $0) }
    }
    private nonisolated static func safeText(_ text: String, maximum: Int) -> Bool {
        text.utf8.count <= maximum && !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
    private nonisolated static func decode<T: Decodable>(_ data: Data, requiresSuccess: Bool = false) throws -> T {
        do {
            let decoder = JSONDecoder(), envelope = try JSONDecoder().decode(Envelope.self, from: data)
            if envelope.success == false || envelope.errorCode.map({ $0 != 0 }) == true { throw DandanplayError.apiRejected(envelope.errorCode ?? -1) }
            guard !requiresSuccess || envelope.success == true else { throw DandanplayError.invalidResponse }
            return try decoder.decode(T.self, from: data)
        } catch let error as DandanplayError { throw error }
        catch { throw DandanplayError.invalidResponse }
    }
    private nonisolated static func candidate(_ value: Candidate) throws -> DandanplayMatchCandidate {
        guard value.episodeId > 0, value.animeId.map({ $0 > 0 }) ?? true,
              safeText(value.animeTitle ?? "", maximum: 2048), safeText(value.episodeTitle ?? "", maximum: 2048),
              safeText(value.type ?? "", maximum: 80), (value.shift ?? 0).isFinite, abs(value.shift ?? 0) <= 86400 else { throw DandanplayError.invalidResponse }
        return .init(episodeID: value.episodeId, animeID: value.animeId, animeTitle: value.animeTitle ?? "",
                     episodeTitle: value.episodeTitle ?? "", type: value.type, shift: value.shift ?? 0)
    }
    private nonisolated static func item(_ value: Comment, episodeID: Int64, shift: Double) -> FlayerDanmakuItem? {
        guard value.cid > 0, let p = value.p, let message = value.m, safeText(p, maximum: 512),
              safeText(message, maximum: 8192), !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let fields = p.split(separator: ",", omittingEmptySubsequences: false)
        guard fields.count == 4, let time = Double(fields[0]), time.isFinite, time >= 0, time <= 604800,
              let mode = Int(fields[1]), [1, 4, 5].contains(mode), let color = UInt32(fields[2]), color <= 0xFFFFFF,
              !fields[3].isEmpty, fields[3].utf8.count <= 256 else { return nil }
        let shifted = time + shift
        guard shifted.isFinite, shifted >= 0 else { return nil }
        let sender = SHA256.hash(data: Data(("dandanplay|" + fields[3]).utf8)).map { String(format: "%02x", $0) }.joined()
        return .init(id: "dandanplay:\(episodeID):\(value.cid)", text: message, colorRGB: color,
                     mode: mode == 4 ? .bottom : mode == 5 ? .top : .scroll, time: shifted, senderHash: sender)
    }
    private struct Envelope: Decodable { let success: Bool?; let errorCode: Int? }
    private struct MatchRequest: Encodable { let fileName: String; let fileHash: String; let fileSize: Int64; let videoDuration: Int32; let matchMode: String }
    private struct Candidate: Decodable { let episodeId: Int64; let animeId: Int64?; let animeTitle: String?; let episodeTitle: String?; let type: String?; let shift: Double? }
    private struct MatchResponse: Decodable { let isMatched: Bool; let matches: [Candidate]? }
    private struct SearchResponse: Decodable { let hasMore: Bool; let animes: [Anime]? }
    private struct Anime: Decodable { let animeId: Int64?; let animeTitle: String?; let type: String?; let episodes: [Episode]? }
    private struct Episode: Decodable { let episodeId: Int64; let episodeTitle: String? }
    private struct CommentResponse: Decodable { let count: Int; let comments: [Comment]? }
    private struct Comment: Decodable { let cid: Int64; let p: String?; let m: String? }
}

/// A fresh ephemeral transfer owns its redirect policy and bounds incoming bytes
/// before accumulation, including injected URLProtocol fixture sessions.
private final class DandanplayHTTPJob: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Response { let data: Data; let http: HTTPURLResponse }
    private let configuration: URLSessionConfiguration
    private let maximumBytes: Int
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Response, Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var response: HTTPURLResponse?
    private var data = Data()
    private var cancelled = false
    init(configuration: URLSessionConfiguration, maximumBytes: Int) { self.configuration = configuration; self.maximumBytes = maximumBytes }
    func run(_ request: URLRequest) async throws -> Response {
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                guard !cancelled else { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
                self.continuation = continuation
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                let task = session.dataTask(with: request)
                self.session = session; self.task = task
                lock.unlock(); task.resume()
            }
        }, onCancel: { self.cancel() })
    }
    private func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
        finish(.failure(CancellationError()))
    }
    private func finish(_ result: Result<Response, Error>) {
        lock.lock()
        let continuation = self.continuation, session = self.session
        self.continuation = nil; self.session = nil; self.task = nil
        lock.unlock()
        session?.invalidateAndCancel(); continuation?.resume(with: result)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, http.url == dataTask.originalRequest?.url else {
            completionHandler(.cancel); finish(.failure(DandanplayError.invalidResponse)); return
        }
        if !(200...299).contains(http.statusCode) {
            completionHandler(.cancel); finish(.success(.init(data: Data(), http: http))); return
        }
        guard response.expectedContentLength <= Int64(maximumBytes) else {
            completionHandler(.cancel); finish(.failure(DandanplayError.responseTooLarge)); return
        }
        lock.lock(); self.response = http; lock.unlock(); completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        lock.lock()
        guard continuation != nil else { lock.unlock(); return }
        guard chunk.count <= maximumBytes - data.count else { lock.unlock(); finish(.failure(DandanplayError.responseTooLarge)); return }
        data.append(chunk); lock.unlock()
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            let code = (error as? URLError)?.code
            if code == .cancelled { finish(.failure(CancellationError())) }
            else { finish(.failure(code == .timedOut ? DandanplayError.timeout : DandanplayError.network)) }
        } else {
            lock.lock(); let response = self.response, data = self.data; lock.unlock()
            guard let response else { finish(.failure(DandanplayError.invalidResponse)); return }
            finish(.success(.init(data: data, http: response)))
        }
    }
}
