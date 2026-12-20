import Foundation
import Testing
@testable import Flayer

/// Site adapter for tests: pages on one host resolve to the given renditions (local files or
/// example.com placeholders) without any network access.
final class QualityFixtureAdapter: LiveSiteAdapter, @unchecked Sendable {
    let platform = FlayerLivePlatformInfo(id: "fixture", displayName: "Fixture", brandColorHex: 0x687078)
    let host: String
    let status: LiveRoomInfo.Status
    private let renditions: @Sendable () -> [LiveStreamCandidate]
    private let lock = NSLock()
    private var fetches = 0
    private var fetchHook: (@Sendable () async -> Void)?

    init(host: String, status: LiveRoomInfo.Status = .replay, renditions: @escaping @Sendable () -> [LiveStreamCandidate]) {
        self.host = host; self.status = status; self.renditions = renditions
    }
    /// How many times the page's streams were resolved.
    var fetchCount: Int { lock.withLock { fetches } }
    /// Runs before each resolution of the page's streams, so a test can hold one there.
    var willFetch: (@Sendable () async -> Void)? {
        get { lock.withLock { fetchHook } }
        set { lock.withLock { fetchHook = newValue } }
    }

    func match(_ url: URL) -> FlayerLivePlatformMatch? {
        url.host == host ? .init(platform: platform, roomID: url.lastPathComponent, normalizedURL: url) : nil
    }
    func resolveRoom(_ match: FlayerLivePlatformMatch, session: LiveHTTPSession) async throws -> LiveRoomInfo {
        LiveRoomInfo(platform: platform, roomID: match.roomID ?? "", pageURL: match.normalizedURL, title: "Quality fixture", status: status)
    }
    func fetchStreams(_ room: LiveRoomInfo, session: LiveHTTPSession) async throws -> [LiveStreamCandidate] {
        if let hook = willFetch { await hook() }
        lock.withLock { fetches += 1 }
        return renditions()
    }
}

/// Quality menu of non-live web videos: grouping by resolution and frame rate, labels, the
/// rendition each entry plays (hardware decoding first), the nearest-lower rule, the resolver's
/// non-live policy and the 网页视频默认清晰度 preference. Every fixture is local.
@Suite("Web video quality selection")
struct WebVideoQualityTests {
    private static let all = FlayerDecoderCapabilities(hardware: [.avc, .hevc, .vp9, .av1, .prores])
    private static let noAV1 = FlayerDecoderCapabilities(hardware: [.avc, .hevc, .vp9, .prores])
    private static let avcOnly = FlayerDecoderCapabilities(hardware: [.avc])

    static func rendition(_ id: String, height: Int?, fps: Double? = 30, codec: String? = "avc", bitrate: Double? = nil,
                          range: String? = nil, transport: LiveTransport = .http, expires: Date? = nil, width: Int? = nil,
                          audio: Bool = false, host: String = "cdn.example.com") -> LiveStreamCandidate {
        LiveStreamCandidate(id: "ytDLP.\(id).\(host)", variantID: "ytDLP.\(id)", label: id,
                            url: URL(string: "https://\(host)/\(id)?expire=1900000000&sig=FAKE_SIGNATURE")!,
                            audioURL: audio ? URL(string: "https://\(host)/audio-\(id)?expire=1900000000&sig=FAKE_SIGNATURE")! : nil,
                            codec: codec, transport: transport, lineID: host, expiresAt: expires,
                            height: height, framesPerSecond: fps, bitrate: bitrate, dynamicRange: range, width: width)
    }

    /// The shape of a YouTube page: several codecs per resolution, HLS next to direct
    /// renditions, 60 and 30 fps at 1080p, and an HLS master without a height.
    static let youtube: [LiveStreamCandidate] = [
        rendition("401", height: 2160, fps: 60, codec: "av1", bitrate: 20_000_000),
        rendition("315", height: 2160, fps: 60, codec: "vp9", bitrate: 18_000_000),
        rendition("400", height: 1440, fps: 60, codec: "av1", bitrate: 9_000_000),
        rendition("308", height: 1440, fps: 60, codec: "vp9", bitrate: 10_000_000),
        rendition("399", height: 1080, fps: 60, codec: "av1", bitrate: 4_000_000),
        rendition("303", height: 1080, fps: 59.94, codec: "vp9", bitrate: 5_000_000),
        rendition("299", height: 1080, fps: 60, codec: "avc", bitrate: 6_000_000),
        rendition("301", height: 1080, fps: 60, codec: "avc", bitrate: 5_500_000, transport: .hls),
        rendition("137", height: 1080, fps: 30, codec: "avc", bitrate: 3_000_000),
        rendition("302", height: 720, fps: 60, codec: "vp9", bitrate: 2_500_000),
        rendition("136", height: 720, fps: 29.97, codec: "avc", bitrate: 1_500_000),
        rendition("135", height: 480, fps: 30, codec: "avc", bitrate: 800_000),
        rendition("master", height: nil, fps: nil, codec: nil, transport: .hls),
    ]

    private func ranked(_ caps: FlayerDecoderCapabilities, _ candidates: [LiveStreamCandidate] = Self.youtube,
                        sdrOutput: Bool = true) throws -> [LiveStreamCandidate] {
        try LiveStreamSelector.rank(candidates, policy: .best, options: .init(decoders: caps, sdrOutput: sdrOutput))
    }

    private func entries(_ caps: FlayerDecoderCapabilities, _ candidates: [LiveStreamCandidate] = Self.youtube) throws -> [WebVideoQualityEntry] {
        WebVideoQualityCatalog.entries(try ranked(caps, candidates), options: .init(decoders: caps))
    }

    private func resolution(_ ranked: [LiveStreamCandidate], selected: LiveStreamCandidate? = nil) -> LiveRoomResolution {
        let platform = FlayerLivePlatformInfo(id: "generic", displayName: "example.com", brandColorHex: 0)
        let room = LiveRoomInfo(platform: platform, roomID: "", pageURL: URL(string: "https://www.example.com/watch?v=fixture")!,
                                title: "Fixture", status: .replay)
        return LiveRoomResolution(room: room, candidates: ranked, selected: selected ?? ranked[0], warnings: [], resolvedAt: Date(),
                                  timing: .init(roomSeconds: 0, streamSeconds: 0, probeSeconds: 0))
    }

    /// A coordinator whose playlist and library live in a temporary folder, never the user's.
    @MainActor private static func coordinator(_ folder: URL) -> PlaybackCoordinator {
        PlaybackCoordinator(configuration: .init(audioEnabled: false, persistHistory: false),
                            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
    }

    @Test func entriesGroupByResolutionAndFrameRateHighestFirst() throws {
        let list = try entries(Self.all)
        #expect(list.map(\.label) == ["2160p60", "1440p60", "1080p60", "1080p", "720p60", "720p", "480p"],
                "59.94 fps joins 60, 29.97 fps carries no suffix, and a rendition without a height has no entry")
        #expect(list.map(\.height) == [2160, 1440, 1080, 1080, 720, 720, 480])
        #expect(list.map(\.framesPerSecond) == [60, 60, 60, 0, 60, 0, 0])
        #expect(Set(list.map(\.id)).count == list.count)
        #expect(WebVideoQualityCatalog.frameRateClass(29.97) == 0 && WebVideoQualityCatalog.frameRateClass(30) == 0)
        #expect(WebVideoQualityCatalog.frameRateClass(50) == 50 && WebVideoQualityCatalog.frameRateClass(59.94) == 60)
        #expect(WebVideoQualityCatalog.frameRateClass(nil) == 0 && WebVideoQualityCatalog.frameRateClass(.nan) == 0)
        #expect(WebVideoQualityCatalog.entryID(of: Self.youtube.last!) == nil)
    }

    @Test func anEntryPlaysAHardwareDecodableRenditionWhenItHasOne() throws {
        func pick(_ caps: FlayerDecoderCapabilities, _ label: String) throws -> String? {
            try entries(caps).first { $0.label == label }.map { entry in entry.candidateID }
        }
        // Only H.264 in hardware: 1080p60 plays H.264, never AV1 or VP9 in software.
        #expect(try pick(Self.avcOnly, "1080p60") == "ytDLP.299.cdn.example.com")
        // No hardware rendition at 2160p60: the ranking's own order (bitrate) decides.
        #expect(try pick(Self.avcOnly, "2160p60") == "ytDLP.401.cdn.example.com")
        // No AV1 decoder: VP9 rather than the higher-bitrate AV1.
        #expect(try pick(Self.noAV1, "2160p60") == "ytDLP.315.cdn.example.com")
        #expect(try pick(Self.noAV1, "1440p60") == "ytDLP.308.cdn.example.com")
        // Every 1080p60 rendition decodes in hardware: the ranking order (bitrate) decides.
        #expect(try pick(Self.all, "1080p60") == "ytDLP.299.cdn.example.com")
        let entry = try #require(try entries(Self.avcOnly).first { $0.label == "1080p60" })
        #expect(entry.codec == "avc" && entry.bitrate == 6_000_000 && !entry.isHDR)

        // The ranking puts SDR first when HDR is tone mapped; hardware decoding still wins within an entry.
        let sdrSoftware = Self.rendition("sdr-av1", height: 2160, fps: 60, codec: "av1", bitrate: 20_000_000, range: "SDR")
        let hdrHardware = Self.rendition("hdr-vp9", height: 2160, fps: 60, codec: "vp9", bitrate: 18_000_000, range: "HDR10")
        let order = try ranked(Self.noAV1, [hdrHardware, sdrSoftware])
        #expect(order.first?.id == sdrSoftware.id)
        let hdr = try #require(WebVideoQualityCatalog.entries(order, options: .init(decoders: Self.noAV1)).first)
        #expect(hdr.candidateID == hdrHardware.id && hdr.isHDR)
        // Ranked with one Mac's decoders but grouped for another (hardware decoding turned off since): the current options decide.
        let grouped = WebVideoQualityCatalog.entries(try ranked(Self.all), options: .init(decoders: Self.avcOnly))
        #expect(grouped.first { $0.label == "1080p60" }?.codec == "avc")
    }

    @Test func aResolutionPlaysTheSameOneOrTheNearestLower() throws {
        let list = try entries(Self.all)
        func label(_ choice: WebVideoQualityChoice) -> String? { WebVideoQualityCatalog.entry(for: choice, in: list)?.label }
        #expect(label(.automatic) == nil, "Automatic names no entry: the resolver's own choice plays")
        #expect(label(.resolution(height: 1080, framesPerSecond: 0)) == "1080p")
        #expect(label(.resolution(height: 1080, framesPerSecond: 60)) == "1080p60")
        #expect(label(.resolution(height: 1080, framesPerSecond: nil)) == "1080p60", "Without a frame rate the highest at that resolution")
        #expect(label(.resolution(height: 1200, framesPerSecond: nil)) == "1080p60", "1200 is not offered: the nearest lower")
        #expect(label(.resolution(height: 1440, framesPerSecond: 0)) == "1440p60", "The resolution matters before the frame rate")
        #expect(label(.resolution(height: 900, framesPerSecond: 50)) == "720p60")
        #expect(label(.resolution(height: 4320, framesPerSecond: nil)) == "2160p60")
        #expect(label(.resolution(height: 360, framesPerSecond: nil)) == "480p", "Nothing lower: the lowest offered")
        #expect(WebVideoQualityCatalog.entry(for: .resolution(height: 720, framesPerSecond: nil), in: []) == nil)
        #expect(WebVideoQualityCatalog.defaultChoice(maximumHeight: nil) == .automatic)
        #expect(WebVideoQualityCatalog.defaultChoice(maximumHeight: 1080) == .resolution(height: 1080, framesPerSecond: nil))
    }

    @Test func aChoicePlaysItsEntrysRenditionAndAutomaticTheResolversChoice() throws {
        let options = LiveRankingOptions(decoders: Self.noAV1)
        let order = try ranked(Self.noAV1)
        // The resolver probed and settled on something other than the first ranked rendition.
        let probed = try #require(order.first { $0.id == "ytDLP.308.cdn.example.com" })
        let result = resolution(order, selected: probed)
        #expect(WebVideoQualityCatalog.candidate(for: .automatic, in: result, options: options).id == probed.id)
        #expect(WebVideoQualityCatalog.candidate(for: .resolution(height: 720, framesPerSecond: 0), in: result, options: options).id
                == "ytDLP.136.cdn.example.com")
        #expect(WebVideoQualityCatalog.candidate(for: .resolution(height: 2160, framesPerSecond: 60), in: result, options: options).id
                == "ytDLP.315.cdn.example.com")
        // Renditions without heights only: no entry applies, the resolver's choice plays.
        let master = Self.rendition("master", height: nil, fps: nil, codec: nil, transport: .hls)
        #expect(WebVideoQualityCatalog.candidate(for: .resolution(height: 720, framesPerSecond: nil), in: resolution([master]), options: options).id
                == master.id)
    }

    @MainActor @Test func theMenuStateNamesTheChoiceAndWhatPlays() throws {
        let options = LiveRankingOptions(decoders: Self.all)
        let order = try ranked(Self.all)
        let state = PlaybackWebQuality()
        #expect(!state.isAvailable && state.selectedEntryID == nil && state.playingLabel == nil)
        let playing = try #require(order.first { $0.id == "ytDLP.137.cdn.example.com" })
        state.publish(resolution(order), choice: .resolution(height: 1080, framesPerSecond: 0), playing: playing, options: options)
        #expect(state.isAvailable && state.entries.count == 7)
        #expect(state.selectedEntryID == "1080p" && state.playingEntryID == "1080p" && state.playingLabel == "1080p")
        state.publish(resolution(order), choice: .automatic, playing: Self.youtube.last!, options: options)
        #expect(state.selectedEntryID == nil && state.playingEntryID == nil, "A rendition without a height plays under automatic")
        // One quality only: nothing to choose, the picker stays hidden.
        let single = [Self.rendition("a", height: 720, codec: "avc"), Self.rendition("b", height: 720, codec: "vp9")]
        state.publish(resolution(single), choice: .automatic, playing: single[0], options: options)
        #expect(state.entries.count == 1 && !state.isAvailable)
        state.reset()
        #expect(state.entries.isEmpty && state.choice == .automatic && state.playingEntryID == nil && !state.isSwitching)
    }

    /// A web video lists every rendition whatever the live quality cap; a live room keeps the cap.
    @Test func theLiveCapAppliesToLiveRoomsOnly() async throws {
        let renditions: @Sendable () -> [LiveStreamCandidate] = { Self.youtube }
        let video = QualityFixtureAdapter(host: "video.example.com", renditions: renditions)
        let room = QualityFixtureAdapter(host: "live.example.com", status: .live, renditions: renditions)
        let resolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [video, room]), session: LiveHTTPSession())
        let options = LiveRankingOptions(decoders: Self.all)
        let vod = try await resolver.resolve(url: URL(string: "https://video.example.com/watch/1")!, policy: .maximumHeight(720),
                                             options: options, nonLivePolicy: .best)
        #expect(vod.candidates.count == Self.youtube.count && vod.selected.height == 2160)
        #expect(WebVideoQualityCatalog.entries(vod.candidates, options: options).first?.label == "2160p60")
        let capped = try await resolver.resolve(url: URL(string: "https://video.example.com/watch/1")!, policy: .maximumHeight(720), options: options)
        #expect(capped.candidates.allSatisfy { ($0.height ?? 0) <= 720 }, "Without a non-live policy the cap still applies")
        let live = try await resolver.resolve(url: URL(string: "https://live.example.com/room/1")!, policy: .maximumHeight(720),
                                              options: options, nonLivePolicy: .best)
        #expect(live.room.isLive == true && live.candidates.allSatisfy { ($0.height ?? 0) <= 720 } && live.selected.height == 720)
        #expect(video.fetchCount == 2 && room.fetchCount == 1)
    }

    @Test func theDefaultQualityPreferenceDecodesAndMapsToAChoice() throws {
        #expect(FlayerPreferences().webVideoQuality == "best" && FlayerPreferences().webVideoQualityChoice == .automatic)
        // Before the setting existed the live cap applied to web videos too; a file from then keeps that cap.
        let older = try JSONDecoder().decode(FlayerPreferences.self, from: Data(#"{"livePolicy": "720"}"#.utf8))
        #expect(older.webVideoQuality == "720", "A settings file from before the setting keeps its live cap for web videos")
        #expect(older.webVideoQualityChoice == .resolution(height: 720, framesPerSecond: nil))
        func migrated(_ json: String) throws -> String { try JSONDecoder().decode(FlayerPreferences.self, from: Data(json.utf8)).webVideoQuality }
        #expect(try migrated(#"{"livePolicy": "best"}"#) == "best", "An uncapped file from before the setting starts at the highest")
        #expect(try migrated("{}") == "best")
        #expect(try migrated(#"{"livePolicy": "dataSaver"}"#) == "480", "省流量 maps to the lowest offered default")
        #expect(try migrated(#"{"livePolicy": "1080"}"#) == "1080")
        #expect(try migrated(#"{"livePolicy": "720", "webVideoQuality": "best"}"#) == "best", "A saved choice is never migrated")
        var preferences = FlayerPreferences()
        preferences.webVideoQuality = "1080"
        let decoded = try JSONDecoder().decode(FlayerPreferences.self, from: JSONEncoder().encode(preferences))
        #expect(decoded.webVideoQuality == "1080" && decoded.webVideoQualityChoice == .resolution(height: 1080, framesPerSecond: nil))
        preferences.webVideoQuality = "nonsense"
        #expect(preferences.webVideoQualityChoice == .automatic)
    }

    /// The settings store hands the default to the coordinator at launch and when it changes
    /// (`FlayerPreferencesStore.applyWebVideoQuality`). That a change forgets a quality picked
    /// earlier in the run is checked by the real-mpv suite.
    @MainActor @Test func theDefaultReachesTheCoordinator() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-web-quality-default-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let c = Self.coordinator(folder)
        #expect(c.configuration.webVideoQuality == .automatic && !c.webQuality.isAvailable)
        c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
        #expect(c.configuration.webVideoQuality == .resolution(height: 720, framesPerSecond: nil))

        var launch = FlayerPreferences()
        launch.webVideoQuality = "1440"
        FlayerPreferencesStore.applyWebVideoQuality(launch, old: nil, to: c)
        #expect(c.configuration.webVideoQuality == .resolution(height: 1440, framesPerSecond: nil), "Applied at launch")
        var changed = launch
        changed.webVideoQuality = "1080"
        FlayerPreferencesStore.applyWebVideoQuality(changed, old: launch, to: c)
        #expect(c.configuration.webVideoQuality == .resolution(height: 1080, framesPerSecond: nil), "Applied when changed")
        changed.webVideoQuality = "best"
        FlayerPreferencesStore.applyWebVideoQuality(changed, old: launch, to: c)
        #expect(c.configuration.webVideoQuality == .automatic)
    }

    /// Portrait pictures are classed by their width and pictures wider than 16:9 by the height a
    /// 16:9 picture of their width has, so labels, the default and a remembered choice name the
    /// classes the Settings picker offers.
    @MainActor @Test func aQualityClassFollowsThePictureShape() throws {
        #expect(WebVideoQualityCatalog.qualityClass(width: 1920, height: 1080) == 1080)
        #expect(WebVideoQualityCatalog.qualityClass(width: 1440, height: 1080) == 1080, "4:3 keeps its height")
        #expect(WebVideoQualityCatalog.qualityClass(width: 1080, height: 1080) == 1080)
        #expect(WebVideoQualityCatalog.qualityClass(width: nil, height: 1920) == 1920, "Without a width the height is the class")
        #expect(WebVideoQualityCatalog.qualityClass(width: 1080, height: nil) == nil)
        #expect(WebVideoQualityCatalog.qualityClass(width: 1080, height: 1920) == 1080, "A vertical Short is 1080p")
        #expect(WebVideoQualityCatalog.qualityClass(width: 1920, height: 804) == 1080, "A 2.39:1 film is labelled by its width")
        #expect(WebVideoQualityCatalog.qualityClass(width: 1916, height: 798) == 1080, "Snapped to the class it is close to")
        #expect(WebVideoQualityCatalog.qualityClass(width: 5120, height: 2160) == 2880, "Far from every class: the 16:9 equivalent")

        let options = LiveRankingOptions(decoders: Self.all)
        let vertical = [Self.rendition("v1920", height: 1920, width: 1080), Self.rendition("v1280", height: 1280, width: 720),
                        Self.rendition("v854", height: 854, width: 480)]
        let portrait = WebVideoQualityCatalog.entries(try ranked(Self.all, vertical), options: options)
        #expect(portrait.map(\.label) == ["1080p", "720p", "480p"])
        let defaultChoice = WebVideoQualityCatalog.defaultChoice(maximumHeight: 1080)
        #expect(WebVideoQualityCatalog.candidate(for: defaultChoice, in: resolution(try ranked(Self.all, vertical)), options: options).id
                == "ytDLP.v1920.cdn.example.com", "A 1080p default plays the 1080×1920 rendition, not the 480×854 one")
        let film = [Self.rendition("f2160", height: 1608, width: 3840), Self.rendition("f1440", height: 1072, width: 2560),
                    Self.rendition("f1080", height: 804, width: 1920)]
        #expect(WebVideoQualityCatalog.entries(try ranked(Self.all, film), options: options).map(\.label) == ["2160p", "1440p", "1080p"])
        #expect(WebVideoQualityCatalog.candidate(for: defaultChoice, in: resolution(try ranked(Self.all, film)), options: options).id
                == "ytDLP.f1080.cdn.example.com", "A 1080p default plays the 1920×804 rendition, not the 1440p-class one")
        let menu = PlaybackWebQuality()
        menu.publish(resolution(film), choice: defaultChoice, playing: film[2], options: options)
        #expect(menu.playingEntryID == "1080p" && menu.selectedEntryID == "1080p")
    }

    /// YouTube's HLS manifests carry their lease in the path; a separate audio track's lease counts too.
    @Test func pathLeasesAndSeparateAudioLeasesSetTheExpiry() async throws {
        let manifest = URL(string: "https://manifest.example.com/api/manifest/hls_playlist/expire/1900000000/itag/628/sig/FAKE_SIGNATURE/index.m3u8")!
        #expect(LiveNativeUtilities.expiry(manifest) == Date(timeIntervalSince1970: 1_900_000_000))
        #expect(LiveNativeUtilities.expiry(URL(string: "https://cdn.example.com/a/EXPIRES/1900000000000/b.m3u8")!)
                == Date(timeIntervalSince1970: 1_900_000_000), "Milliseconds and either spelling")
        #expect(LiveNativeUtilities.expiry(URL(string: "https://cdn.example.com/expire/soon/index.m3u8")!) == nil)
        #expect(LiveNativeUtilities.expiry(URL(string: "https://cdn.example.com/expire/1/index.m3u8")!) == nil, "Not an epoch")
        #expect(LiveNativeUtilities.expiry(URL(string: "https://cdn.example.com/video/expire")!) == nil)
        #expect(LiveNativeUtilities.expiry(URL(string: "https://cdn.example.com/v.mp4?expire=1800000000")!) == Date(timeIntervalSince1970: 1_800_000_000))

        let headers = ["User-Agent": "Fixture/1.0"]
        func format(_ id: String, url: String, vcodec: String, acodec: String, width: Int? = nil, height: Int? = nil,
                    protocolName: String = "https", tbr: Double) -> [String: Any] {
            var format: [String: Any] = ["format_id": id, "url": url, "vcodec": vcodec, "acodec": acodec, "protocol": protocolName, "tbr": tbr]
            if let width { format["width"] = width }
            if let height { format["height"] = height; format["fps"] = 60 }
            if vcodec == "none" { format["abr"] = tbr }
            return format
        }
        let formats: [[String: Any]] = [
            format("251", url: "https://rr1---sn-fixture.example.com/videoplayback?expire=1800000000&itag=251&sig=FAKE_SIGNATURE",
                   vcodec: "none", acodec: "opus", tbr: 135),
            format("18", url: "https://rr1---sn-fixture.example.com/videoplayback?expire=1900000000&itag=18&sig=FAKE_SIGNATURE",
                   vcodec: "avc1.42001E", acodec: "mp4a.40.2", width: 640, height: 360, tbr: 520),
            format("628", url: manifest.absoluteString, vcodec: "vp09.00.51.08", acodec: "none", width: 3840, height: 2160,
                   protocolName: "m3u8_native", tbr: 28_000),
        ]
        let payload = try JSONSerialization.data(withJSONObject: ["id": "FAKEVIDEO01", "title": "Fixture VOD", "is_live": false,
                                                                  "http_headers": headers, "formats": formats])
        let room = LiveRoomInfo(platform: FlayerLivePlatformInfo(id: "generic", displayName: "example.com", brandColorHex: 0),
                                roomID: "", pageURL: URL(string: "https://video.example.com/watch/1")!, title: "")
        let result = try await NativeLiveResolver.helperResolution(room: room, capabilities: .init(ytDLP: URL(fileURLWithPath: "/fixture/bin/yt-dlp")),
                                                                   runner: FixedHelperRunner(payload), options: .init(decoders: Self.all))
        let hls = try #require(result.candidates.first { $0.variantID == "ytDLP.628" })
        #expect(hls.audioURL != nil && hls.width == 3840 && hls.height == 2160)
        #expect(hls.expiresAt == Date(timeIntervalSince1970: 1_800_000_000), "The audio track's earlier lease ends the rendition's")
        let muxed = try #require(result.candidates.first { $0.variantID == "ytDLP.18" })
        #expect(muxed.audioURL == nil && muxed.width == 640 && muxed.expiresAt == Date(timeIntervalSince1970: 1_900_000_000))
    }

    /// A switch resolves the page again when the address expires within a minute, or when it reports
    /// no expiry and the page was resolved hours ago.
    @Test func aSwitchResolvesAgainBeforeAnAddressRunsOut() {
        let now = Date()
        let soon = Self.rendition("soon", height: 720, expires: now.addingTimeInterval(30))
        let later = Self.rendition("later", height: 720, expires: now.addingTimeInterval(3600))
        let unleased = Self.rendition("unleased", height: 720)
        #expect(PlaybackCoordinator.needsFreshAddress(soon, resolvedAt: now, now: now))
        #expect(!PlaybackCoordinator.needsFreshAddress(later, resolvedAt: now.addingTimeInterval(-5 * 3600), now: now),
                "A reported expiry decides however old the resolution is")
        #expect(!PlaybackCoordinator.needsFreshAddress(unleased, resolvedAt: now.addingTimeInterval(-600), now: now))
        #expect(PlaybackCoordinator.needsFreshAddress(unleased, resolvedAt: now.addingTimeInterval(-3 * 3600), now: now))
    }

    /// After a page is resolved again, the stream to fall back to is the previous rendition's fresh address.
    @Test func theFallbackComesFromTheFreshResolution() throws {
        let options = LiveRankingOptions(decoders: Self.all)
        let old = resolution(try ranked(Self.all, [Self.rendition("299", height: 1080, fps: 60, host: "rr1.example.com"),
                                                  Self.rendition("136", height: 720, host: "rr1.example.com")]))
        let fresh = resolution(try ranked(Self.all, [Self.rendition("299", height: 1080, fps: 60, host: "rr7.example.com"),
                                                    Self.rendition("136", height: 720, host: "rr7.example.com"),
                                                    Self.rendition("137", height: 1080, fps: 30, host: "rr7.example.com")]))
        let previous = try #require(old.candidates.first { $0.variantID == "ytDLP.136" })
        let counterpart = WebVideoQualityCatalog.counterpart(of: previous, in: fresh, options: options)
        #expect(counterpart.id == "ytDLP.136.rr7.example.com" && counterpart.url.host == "rr7.example.com",
                "The same format on the host the fresh resolution names")
        // The format is gone: what its entry plays now.
        let gone = Self.rendition("298", height: 720, host: "rr1.example.com")
        #expect(WebVideoQualityCatalog.counterpart(of: gone, in: fresh, options: options).id == "ytDLP.136.rr7.example.com")
        let unknown = Self.rendition("unknown", height: nil, host: "rr1.example.com")
        #expect(WebVideoQualityCatalog.counterpart(of: unknown, in: fresh, options: options).id == fresh.selected.id)
    }

    /// Extractor metadata is untrusted: a crafted page (an HLS master with
    /// `RESOLUTION=9223372036854775807x1,FRAME-RATE=1e300`, or JSON-LD with a huge width) reaches the
    /// catalog through yt-dlp unchanged. A size or frame rate no picture has counts as unreported; the
    /// quality arithmetic never traps, so opening such a page cannot crash the player.
    @MainActor @Test func implausibleSizesAndFrameRatesCountAsUnreported() async throws {
        #expect(WebVideoQualityCatalog.qualityClass(width: Int.max, height: 1) == 1, "An implausible width is unreported")
        #expect(WebVideoQualityCatalog.qualityClass(width: 700_000_000_000_000_000, height: 1) == 1)
        #expect(WebVideoQualityCatalog.qualityClass(width: 1920, height: Int.max) == nil, "An implausible height gives no class")
        #expect(WebVideoQualityCatalog.qualityClass(width: Int.max, height: Int.max) == nil)
        #expect(WebVideoQualityCatalog.frameRateClass(1e300) == 0 && WebVideoQualityCatalog.frameRateClass(.greatestFiniteMagnitude) == 0)
        #expect(WebVideoQualityCatalog.frameRateClass(-60) == 0 && WebVideoQualityCatalog.frameRateClass(-.infinity) == 0)

        func format(_ id: String, width: Any, height: Any, fps: Any) -> [String: Any] {
            ["format_id": id, "url": "https://cdn.example.com/\(id).m3u8?expire=1900000000&sig=FAKE_SIGNATURE", "protocol": "m3u8_native",
             "vcodec": "avc1.64001F", "acodec": "mp4a.40.2", "width": width, "height": height, "fps": fps, "tbr": 1_000]
        }
        let formats = [format("huge", width: NSNumber(value: Int.max), height: 1, fps: 30),
                       format("wide", width: NSNumber(value: 700_000_000_000_000_000 as Int), height: 1, fps: 30),
                       format("fast", width: 1280, height: 720, fps: 1e300),
                       format("plain", width: 640, height: 360, fps: 30)]
        let payload = try JSONSerialization.data(withJSONObject: ["id": "FAKEVIDEO02", "title": "Crafted", "is_live": false, "formats": formats])
        let room = LiveRoomInfo(platform: FlayerLivePlatformInfo(id: "generic", displayName: "example.com", brandColorHex: 0),
                                roomID: "", pageURL: URL(string: "https://crafted.example.com/watch/1")!, title: "")
        let options = LiveRankingOptions(decoders: Self.all)
        let resolved = try await NativeLiveResolver.helperResolution(room: room, capabilities: .init(ytDLP: URL(fileURLWithPath: "/fixture/bin/yt-dlp")),
                                                                     runner: FixedHelperRunner(payload), options: options)
        #expect(resolved.candidates.contains { $0.width == Int.max }, "The crafted width reaches the catalog")
        let result = resolution(resolved.candidates)
        let entries = WebVideoQualityCatalog.entries(result.candidates, options: options)
        #expect(entries.map(\.label) == ["720p", "360p", "1p"], "\(entries.map(\.label))")
        for choice in [WebVideoQualityChoice.automatic, .resolution(height: 720, framesPerSecond: nil), .resolution(height: 1, framesPerSecond: 0)] {
            _ = WebVideoQualityCatalog.candidate(for: choice, in: result, options: options)
            _ = WebVideoQualityCatalog.systemCandidate(for: choice, in: result, options: options)
        }
        let menu = PlaybackWebQuality()
        menu.publish(result, choice: .resolution(height: 720, framesPerSecond: nil), playing: result.candidates[0], options: options)
        #expect(menu.isAvailable && menu.selectedEntryID == "720p")
    }

    /// Classes follow the sites' rungs for every shape: the smallest standard class whose 16:9 frame
    /// (9:16 for a portrait picture) holds the picture, so an ultrawide 3440×1440 video is 2160p and a
    /// 19.5:9 phone video's 1080p rung (886×1920) is 1080p, never "1935p" or "886p".
    @MainActor @Test func ultrawideAndTallPicturesTakeTheSitesClasses() throws {
        #expect(WebVideoQualityCatalog.qualityClass(width: 3440, height: 1440) == 2160, "Ultrawide gameplay is in the 2160p rung")
        #expect(WebVideoQualityCatalog.qualityClass(width: 2560, height: 1080) == 1440)
        #expect(WebVideoQualityCatalog.qualityClass(width: 886, height: 1920) == 1080, "A 19.5:9 phone video's 1080p rung")
        #expect(WebVideoQualityCatalog.qualityClass(width: 590, height: 1280) == 720)
        #expect(WebVideoQualityCatalog.qualityClass(width: 1920, height: 886) == 1080, "Portrait and landscape of one shape share a class")
        #expect(WebVideoQualityCatalog.qualityClass(width: 854, height: 480) == 480, "A picture a fraction of a pixel wider than 16:9 keeps its height")
        #expect(WebVideoQualityCatalog.qualityClass(width: 1024, height: 576) == 576, "Up to 16:9 the height is the class, standard or not")

        let options = LiveRankingOptions(decoders: Self.all)
        let phone = [Self.rendition("p1920", height: 1920, width: 886), Self.rendition("p1280", height: 1280, width: 590),
                     Self.rendition("p854", height: 854, width: 394)]
        #expect(WebVideoQualityCatalog.entries(try ranked(Self.all, phone), options: options).map(\.label) == ["1080p", "720p", "480p"])
        #expect(WebVideoQualityCatalog.candidate(for: WebVideoQualityCatalog.defaultChoice(maximumHeight: 1080), in: resolution(try ranked(Self.all, phone)),
                                                 options: options).id == "ytDLP.p1920.cdn.example.com", "A 1080p default plays the 886×1920 rung")
        let ultrawide = [Self.rendition("u1440", height: 1440, width: 3440), Self.rendition("u1072", height: 1072, width: 2560)]
        #expect(WebVideoQualityCatalog.entries(try ranked(Self.all, ultrawide), options: options).map(\.label) == ["2160p", "1440p"])
        #expect(WebVideoQualityCatalog.candidate(for: WebVideoQualityCatalog.defaultChoice(maximumHeight: 2160), in: resolution(try ranked(Self.all, ultrawide)),
                                                 options: options).id == "ytDLP.u1440.cdn.example.com", "A 2160p default plays the 3440×1440 rendition")
    }

    /// The settings store itself hands 网页视频默认清晰度 to the coordinator: when it attaches at
    /// launch, and when the value changes in Settings, which also forgets a quality picked in this
    /// run. The store works on a temporary file, never the user's preferences.
    @MainActor @Test func theSettingsStoreHandsTheDefaultOver() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-web-quality-store-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("preferences.json")
        try Data(#"{"webVideoQuality": "1440"}"#.utf8).write(to: file)
        let store = FlayerPreferencesStore(fileURL: file)
        #expect(store.value.webVideoQuality == "1440")
        let c = Self.coordinator(folder)
        let session = FlayerSession(controller: c)
        store.attach(to: session)
        #expect(c.configuration.webVideoQuality == .resolution(height: 1440, framesPerSecond: nil), "Applied at launch")

        c.webQualityChoice = .resolution(height: 480, framesPerSecond: 0)
        store.value.danmakuOpacity = store.value.danmakuOpacity == 0.5 ? 0.6 : 0.5
        #expect(c.webQualityChoice == .resolution(height: 480, framesPerSecond: 0), "Another setting keeps the quality picked in this run")
        store.value.webVideoQuality = "1080"
        #expect(c.configuration.webVideoQuality == .resolution(height: 1080, framesPerSecond: nil), "Applied when changed in Settings")
        #expect(c.webQualityChoice == nil, "Changing the default forgets the quality picked in this run")
        let saved = try JSONDecoder().decode(FlayerPreferences.self, from: Data(contentsOf: file))
        #expect(saved.webVideoQuality == "1080", "Saved to the store's own file")
    }

    /// The note under 网页视频默认清晰度 sends the user to the Inspector tab by the title it shows.
    @MainActor @Test func theSettingsNoteNamesTheInspectorTabByItsTitle() {
        let note = LiveSettingsPane.webVideoQualityNote
        #expect(note.contains("“\(FlayerInspectorTab.video.title)”"), "\(note)")
    }

    /// The system engine plays one URL: it gets a rendition of the chosen quality that carries its own
    /// audio, and none when every rendition of that quality has separate audio.
    @Test func theSystemEngineGetsARenditionWithItsOwnAudio() throws {
        let options = LiveRankingOptions(decoders: Self.avcOnly)
        let renditions = [
            Self.rendition("299", height: 1080, fps: 60, codec: "avc", bitrate: 6_000_000, audio: true),
            Self.rendition("hls96", height: 1080, fps: 60, codec: "avc", bitrate: 5_000_000, transport: .hls),
            Self.rendition("136", height: 720, codec: "avc", bitrate: 1_500_000, audio: true),
            Self.rendition("vp9-480", height: 480, codec: "vp9", bitrate: 900_000),
            Self.rendition("18", height: 360, codec: "avc", bitrate: 500_000),
        ]
        let result = resolution(try ranked(Self.avcOnly, renditions))
        func system(_ choice: WebVideoQualityChoice) -> String? { WebVideoQualityCatalog.systemCandidate(for: choice, in: result, options: options)?.id }
        #expect(WebVideoQualityCatalog.candidate(for: .resolution(height: 1080, framesPerSecond: 60), in: result, options: options).id
                == "ytDLP.299.cdn.example.com", "mpv plays the DASH rendition")
        #expect(system(.resolution(height: 1080, framesPerSecond: 60)) == "ytDLP.hls96.cdn.example.com", "The muxed HLS rendition of the same quality")
        #expect(system(.resolution(height: 720, framesPerSecond: nil)) == nil, "720p has separate audio only")
        #expect(system(.resolution(height: 480, framesPerSecond: nil)) == nil, "VP9 without a hardware decoder")
        #expect(system(.resolution(height: 360, framesPerSecond: nil)) == "ytDLP.18.cdn.example.com")
        #expect(system(.automatic) == "ytDLP.hls96.cdn.example.com", "Automatic: the resolver's choice, or its quality with its own audio")
    }

    /// An open on the system engine takes the chosen quality's rendition with its own audio, else the
    /// nearest lower quality that has one (then the nearest higher), and nothing when no rendition has one.
    @Test func anOpenOnTheSystemEngineTakesTheNearestQualityWithItsOwnAudio() throws {
        let options = LiveRankingOptions(decoders: Self.avcOnly)
        let renditions = [
            Self.rendition("299", height: 1080, fps: 60, codec: "avc", bitrate: 6_000_000, audio: true),
            Self.rendition("hls96", height: 1080, fps: 60, codec: "avc", bitrate: 5_000_000, transport: .hls),
            Self.rendition("136", height: 720, codec: "avc", bitrate: 1_500_000, audio: true),
            Self.rendition("vp9-480", height: 480, codec: "vp9", bitrate: 900_000),
            Self.rendition("18", height: 360, codec: "avc", bitrate: 500_000),
        ]
        let result = resolution(try ranked(Self.avcOnly, renditions))
        func open(_ choice: WebVideoQualityChoice) -> String? { WebVideoQualityCatalog.systemOpenCandidate(for: choice, in: result, options: options)?.id }
        #expect(open(.resolution(height: 1080, framesPerSecond: 60)) == "ytDLP.hls96.cdn.example.com", "The chosen quality has one")
        #expect(open(.automatic) == "ytDLP.hls96.cdn.example.com")
        #expect(open(.resolution(height: 720, framesPerSecond: nil)) == "ytDLP.18.cdn.example.com", "720p and 480p have none: the nearest lower that has one")
        #expect(open(.resolution(height: 480, framesPerSecond: nil)) == "ytDLP.18.cdn.example.com")
        #expect(open(.resolution(height: 240, framesPerSecond: nil)) == "ytDLP.18.cdn.example.com")
        let onlyHigher = resolution(try ranked(Self.avcOnly, [renditions[1], renditions[2]]))
        #expect(WebVideoQualityCatalog.systemOpenCandidate(for: .resolution(height: 720, framesPerSecond: nil), in: onlyHigher, options: options)?.id
                == "ytDLP.hls96.cdn.example.com", "Nothing lower has one: the nearest higher")
        let separateOnly = resolution(try ranked(Self.avcOnly, [renditions[0], renditions[2]]))
        #expect(WebVideoQualityCatalog.systemOpenCandidate(for: .automatic, in: separateOnly, options: options) == nil)
    }
}

/// Answers every helper run with one yt-dlp payload.
private struct FixedHelperRunner: LiveToolRunning {
    let payload: Data
    init(_ payload: Data) { self.payload = payload }
    func run(executable: URL, arguments: [String], timeout: TimeInterval, privateDirectory: URL?) async throws -> LiveToolOutput {
        LiveToolOutput(stdout: payload, exitCode: 0)
    }
}
