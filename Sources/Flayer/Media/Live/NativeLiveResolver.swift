import Foundation

public actor NativeLiveResolver {
    public let registry: LiveSiteRegistry
    public let session: LiveHTTPSession
    private let selector: LiveStreamSelector
    private let shortLinks: ShortLinkResolver
    private let cookieProvider: (any LiveCookieProviding)?
    private let capabilities: LiveToolCapabilities?
    private let runner: (any LiveToolRunning)?
    /// `capabilities` and `runner` replace tool discovery and the helper process (tests); nil uses the installed helpers.
    public init(registry: LiveSiteRegistry = .standard, session: LiveHTTPSession = .init(), selector: LiveStreamSelector = .init(),
                shortLinks: ShortLinkResolver = .init(), cookieProvider: (any LiveCookieProviding)? = nil,
                capabilities: LiveToolCapabilities? = nil, runner: (any LiveToolRunning)? = nil) {
        self.registry = registry; self.session = session; self.selector = selector
        self.shortLinks = shortLinks; self.cookieProvider = cookieProvider
        self.capabilities = capabilities; self.runner = runner
    }
    /// Synchronous routing only. Actual capability comes from the native adapter
    /// or installed helper's extractor; unknown sites are not promised to work.
    public nonisolated static func shouldResolveWebpage(_ url: URL) -> Bool {
        guard ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { return false }
        let media: Set<String> = ["m3u8","mpd","mp4","m4v","mov","mkv","webm","flv","ts","m2ts","mp3","aac","m4a","ogg","wav","flac","opus","avi","mpg","mpeg"]
        return !media.contains(url.pathExtension.lowercased())
    }
    /// The page a platform's short link leads to (one bounded request to the platform's own domains, no cookies).
    public func expandShortLink(_ url: URL) async throws -> URL {
        do { return try await shortLinks.resolve(url) }
        catch let error as LiveResolverError where error == .cancelled { throw CancellationError() }
    }

    /// An anonymous cache hit must not hide the renditions a newly signed-in account can use.
    /// Consult Flayer's own store only, and do not start any helper or a website visit for a hit.
    func mayReuseWebResolution(for url: URL, options: LiveRankingOptions) async -> Bool {
        if options.googleCookieBrowser != nil, GoogleBrowserLogin.appliesTo(url) { return false }
        guard let platform = LoginPlatforms.platform(forPage: url) else { return true }
        var cookies = await session.store.cookiesForPlatform(platform.id)
        if cookies.isEmpty, let browser = cookieProvider as? LiveBrowserSessionStore, await browser.hasStore(for: platform.id) {
            cookies = await browser.storedCookies(platformID: platform.id)
        }
        return LoginState.evaluate(cookies, platform: platform) == .signedOut
    }
    /// `nonLivePolicy` ranks a page that turns out not to be a live room (a web video); nil
    /// applies `policy` to it too. The coordinator passes `.best` so a web video lists every
    /// rendition for its quality menu, and a live quality cap applies to live rooms only.
    public func resolve(url: URL, policy: FlayerLiveQualityPolicy = .best,
                        preferredVariantID: String? = nil, preferredLineID: String? = nil,
                        probe: Bool = true, options: LiveRankingOptions = .init(),
                        nonLivePolicy: FlayerLiveQualityPolicy? = nil) async throws -> LiveRoomResolution {
        var validated = try LiveURLPolicy.validatedURL(url.absoluteString)
        // A platform's redirector is unknown until it is resolved: one bounded request to the platform's own domains.
        if case .shortLink = LinkClassifier.classify(validated) {
            do { validated = try await expandShortLink(validated) }
            catch let error as LiveResolverError {
                throw NativeLiveError(error == .timedOut ? .timeout : .network, error.localizedDescription)
            }
        }
        if let message = LiveRetiredPlatform.message(for: validated) { throw NativeLiveError(.liveUnsupportedSite, message) }
        let adapter: any LiveSiteAdapter = registry.adapter(for: validated)
            ?? HelperLiveAdapter(platform: .init(id: "generic", displayName: validated.host ?? FL("网页媒体"), brandColorHex: 0x687078))
        let match = adapter.match(validated) ?? .init(platform: adapter.platform, roomID: nil, normalizedURL: validated)
        try Task.checkCancellation()
        // Native adapters can read the in-memory session directly on their first request after launch.
        if !(adapter is HelperLiveAdapter), let cookieProvider, await session.store.cookiesForPlatform(match.platform.id).isEmpty {
            let persisted = await cookieProvider.storedCookies(platformID: match.platform.id)
            try Task.checkCancellation()
            // The WebKit provider already synchronized its own session. Replaying that snapshot could undo a sign-out.
            let synchronizedStore = (cookieProvider as? LiveBrowserSessionStore)?.httpSession.store
            if synchronizedStore !== session.store {
                await session.store.restoreCookiesIfEmpty(persisted, platformID: match.platform.id)
            }
        }
        var room: LiveRoomInfo
        var candidates: [LiveStreamCandidate]
        var warnings: [String] = []
        var anonymousPlatform: String?
        var browserCookieReadFailure: BrowserCookieReadFailure?
        var webCacheScope: LiveRoomResolution.WebCacheScope = .memoryOnly
        let started = ProcessInfo.processInfo.systemUptime
        var roomFinished = started
        var streamsFinished = started
        do {
            room = try await adapter.resolveRoom(match, session: session)
            roomFinished = ProcessInfo.processInfo.systemUptime
            if adapter is HelperLiveAdapter {
                let result = try await Self.helperResolution(room: room, session: session, capabilities: capabilities ?? .discover(), runner: runner ?? LiveProcessRunner(), options: options, cookieProvider: cookieProvider)
                candidates = result.candidates; anonymousPlatform = result.anonymousPlatformID
                browserCookieReadFailure = result.browserCookieReadFailure
                webCacheScope = result.webCacheScope
                if !result.title.isEmpty { room.title = result.title }
                room.status = result.isLive.map { $0 ? .live : .replay } ?? .unknown
            } else { candidates = try await adapter.fetchStreams(room, session: session) }
            streamsFinished = ProcessInfo.processInfo.systemUptime
        } catch is CancellationError { throw CancellationError() }
        catch let error as NativeLiveError where adapter is HelperLiveAdapter { throw error }
        catch let error as NativeLiveError where [.liveOffline, .liveLoginRequired, .drmProtected].contains(error.category) { throw error }
        catch {
            room = .init(platform: adapter.platform, roomID: match.roomID ?? "", pageURL: validated, title: adapter.platform.displayName)
            let result = try await Self.helperResolution(room: room, session: session, capabilities: capabilities ?? .discover(), runner: runner ?? LiveProcessRunner(), options: options, cookieProvider: cookieProvider)
            candidates = result.candidates; anonymousPlatform = result.anonymousPlatformID
            browserCookieReadFailure = result.browserCookieReadFailure
            webCacheScope = result.webCacheScope
            if !result.title.isEmpty { room.title = result.title }
            room.status = result.isLive.map { $0 ? .live : .replay } ?? .unknown
            roomFinished = started; streamsFinished = ProcessInfo.processInfo.systemUptime
            warnings.append(FL("原生接口暂不可用，已通过本机后备解析器获取候选流。"))
        }
        try Task.checkCancellation()
        let rankingPolicy = room.isLive == true ? policy : nonLivePolicy ?? policy
        let ranked: [LiveStreamCandidate]
        do {
            ranked = try LiveStreamSelector.rank(candidates, policy: rankingPolicy, preferredVariantID: preferredVariantID,
                                                 preferredLineID: preferredLineID, options: options)
        } catch {
            // A ranking failure keeps its own meaning; the cookie problem rides along for the coordinator.
            guard let failure = error as? NativeLiveError else { throw error }
            if room.isLive != true, [.liveNoPlayableStream, .drmProtected].contains(failure.category) {
                // The page is not a live room: the message is about the video, not about live streams.
                var replaced = LinkFailure.error(failure.category == .drmProtected ? .drmProtected : nil, context: LinkContext(url: validated))
                replaced.browserCookieReadFailure = browserCookieReadFailure
                throw replaced
            }
            var carried = failure
            carried.browserCookieReadFailure = carried.browserCookieReadFailure ?? browserCookieReadFailure
            throw carried
        }
        let selected: LiveStreamCandidate
        if probe { selected = try await selector.select(ranked, session: session, platformID: room.platform.id) }
        else { selected = ranked[0] }
        if selected.variantID != ranked[0].variantID {
            warnings.append(FL("平台拒绝了「\(ranked[0].label)」档（可能需要登录或会员），已改用「\(selected.label)」。"))
        }
        if let requested = selected.requestedQualityRank, let confirmed = selected.confirmedQualityRank, requested != confirmed {
            warnings.append(FL("平台实际返回的画质与请求档位不同，界面以服务端确认档位为准。"))
        }
        if selected.confirmedQualityRank == nil { warnings.append(FL("此平台未确认实际档位，画质标签表示请求值；起播后以解码分辨率为准。")) }
        // No login in Flayer's own store: say what the answer really offers, not what a login might add.
        if let platform = anonymousPlatform, room.isLive != true, let best = ranked.compactMap(\.height).max() {
            warnings.append(FL("未登录：\(LinkPlatforms.displayName(forID: platform))目前提供的最高画质是 \(best)p。在“设置 › 账号”中登录后可能有更高画质。"))
        }
        if let browserCookieReadFailure { warnings.append(browserCookieReadFailure.message) }
        return .init(room: room, candidates: ranked, selected: selected, warnings: warnings, resolvedAt: Date(),
            timing: .init(roomSeconds: roomFinished - started, streamSeconds: streamsFinished - roomFinished,
                          probeSeconds: ProcessInfo.processInfo.systemUptime - streamsFinished),
            browserCookieReadFailure: browserCookieReadFailure, webCacheScope: webCacheScope)
    }

    public static func helperCandidates(room: LiveRoomInfo, session: LiveHTTPSession? = nil, capabilities: LiveToolCapabilities = .discover(),
                                         runner: any LiveToolRunning = LiveProcessRunner()) async throws -> [LiveStreamCandidate] {
        try await helperResolution(room: room, session: session, capabilities: capabilities, runner: runner).candidates
    }
    public struct HelperResolution: Sendable {
        public let title: String
        public let isLive: Bool?
        public let candidates: [LiveStreamCandidate]
        public let provider: LiveProvider
        /// The platform whose pages need a login for full quality, when this answer came without one
        /// (no login cookie in Flayer's own store); nil otherwise.
        public var anonymousPlatformID: String?
        var browserCookieReadFailure: BrowserCookieReadFailure?
        let webCacheScope: LiveRoomResolution.WebCacheScope
    }

    /// Cookie names that show a platform's login in Flayer's own store. Only platforms whose quality depends on it.
    static let loginCookieNames: [String: Set<String>] = [
        "bilibili": ["SESSDATA"], "douyin": ["sessionid", "sessionid_ss"]
    ]
    static func hasLogin(_ cookies: [HTTPCookie], platformID: String) -> Bool {
        guard let names = loginCookieNames[platformID] else { return true }
        return cookies.contains { names.contains($0.name) && LoginState.isCredentialValue($0.value) }
    }

    /// Known live rooms ask streamlink first; VOD and other pages ask yt-dlp first,
    /// because streamlink lists only a VOD page's progressive formats.
    /// `cookieProvider` (Flayer's own browser stores) supplies the stored login, and visitor cookies when a site
    /// refuses an anonymous request (HTTP 412, "fresh cookies are needed"). The optional YouTube browser route is separate.
    public static func helperResolution(room: LiveRoomInfo, session: LiveHTTPSession? = nil, capabilities: LiveToolCapabilities = .discover(),
                                         runner: any LiveToolRunning = LiveProcessRunner(),
                                         options: LiveRankingOptions = .init(),
                                         cookieProvider: (any LiveCookieProviding)? = nil,
                                         timeBudget: TimeInterval = 30, retryPause: TimeInterval = 0.8) async throws -> HelperResolution {
        let context = LinkContext(url: room.pageURL)
        guard capabilities.canResolveWebpages else { throw NativeLiveError(.liveDependencyMissing, FL("后备解析器尚未安装，请配置 Streamlink 或 yt-dlp")) }
        let deadline = Date().addingTimeInterval(timeBudget)
        var failureKind: LiveToolFailureKind?
        var browserCookieReadFailure: BrowserCookieReadFailure?
        func carrying(_ error: NativeLiveError) -> NativeLiveError {
            var error = error
            error.browserCookieReadFailure = error.browserCookieReadFailure ?? browserCookieReadFailure
            return error
        }
        let liveOnly = LivePlatformMatcher.isLiveOnlyPage(room.pageURL, platformID: room.platform.id)
        // A generic page on a known site (a bilibili.com video, say) uses that site's own Flayer store.
        let cookiePlatform = room.platform.id == "generic"
            ? LivePlatformMatcher.cookiePlatformID(for: room.pageURL) ?? room.platform.id : room.platform.id
        // The bundled helper takes one form of a video address (a desktop page); a mobile or share form of the
        // same video id is rewritten to it.
        let helperURL = LinkClassifier.helperAddress(for: room.pageURL, kind: LinkClassifier.classify(room.pageURL)) ?? room.pageURL
        // Only Twitch pages carry the flag, so an older streamlink without it still serves other sites.
        let twitchCodecs = room.platform.id == "twitch" ? options.decoders.twitchSupportedCodecs : nil
        // Playback reads from the selected browser only on the opted-in YouTube route.
        let browserCookies = options.googleCookieBrowser.flatMap { GoogleBrowserLogin.appliesTo(helperURL) ? $0 : nil }
        var cookies: [HTTPCookie] = []
        if let session { cookies = await session.store.cookiesForPlatform(cookiePlatform) }
        if cookies.isEmpty, let cookieProvider, LivePlatformMatcher.cookieDomains[cookiePlatform] != nil {
            cookies = await cookieProvider.storedCookies(platformID: cookiePlatform)
        }
        var triedVisitorCookies = false, visitorCookiesObtained = false, retriedAfterVisit = false
        // Only yt-dlp can use the opted-in browser route, even for a known YouTube live page.
        for (provider, executable) in LiveResolver.providerOrder(capabilities, liveOnlyPage: liveOnly && browserCookies == nil) {
            guard let executable else { continue }
            do {
                try Task.checkCancellation()
                var output: LiveToolOutput
                var decodedWithCookieWarning: LiveJSONDecoder.Result?
                var usedCookies = cookies
                var browser = provider == .ytDLP ? browserCookies : nil
                repeat {
                    let remaining = deadline.timeIntervalSinceNow
                    guard remaining > 0 else { throw LinkFailure.timeout(context: context) }
                    let input = try LivePrivateToolInput(provider: provider, url: helperURL, cookies: usedCookies, twitchCodecs: twitchCodecs,
                                                         jsRuntime: capabilities.ytDLPJSRuntime, browserCookies: browser)
                    defer { input.cleanup() }
                    output = try await runner.run(executable: executable, arguments: input.arguments, timeout: remaining)
                    try Task.checkCancellation()
                    if let activeBrowser = browser,
                       let failure = BrowserCookieReadFailure.classify(browser: activeBrowser, stdout: Data(), stderr: output.stderr)
                           ?? (output.failureKind == .browserCookiesUnreadable ? .unknown : nil) {
                        browserCookieReadFailure = failure
                        // Keep usable streams that arrived with a warning. Otherwise ask the same
                        // extractor anonymously within the original time budget.
                        if output.exitCode == 0,
                           let decoded = try? LiveJSONDecoder.decode(output.stdout, provider: provider, allowSeparatedAudio: true,
                                                                     audioLanguages: options.preferredAudioLanguages) {
                            decodedWithCookieWarning = decoded
                            break
                        }
                        browser = nil
                        continue
                    }
                    // The site wants cookies from a visit, not necessarily a login: get visitor cookies from the
                    // platform's front page in Flayer's own store, and ask once more.
                    guard output.exitCode != 0, output.failureKind == .needsSiteCookies,
                          let cookieProvider, !hasLogin(usedCookies, platformID: cookiePlatform) else { break }
                    if triedVisitorCookies {
                        // The visit worked but the site refused once more (such a block window can last a moment):
                        // one more try, after a short pause, within the time budget.
                        guard visitorCookiesObtained, !retriedAfterVisit else { break }
                        retriedAfterVisit = true
                        let pause = min(retryPause, max(0, deadline.timeIntervalSinceNow))
                        if pause > 0 { try await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000)) }
                        continue
                    }
                    triedVisitorCookies = true
                    let fresh = await cookieProvider.anonymousCookies(platformID: cookiePlatform)
                    try Task.checkCancellation()
                    guard !fresh.isEmpty else { break }
                    visitorCookiesObtained = true
                    cookies = fresh; usedCookies = fresh
                } while true
                guard output.exitCode == 0 else {
                    if let kind = output.failureKind, kind != .browserCookiesUnreadable { failureKind = kind }
                    continue
                }
                let data = try decodedWithCookieWarning ?? LiveJSONDecoder.decode(output.stdout, provider: provider, allowSeparatedAudio: true,
                                                                                  audioLanguages: options.preferredAudioLanguages)
                let playableVariants = data.variants.contains(where: { !$0.audioOnly }) ? data.variants.filter { !$0.audioOnly } : data.variants
                let candidates = playableVariants.map { item in
                    let line = item.url.host ?? provider.rawValue
                    return LiveStreamCandidate(id: provider.rawValue + "." + item.id + "." + line,
                        variantID: provider.rawValue + "." + item.id, label: item.label, url: item.url,
                        headers: item.headers, audioURL: item.audioURL, codec: LiveNativeUtilities.codecName(item.videoCodec),
                        transport: item.transport, container: item.transport.rawValue,
                        // A separate audio track can carry its own, earlier lease.
                        lineID: line, expiresAt: [item.url, item.audioURL].compactMap { $0.flatMap(LiveNativeUtilities.expiry) }.min(),
                        height: item.height > 0 ? item.height : nil,
                        framesPerSecond: item.framesPerSecond > 0 ? item.framesPerSecond : nil,
                        bitrate: item.bitrate > 0 ? item.bitrate : nil, dynamicRange: item.dynamicRange,
                        width: item.width > 0 ? item.width : nil)
                }
                guard !candidates.isEmpty else { continue }
                let live = data.isLive ?? (provider == .streamlink && liveOnly ? true : nil)
                let anonymous = loginCookieNames[cookiePlatform] != nil && !hasLogin(cookies, platformID: cookiePlatform) ? cookiePlatform : nil
                let signedIn = LoginPlatforms.platform(cookiePlatform).map { LoginState.evaluate(usedCookies, platform: $0) != .signedOut } ?? false
                let cacheScope: LiveRoomResolution.WebCacheScope
                if (browserCookies != nil && provider == .ytDLP) || signedIn { cacheScope = .resolveAgain }
                else { cacheScope = usedCookies.isEmpty ? .publicPlayback : .memoryOnly }
                return .init(title: data.title, isLive: live, candidates: candidates, provider: provider,
                             anonymousPlatformID: anonymous, browserCookieReadFailure: browserCookieReadFailure,
                             webCacheScope: cacheScope)
            } catch is CancellationError { throw CancellationError() }
            catch LiveResolverError.cancelled { throw CancellationError() }
            catch LiveResolverError.drmProtected { throw carrying(LinkFailure.error(.drmProtected, context: context)) }
            catch LiveResolverError.timedOut { throw carrying(NativeLiveError(.timeout, FL("网页解析器响应超时，请稍后重试"))) }
            catch LiveResolverError.outputTooLarge { throw carrying(NativeLiveError(.livePlatformChanged, FL("网页解析结果超过大小限制，请更新解析器或换用媒体直链"))) }
            catch let error as NativeLiveError { throw carrying(error) }
            catch { continue }
        }
        // Only a missing sign-in can plausibly come from the unreadable cookie store; any other failure keeps its own message.
        if let failure = browserCookieReadFailure, [nil, .loginRequired, .membershipRequired, .needsSiteCookies].contains(failureKind) {
            throw LinkFailure.browserCookieError(failure)
        }
        throw carrying(LinkFailure.error(failureKind, context: context))
    }
}

public actor LiveStreamSelector {
    public typealias ProbeOperation = @Sendable (LiveStreamCandidate, TimeInterval) async throws -> Int
    private var lineHistory: [String: Double] = [:]
    private let probeTimeout: TimeInterval
    private let probeOperation: ProbeOperation
    public init(probeTimeout: TimeInterval = 0.6, probe: @escaping ProbeOperation = { candidate, timeout in
        try await LiveStreamProbe.probe(candidate, timeout: timeout)
    }) {
        self.probeTimeout = probeTimeout.isFinite ? max(0.1, min(2.5, probeTimeout)) : 0.6
        self.probeOperation = probe
    }
    /// The returned order is deterministic and never compares resolution labels lexically:
    /// tier/height, frame rate, SDR before HDR, hardware decodability, bitrate, codec,
    /// CDN, FLV transport, then id. `.dataSaver` reverses tier and bitrate only.
    public nonisolated static func rank(_ candidates: [LiveStreamCandidate], policy: FlayerLiveQualityPolicy,
                                        preferredVariantID: String? = nil, preferredLineID: String? = nil,
                                        options: LiveRankingOptions = .init()) throws -> [LiveStreamCandidate] {
        let eligible = candidates.filter { candidate in
            guard !candidate.isDRM, candidate.audioVideoComplete, !candidate.requiresLogin else { return false }
            if let preferredVariantID, candidate.variantID != preferredVariantID { return false }
            if let preferredLineID, candidate.lineID != preferredLineID { return false }
            if let expires = candidate.expiresAt, expires <= Date().addingTimeInterval(5) { return false }
            switch policy {
            case .maximumHeight(let maximum): return candidate.height.map { $0 <= max(1, maximum) } ?? true
            case .best, .dataSaver: return true
            }
        }
        guard !eligible.isEmpty else { throw NativeLiveError(candidates.contains(where: \.isDRM) ? .drmProtected : .liveNoPlayableStream, FL("没有符合画质和权限条件的可播放直播流")) }
        let saver = policy == .dataSaver
        func score(_ item: LiveStreamCandidate) -> Int { item.confirmedQualityRank ?? item.height ?? item.requestedQualityRank ?? 0 }
        func decodability(_ item: LiveStreamCandidate) -> Int { Self.decodability(item, options: options) }
        // An unreported bitrate sorts after reported ones in either direction.
        func bitrate(_ item: LiveStreamCandidate) -> Double {
            guard let value = item.bitrate, value.isFinite, value > 0 else { return saver ? .infinity : 0 }
            return value
        }
        // The modern order applies only between hardware-decodable renditions.
        func codec(_ item: LiveStreamCandidate) -> Int {
            if options.preferModernCodec, decodability(item) == 2 {
                switch FlayerDecoderCapabilities.family(item.codec) {
                case .hevc: return 4
                case .av1: return 3
                case .vp9: return 2
                case .avc: return 1
                default: return 0
                }
            }
            let c = item.codec?.lowercased() ?? ""
            return c.contains("avc") || c.contains("264") ? 3 : c.contains("hevc") || c.contains("265") ? 2 : c.contains("av1") ? 1 : 0
        }
        func cdn(_ item: LiveStreamCandidate) -> Int { item.lineID.contains("mcdn") ? -1 : item.lineID.contains("gotcha") ? 1 : 0 }
        return eligible.sorted { a, b in
            if score(a) != score(b) { return saver ? score(a) < score(b) : score(a) > score(b) }
            if (a.framesPerSecond ?? 0) != (b.framesPerSecond ?? 0) { return (a.framesPerSecond ?? 0) > (b.framesPerSecond ?? 0) }
            if options.sdrOutput, a.isHDR != b.isHDR { return !a.isHDR }
            if decodability(a) != decodability(b) { return decodability(a) > decodability(b) }
            if bitrate(a) != bitrate(b) { return saver ? bitrate(a) < bitrate(b) : bitrate(a) > bitrate(b) }
            if codec(a) != codec(b) { return codec(a) > codec(b) }
            if cdn(a) != cdn(b) { return cdn(a) > cdn(b) }
            if a.transport != b.transport { return a.transport == .flv }
            return a.id < b.id
        }
    }
    /// 2: this Mac decodes the rendition in hardware; 1: codec not reported; 0: software only,
    /// which is every rendition while hardware decoding is off.
    public nonisolated static func decodability(_ item: LiveStreamCandidate, options: LiveRankingOptions) -> Int {
        guard !options.decoders.hardware.isEmpty else { return 0 }
        let family = FlayerDecoderCapabilities.family(item.codec)
        return family == .other ? 1 : options.decoders.hardware.contains(family) ? 2 : 0
    }
    /// Probe only same-quality alternatives; a faster lower-quality line must not
    /// silently beat the user's requested quality. One line needs no comparison.
    /// The first successful prefix wins and cancels slower probes immediately.
    /// The first tier whose lines are not all refused by the platform. A tier whose
    /// probes only time out or fail on the network keeps its place: slowness never
    /// lowers the quality, only an explicit refusal (401/403/404/410) does.
    public func select(_ ranked: [LiveStreamCandidate], session: LiveHTTPSession, platformID: String) async throws -> LiveStreamCandidate {
        try Task.checkCancellation()
        guard let first = ranked.first else { throw NativeLiveError(.liveNoPlayableStream, FL("没有可探测的直播流")) }
        var variants: [String] = []
        for candidate in ranked where !variants.contains(candidate.variantID) { variants.append(candidate.variantID) }
        for variant in variants.prefix(4) {
            let lines = ranked.filter { $0.variantID == variant }
            let outcome = try await selectLine(lines, session: session, platformID: platformID)
            if let selected = outcome.selected { return selected }
            if !outcome.refused { return outcome.unrefused ?? lines[0] }
        }
        return first
    }

    /// Probes the lines of one tier, three at a time. Returns the fastest working
    /// line; otherwise a probed line that was not refused (it may only have been
    /// slow), and whether every probed line was refused. A second batch is probed
    /// only when the whole first batch was refused.
    private func selectLine(_ sameQuality: [LiveStreamCandidate], session: LiveHTTPSession,
                            platformID: String) async throws -> (selected: LiveStreamCandidate?, unrefused: LiveStreamCandidate?, refused: Bool) {
        guard let first = sameQuality.first else { return (nil, nil, false) }
        // One line has nothing to compare against; it is used without a probe, as before.
        guard sameQuality.count > 1 else { return (first, nil, false) }
        var remaining = sameQuality.sorted { lhs, rhs in
            let a = lineHistory[platformID + "." + lhs.lineID]
            let b = lineHistory[platformID + "." + rhs.lineID]
            if let a, let b, a != b { return a < b }
            return a != nil && b == nil
        }
        let operation = probeOperation, timeout = probeTimeout
        for _ in 0..<2 where !remaining.isEmpty {
            // Several platform line labels can share one CDN origin. Give each
            // origin a chance before spending the three-probe budget on alternate
            // paths from the same host; quality and the concurrency limit stay fixed.
            var top: [LiveStreamCandidate] = []
            var chosen = Set<Int>(), origins = Set<String>()
            for (index, candidate) in remaining.enumerated() {
                let scheme = candidate.url.scheme?.lowercased() ?? ""
                let port = candidate.url.port ?? (scheme == "https" ? 443 : 80)
                let origin = scheme + "://" + (candidate.url.host?.lowercased() ?? "") + ":" + String(port)
                if origins.insert(origin).inserted { top.append(candidate); chosen.insert(index) }
                if top.count == 3 { break }
            }
            // Same-origin paths can still be useful when fewer origins are offered.
            if top.count < 3 {
                for (index, candidate) in remaining.enumerated() where !chosen.contains(index) {
                    top.append(candidate); chosen.insert(index)
                    if top.count == 3 { break }
                }
            }
            remaining = remaining.enumerated().filter { !chosen.contains($0.offset) }.map(\.element)
            let outcome = await withTaskGroup(of: (LiveStreamCandidate, Double?, Bool).self,
                                              returning: ((LiveStreamCandidate, Double)?, LiveStreamCandidate?).self) { group in
                for candidate in top {
                    group.addTask {
                        do {
                            let start = ProcessInfo.processInfo.systemUptime
                            _ = try await operation(candidate, timeout)
                            return (candidate, ProcessInfo.processInfo.systemUptime - start, false)
                        } catch { return (candidate, nil, (error as? NativeLiveError)?.category == .permissionDenied) }
                    }
                }
                var unrefused = Set<String>()
                for await result in group {
                    if let seconds = result.1 { group.cancelAll(); return ((result.0, seconds), nil) }
                    if !result.2 { unrefused.insert(result.0.id) }
                }
                // Ranked order among the unrefused lines, not completion order.
                return (nil, top.first { unrefused.contains($0.id) })
            }
            try Task.checkCancellation()
            if let (candidate, seconds) = outcome.0 {
                lineHistory[platformID + "." + candidate.lineID] = seconds
                return (candidate, nil, false)
            }
            if let unrefused = outcome.1 { return (nil, unrefused, false) }
        }
        return (nil, nil, true)
    }
}

public enum LiveStreamProbe {
    public static let prefixLimit = 4096
    /// Read a short bounded prefix without waiting for a live response to finish.
    /// Delegate callbacks deliver whole chunks; byte-by-byte AsyncBytes iteration
    /// cost thousands of async calls per probe and sat on a task-allocator SIGBUS
    /// seen in Swift 6.4.2 debug test builds.
    public static func probe(_ candidate: LiveStreamCandidate, timeout: TimeInterval = 2.5) async throws -> Int {
        _ = try LiveURLPolicy.validatedURL(candidate.url.absoluteString)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout; config.timeoutIntervalForResource = timeout
        config.httpCookieStorage = nil; config.urlCache = nil
        var request = URLRequest(url: candidate.url)
        // Live FLV endpoints may reject Range even though ordinary playback
        // succeeds. The response is bounded by cancelling after a short prefix.
        for (key, value) in try LiveURLPolicy.safeHeaders(candidate.headers) { request.setValue(value, forHTTPHeaderField: key) }
        let reader = ProbePrefixReader(limit: prefixLimit)
        let session = URLSession(configuration: config, delegate: reader, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reader.start(task, continuation: $0) }
        } onCancel: { reader.cancel() }
    }
    /// How a finished transfer settles the probe. A transfer that breaks before the
    /// prefix limit fails the line, as the old byte iterator's thrown error did; a
    /// short body that ends cleanly passes.
    static func completion(received: Int, limit: Int, error: Error?) -> Result<Int, Error> {
        if let error, received < limit { return .failure(error) }
        if received > 0 { return .success(min(received, limit)) }
        return .failure(NativeLiveError(.network, FL("候选线路没有返回媒体数据")))
    }
}
/// Completes once with the received prefix length (at most `limit`) or an error.
private final class ProbePrefixReader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var continuation: CheckedContinuation<Int, Error>?
    private var task: URLSessionDataTask?
    private var received = 0
    private var cancelled = false
    init(limit: Int) { self.limit = limit }

    func start(_ task: URLSessionDataTask, continuation: CheckedContinuation<Int, Error>) {
        lock.lock()
        guard !cancelled else { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
        self.task = task; self.continuation = continuation
        lock.unlock()
        task.resume()
    }
    func cancel() {
        lock.lock(); cancelled = true; let task = self.task; lock.unlock()
        finish(.failure(CancellationError())); task?.cancel()
    }
    private func finish(_ result: Result<Int, Error>) {
        lock.lock(); let continuation = self.continuation; self.continuation = nil; lock.unlock()
        continuation?.resume(with: result)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // A signed stream must not transfer auth to a redirect origin. Resolution
        // can provide the final CDN URL on the next attempt instead.
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            // 401/403/404/410: the platform refuses this stream (often a tier that needs an account).
            let refused = (response as? HTTPURLResponse).map { [401, 403, 404, 410].contains($0.statusCode) } ?? false
            finish(.failure(refused ? NativeLiveError(.permissionDenied, FL("平台拒绝了这条直播流"))
                                    : NativeLiveError(.network, FL("候选线路暂不可用"))))
            completionHandler(.cancel); return
        }
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock(); received += data.count; let total = received; lock.unlock()
        if total >= limit { finish(.success(limit)); dataTask.cancel() }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let total = received; lock.unlock()
        finish(LiveStreamProbe.completion(received: total, limit: limit, error: error))
    }
}

public struct LiveRetryBudget: Sendable {
    private var attempts: [Date] = []
    public let maximumAttempts: Int
    public let window: TimeInterval
    public init(maximumAttempts: Int = 6, window: TimeInterval = 120) {
        self.maximumAttempts = max(1, maximumAttempts); self.window = max(1, window)
    }
    public mutating func nextDelay(now: Date = Date()) -> TimeInterval? {
        attempts.removeAll { now.timeIntervalSince($0) >= window }
        guard attempts.count < maximumAttempts else { return nil }
        let delay = min(30, pow(2, Double(attempts.count)))
        attempts.append(now)
        return delay
    }
    public mutating func reset() { attempts.removeAll() }
    /// When nextDelay will next accept an attempt (`now` if it would right away); records nothing.
    public func availableAt(now: Date = Date()) -> Date {
        let recent = attempts.filter { now.timeIntervalSince($0) < window }
        guard recent.count >= maximumAttempts, let oldest = recent.min() else { return now }
        return oldest.addingTimeInterval(window)
    }
}

/// Line order for one live recovery run. Lines that are already resolved cost
/// no room-API request, so the coordinator retries them at a steady pace and
/// playback resumes about a second after the network does; only re-resolving
/// the room spends LiveRetryBudget and its back-off.
public struct LiveRecoveryPlan: Sendable {
    public static let pace: TimeInterval = 1
    private var tried: Set<String> = []
    public init() {}
    /// Another line of the active quality first, then other qualities, then the
    /// active line itself. nil once every unexpired line was tried this cycle.
    public mutating func next(candidates: [LiveStreamCandidate], active: LiveStreamCandidate?, now: Date = Date()) -> LiveStreamCandidate? {
        let open = candidates.filter { !tried.contains($0.id) && ($0.expiresAt.map { $0 > now } ?? true) }
        let pick = open.first { $0.id != active?.id && $0.variantID == active?.variantID }
            ?? open.first { $0.id != active?.id } ?? open.first
        if let pick { tried.insert(pick.id) }
        return pick
    }
    public mutating func markTried(_ id: String) { tried.insert(id) }
    public mutating func restartCycle() { tried.removeAll() }
}
