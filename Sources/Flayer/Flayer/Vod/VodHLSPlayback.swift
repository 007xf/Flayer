import Foundation

/// In-process, read-only delivery of precisely the generated renditions. Routes own only immutable bytes and never proxy
/// arbitrary URLs. The optional local EDL contains only random loopback routes, never upstream addresses or credentials.
final class VodHLSPlaybackLease: @unchecked Sendable {
    let url: URL
    let rendition: VodHLSRendition
    let rule: VodHLSRules
    private let routes: [URL]
    private let folder: URL?
    private let server: RemoteCacheHTTPServer
    init(url: URL, rendition: VodHLSRendition, rule: VodHLSRules, routes: [URL], folder: URL?, server: RemoteCacheHTTPServer) {
        self.url = url; self.rendition = rendition; self.rule = rule; self.routes = routes; self.folder = folder; self.server = server
    }
    deinit {
        server.unregisterOnDeinit(routes)
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }
}
enum VodHLSPlayback {
    static func media(_ source: MediaSource, rules: VodHLSRules, server: RemoteCacheHTTPServer = .shared,
                      configuration: URLSessionConfiguration? = nil,
                      enabled: @escaping @MainActor @Sendable () -> Bool) async throws -> VodHLSPlaybackLease? {
        try await attempt(source, rules: rules, server: server, configuration: configuration, enabled: enabled).lease
    }
    static func attempt(_ source: MediaSource, rules: VodHLSRules, server: RemoteCacheHTTPServer = .shared,
                        configuration: URLSessionConfiguration? = nil,
                        enabled: @escaping @MainActor @Sendable () -> Bool) async throws
        -> (lease: VodHLSPlaybackLease?, disposition: VodHLSDisposition) {
        guard await enabled(), (rules.automaticThresholds != nil || rules.honorTimedCuePairs || rules.exactAdSegmentCount > 0),
              rules.admits(source.url), source.url.pathExtension.lowercased() == "m3u8",
              !source.isLiveStream, source.headers.isEmpty, source.audioURL == nil else { return (nil, .unsupported) }
        let config = BoundedHTTPTransfer.hardenedConfiguration(configuration, timeout: 3)
        config.timeoutIntervalForResource = 4
        var req = URLRequest(url: source.url); req.httpShouldHandleCookies = false
        if let ua = source.userAgent {
            guard ua.utf8.count <= 512, ua.utf8.allSatisfy({ (32...126).contains($0) }) else { return (nil, .unsupported) }
            req.setValue(ua, forHTTPHeaderField: "User-Agent")
        }
        if let ref = source.referer {
            guard let u = URL(string: ref), rules.admits(u), u.query == nil, u.path.isEmpty || u.path == "/" else { return (nil, .unsupported) }
            req.setValue(ref, forHTTPHeaderField: "Referer")
        }
        // Never authenticate, switch to another CDN, or fetch keys on behalf of the editor.
        let response = try await BoundedHTTPTransfer(configuration: config, maximumBytes: VodHLSEditor.maximumBytes,
                                                     redirects: .sameOrigin(maximum: 2)).run(req)
        try Task.checkCancellation()
        guard await enabled(), response.http.statusCode == 200, let final = response.http.url, rules.admits(final) else { return (nil, .unsupported) }
        let rendition = VodHLSEditor.render(response.data, finalURL: final, rules: rules)
        guard rendition.disposition == .edited else { return (nil, rendition.disposition) }
        let lease = try await publish(rendition, rule: rules, server: server, enabled: enabled)
        return (lease, lease == nil ? .unsupported : .edited)
    }
    private static func publish(_ rendition: VodHLSRendition, rule: VodHLSRules, server: RemoteCacheHTTPServer,
                        enabled: @escaping @MainActor @Sendable () -> Bool) async throws -> VodHLSPlaybackLease? {
        var routes: [URL] = [], folder: URL?, transferred = false
        defer { if !transferred {
            server.unregisterOnDeinit(routes)
            if let folder { try? FileManager.default.removeItem(at: folder) }
        } }
        guard rendition.disposition == .edited, !rendition.parts.isEmpty else { return nil }
        for part in rendition.parts {
            try Task.checkCancellation()
            guard await enabled(), let url = await server.register(fileExtension: "m3u8", handler: { request, connection in
                guard await enabled() else {
                    _ = await RemoteCacheHTTPServer.send(RemoteCacheHTTPServer.head(status: 410, length: 0), on: connection, final: true); return
                }
                let total = Int64(part.playlist.count)
                let range: Range<Int64>
                let ranged = request.range != nil
                if ranged || request.hasMultipleRanges {
                    guard !request.hasMultipleRanges, let raw = request.range,
                          let matched = RemoteCacheHTTPServer.ByteRange(raw)?.resolve(length: total) else {
                        _ = await RemoteCacheHTTPServer.send(RemoteCacheHTTPServer.head(status: 416, length: 0,
                            contentRange: "bytes */\(total)"), on: connection, final: true); return
                    }
                    range = matched
                } else { range = 0..<total }
                let head = RemoteCacheHTTPServer.head(status: ranged ? 206 : 200, length: Int64(range.count),
                    contentRange: ranged ? "bytes \(range.lowerBound)-\(range.upperBound-1)/\(total)" : nil,
                    contentType: "application/vnd.apple.mpegurl", acceptsRanges: true)
                guard await RemoteCacheHTTPServer.send(head, on: connection, final: request.method == "HEAD"), request.method == "GET" else { return }
                _ = await RemoteCacheHTTPServer.send(part.playlist.subdata(in: Int(range.lowerBound)..<Int(range.upperBound)), on: connection, final: true)
            }) else { return nil }
            routes.append(url)
        }
        try Task.checkCancellation(); guard await enabled() else { return nil }
        let url: URL
        if routes.count == 1 { url = routes[0] }
        else {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-vod-edl-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            folder = tmp
            url = tmp.appendingPathComponent("program.edl")
            var edl = "# mpv EDL v0\n"
            for (u, p) in zip(routes, rendition.parts) {
                let a = u.absoluteString
                edl += "%\(a.utf8.count)%\(a),0,\(String(format: "%.9f", locale: Locale(identifier: "en_US_POSIX"), p.duration))\n"
            }
            guard FileManager.default.createFile(atPath: url.path, contents: Data(edl.utf8), attributes: [.posixPermissions: 0o600]) else { return nil }
        }
        try Task.checkCancellation(); guard await enabled() else { return nil }
        transferred = true
        return .init(url: url, rendition: rendition, rule: rule, routes: routes, folder: folder, server: server)
    }
}
