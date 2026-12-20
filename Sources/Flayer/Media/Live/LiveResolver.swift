import Foundation

public struct LiveResolver: Sendable {
    public let capabilities: LiveToolCapabilities
    public let timeout: TimeInterval
    private let runner: any LiveToolRunning
    public init(capabilities: LiveToolCapabilities = .discover(), timeout: TimeInterval = 25,
                runner: any LiveToolRunning = LiveProcessRunner()) {
        self.capabilities = capabilities; self.timeout = timeout; self.runner = runner
    }

    public func resolve(input text: String, policy: LiveQualityPolicy = LiveQualityPolicy()) async throws -> LiveResolution {
        do { try Task.checkCancellation() } catch { throw LiveResolverError.cancelled }
        let input = try LiveURLPolicy.classify(text)
        if case .directMedia(let url) = input {
            let variant = LiveVariant(id: "direct", label: FL("原始媒体"), url: url, transport: LiveURLPolicy.transport(for: url))
            return LiveResolution(input: input, provider: .direct, title: url.lastPathComponent,
                                  variants: [variant], selected: try policy.select(from: [variant]), isLive: nil,
                                  warnings: [FL("直接媒体链接未执行网页解析；流是否在线、是否直播由播放阶段确认。")], resolvedAt: Date())
        }
        guard capabilities.canResolveWebpages else { throw LiveResolverError.missingDependencies }
        let started = Date(), deadline = started.addingTimeInterval(max(0.1, min(timeout, 300)))
        var lastError: LiveResolverError = .noPlayableVariants
        var warnings: [String] = []
        var liveOnly = false, twitchCodecs: String?
        if case .webpage(let url, let platform) = input {
            liveOnly = LivePlatformMatcher.isLiveOnlyPage(url, platformID: platform.rawValue)
            if platform == .twitch { twitchCodecs = FlayerDecoderCapabilities.current.twitchSupportedCodecs }
        }
        for (provider, executable) in Self.providerOrder(capabilities, liveOnlyPage: liveOnly) {
            guard let executable else { continue }
            do {
                try Task.checkCancellation()
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0 else { throw LiveResolverError.timedOut }
                let invocation = try LivePrivateToolInput(provider: provider, url: input.url, twitchCodecs: twitchCodecs, jsRuntime: capabilities.ytDLPJSRuntime)
                defer { invocation.cleanup() }
                let result = try await runner.run(executable: executable,
                                                 arguments: invocation.arguments, timeout: remaining, privateDirectory: invocation.directory)
                guard result.exitCode == 0 else { throw LiveResolverError.helperFailed(provider, result.exitCode) }
                let decoded = try LiveJSONDecoder.decode(result.stdout, provider: provider)
                let selected = try policy.select(from: decoded.variants)
                warnings.append(FL("画质按分辨率、帧率和码率排序；尚未执行 CDN 测速或线路健康探测。"))
                if decoded.skipped > 0 { warnings.append(FL("已跳过 \(decoded.skipped) 个不支持、受保护或分离音视频的流。")) }
                return LiveResolution(input: input, provider: provider,
                                      title: decoded.title.isEmpty ? (input.url.host ?? FL("在线媒体")) : decoded.title,
                                      variants: decoded.variants, selected: selected, isLive: decoded.isLive,
                                      warnings: warnings, resolvedAt: Date())
            } catch is CancellationError { throw LiveResolverError.cancelled
            } catch let error as LiveResolverError {
                if [.cancelled, .timedOut, .outputTooLarge, .drmProtected].contains(error) { throw error }
                lastError = error
                warnings.append(FL("\(provider.rawValue) 未取得可播放结果，尝试下一解析器。"))
            } catch { lastError = .invalidResponse(provider) }
        }
        throw lastError
    }

    /// Re-resolves the original webpage after an expired signed URL/playback failure.
    /// Caller must bound retries and preserve its own current playback generation.
    public func refresh(_ previous: LiveResolution, policy: LiveQualityPolicy = LiveQualityPolicy()) async throws -> LiveResolution {
        try await resolve(input: previous.input.url.absoluteString, policy: policy)
    }

    /// Streamlink only lists a VOD page's progressive formats (YouTube /watch gives
    /// 360p), so pages that are not known live rooms ask yt-dlp first.
    public static func providerOrder(_ capabilities: LiveToolCapabilities, liveOnlyPage: Bool) -> [(LiveProvider, URL?)] {
        liveOnlyPage ? [(.streamlink, capabilities.streamlink), (.ytDLP, capabilities.ytDLP)]
            : [(.ytDLP, capabilities.ytDLP), (.streamlink, capabilities.streamlink)]
    }

    /// Explicit request-file arguments; secret URLs never enter the process argv.
    /// `twitchCodecs` (not secret) lets Twitch offer HEVC/AV1 renditions this Mac decodes in hardware;
    /// `jsRuntime` is a local deno path for yt-dlp, not a secret.
    public static func arguments(for provider: LiveProvider, requestFile: URL, twitchCodecs: String? = nil, jsRuntime: URL? = nil,
                                 includeWarnings: Bool = false) -> [String] {
        switch provider {
        case .streamlink:
            let codecs = twitchCodecs.map { ["--twitch-supported-codecs", $0] } ?? []
            return ["--no-config", "--no-plugin-sideloading", "--no-plugin-cache", "--json", "--http-timeout", "12"] + codecs + ["@" + requestFile.path]
        case .ytDLP:
            return ["--ignore-config", "--no-plugin-dirs", "--no-cache-dir", "--no-playlist", "--skip-download"]
                + (includeWarnings ? [] : ["--no-warnings"])
                + ["--socket-timeout", "12", "--retries", "0", "--extractor-retries", "0", "-J", "--batch-file", requestFile.path]
                + (jsRuntime.map { ["--js-runtimes", "deno:" + $0.path] } ?? [])
        case .direct: return []
        }
    }
}

/// Adapter normalization is separately testable; raw helper output is never logged.
public enum LiveJSONDecoder {
    public struct Result: Sendable {
        public let title: String
        public let isLive: Bool?
        public let variants: [LiveVariant]
        public let skipped: Int
    }

    /// `audioLanguages` (ISO 639 codes in preference order) chooses between separate audio
    /// tracks that are neither original nor default.
    public static func decode(_ data: Data, provider: LiveProvider, allowSeparatedAudio: Bool = false,
                              audioLanguages: [String] = []) throws -> Result {
        guard data.count <= 8 * 1024 * 1024,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LiveResolverError.invalidResponse(provider)
        }
        switch provider {
        case .streamlink: return try streamlink(root)
        case .ytDLP: return try ytDLP(root, allowSeparatedAudio: allowSeparatedAudio, audioLanguages: audioLanguages)
        case .direct: throw LiveResolverError.invalidResponse(provider)
        }
    }

    private static func streamlink(_ root: [String: Any]) throws -> Result {
        guard let streams = root["streams"] as? [String: [String: Any]] else { throw LiveResolverError.invalidResponse(.streamlink) }
        let bestURL = streams["best"]?["url"] as? String
        var variants: [LiveVariant] = [], skipped = 0
        var seen = Set<String>()
        let keys = streams.keys.sorted { lhs, rhs in
            let lhsAlias = ["best", "worst"].contains(lhs), rhsAlias = ["best", "worst"].contains(rhs)
            return lhsAlias == rhsAlias ? lhs < rhs : !lhsAlias
        }
        for label in keys {
            guard let stream = streams[label], let rawURL = stream["url"] as? String,
                  let type = stream["type"] as? String, ["hls", "http"].contains(type),
                  (stream["method"] as? String ?? "GET").uppercased() == "GET",
                  stream["body"] == nil || stream["body"] is NSNull,
                  let url = try? LiveURLPolicy.validatedURL(rawURL),
                  let headers = try? LiveURLPolicy.safeHeaders(stream["headers"]) else { skipped += 1; continue }
            let signature = rawURL + "|" + headers.keys.sorted().map { $0 + "=" + (headers[$0] ?? "") }.joined(separator: "&")
            guard seen.insert(signature).inserted else { continue }
            let dimensions = parseQuality(label)
            variants.append(LiveVariant(id: label, label: label, url: url, headers: headers,
                                        transport: LiveURLPolicy.transport(for: url, hint: type), height: dimensions.0,
                                        framesPerSecond: dimensions.1, audioOnly: label.lowercased().contains("audio"), preferred: rawURL == bestURL))
        }
        guard !variants.isEmpty else { throw LiveResolverError.noPlayableVariants }
        let metadata = root["metadata"] as? [String: Any]
        return Result(title: safeTitle(metadata?["title"]), isLive: nil, variants: variants, skipped: skipped)
    }

    private static func ytDLP(_ root: [String: Any], allowSeparatedAudio: Bool, audioLanguages: [String]) throws -> Result {
        if root["has_drm"] as? Bool == true { throw LiveResolverError.drmProtected }
        if root["_type"] as? String == "playlist" || root["entries"] != nil { throw LiveResolverError.noPlayableVariants }
        let formats = root["formats"] as? [[String: Any]] ?? [root]
        let audio = allowSeparatedAudio ? separateAudio(formats, root: root, languages: audioLanguages) : []
        var variants: [LiveVariant] = [], skipped = 0
        for (index, format) in formats.enumerated() {
            guard format["has_drm"] as? Bool != true,
                  let rawURL = format["url"] as? String,
                  let url = try? LiveURLPolicy.validatedURL(rawURL),
                  let headers = try? LiveURLPolicy.safeHeaders(format["http_headers"] ?? root["http_headers"]) else { skipped += 1; continue }
            let videoCodec = format["vcodec"] as? String, audioCodec = format["acodec"] as? String
            // The coordinator can attach a separate audio track. Legacy callers
            // opt out so they never silently select video with missing audio.
            var audioURL: URL?
            if audioCodec == "none" {
                audioURL = audio.first { $0.headers == headers }?.url
                guard audioURL != nil else { skipped += 1; continue }
            }
            let hint = format["protocol"] as? String ?? ""
            guard !hint.contains("dash_segments"), format["fragments"] == nil || hint.contains("m3u8") else { skipped += 1; continue }
            let id = format["format_id"] as? String ?? String(index)
            let height = max(0, (format["height"] as? NSNumber)?.intValue ?? 0)
            variants.append(LiveVariant(id: id, label: format["format_note"] as? String ?? (height > 0 ? "\(height)p" : id),
                                        url: url, headers: headers, transport: LiveURLPolicy.transport(for: url, hint: hint),
                                        height: height, framesPerSecond: number(format["fps"]),
                                        bitrate: number(format["tbr"]) * 1000, audioOnly: videoCodec == "none", audioURL: audioURL,
                                        videoCodec: videoCodec == "none" ? nil : token(videoCodec),
                                        dynamicRange: token(format["dynamic_range"]),
                                        width: (format["width"] as? NSNumber)?.intValue ?? 0))
        }
        guard !variants.isEmpty else {
            if formats.contains(where: { $0["has_drm"] as? Bool == true }) { throw LiveResolverError.drmProtected }
            throw LiveResolverError.noPlayableVariants
        }
        let live = root["is_live"] as? Bool
        return Result(title: safeTitle(root["title"]), isLive: live, variants: variants, skipped: skipped)
    }

    /// Separate audio tracks in pairing order. yt-dlp marks YouTube's original track
    /// (language_preference 10, "original" in format_note), the default one (5, "default")
    /// and audio description (-10, "descriptive"). An original track rules out every other
    /// track, and audio description is used only when nothing else is offered. Then the
    /// preferred languages, undubbed before dubbed, bitrate, and yt-dlp's own worst-to-best
    /// order break ties.
    private static func separateAudio(_ formats: [[String: Any]], root: [String: Any], languages: [String]) -> [(url: URL, headers: [String: String])] {
        struct Track { let url: URL; let headers: [String: String]; let role: Int; let language: Int; let dubbed: Bool; let bitrate: Double; let index: Int }
        var tracks: [Track] = []
        for (index, format) in formats.enumerated() {
            let hint = format["protocol"] as? String ?? ""
            guard format["has_drm"] as? Bool != true, format["vcodec"] as? String == "none", format["acodec"] as? String != "none",
                  format["fragments"] == nil || hint.contains("m3u8"), !hint.contains("dash_segments"),
                  let text = format["url"] as? String, let url = try? LiveURLPolicy.validatedURL(text),
                  let headers = try? LiveURLPolicy.safeHeaders(format["http_headers"] ?? root["http_headers"]) else { continue }
            let note = (format["format_note"] as? String ?? "").lowercased()
            tracks.append(Track(url: url, headers: headers, role: audioRole(format), language: languageRank(format["language"], languages),
                                dubbed: note.contains("dubbed"), bitrate: number(format["abr"] ?? format["tbr"]), index: index))
        }
        let top = tracks.map(\.role).max() ?? 0
        let eligible = tracks.filter { top == 3 ? $0.role == 3 : top == 0 || $0.role > 0 }
        return eligible.sorted { a, b in
            if a.role != b.role { return a.role > b.role }
            if a.language != b.language { return a.language < b.language }
            if a.dubbed != b.dubbed { return !a.dubbed }
            if a.bitrate != b.bitrate { return a.bitrate > b.bitrate }
            return a.index > b.index
        }.map { ($0.url, $0.headers) }
    }
    /// 3 original, 2 default, 1 other, 0 audio description.
    private static func audioRole(_ format: [String: Any]) -> Int {
        let note = (format["format_note"] as? String ?? "").lowercased()
        let language = (format["language"] as? String ?? "").lowercased()
        let preference = (format["language_preference"] as? NSNumber)?.intValue ?? 0
        if note.contains("descriptive") || note.contains("audio description") || language.hasSuffix("-desc") || preference <= -10 { return 0 }
        if note.contains("original") || preference >= 10 { return 3 }
        if note.contains("default") || preference > 0 { return 2 }
        return 1
    }
    /// Position of the track's language in `languages` (exact or as a "-" prefix); count when absent.
    private static func languageRank(_ value: Any?, _ languages: [String]) -> Int {
        let code = (value as? String ?? "").lowercased()
        guard !code.isEmpty, let index = languages.firstIndex(where: { code == $0.lowercased() || code.hasPrefix($0.lowercased() + "-") }) else {
            return languages.count
        }
        return index
    }

    private static func safeTitle(_ value: Any?) -> String {
        guard let string = value as? String else { return "" }
        return String(string.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.map(String.init).joined().prefix(500))
    }
    /// Short identifier text from helper output (codec, dynamic range); never a URL.
    private static func token(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let clean = String(string.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.map(String.init).joined().prefix(64))
            .trimmingCharacters(in: .whitespaces)
        return clean.isEmpty ? nil : clean
    }
    private static func number(_ value: Any?) -> Double {
        let number = (value as? NSNumber)?.doubleValue ?? 0
        return number.isFinite ? max(0, number) : 0
    }
    private static func parseQuality(_ label: String) -> (Int, Double) {
        guard let expression = try? NSRegularExpression(pattern: "^(\\d{2,4})p(?:(\\d{1,3}))?"),
              let match = expression.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)),
              let heightRange = Range(match.range(at: 1), in: label) else { return (0, 0) }
        let fps = Range(match.range(at: 2), in: label).flatMap { Double(label[$0]) } ?? 0
        return (Int(label[heightRange]) ?? 0, fps)
    }
}
