import Foundation
import Testing
@testable import Flayer

/// Highest-quality selection for live rooms and web videos: helper order, codec,
/// hardware decode, dynamic range and bitrate tie-breaks, and platform tier parsing.
/// Every fixture is local; URLs are example.com placeholders with fake signatures.
@Suite("Live and web quality selection")
struct LiveQualitySelectionTests {
    private static let all = FlayerDecoderCapabilities(hardware: [.avc, .hevc, .vp9, .av1, .prores])
    private static let noAV1 = FlayerDecoderCapabilities(hardware: [.avc, .hevc, .vp9, .prores])
    private static let avcOnly = FlayerDecoderCapabilities(hardware: [.avc])

    // MARK: Ranking

    private func bilibili(_ codec: String, container: String, transport: LiveTransport) -> LiveStreamCandidate {
        let variant = "bili.10000.\(codec).\(container)"
        return LiveStreamCandidate(id: variant + ".gotcha.example.com", variantID: variant, label: "原画",
            url: URL(string: "https://gotcha.example.com/live/\(codec).\(container)?expires=1900000000&token=FAKE_TOKEN")!,
            codec: codec, transport: transport, container: container, lineID: "gotcha.example.com",
            requestedQualityRank: 10000, confirmedQualityRank: 10000)
    }

    @Test func equalBilibiliTierPrefersHardwareModernCodec() throws {
        let tier = [bilibili("avc", container: "flv", transport: .flv), bilibili("av1", container: "fmp4", transport: .hls),
                    bilibili("hevc", container: "flv", transport: .flv)]
        func order(_ caps: FlayerDecoderCapabilities, modern: Bool) throws -> [String] {
            try LiveStreamSelector.rank(tier, policy: .best, options: .init(decoders: caps, preferModernCodec: modern)).compactMap(\.codec)
        }
        let first = try #require(try LiveStreamSelector.rank(tier, policy: .best, options: .init(decoders: Self.noAV1)).first)
        #expect(first.codec == "hevc" && first.transport == .flv)
        #expect(try order(Self.noAV1, modern: true) == ["hevc", "avc", "av1"], "AV1 without hardware ranks below AVC")
        #expect(try order(Self.all, modern: true) == ["hevc", "av1", "avc"])
        #expect(try order(Self.all, modern: false) == ["avc", "hevc", "av1"], "Off keeps the earlier AVC-first order")
        #expect(try order(Self.noAV1, modern: false) == ["avc", "hevc", "av1"])
        let options = LiveRankingOptions(decoders: Self.noAV1)
        #expect(try LiveStreamSelector.rank(tier, policy: .best, preferredVariantID: "bili.10000.avc.flv", options: options).first?.codec == "avc",
                "A manual variant choice still wins")
    }

    @Test func sdrBeforeHDRThenDecodabilityThenBitrate() throws {
        let url = URL(string: "https://cdn.example.com/v.m3u8")!
        func item(_ id: String, codec: String?, range: String? = nil, bitrate: Double? = nil, height: Int = 2160) -> LiveStreamCandidate {
            LiveStreamCandidate(id: id, variantID: id, label: id, url: url, codec: codec, transport: .hls, lineID: "one",
                                height: height, framesPerSecond: 60, bitrate: bitrate, dynamicRange: range)
        }
        let hdr = item("hdr", codec: "av1", range: "HDR10", bitrate: 40_000_000)
        let sdr = item("sdr", codec: "vp9", range: "SDR", bitrate: 20_000_000)
        #expect(try LiveStreamSelector.rank([hdr, sdr], policy: .best, options: .init(decoders: Self.all)).first?.id == "sdr")
        #expect(try LiveStreamSelector.rank([hdr, sdr], policy: .best, options: .init(decoders: Self.all, sdrOutput: false)).first?.id == "hdr")

        let software = item("software", codec: "av1", bitrate: 30_000_000), unknown = item("unknown", codec: nil, bitrate: 25_000_000)
        let hardware = item("hardware", codec: "vp9", bitrate: 20_000_000)
        #expect(try LiveStreamSelector.rank([software, unknown, hardware], policy: .best, options: .init(decoders: Self.noAV1)).map(\.id)
                == ["hardware", "unknown", "software"])

        let rich = item("rich", codec: "vp9", bitrate: 28_000_000), lean = item("lean", codec: "vp9", bitrate: 17_000_000)
        let silent = item("silent", codec: "vp9")
        #expect(try LiveStreamSelector.rank([lean, silent, rich], policy: .best, options: .init(decoders: Self.all)).map(\.id) == ["rich", "lean", "silent"])
        let low = item("low", codec: "vp9", bitrate: 1_000_000, height: 480)
        #expect(try LiveStreamSelector.rank([rich, low, silent, lean], policy: .dataSaver, options: .init(decoders: Self.all)).map(\.id)
                == ["low", "lean", "rich", "silent"], "Data saver: lowest tier, then lowest known bitrate")
    }

    // MARK: Web pages through the helpers

    private static let youtubePage = URL(string: "https://www.youtube.com/watch?v=FAKEVIDEO01")!
    private static let helperHeaders = ["User-Agent": "Fixture/1.0", "Accept": "*/*", "Sec-Fetch-Mode": "navigate"]

    /// The format table yt-dlp returned for a public 2160p60 YouTube VOD, with
    /// placeholder URLs. 701 is a synthetic HDR rendition that must lose to SDR.
    private static func ytDLPFormats() throws -> Data {
        func https(_ id: String, _ ext: String, _ vcodec: String, _ acodec: String, height: Int?, fps: Int?, tbr: Double, range: String? = "SDR") -> [String: Any] {
            var format: [String: Any] = ["format_id": id, "ext": ext, "vcodec": vcodec, "acodec": acodec, "tbr": tbr, "protocol": "https",
                "url": "https://rr1---sn-fixture.example.com/videoplayback?expire=1900000000&itag=\(id)&sig=FAKE_SIGNATURE",
                "http_headers": helperHeaders]
            if let height { format["height"] = height; format["width"] = height * 16 / 9 }
            if let fps { format["fps"] = fps }
            if let range { format["dynamic_range"] = range }
            if vcodec == "none" { format["abr"] = tbr }
            return format
        }
        func hls(_ id: String, _ vcodec: String, height: Int?, fps: Int?, tbr: Double, acodec: String = "none") -> [String: Any] {
            var format = https(id, "mp4", vcodec, acodec, height: height, fps: fps, tbr: tbr, range: vcodec == "none" ? nil : "SDR")
            format["protocol"] = "m3u8_native"
            format["url"] = "https://manifest.example.com/api/manifest/hls_playlist/expire/1900000000/itag/\(id)/sig/FAKE_SIGNATURE/index.m3u8"
            if vcodec == "none" { format.removeValue(forKey: "abr") }
            return format
        }
        let formats: [[String: Any]] = [
            hls("233", "none", height: nil, fps: nil, tbr: 0, acodec: "mp4a.40.5"),
            https("140", "m4a", "none", "mp4a.40.2", height: nil, fps: nil, tbr: 129.5, range: nil),
            https("251", "webm", "none", "opus", height: nil, fps: nil, tbr: 135.2, range: nil),
            https("18", "mp4", "avc1.42001E", "mp4a.40.2", height: 360, fps: 30, tbr: 520),
            https("299", "mp4", "avc1.64002a", "none", height: 1080, fps: 60, tbr: 6_100),
            https("303", "webm", "vp09.00.41.08", "none", height: 1080, fps: 60, tbr: 4_300),
            https("399", "mp4", "av01.0.09M.08", "none", height: 1080, fps: 60, tbr: 2_700),
            hls("312", "avc1.64002A", height: 1080, fps: 60, tbr: 8_600),
            hls("617", "vp09.00.41.08", height: 1080, fps: 60, tbr: 5_200),
            hls("623", "vp09.00.50.08", height: 1440, fps: 60, tbr: 13_100),
            https("308", "webm", "vp09.00.50.08", "none", height: 1440, fps: 60, tbr: 9_200),
            https("400", "mp4", "av01.0.12M.08", "none", height: 1440, fps: 60, tbr: 6_300),
            hls("628", "vp09.00.51.08", height: 2160, fps: 60, tbr: 28_000),
            https("315", "webm", "vp09.00.51.08", "none", height: 2160, fps: 60, tbr: 17_000),
            https("401", "mp4", "av01.0.13M.08", "none", height: 2160, fps: 60, tbr: 9_000),
            https("701", "mp4", "av01.0.13M.10.0.110.09.16.09.0", "none", height: 2160, fps: 60, tbr: 40_000, range: "HDR10"),
        ]
        return try JSONSerialization.data(withJSONObject: ["id": "FAKEVIDEO01", "title": "Fixture VOD", "is_live": false,
                                                           "was_live": false, "http_headers": helperHeaders, "formats": formats])
    }
    /// What streamlink 8.6 lists for the same VOD page: one progressive 360p file.
    private static func streamlink360p() throws -> Data {
        let stream: [String: Any] = ["type": "http", "url": "https://rr1---sn-fixture.example.com/videoplayback?expire=1900000000&itag=18&sig=FAKE_SIGNATURE",
                                     "headers": helperHeaders]
        return try JSONSerialization.data(withJSONObject: ["plugin": "youtube", "metadata": ["title": "Fixture VOD"],
                                                           "streams": ["360p": stream, "best": stream, "worst": stream]])
    }
    private static let tools = LiveToolCapabilities(streamlink: URL(fileURLWithPath: "/fixture/bin/streamlink"),
                                                    ytDLP: URL(fileURLWithPath: "/fixture/bin/yt-dlp"))
    private func room(_ platform: String, _ page: URL) -> LiveRoomInfo {
        let info = platform == "generic" ? FlayerLivePlatformInfo(id: "generic", displayName: "网页媒体", brandColorHex: 0x687078)
            : LivePlatformMatcher.info(platform)
        return LiveRoomInfo(platform: info, roomID: "", pageURL: page, title: "")
    }

    @Test func youtubeWatchPageAsksYtDLPFirstAndPicksHighestHardwareRendition() async throws {
        let runner = RecordingHelperRunner(["yt-dlp": .init(stdout: try Self.ytDLPFormats(), exitCode: 0),
                                            "streamlink": .init(stdout: try Self.streamlink360p(), exitCode: 0)])
        let result = try await NativeLiveResolver.helperResolution(room: room("youtube", Self.youtubePage), capabilities: Self.tools,
                                                                   runner: runner, options: .init(decoders: Self.all))
        #expect(await runner.calls.map(\.tool) == ["yt-dlp"], "streamlink is not consulted once yt-dlp answers")
        #expect(result.provider == .ytDLP)
        #expect(result.isLive == false)
        let ranked = try LiveStreamSelector.rank(result.candidates, policy: .best, options: .init(decoders: Self.all))
        let best = try #require(ranked.first)
        #expect(best.variantID == "ytDLP.628")
        #expect(best.height == 2160 && best.framesPerSecond == 60)
        #expect(best.codec == "vp9" && best.dynamicRange == "SDR" && best.bitrate == 28_000_000)
        #expect(best.audioURL?.absoluteString.contains("itag=251") == true, "The highest-bitrate audio with matching headers")
        #expect(ranked.first { $0.variantID == "ytDLP.701" }.map { $0.isHDR } == true)
        #expect(!ranked.contains { $0.variantID.hasSuffix(".140") || $0.variantID.hasSuffix(".251") }, "Audio-only formats are not offered as video")
        #expect(ranked.filter { $0.variantID != "ytDLP.18" }.allSatisfy { $0.audioURL != nil }, "Every video-only rendition carries its audio track")

        let noVP9 = FlayerDecoderCapabilities(hardware: [.avc, .hevc, .av1])
        #expect(try LiveStreamSelector.rank(result.candidates, policy: .best, options: .init(decoders: noVP9)).first?.variantID == "ytDLP.401",
                "Within 2160p60 the hardware-decodable AV1 rendition beats higher-bitrate software VP9")
        let avc = try LiveStreamSelector.rank(result.candidates, policy: .maximumHeight(1080), options: .init(decoders: Self.avcOnly))
        #expect(avc.first?.variantID == "ytDLP.312" && avc.first?.codec == "avc", "Only AVC in hardware: an AVC 1080p60 rendition wins its tier")
        #expect(try LiveStreamSelector.rank(result.candidates, policy: .best, options: .init(decoders: Self.avcOnly)).first?.height == 2160,
                "Resolution still comes first; hardware only breaks ties")
    }

    @Test func helperOrderFollowsLiveOnlyPagesAndKeepsStreamlinkAsFallback() async throws {
        let twitchStream: [String: Any] = ["type": "hls", "url": "https://video-weaver.fixture.example.com/v1/playlist/FAKE_PLAYLIST.m3u8"]
        let twitch = try JSONSerialization.data(withJSONObject: ["streams": ["1080p60": twitchStream, "best": twitchStream]])
        let live = RecordingHelperRunner(["streamlink": .init(stdout: twitch, exitCode: 0), "yt-dlp": .init(stdout: try Self.ytDLPFormats(), exitCode: 0)])
        let channel = try await NativeLiveResolver.helperResolution(room: room("twitch", URL(string: "https://www.twitch.tv/fixturechannel")!),
            capabilities: Self.tools, runner: live, options: .init(decoders: Self.noAV1))
        #expect(await live.calls.map(\.tool) == ["streamlink"])
        #expect(channel.provider == .streamlink && channel.isLive == true)
        let arguments = try #require(await live.calls.first?.arguments)
        let flag = try #require(arguments.firstIndex(of: "--twitch-supported-codecs"))
        #expect(arguments[flag + 1] == "h264,h265", "Codecs follow this Mac's hardware decoders")
        #expect(!arguments.joined(separator: " ").contains("fixturechannel"), "The page URL stays in the private request file")
        let kick = RecordingHelperRunner(["streamlink": .init(stdout: twitch, exitCode: 0)])
        _ = try await NativeLiveResolver.helperResolution(room: room("kick", URL(string: "https://kick.com/fixturechannel")!),
            capabilities: Self.tools, runner: kick, options: .init(decoders: Self.noAV1))
        #expect(await kick.calls.map(\.tool) == ["streamlink"])
        #expect(await kick.calls.first?.arguments.contains("--twitch-supported-codecs") == false, "Other sites do not depend on the Twitch flag")

        let failing = RecordingHelperRunner(["yt-dlp": .init(stdout: Data(), exitCode: 1), "streamlink": .init(stdout: try Self.streamlink360p(), exitCode: 0)])
        let fallback = try await NativeLiveResolver.helperResolution(room: room("youtube", Self.youtubePage), capabilities: Self.tools,
                                                                     runner: failing, options: .init(decoders: Self.all))
        #expect(await failing.calls.map(\.tool) == ["yt-dlp", "streamlink"])
        #expect(fallback.provider == .streamlink && fallback.candidates.first?.height == 360)

        let generic = RecordingHelperRunner(["yt-dlp": .init(stdout: try Self.ytDLPFormats(), exitCode: 0)])
        _ = try await NativeLiveResolver.helperResolution(room: room("generic", URL(string: "https://video.example.com/watch/1")!),
                                                          capabilities: Self.tools, runner: generic, options: .init(decoders: Self.all))
        #expect(await generic.calls.map(\.tool) == ["yt-dlp"])
        #expect(LiveResolver.providerOrder(Self.tools, liveOnlyPage: true).map(\.0) == [.streamlink, .ytDLP])
        #expect(LiveResolver.providerOrder(Self.tools, liveOnlyPage: false).map(\.0) == [.ytDLP, .streamlink])
    }

    @Test func genericPageOnAKnownSiteUsesThatSitesFlayerLoginThroughAPrivateJar() async throws {
        #expect(LivePlatformMatcher.cookiePlatformID(for: URL(string: "https://www.bilibili.com/video/BV1FAKE")!) == "bilibili")
        #expect(LivePlatformMatcher.cookiePlatformID(for: URL(string: "https://m.youtube.com/watch?v=FAKE")!) == "youtube")
        #expect(LivePlatformMatcher.cookiePlatformID(for: URL(string: "https://youtu.be/FAKE")!) == "youtube")
        #expect(LivePlatformMatcher.cookiePlatformID(for: URL(string: "https://evilbilibili.com/video/1")!) == nil)
        #expect(LivePlatformMatcher.cookiePlatformID(for: URL(string: "https://bilibili.com.evil.example/video/1")!) == nil)
        #expect(LivePlatformMatcher.cookiePlatformID(for: URL(string: "https://video.example.com/1")!) == nil)

        let store = LiveSessionStore()
        let cookie = try #require(HTTPCookie(properties: [.domain: ".bilibili.com", .path: "/", .name: "SESSDATA", .value: "FAKE_BILI_SESSION", .secure: "TRUE"]))
        let other = try #require(HTTPCookie(properties: [.domain: ".twitch.tv", .path: "/", .name: "auth", .value: "FAKE_TWITCH_SESSION"]))
        await store.importCookies([cookie], platformID: "bilibili")
        await store.importCookies([other], platformID: "twitch")
        let session = LiveHTTPSession(store: store)
        let runner = RecordingHelperRunner(["yt-dlp": .init(stdout: try Self.ytDLPFormats(), exitCode: 0)])
        _ = try await NativeLiveResolver.helperResolution(room: room("generic", URL(string: "https://www.bilibili.com/video/BV1FAKE")!),
            session: session, capabilities: Self.tools, runner: runner, options: .init(decoders: Self.all))
        let call = try #require(await runner.calls.first)
        #expect(call.tool == "yt-dlp")
        #expect(!call.arguments.joined(separator: " ").contains("FAKE_BILI_SESSION"), "Cookies never enter argv")
        #expect(call.jarMode == 0o600)
        #expect(call.jar?.contains("SESSDATA\tFAKE_BILI_SESSION") == true)
        #expect(call.jar?.contains("FAKE_TWITCH_SESSION") == false, "Only the matching site's login is used")

        let unknown = RecordingHelperRunner(["yt-dlp": .init(stdout: try Self.ytDLPFormats(), exitCode: 0)])
        _ = try await NativeLiveResolver.helperResolution(room: room("generic", URL(string: "https://video.example.com/1")!),
            session: session, capabilities: Self.tools, runner: unknown, options: .init(decoders: Self.all))
        #expect(await unknown.calls.first?.jar == nil, "An unrelated site gets no cookies at all")
    }

    /// A 2160p video-only format plus separate audio tracks as yt-dlp lists a YouTube video
    /// with several audio languages: (itag, format_note, language, language_preference, abr).
    private static func multiAudioFormats(_ tracks: [(String, String, String, Int?, Double)]) throws -> Data {
        var formats: [[String: Any]] = tracks.map { id, note, language, preference, abr in
            var format: [String: Any] = ["format_id": id, "ext": "webm", "vcodec": "none", "acodec": "opus", "abr": abr, "tbr": abr,
                "protocol": "https", "format_note": note, "language": language, "http_headers": helperHeaders,
                "url": "https://rr1---sn-fixture.example.com/videoplayback?expire=1900000000&itag=\(id)&sig=FAKE_SIGNATURE"]
            if let preference { format["language_preference"] = preference }
            return format
        }
        formats.append(["format_id": "315", "ext": "webm", "vcodec": "vp09.00.51.08", "acodec": "none", "height": 2160, "fps": 60,
                        "tbr": 17_000, "protocol": "https", "dynamic_range": "SDR", "http_headers": helperHeaders,
                        "url": "https://rr1---sn-fixture.example.com/videoplayback?expire=1900000000&itag=315&sig=FAKE_SIGNATURE"])
        return try JSONSerialization.data(withJSONObject: ["id": "FAKEVIDEO02", "title": "Fixture dubbed VOD", "is_live": false,
                                                           "http_headers": helperHeaders, "formats": formats])
    }
    private func pairedAudio(_ body: Data, languages: [String] = []) throws -> String? {
        let decoded = try LiveJSONDecoder.decode(body, provider: .ytDLP, allowSeparatedAudio: true, audioLanguages: languages)
        let video = try #require(decoded.variants.first { !$0.audioOnly })
        return video.audioURL.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "itag" }?.value }
    }

    @Test func separateAudioIsTheOriginalTrackNeverADubOrAudioDescription() async throws {
        let dubbed = try Self.multiAudioFormats([
            ("251-0", "English (United States) original (default), medium", "en", 10, 129),
            ("251-1", "Spanish (Spain), medium", "es", -1, 160),
            ("251-2", "French (France) dubbed-auto, medium", "fr", -1, 175),
            ("251-3", "English (United States) descriptive, medium", "en-desc", -10, 190),
        ])
        #expect(try pairedAudio(dubbed) == "251-0", "A higher-bitrate dub or description never beats the original")
        #expect(try pairedAudio(dubbed, languages: ["es", "fr"]) == "251-0", "Preferred languages do not replace the original")

        // Marked only in format_note, as older yt-dlp releases did.
        let notes = try Self.multiAudioFormats([("140-0", "Japanese original, medium", "ja", nil, 128), ("140-1", "English, medium", "en", nil, 160)])
        #expect(try pairedAudio(notes, languages: ["en"]) == "140-0")

        // No original: the default track, then the preferred languages, then bitrate.
        let defaulted = try Self.multiAudioFormats([("251-0", "German (default), medium", "de", 5, 120), ("251-1", "Spanish, medium", "es", -1, 160)])
        #expect(try pairedAudio(defaulted, languages: ["es"]) == "251-0")
        let unmarked = try Self.multiAudioFormats([
            ("251-0", "Spanish, medium", "es-ES", -1, 120), ("251-1", "French, medium", "fr", -1, 160),
            ("251-2", "English descriptive, medium", "en-desc", -10, 200), ("251-3", "Italian dubbed-auto, medium", "it", -1, 180),
        ])
        #expect(try pairedAudio(unmarked) == "251-1", "Highest bitrate among undescribed, undubbed tracks")
        #expect(try pairedAudio(unmarked, languages: ["ja", "es"]) == "251-0", "A preferred language matches its regional form")
        #expect(try pairedAudio(unmarked, languages: ["it"]) == "251-3", "A dub in a preferred language beats other languages")
        let describedOnly = try Self.multiAudioFormats([("251-0", "English descriptive, medium", "en-desc", -10, 130)])
        #expect(try pairedAudio(describedOnly) == "251-0", "Audio description is still better than no audio")

        // The coordinator's preferred languages reach the decoder through the ranking options.
        let runner = RecordingHelperRunner(["yt-dlp": .init(stdout: unmarked, exitCode: 0)])
        let result = try await NativeLiveResolver.helperResolution(room: room("youtube", Self.youtubePage), capabilities: Self.tools, runner: runner,
                                                                   options: .init(decoders: Self.all, preferredAudioLanguages: ["es"]))
        #expect(result.candidates.first { $0.variantID == "ytDLP.315" }?.audioURL?.absoluteString.contains("itag=251-0") == true)
    }

    @Test func softwareDecodingDropsTheModernCodecPreference() throws {
        let url = URL(string: "https://cdn.example.com/v.m3u8")!
        func item(_ id: String, codec: String?) -> LiveStreamCandidate {
            LiveStreamCandidate(id: id, variantID: id, label: id, url: url, codec: codec, transport: .hls, lineID: "one",
                                height: 1080, framesPerSecond: 60, bitrate: 6_000_000)
        }
        let tier = [item("hevc", codec: "hevc"), item("av1", codec: "av1"), item("avc", codec: "avc"), item("unknown", codec: nil)]
        let none = FlayerDecoderCapabilities(hardware: [])
        #expect(try LiveStreamSelector.rank(tier, policy: .best, options: .init(decoders: none)).map(\.id) == ["avc", "hevc", "av1", "unknown"],
                "Nothing decodes in hardware: AVC first, and an unreported codec gains nothing")
        #expect(try LiveStreamSelector.rank(tier, policy: .best, options: .init(decoders: Self.all)).map(\.id) == ["hevc", "av1", "avc", "unknown"])
        #expect(try LiveStreamSelector.rank(tier, policy: .best, options: .init(decoders: Self.avcOnly)).map(\.id).first == "avc",
                "Software-only HEVC and AV1 never win on codec preference")
    }

    @MainActor @Test func coordinatorRanksWithItsHardwareDecodingAndHDROutput() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-live-ranking-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: false, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let edr = HDRDisplayCapability(potentialHeadroom: 16, currentHeadroom: 4, systemEligible: true)
        c.configuration.liveRanking.decoders = Self.all
        c.configuration.displayCapabilityOverride = edr
        #expect(c.liveRankingOptions.sdrOutput, "mpv EDR output is off by default")
        #expect(c.liveRankingOptions.decoders == Self.all)

        c.configuration.mpvEDROutput = true
        #expect(!c.liveRankingOptions.sdrOutput, "mpv presents HDR in EDR on this screen")
        c.configuration.displayCapabilityOverride = .sdr
        #expect(c.liveRankingOptions.sdrOutput, "A screen without EDR tone-maps")
        c.configuration.displayCapabilityOverride = edr
        c.configuration.hdrNativeDisplay = false
        #expect(c.liveRankingOptions.sdrOutput, "HDR native display off tone-maps")
        c.configuration.hdrNativeDisplay = true
        c.configuration.softwareRendering = true
        #expect(c.liveRankingOptions.sdrOutput, "Software rendering has no float framebuffer")

        c.configuration.hardwareDecoding = false
        #expect(c.liveRankingOptions.decoders.hardware.isEmpty)
        #expect(c.liveRankingOptions.decoders.twitchSupportedCodecs == "h264")
        #expect(c.liveRankingOptions.preferModernCodec, "The user's toggle is kept; ranking ignores it without hardware decoders")
        #expect(c.configuration.liveRanking.decoders == Self.all, "The stored configuration is unchanged")

        c.configuration.preferredAudioLanguages = ["ja", "jpn"]
        #expect(c.liveRankingOptions.preferredAudioLanguages == ["ja", "jpn"])
    }

    // MARK: Platforms

    @Test func douyinStreamDataSelectsOriginWithResolutionCodecAndBitrate() throws {
        func params(_ codec: String, _ resolution: String, _ bitrate: Int) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: ["VCodec": codec, "resolution": resolution, "vbitrate": bitrate, "gop": 4]), as: UTF8.self)
        }
        let base = "https://pull-flv-fixture.example.com/stage/stream-123"
        let uhdURL = base + "_uhd.flv?expire=1900000000&sign=FAKE_SIGN"
        let data: [String: Any] = ["common": ["session_id": "FAKE"], "data": [
            "origin": ["main": ["flv": base + "_or4.flv?expire=1900000000&sign=FAKE_SIGN", "hls": base + "_or4.m3u8", "sdk_params": try params("h265", "1920x1080", 8_000_000)]],
            "uhd": ["main": ["flv": uhdURL, "hls": "", "sdk_params": try params("h264", "1920x1080", 4_000_000)]],
            "hd": ["main": ["flv": "", "hls": base + "_hd.m3u8", "sdk_params": try params("bytevc1", "720x1280", 2_000)]],
            "ao": ["main": ["flv": base + "_ao.flv", "sdk_params": "{}"]]
        ]]
        let stream: [String: Any] = [
            "flv_pull_url": ["FULL_HD1": uhdURL, "SD1": base + "_sd.flv"],
            "live_core_sdk_data": ["pull_data": [
                "stream_data": String(decoding: try JSONSerialization.data(withJSONObject: data), as: UTF8.self),
                "options": ["qualities": [["name": "原画", "sdk_key": "origin"], ["name": "蓝光", "sdk_key": "uhd"]]]
            ]]
        ]
        let candidates = try DouyinLiveAdapter.decodeStreams(["status": 2, "id_str": "123", "title": "直播", "stream_url": stream])
        #expect(Set(candidates.map(\.variantID)) == ["douyin.origin", "douyin.uhd", "douyin.hd", "douyin.sd1"],
                "Audio-only ao is skipped and FULL_HD1 is the same URL as uhd")
        let ranked = try LiveStreamSelector.rank(candidates, policy: .best, options: .init(decoders: Self.all))
        let origin = try #require(ranked.first)
        #expect(origin.variantID == "douyin.origin" && origin.label == "原画")
        #expect(origin.height == 1080 && origin.codec == "hevc" && origin.bitrate == 8_000_000 && origin.transport == .flv)
        let hd = try #require(candidates.first { $0.variantID == "douyin.hd" })
        #expect(hd.height == 720 && hd.codec == "hevc" && hd.transport == .hls && hd.bitrate == 2_000_000 && hd.label == "超清",
                "Portrait WxH reads as its shorter side; bytevc1 is HEVC")
        #expect(try LiveStreamSelector.rank(candidates, policy: .maximumHeight(720), options: .init(decoders: Self.all)).first?.variantID == "douyin.hd")
        #expect(!String(describing: origin).contains("FAKE_SIGN"))

        let legacy: [String: Any] = ["stream_url": ["flv_pull_url": [
            "FULL_HD1": base + "_full.flv", "ORIGION": base + "_origion.flv", "SD1": base + "_sd1.flv"]]]
        let legacyRanked = try LiveStreamSelector.rank(try DouyinLiveAdapter.decodeStreams(legacy), policy: .best)
        #expect(legacyRanked.map(\.label) == ["ORIGION", "FULL_HD1", "SD1"])
    }

    @Test func bilibiliHigherAcceptedRankStaysWithinTheRenderableCeiling() {
        func root(_ accepts: [[Int]]) -> [String: Any] {
            ["code": 0, "data": ["playurl_info": ["playurl": ["stream": [["protocol_name": "http_stream", "format": [[
                "format_name": "flv", "codec": accepts.map { ["codec_name": "avc", "current_qn": 10000, "accept_qn": $0] }
            ]]]]]]]]
        }
        #expect(BilibiliLiveAdapter.higherAcceptedRank(root([[20000, 10000], [10000, 400]]), confirmed: 10000, ceiling: 20000) == 20000)
        #expect(BilibiliLiveAdapter.higherAcceptedRank(root([[20000, 10000, 400]]), confirmed: 20000, ceiling: 20000) == nil)
        #expect(BilibiliLiveAdapter.higherAcceptedRank(root([[30000, 10000, 400]]), confirmed: 10000, ceiling: 20000) == nil, "杜比视界 is not requested")
        #expect(BilibiliLiveAdapter.higherAcceptedRank(root([[30000, 20000, 10000]]), confirmed: 10000, ceiling: 20000) == 20000)
        #expect(BilibiliLiveAdapter.higherAcceptedRank(root([[400, 250]]), confirmed: nil, ceiling: 20000) == 400)
        #expect(BilibiliLiveAdapter.higherAcceptedRank(["code": 0], confirmed: 10000, ceiling: 20000) == nil)
        #expect(BilibiliLiveAdapter.highestRequestedRank == 20000)
    }

    @Test func bilibiliAsksForAccepted4KOnceAndKeepsTheServersAnswer() async throws {
        let session = LiveHTTPSession(store: LiveSessionStore(), timeout: 5, session: BilibiliPlayInfoFixture.session())
        let adapter = BilibiliLiveAdapter()
        func streams(_ room: String) async throws -> [LiveStreamCandidate] {
            try await adapter.fetchStreams(.init(platform: adapter.platform, roomID: room, pageURL: URL(string: "https://live.bilibili.com/\(room)")!,
                                                 title: "", status: .live), session: session)
        }
        // Granted: the 20000 answer is merged ahead of the original candidates.
        let granted = try await streams("9000001")
        #expect(BilibiliPlayInfoFixture.requestedQualities(room: "9000001") == ["10000", "20000"])
        let top = try #require(try LiveStreamSelector.rank(granted, policy: .best, options: .init(decoders: Self.all)).first)
        #expect(top.confirmedQualityRank == 20000 && top.requestedQualityRank == 20000 && top.codec == "hevc")
        #expect(granted.contains { $0.confirmedQualityRank == 10000 }, "The original tier stays available for recovery")
        // Not entitled: the server answers 10000 again and nothing changes.
        let refused = try await streams("9000002")
        #expect(BilibiliPlayInfoFixture.requestedQualities(room: "9000002") == ["10000", "20000"])
        #expect(refused.allSatisfy { $0.requestedQualityRank == 10000 && $0.confirmedQualityRank == 10000 })
        // No higher tier listed: a single request.
        _ = try await streams("9000003")
        #expect(BilibiliPlayInfoFixture.requestedQualities(room: "9000003") == ["10000"])
    }

    @Test func olderPreferencesKeepTheModernCodecPreferenceOn() throws {
        let old = try JSONDecoder().decode(FlayerPreferences.self, from: Data(#"{"version":1,"livePolicy":"720"}"#.utf8))
        #expect(old.livePreferModernCodec)
        var off = old; off.livePreferModernCodec = false
        #expect(try JSONDecoder().decode(FlayerPreferences.self, from: JSONEncoder().encode(off)).livePreferModernCodec == false)
        #expect(PlaybackCoordinatorConfiguration().liveRanking.preferModernCodec)
        #expect(PlaybackCoordinatorConfiguration().liveRanking.sdrOutput)
    }
}

/// Records each helper invocation: tool name, argv and the private cookie jar as it
/// existed during the run (the jar is deleted when resolution finishes).
private actor RecordingHelperRunner: LiveToolRunning {
    struct Call: Sendable {
        let tool: String
        let arguments: [String]
        let jar: String?
        let jarMode: Int?
    }
    private let outputs: [String: LiveToolOutput]
    private(set) var calls: [Call] = []
    init(_ outputs: [String: LiveToolOutput]) { self.outputs = outputs }
    func run(executable: URL, arguments: [String], timeout: TimeInterval, privateDirectory: URL?) async throws -> LiveToolOutput {
        var jar: String?, mode: Int?
        if let index = arguments.firstIndex(where: { $0 == "--cookies" || $0 == "--http-cookies-file" }), index + 1 < arguments.count {
            let path = arguments[index + 1]
            jar = try? String(contentsOfFile: path, encoding: .utf8)
            mode = (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue
        }
        calls.append(.init(tool: executable.lastPathComponent, arguments: arguments, jar: jar, jarMode: mode))
        return outputs[executable.lastPathComponent] ?? LiveToolOutput(stdout: Data(), exitCode: 1)
    }
}

/// Serves Bilibili's play-info API from memory. Rooms: 9000001 grants 20000,
/// 9000002 answers 10000 to every request, 9000003 lists no tier above 10000.
private final class BilibiliPlayInfoFixture: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var requested: [String: [String]] = [:]
    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BilibiliPlayInfoFixture.self]
        return URLSession(configuration: configuration)
    }
    static func requestedQualities(room: String) -> [String] { lock.lock(); defer { lock.unlock() }; return requested[room, default: []] }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let room = query.first { $0.name == "room_id" }?.value ?? "", qn = query.first { $0.name == "qn" }?.value ?? ""
        let body: [String: Any]
        if url.path.hasSuffix("getRoomPlayInfo") {
            Self.lock.lock(); Self.requested[room, default: []].append(qn); Self.lock.unlock()
            let accept = room == "9000003" ? [10000, 400] : [20000, 10000, 400]
            let current = room == "9000001" && qn == "20000" ? 20000 : 10000
            let codec = current == 20000 ? "hevc" : "avc"
            body = ["code": 0, "data": ["playurl_info": ["playurl": [
                "g_qn_desc": [["qn": 20000, "desc": "4K"], ["qn": 10000, "desc": "原画"], ["qn": 400, "desc": "蓝光"]],
                "stream": [["protocol_name": "http_stream", "format": [["format_name": "flv", "codec": [[
                    "codec_name": codec, "current_qn": current, "accept_qn": accept, "base_url": "/live-bvc/\(current)/stream.flv",
                    "url_info": [["host": "https://gotcha.example.com", "extra": "?expires=1900000000&token=FAKE_TOKEN"]]
                ]]]]]]
            ]]]]
        } else {
            body = ["code": 0, "data": ["b_3": "FAKE_BUVID3", "b_4": "FAKE_BUVID4"]]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: body),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse)); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
