import Foundation
import Testing
@testable import Flayer

@Suite("Native live adapters")
struct NativeLiveTests {
    @Test func registryExtendsOriginal18PlatformsAndPathBasedMatches() {
        let registry = LiveSiteRegistry.standard
        #expect(registry.supportedPlatforms.count >= 34)
        #expect(Set(registry.supportedPlatforms.map(\.id)).count == registry.supportedPlatforms.count)
        let samples = [
            ("bilibili", "https://live.bilibili.com/blanc/123"), ("douyu", "https://m.douyu.com/123"),
            ("huya", "https://www.huya.com/abc"), ("douyin", "https://live.douyin.com/123"),
            ("kuaishou", "https://live.kuaishou.com/u/abc"), ("twitch", "https://www.twitch.tv/lofigirl"),
            ("youtube", "https://www.youtube.com/@LofiGirl/live"), ("x", "https://x.com/i/spaces/1example12345"),
            ("acfun", "https://live.acfun.cn/live/123"), ("yy", "https://www.yy.com/123"),
            ("kick", "https://kick.com/abc"), ("soop", "https://play.sooplive.co.kr/abc"),
            ("chzzk", "https://chzzk.naver.com/live/abc"), ("twitcasting", "https://twitcasting.tv/abc"),
            ("tiktok", "https://www.tiktok.com/@abc/live"), ("huajiao", "https://www.huajiao.com/l/123"),
            ("weibo", "https://weibo.com/l/wblive/p/show/123"), ("niconico", "https://live.nicovideo.jp/watch/lv123"),
            ("x", "https://x.com/i/broadcasts/1abc"), ("x", "https://twitter.com/author/status/123"),
            ("showroom", "https://www.showroom-live.com/r/sample"), ("openrec", "https://www.openrec.tv/live/sample"),
            ("abema", "https://abema.tv/now-on-air/abema-news"), ("bigo", "https://www.bigo.tv/123"),
            ("17live", "https://17.live/en/live/123"), ("facebook", "https://www.facebook.com/author/videos/123"),
            ("vimeo", "https://vimeo.com/event/123"), ("dailymotion", "https://www.dailymotion.com/video/sample"),
            ("dlive", "https://dlive.tv/sample"), ("vk", "https://live.vkvideo.ru/sample"),
            ("goodgame", "https://goodgame.ru/channel/sample"), ("nimo", "https://www.nimo.tv/sample"),
            ("picarto", "https://picarto.tv/sample"), ("mixcloud", "https://www.mixcloud.com/live/sample"),
            ("steam", "https://steamcommunity.com/broadcast/watch/123"), ("livestream", "https://livestream.com/accounts/123/events/456")
        ]
        for (id, text) in samples { #expect(registry.detect(URL(string: text)!)?.platform.id == id) }
        for text in ["https://www.bilibili.com/video/BV123", "https://www.douyin.com/video/123", "https://twitch.tv.evil.example/abc", "https://www.youtube.com/shorts/123"] {
            #expect(registry.detect(URL(string: text)!) == nil)
        }
        #expect(registry.detect(URL(string: "https://www.douyu.com/topic/worlds?rid=24422")!)?.roomID == "24422")
        #expect(registry.detect(URL(string: "https://www.douyu.com/roomAlias")!)?.roomID == "roomAlias")
        #expect(registry.detect(URL(string: "https://www.douyin.com/root/live/123")!)?.platform.id == "douyin")
        #expect(LiveRetiredPlatform.message(for: URL(string: "https://cc.163.com/123")!) != nil)
        #expect(!registry.supportedPlatforms.contains { ["mildom", "cc"].contains($0.id) })
    }

    @Test func genericWebpageRoutingKeepsDirectMediaAndVODDistinct() {
        for text in ["https://example.com/watch/123", "https://www.bilibili.com/video/BV123", "https://x.com/author/status/123"] {
            #expect(NativeLiveResolver.shouldResolveWebpage(URL(string:text)!))
        }
        for text in ["https://cdn.example.com/a.m3u8?token=secret", "https://cdn.example.com/a.mp4", "https://cdn.example.com/a.flv", "rtmp://cdn.example.com/live"] {
            #expect(!NativeLiveResolver.shouldResolveWebpage(URL(string:text)!))
        }
        let replay = LiveRoomInfo(platform: LivePlatformMatcher.info("youtube"), roomID: "x", pageURL:URL(string:"https://youtube.com/watch?v=x")!, title:"", status:.replay)
        #expect(replay.isLive == false)
        var unknown = replay; unknown.status = .unknown
        #expect(unknown.isLive == nil)
    }

    @Test func bilibiliUsesConfirmedRankAndDoesNotInventResolution() throws {
        let body: [String: Any] = ["code": 0, "data": ["playurl_info": ["playurl": [
            "g_qn_desc": [["qn": 400, "desc": "蓝光"]], "stream": [["protocol_name": "http_stream", "format": [[
                "format_name": "flv", "codec": [["codec_name": "avc", "current_qn": 400, "base_url": "/stream.flv",
                    "url_info": [["host": "https://gotcha.example.com", "extra": "?expires=1900000000&token=secret"], ["host": "https://mcdn.example.com", "extra": "?expires=1900000000&token=secret2"]]]]
            ]]]]
        ]]]]
        let candidates = try BilibiliLiveAdapter.decodeStreams(body, headers: ["Referer": "https://live.bilibili.com/"], requestedRank: 10000)
        #expect(candidates.count == 2)
        #expect(candidates.allSatisfy { $0.confirmedQualityRank == 400 && $0.requestedQualityRank == 10000 })
        #expect(candidates[0].label == "蓝光")
        #expect(candidates[0].height == nil)
        #expect(candidates[0].expiresAt == Date(timeIntervalSince1970: 1900000000))
        #expect(!String(describing: candidates[0]).contains("secret"))
        #expect(try LiveStreamSelector.rank(candidates, policy: .best).first?.lineID == "gotcha.example.com")
        #expect(try LiveStreamSelector.rank(candidates, policy: .maximumHeight(720)).count == 2)
    }

    @Test func huyaSignerMatchesIndependentVectorAndKeepsCDNIdentity() throws {
        let fm = Data("prefix_$0_$1_$2_$3".utf8).base64EncodedString()
        let code = "fm=\(fm)&wsTime=FFFFFFFF&ctype=huya_live&fs=1"
        let params = try HuyaSigner.parameters(antiCode: code, streamName: "sample-stream", bitrate: 2000,
                                               uid: 12345678, timestampMilliseconds: 1700000000000)
        #expect(params.first { $0.name == "wsSecret" }?.value == "458d933d6dcd26a4f8b7234729ccff95")
        #expect(params.first { $0.name == "ratio" }?.value == "2000")
        let root: [String: Any] = ["vMultiStreamInfo": [["iBitRate": 2000, "sDisplayName": "高清"]], "data": [["gameStreamInfoList": [
            ["sCdnType": "TX", "sStreamName": "sample-stream", "sFlvUrl": "https://cdn.example.com", "sFlvUrlSuffix": "flv", "sFlvAntiCode": code]
        ]]]]
        let result = try HuyaLiveAdapter.decodeStreams(root, now: Date(timeIntervalSince1970: 1700000000), uid: 12345678)
        #expect(result.count == 1)
        #expect(result[0].lineID == "TX")
        #expect(result[0].confirmedQualityRank == nil)
        #expect(result[0].requestedQualityRank == 2000)
        let encoded = try JSONSerialization.data(withJSONObject: root).base64EncodedString()
        let html = "<script>var hyPlayerConfig={stream:\"\(encoded)\"};</script>"
        #expect(try HuyaLiveAdapter.streamObject(html)["data"] != nil)
    }

    @Test func huyaHEVCTiersAreRequestedAsHEVCAndRankBelowTheOriginalStream() throws {
        let fm = Data("prefix_$0_$1_$2_$3".utf8).base64EncodedString()
        let code = "fm=\(fm)&wsTime=FFFFFFFF&ctype=huya_live&fs=1"
        // The tier list Huya served for a 4K room on 2026-11-05 (bitrates in kbps).
        let tiers: [[String: Any]] = [
            ["sDisplayName": "4K HDR", "iBitRate": 20100, "iCodecType": 1, "iCompatibleFlag": 24576],
            ["sDisplayName": "4K", "iBitRate": 20000, "iCodecType": 1, "iCompatibleFlag": 0],
            ["sDisplayName": "2K", "iBitRate": 14000, "iCodecType": 1, "iCompatibleFlag": 0],
            ["sDisplayName": "HDR(10M)", "iBitRate": 4200, "iCodecType": 1, "iCompatibleFlag": 24576],
            ["sDisplayName": "蓝光10M", "iBitRate": 0, "iCodecType": 0, "iCompatibleFlag": 0],
            ["sDisplayName": "蓝光4M", "iBitRate": 4000, "iCodecType": 0, "iCompatibleFlag": 0],
        ]
        let root: [String: Any] = ["vMultiStreamInfo": tiers, "data": [["gameStreamInfoList": [
            ["sCdnType": "TX", "sStreamName": "sample-stream", "sFlvUrl": "https://cdn.example.com", "sFlvUrlSuffix": "flv", "sFlvAntiCode": code]
        ]]]]
        let result = try HuyaLiveAdapter.decodeStreams(root, now: Date(timeIntervalSince1970: 1700000000), uid: 12345678)
        func query(_ label: String, _ name: String) -> String? {
            URLComponents(url: result.first { $0.label == label }!.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
        }
        #expect(query("4K", "codec") == "265" && query("蓝光10M", "codec") == "264")
        #expect(result.first { $0.label == "4K HDR" }?.isHDR == true && result.first { $0.label == "4K" }?.isHDR == false)
        let caps = FlayerDecoderCapabilities(hardware: [.avc, .hevc])
        let ranked = try LiveStreamSelector.rank(result, policy: .best, options: .init(decoders: caps, preferModernCodec: true, sdrOutput: true))
        #expect(ranked.map(\.label) == ["蓝光10M", "4K", "4K HDR", "2K", "HDR(10M)", "蓝光4M"])
        #expect(try LiveStreamSelector.rank(result, policy: .dataSaver).first?.label == "蓝光4M")
        #expect(HuyaLiveAdapter.qualityRank(label: "高清", rate: 2000) == 2000)
    }

    @Test func douyuSignerBoundedAndServerQualityNotRequestedQuality() throws {
        #expect(try DouyuSigner.authentication(roomID: "123", timestamp: 1700000000, key: "key", random: "random", rounds: 3, special: false) == "1a54c28bdcb0577896970832565f23c6")
        #expect(throws: NativeLiveError.self) { try DouyuSigner.authentication(roomID: "123", timestamp: 1, key: "k", random: "r", rounds: 1001, special: false) }
        let root: [String: Any] = ["error": 0, "data": ["rtmp_url": "https://cdn.example.com", "rtmp_live": "video.flv?token=secret", "cdn": "tct", "rate": 2,
            "multirates": [["rate": 2, "name": "高清", "bit": 2000], ["rate": 0, "name": "原画", "bit": 0]]]]
        let result = try DouyuLiveAdapter.decodeStreams(root)
        #expect(result[0].label == "高清")
        #expect(result[0].confirmedQualityRank == 2000)
        #expect(result[0].lineID == "tct")
    }

    @Test func douyinHydrationParsesWithoutExecutingJavaScript() throws {
        let room: [String: Any] = ["status": 2, "id_str": "123", "title": "直播", "owner": ["nickname": "主播"],
            "stream_url": ["flv_pull_url": ["FULL_HD1": "https://cdn.example.com/live.flv?expire=1900000000&sign=secret", "SD1": "https://cdn.example.com/low.flv"]]]
        let payload: [[String: Any]] = [["state": ["roomStore": ["roomInfo": ["room": room]]]]]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let string = "a:" + String(decoding: data, as: UTF8.self)
        let encoded = String(decoding: try JSONEncoder().encode(string), as: UTF8.self)
        let html = "<script>self.__pace_f.push([1,\(encoded)])</script>"
        let decoded = try DouyinLiveAdapter.roomObject(html)
        #expect(decoded["id_str"] as? String == "123")
        let variants = try DouyinLiveAdapter.decodeStreams(decoded)
        #expect(variants.count == 2)
        #expect(try LiveStreamSelector.rank(variants, policy: .best).first?.label == "FULL_HD1")
        let batched = string + "\nb:{\"nextFrame\":true}"
        let batchedJSON = String(decoding:try JSONEncoder().encode(batched),as:UTF8.self)
        #expect(try DouyinLiveAdapter.roomObject("<script>self.__pace_f.push([1,\(batchedJSON)])</script>")["id_str"] as? String == "123")
        let large: [[String: Any]] = [["padding": String(repeating: "escaped\\line ", count: 80_000), "state": ["roomStore": ["roomInfo": ["room": room]]]]]
        let largeJSON = try JSONSerialization.data(withJSONObject: large)
        let largeEncoded = String(decoding: try JSONEncoder().encode("abc:" + String(decoding: largeJSON, as: UTF8.self)), as: UTF8.self)
        let largeHTML = "<script>self.__pace_f.push([1,\(largeEncoded)])</script>"
        #expect(try DouyinLiveAdapter.roomObject(largeHTML)["id_str"] as? String == "123")
    }

    @Test func qualityRanksNumericallyAndFiltersDRMAndSupportsExplicitLines() throws {
        let url = URL(string: "https://cdn.example.com/stream.flv")!
        let a = LiveStreamCandidate(id: "a", variantID: "1080", label: "1080p", url: url, codec: "avc", transport: .flv, lineID: "one", height: 1080, framesPerSecond: 30)
        let b = LiveStreamCandidate(id: "b", variantID: "720", label: "720p60", url: url, codec: "avc", transport: .flv, lineID: "two", height: 720, framesPerSecond: 60)
        var drm = a; drm.isDRM = true
        #expect(try LiveStreamSelector.rank([b, drm, a], policy: .best).first?.height == 1080)
        #expect(try LiveStreamSelector.rank([a, b], policy: .dataSaver).first?.height == 720)
        #expect(try LiveStreamSelector.rank([a, b], policy: .maximumHeight(720)).first?.height == 720)
        #expect(try LiveStreamSelector.rank([a, b], policy: .best, preferredLineID: "two").first?.id == "b")
    }

    @Test func retryBudgetIsSlidingWindowRatherThanLifetime() {
        var budget = LiveRetryBudget(maximumAttempts: 3, window: 10)
        let now = Date(timeIntervalSince1970: 100)
        #expect(budget.nextDelay(now: now) == 1)
        #expect(budget.nextDelay(now: now) == 2)
        #expect(budget.nextDelay(now: now) == 4)
        #expect(budget.nextDelay(now: now) == nil)
        #expect(budget.nextDelay(now: now.addingTimeInterval(11)) == 1)
    }
    @Test func retryBudgetReportsWhenItFreesWithoutSpendingAnAttempt() {
        var budget = LiveRetryBudget(maximumAttempts: 2, window: 10)
        let now = Date(timeIntervalSince1970: 100)
        #expect(budget.availableAt(now: now) == now)
        _ = budget.nextDelay(now: now); _ = budget.nextDelay(now: now.addingTimeInterval(3))
        #expect(budget.availableAt(now: now.addingTimeInterval(4)) == now.addingTimeInterval(10), "The oldest attempt ages out first")
        #expect(budget.availableAt(now: now.addingTimeInterval(4)) == now.addingTimeInterval(10), "Asking records nothing")
        #expect(budget.availableAt(now: now.addingTimeInterval(10)) == now.addingTimeInterval(10))
        #expect(budget.nextDelay(now: now.addingTimeInterval(10)) == 2)
    }
    /// Regression: the selector's default network probe crashed (SIGBUS in
    /// swift_task_alloc) once a probe group read real response bytes. Loopback
    /// hosts are refused by LiveURLPolicy, so this needs the public network.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_NETWORK_PROBE_TEST"] == "1"))
    func defaultNetworkProbeRunsInsideTheProbeGroup() async throws {
        let a = LiveStreamCandidate(id: "a", variantID: "v", label: "x", url: URL(string: "https://www.apple.com/")!, transport: .flv, lineID: "one")
        let b = LiveStreamCandidate(id: "b", variantID: "v", label: "x", url: URL(string: "https://www.icloud.com/")!, transport: .flv, lineID: "two")
        let selected = try await LiveStreamSelector(probeTimeout: 2.5).select([a, b], session: LiveHTTPSession(), platformID: "regression")
        #expect(["a", "b"].contains(selected.id))
    }
    @Test func onlyARefusedTierFallsToTheNextOne() async throws {
        func line(_ variant: String, _ line: String) -> LiveStreamCandidate {
            LiveStreamCandidate(id: variant + "." + line, variantID: variant, label: variant, url: URL(string: "https://\(line).example.com/\(variant).flv")!,
                                transport: .flv, lineID: line)
        }
        let ranked = [line("4k", "a"), line("4k", "b"), line("1080", "a"), line("1080", "b")]
        let refused = LiveStreamSelector(probeTimeout: 0.5) { candidate, _ in
            if candidate.variantID == "4k" { throw NativeLiveError(.permissionDenied, "refused") }
            return 4096
        }
        #expect(try await refused.select(ranked, session: LiveHTTPSession(), platformID: "t").variantID == "1080")
        // Slow or broken lines are not a refusal: the top tier keeps its place.
        let slow = LiveStreamSelector(probeTimeout: 0.5) { candidate, _ in
            if candidate.variantID == "4k" { throw NativeLiveError(.timeout, "slow") }
            return 4096
        }
        #expect(try await slow.select(ranked, session: LiveHTTPSession(), platformID: "t").variantID == "4k")
        let mixed = LiveStreamSelector(probeTimeout: 0.5) { candidate, _ in
            if candidate.variantID == "4k" { throw NativeLiveError(candidate.lineID == "a" ? .permissionDenied : .network, "x") }
            return 4096
        }
        #expect(try await mixed.select(ranked, session: LiveHTTPSession(), platformID: "t").id == "4k.b",
                "A slow line beats a refused one when no line answers in time")
        // Four lines from four origins: a refused first batch leads to the fourth line.
        let wide = ["a", "b", "c", "d"].map { line("4k", $0) } + [line("1080", "a")]
        let lastWorks = LiveStreamSelector(probeTimeout: 0.5) { candidate, _ in
            if candidate.lineID != "d" { throw NativeLiveError(.permissionDenied, "refused") }
            return 4096
        }
        #expect(try await lastWorks.select(wide, session: LiveHTTPSession(), platformID: "t2").id == "4k.d")
    }

    @Test func probeCompletionFailsTransfersThatBreakBeforeThePrefixLimit() {
        let lost = URLError(.networkConnectionLost)
        func outcome(_ received: Int, _ error: Error?) -> Int? { try? LiveStreamProbe.completion(received: received, limit: 4096, error: error).get() }
        #expect(outcome(1200, lost) == nil, "A partial prefix followed by a transport error is a failed line")
        #expect(outcome(0, lost) == nil)
        #expect(outcome(0, nil) == nil, "No media bytes at all")
        #expect(outcome(1200, nil) == 1200, "A short body that ends cleanly still passes")
        #expect(outcome(9000, URLError(.cancelled)) == 4096, "Cancelling after the prefix is not a failure")
    }
    @Test func recoveryPlanCyclesResolvedLinesWithoutTheRoomAPI() {
        let url = URL(string: "https://cdn.example.com/a.flv")!
        let now = Date(timeIntervalSince1970: 100)
        let active = LiveStreamCandidate(id: "a1", variantID: "720", label: "720p", url: url, transport: .flv, lineID: "one")
        let sameQuality = LiveStreamCandidate(id: "a2", variantID: "720", label: "720p", url: url, transport: .flv, lineID: "two")
        let other = LiveStreamCandidate(id: "b1", variantID: "480", label: "480p", url: url, transport: .flv, lineID: "one")
        var expired = LiveStreamCandidate(id: "c1", variantID: "720", label: "720p", url: url, transport: .flv, lineID: "three")
        expired.expiresAt = now
        let all = [active, other, expired, sameQuality]
        var plan = LiveRecoveryPlan()
        #expect(plan.next(candidates: all, active: active, now: now)?.id == "a2")
        #expect(plan.next(candidates: all, active: active, now: now)?.id == "b1")
        #expect(plan.next(candidates: all, active: active, now: now)?.id == "a1")
        #expect(plan.next(candidates: all, active: active, now: now) == nil, "An expired signed line is never retried")
        plan.restartCycle(); plan.markTried("a2")
        #expect(plan.next(candidates: all, active: active, now: now)?.id == "b1")
        #expect(LiveRecoveryPlan.pace <= 1 && PlaybackCoordinator.liveRecoveryWindow >= 30)
    }
    @Test func lineProbeReturnsFirstSuccessfulSameQualityWithoutWaitingForSlowLine() async throws {
        let first = LiveStreamCandidate(id:"slow",variantID:"best",label:"Best",url:URL(string:"https://cdn.example.com/a.flv")!,transport:.flv,lineID:"one",height:1080)
        var fast = first; fast.url = URL(string:"https://cdn.example.com/b.flv")!
        let second = LiveStreamCandidate(id:"fast",variantID:"best",label:"Best",url:fast.url,transport:.flv,lineID:"two",height:1080)
        let slowFinished = LockedFlag()
        let measured = try await LiveSelectionTiming.measure([first, second]) {
            let clock = ProbeClock()
            let selector = LiveStreamSelector { candidate, _ in
                try await Task.sleep(nanoseconds: candidate.id == "slow" ? 2_000_000_000 : 20_000_000)
                if candidate.id == "slow" { slowFinished.set() } else { clock.note() }
                return 4096
            }
            let selected = try await selector.select([first,second],session:LiveHTTPSession(),platformID:"fixture")
            let lag = try #require(clock.lag())
            #expect(selected.id == "fast")
            #expect(selected.height == 1080)
            return lag
        }
        // The slow line was cancelled, not waited for: it did not run to the end of its two seconds.
        #expect(!slowFinished.isSet)
        #expect(measured.lag < measured.allowance, "returned \(measured.lag) s after the fast line answered")
    }
    @Test func oneEligibleLineStartsWithoutAnUnnecessaryNetworkProbe() async throws {
        let first = LiveStreamCandidate(id:"best",variantID:"best",label:"Best",url:URL(string:"https://cdn.example.com/a.flv")!,transport:.flv,lineID:"one",height:2160)
        let selector = LiveStreamSelector { _, _ in Issue.record("A single eligible line must not wait for a probe"); return 1 }
        let selected = try await selector.select([first],session:LiveHTTPSession(),platformID:"fixture")
        #expect(selected.id == first.id)
        #expect(selected.height == 2160)
    }
    @Test func nonEpochCDNSentinelIsNotAnExpiredLease() {
        #expect(LiveNativeUtilities.expiry(URL(string: "https://cdn.example.com/stream.flv?wsTime=1")!) == nil)
        #expect(LiveNativeUtilities.expiry(URL(string: "https://cdn.example.com/stream.flv?expires=1")!) == nil)
        #expect(LiveNativeUtilities.expiry(URL(string: "https://cdn.example.com/stream.flv?expires=1900000000000")!) == Date(timeIntervalSince1970: 1900000000))
    }
    @Test func huyaStaleLiveIDWithoutStreamsIsOfflineAndSecretRoomRequiresLogin() throws {
        let page = URL(string:"https://www.huya.com/1")!
        do {
            _ = try HuyaLiveAdapter.decodeRoom(["data":[["gameLiveInfo":["liveId":"7701532957062586502"], "gameStreamInfoList":[]]]], pageURL:page, roomID:"1")
            Issue.record("Stale live ID was incorrectly accepted as an active room")
        } catch let error as NativeLiveError { #expect(error.category == .liveOffline) }
        do {
            _ = try HuyaLiveAdapter.decodeRoom(["data":[["gameLiveInfo":["liveId":"123", "isSecret":1], "gameStreamInfoList":[]]]], pageURL:page, roomID:"1")
            Issue.record("Restricted room was incorrectly accepted")
        } catch let error as NativeLiveError { #expect(error.category == .liveLoginRequired) }
    }

    @Test func helperURLNeverAppearsInArgvAndFilesArePrivate() throws {
        let url = URL(string: "https://www.twitch.tv/room?token=secret")!
        for provider in [LiveProvider.streamlink, .ytDLP] {
            let input = try LivePrivateToolInput(provider: provider, url: url)
            #expect(!input.arguments.joined().contains("secret"))
            let files = try FileManager.default.contentsOfDirectory(at: input.directory, includingPropertiesForKeys: nil)
            #expect(files.count == 1)
            let perms = try FileManager.default.attributesOfItem(atPath: files[0].path)[.posixPermissions] as? NSNumber
            #expect(perms?.intValue == 0o600)
            #expect(String(decoding: try Data(contentsOf: files[0]), as: UTF8.self).contains(url.absoluteString))
            input.cleanup()
            #expect(!FileManager.default.fileExists(atPath: input.directory.path))
        }
        // Twitch codec negotiation is a plain flag; the request file stays the last argument.
        let codecs = try LivePrivateToolInput(provider: .streamlink, url: url, twitchCodecs: "h264,h265")
        defer { codecs.cleanup() }
        let flag = try #require(codecs.arguments.firstIndex(of: "--twitch-supported-codecs"))
        #expect(codecs.arguments[flag + 1] == "h264,h265")
        #expect(codecs.arguments.last?.hasPrefix("@") == true)
        #expect(!codecs.arguments.joined().contains("secret") && !codecs.arguments.contains(url.absoluteString))
        let ytDLP = try LivePrivateToolInput(provider: .ytDLP, url: url, twitchCodecs: "h264,h265")
        defer { ytDLP.cleanup() }
        #expect(!ytDLP.arguments.contains("--twitch-supported-codecs"))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_NATIVE_LIVE_SMOKE"] != nil))
    func realNativeRoomResolution() async throws {
        let text = try #require(ProcessInfo.processInfo.environment["FLAYER_NATIVE_LIVE_SMOKE"])
        let url = try #require(URL(string: text))
        let registry = LiveSiteRegistry.standard
        let adapter = try #require(registry.adapter(for: url))
        let match = try #require(adapter.match(url))
        let session = LiveHTTPSession(timeout: 10)
        let start = Date()
        let room = try await adapter.resolveRoom(match, session: session)
        let candidates = try await adapter.fetchStreams(room, session: session)
        #expect(!candidates.isEmpty)
        #expect(!room.roomID.isEmpty)
        print("NATIVE_LIVE_SMOKE platform=\(room.platform.id) room=\(room.roomID) candidates=\(candidates.count) elapsed=\(String(format: "%.3f", Date().timeIntervalSince(start)))")
    }
}

@Suite("Native platform response diagnosis")
struct NativeLiveResponseTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_DOUYIN_RESPONSE_SMOKE"] != nil))
    func douyinResponseUsesCurrentHydration() async throws {
        let url = URL(string: "https://live.douyin.com/208823316033")!
        let session = LiveHTTPSession(timeout: 10)
        let response = try await session.get(url, platformID: "douyin", headers: ["Cookie": "__ac_nonce=123456789012345678901", "User-Agent": LiveNativeUtilities.browserUserAgent])
        let text = String(decoding: response.data, as: UTF8.self)
        print("DOUYIN_RESPONSE bytes=\(response.data.count) prefix=\(response.data.prefix(4).map { String(format: "%02x", $0) }.joined()) pace=\(text.components(separatedBy: "self.__pace_f.push").count - 1) store=\(text.components(separatedBy: "roomStore").count - 1)")
        let room = try DouyinLiveAdapter.roomObject(text)
        #expect(room["id_str"] != nil)
    }
}

@Suite("Native live privacy and signing")
struct NativeLivePrivacyTests {
    @Test func helperDiagnosticsYieldTypedHintsWithoutReturningRawText() {
        #expect(LiveToolFailureKind.classify(Data("ERROR: Sign in to confirm you're not a bot https://cdn.example.com/?token=secret".utf8)) == .loginRequired)
        #expect(LiveToolFailureKind.classify(Data("not available in your country".utf8)) == .regionBlocked)
        #expect(LiveToolFailureKind.classify(Data("No plugin can handle URL".utf8)) == .unsupportedSite)
        #expect(LiveToolFailureKind.classify(Data("The channel is currently offline".utf8)) == .offline)
        #expect(!LiveToolFailureKind.loginRequired.error.message.contains("secret"))
    }
    @Test func helpersPreserveVODAndInferLiveOnlyForConstrainedKnownPages() async throws {
        let data = try JSONSerialization.data(withJSONObject:["streams":["720p":["type":"hls", "url":"https://cdn.example.com/live.m3u8"]]])
        let tools = LiveToolCapabilities(streamlink:URL(fileURLWithPath:"/fixture/streamlink"))
        let twitch = LiveRoomInfo(platform: LivePlatformMatcher.info("twitch"), roomID:"sample", pageURL:URL(string:"https://www.twitch.tv/sample")!,title:"")
        let live = try await NativeLiveResolver.helperResolution(room:twitch,capabilities:tools,runner:NativeHelperFixtureRunner(.init(stdout:data,exitCode:0)))
        #expect(live.isLive == true)
        let generic = LiveRoomInfo(platform:.init(id:"generic",displayName:"Website",brandColorHex:0),roomID:"",pageURL:URL(string:"https://example.com/watch")!,title:"")
        let unknown = try await NativeLiveResolver.helperResolution(room:generic,capabilities:tools,runner:NativeHelperFixtureRunner(.init(stdout:data,exitCode:0)))
        #expect(unknown.isLive == nil)
        let vod = try JSONSerialization.data(withJSONObject:["is_live":false, "formats":[["url":"https://cdn.example.com/movie.mp4","vcodec":"h264","acodec":"aac"]]])
        let replay = try await NativeLiveResolver.helperResolution(room:generic,capabilities:.init(ytDLP:URL(fileURLWithPath:"/fixture/yt-dlp")),runner:NativeHelperFixtureRunner(.init(stdout:vod,exitCode:0)))
        #expect(replay.isLive == false)
        #expect(replay.candidates.count == 1)
    }
    @Test func wbiSignatureMatchesIndependentVector() throws {
        let values = try BilibiliWbiSigner.parameters(["id": "7734200", "type": "0"],
            imageKey: "7cd084941338484aae1ad9425b84077c", subKey: "4932caff0ff746eab6f01bf08b70ac45", timestamp: 1700000000)
        #expect(values["wts"] == "1700000000")
        #expect(values["w_rid"] == "e8d2a95dce4d93092f63d2e9d82818c6")
        #expect(throws: NativeLiveError.self) { try BilibiliWbiSigner.parameters([:], imageKey: "short", subKey: "short") }
    }
    @Test func privateHelperCookieJarIsScopedAndNeverInArgv() throws {
        let cookie = try #require(HTTPCookie(properties: [.domain: ".twitch.tv", .path: "/", .name: "session", .value: "secret-token", .secure: "TRUE"]))
        for provider in [LiveProvider.streamlink, .ytDLP] {
            let input = try LivePrivateToolInput(provider: provider, url: URL(string: "https://www.twitch.tv/room")!, cookies: [cookie])
            defer { input.cleanup() }
            #expect(!input.arguments.joined().contains("secret-token"))
            let jar = input.directory.appendingPathComponent("cookies.txt")
            #expect((try FileManager.default.attributesOfItem(atPath: jar.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
            #expect(try String(contentsOf: jar).contains(".twitch.tv\tTRUE\t/\tTRUE\t0\tsession\tsecret-token"))
        }
    }
    @Test func sessionCookiesRequirePlatformAndDomainAndCanBeCleared() async throws {
        let store = LiveSessionStore()
        let cookie = try #require(HTTPCookie(properties: [.domain: ".bilibili.com", .path: "/", .name: "test", .value: "secret"]))
        await store.importCookies([cookie], platformID: "bilibili")
        #expect(await store.header(for: URL(string: "https://api.live.bilibili.com/room")!, platformID: "bilibili") == "test=secret")
        #expect(await store.header(for: URL(string: "https://evil.example.com/room")!, platformID: "bilibili") == nil)
        #expect(await store.header(for: URL(string: "https://api.live.bilibili.com/room")!, platformID: "douyu") == nil)
        await store.clear(platformID: "bilibili")
        #expect(await store.header(for: URL(string: "https://api.live.bilibili.com/room")!, platformID: "bilibili") == nil)
    }
    @Test func anonymousDeviceIdentifierIsSessionScopedStableAndClearable() async {
        let first = LiveSessionStore(), second = LiveSessionStore()
        let value = await first.anonymousDeviceID(platformID: "douyu")
        #expect(value.count == 32)
        #expect(value == (await first.anonymousDeviceID(platformID: "douyu")))
        #expect(value != (await second.anonymousDeviceID(platformID: "douyu")))
        #expect(value != (await first.anonymousDeviceID(platformID: "huya")))
        await first.clear(platformID: "douyu")
        #expect(value != (await first.anonymousDeviceID(platformID: "douyu")))
    }
}
private struct NativeHelperFixtureRunner: LiveToolRunning {
    let value: LiveToolOutput
    init(_ value: LiveToolOutput) { self.value = value }
    func run(executable:URL,arguments:[String],timeout:TimeInterval, privateDirectory: URL?) async throws -> LiveToolOutput { value }
}

final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
