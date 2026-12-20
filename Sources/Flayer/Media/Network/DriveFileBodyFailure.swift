import Foundation

/// A successful drive response closed before it delivered the start of the file.
struct DriveFileBodyFailure: Error, Sendable, Equatable {
    /// Longest time a drive open probe waits for the first body bytes after 2xx headers arrive.
    /// If the connection stays open past this bound, proceed as today (slow is not empty).
    /// Note: `DriveTitleDetailSource.noDataNotice` displays this timeout as "8" seconds in localized UI copy.
    static let firstByteTimeout: TimeInterval = 8

    /// Shorter connect/idle timeout for the post-failure confirmation probe, separate from `firstByteTimeout`.
    static let confirmRequestTimeout: TimeInterval = 5

    let isQuarkFS: Bool
    let quarkFSVersion: String?

    init(isQuarkFS: Bool, quarkFSVersion: String? = nil) {
        self.isQuarkFS = isQuarkFS
        self.quarkFSVersion = quarkFSVersion
    }

    static var title: String { FL("网盘没有送来这个文件的数据") }

    static func detail(isQuarkFS: Bool) -> String {
        guard isQuarkFS else {
            return FL("服务器回了文件信息，但没有送来数据。")
        }
        // A truncated response alone says nothing about account limits, regardless of app version.
        return FL("QuarkFS 返回了文件信息，但收到的数据不足以播放。请查看 QuarkFS 运行记录，并在夸克官方应用中确认此文件能否下载。")
    }

    var flayerError: FlayerError {
        FlayerError(category: .network, message: Self.title,
                    detail: Self.detail(isQuarkFS: isQuarkFS), recoveries: [.retry])
    }

    static func isBodyFailure(_ error: Error) -> Bool {
        if error is DriveFileBodyFailure { return true }
        guard let flayer = error as? FlayerError, flayer.category == .network,
              flayer.message == title else { return false }
        return flayer.detail == detail(isQuarkFS: true) || flayer.detail == detail(isQuarkFS: false)
    }

    static func minimumPrefix(in response: HTTPURLResponse) -> Int {
        guard (200...299).contains(response.statusCode),
              response.statusCode != 204, response.statusCode != 205 else { return 0 }
        let length = max(response.expectedContentLength, rangeLength(in: response))
        // Four bytes cover the initial signature of common media containers. Legitimately smaller
        // responses need only supply their advertised length, and encoded lengths count wire bytes.
        let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        let prefix: Int64 = encoding == nil || encoding == "identity" ? 4 : 1
        return Int(min(max(0, length), prefix))
    }

    /// True when a 2xx response announcing at least `required` bytes closed before `received` bytes
    /// arrived (clean EOF on a Content-Range-only response, or connection loss before the prefix).
    /// Drops after `required` bytes have arrived, timeouts, and cancellations return false.
    static func endedEarly(received: Int, required: Int, error: Error?) -> Bool {
        guard required > 0, received < required else { return false }
        guard let error else { return true }
        if let code = (error as? URLError)?.code {
            return code == .networkConnectionLost || code == .zeroByteResource
        }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain
            && (ns.code == NSURLErrorNetworkConnectionLost || ns.code == NSURLErrorZeroByteResource)
    }

    /// Drive-browser frame sampling no-data timeout check (drive-browser spec 3.4):
    /// true only when 2xx headers expecting body bytes arrived and zero body bytes came for at least
    /// `firstByteDeadline` seconds counted from the headers. An overall deadline that expires earlier
    /// than `firstByteDeadline` after headers returns false (classified as `.timedOut`, never `.noData`).
    static func timedOutWithoutBody(received: Int, required: Int,
                                    elapsedSinceHeaders: TimeInterval?,
                                    firstByteDeadline: TimeInterval) -> Bool {
        guard required > 0, received == 0, let elapsedSinceHeaders,
              elapsedSinceHeaders.isFinite, firstByteDeadline.isFinite else { return false }
        return elapsedSinceHeaders >= max(0, firstByteDeadline)
    }

    /// Post-failure confirmation for direct opens (e.g. cross-origin delivery redirects, cache off,
    /// or diagnostic-log bypass): probes the resolved address once after an engine failed to open it,
    /// throwing `flayerError` only if a 2xx response announcing a non-zero length closes before the
    /// initial prefix arrives. A verified refusal of the original QuarkFS GET is a separate
    /// permission error, never a conclusion about the upstream provider's reason.
    ///
    /// `failOnTimeout` is only for the SECOND sample of the pre-direct body check, after the first sample
    /// already proved the body empty: running out of time (connect or first byte) then reports the same
    /// no-data failure, because `firstByteTimeout` is what is left of the one deadline both samples share.
    /// Every other caller keeps "slow is not empty".
    static func confirmBody(for source: MediaSource, isQuarkFS: Bool, quarkFSVersion: String? = nil, proxy: URL?,
                            requestTimeout: TimeInterval = DriveFileBodyFailure.confirmRequestTimeout,
                            firstByteTimeout: TimeInterval = DriveFileBodyFailure.firstByteTimeout,
                            failOnTimeout: Bool = false,
                            quarkFSReadScope: QuarkFSBridge.ReadScope? = nil,
                            authorize: (@Sendable (URL) throws -> String?)? = nil,
                            configuration: (@Sendable () -> URLSessionConfiguration)? = nil) async throws {
        guard let components = URLComponents(url: source.url, resolvingAgainstBaseURL: true),
              let origin = cleanURL(components) else { return }
        let fields = originHeaders(RemoteCacheRouting.requestHeaders(source), components: components)
        let hadAuthorization = fields["authorization"] != nil
        let failure = DriveFileBodyFailure(isQuarkFS: isQuarkFS, quarkFSVersion: quarkFSVersion)
        let connectTimeout = requestTimeout.isFinite
            ? max(failOnTimeout ? 0.05 : 0.1, requestTimeout)
            : Self.confirmRequestTimeout
        let resourceTimeout = failOnTimeout
            ? (firstByteTimeout.isFinite ? max(0.05, firstByteTimeout) : connectTimeout)
            : max(connectTimeout, connectTimeout + max(0, firstByteTimeout))
        var current = origin
        for hop in 0...3 {
            try Task.checkCancellation()
            var request = URLRequest(url: current)
            request.httpMethod = "GET"
            request.httpShouldHandleCookies = false
            request.setValue("bytes=0-", forHTTPHeaderField: "Range")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            if WebDAVClient.sameOrigin(origin, current) {
                var hopFields = fields
                if let authorize {
                    let value: String?
                    do { value = try authorize(current) }
                    catch is CancellationError { throw CancellationError() }
                    catch { return }
                    if let value {
                        guard !value.isEmpty,
                              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                            return
                        }
                        hopFields["authorization"] = value
                    } else if hadAuthorization {
                        return
                    } else {
                        hopFields.removeValue(forKey: "authorization")
                    }
                }
                for (name, value) in hopFields { request.setValue(value, forHTTPHeaderField: name) }
            }
            let base = configuration?() ?? .ephemeral
            let config = BoundedHTTPTransfer.hardenedConfiguration(base, timeout: connectTimeout)
            config.timeoutIntervalForResource = resourceTimeout
            WebDAVClient.applyProxy(proxy, to: config, for: request)
            let result: WebDAVProbe.Result
            do {
                result = try await WebDAVProbe(bodyFailure: failure, firstByteTimeout: firstByteTimeout,
                                               failOnFirstByteTimeout: failOnTimeout)
                    .run(request, configuration: config)
            } catch let error as DriveFileBodyFailure {
                throw error.flayerError
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if failOnTimeout,
                   (error as? URLError)?.code == .timedOut
                    || ((error as NSError).domain == NSURLErrorDomain && (error as NSError).code == NSURLErrorTimedOut) {
                    throw failure.flayerError
                }
                return
            }
            if isQuarkFS, hop == 0, authorize != nil,
               let refusal = QuarkFSBridge.readRefusal(for: request, status: result.status),
               quarkFSReadScope?(origin) == true {
                try Task.checkCancellation()
                throw refusal
            }
            guard [301, 302, 303, 307, 308].contains(result.status) else { return }
            guard hop < 3, let location = result.location,
                  let target = URL(string: location, relativeTo: current)?.absoluteURL,
                  let targetComponents = URLComponents(url: target, resolvingAgainstBaseURL: true),
                  targetComponents.user == nil, targetComponents.password == nil,
                  let next = cleanURL(targetComponents),
                  !(current.scheme?.lowercased() == "https" && next.scheme?.lowercased() == "http"),
                  LoopbackAudioRelay.admits(next, origin: origin, current: current) else {
                return
            }
            current = next
        }
    }

    private static func cleanURL(_ components: URLComponents) -> URL? {
        guard let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              components.host?.isEmpty == false else { return nil }
        var cleaned = components
        cleaned.user = nil
        cleaned.password = nil
        cleaned.fragment = nil
        return cleaned.url
    }

    private static func originHeaders(_ headers: [String: String], components: URLComponents) -> [String: String] {
        let fieldName = CharacterSet(charactersIn: "!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
        let reserved: Set<String> = ["host", "range", "connection", "content-length", "transfer-encoding",
                                     "accept-encoding", "proxy-authorization", "upgrade", "te", "trailer"]
        var fields: [String: String] = [:]
        for (name, value) in headers {
            guard !name.isEmpty, name.unicodeScalars.allSatisfy(fieldName.contains),
                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { continue }
            let lower = name.lowercased()
            if !reserved.contains(lower) { fields[lower] = value }
        }
        if let user = components.user, fields["authorization"] == nil {
            fields["authorization"] = "Basic " + Data((user + ":" + (components.password ?? "")).utf8).base64EncodedString()
        }
        return fields
    }

    private static func rangeLength(in response: HTTPURLResponse) -> Int64 {
        guard response.statusCode == 206, let header = response.value(forHTTPHeaderField: "Content-Range"),
              header.lowercased().hasPrefix("bytes ") else { return 0 }
        let sides = header.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard sides.count == 2 else { return 0 }
        let bounds = sides[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let first = Int64(bounds[0]), let last = Int64(bounds[1]),
              first >= 0, last >= first, last < Int64.max,
              sides[1] == "*" || Int64(sides[1]).map({ $0 > last }) == true else { return 0 }
        return last - first + 1
    }
}
