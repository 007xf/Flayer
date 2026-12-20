import CryptoKit
import Foundation
import Testing
@testable import Flayer

@Suite("VOD player feature backend: authorized fixtures only", .serialized)
@MainActor struct VodPlayerFeatureTests {
    private let origin = URL(string: "https://fixture.invalid")!
    private func url(_ episode: Int, title: String = "series") -> URL {
        VodURLCodec.encode(.init(titleKey: title, episodeNumber: episode, displayName: "Media"))!
    }
    private static let manifest = """
    #EXTM3U
    #EXT-X-VERSION:6
    #EXT-X-PLAYLIST-TYPE:VOD
    #EXT-X-TARGETDURATION:1
    #EXT-X-INDEPENDENT-SEGMENTS
    #EXT-X-MEDIA-SEQUENCE:41
    #EXT-X-DISCONTINUITY-SEQUENCE:7
    #EXTINF:1,
    a.ts
    #EXT-X-CUE-OUT:DURATION=1
    #EXT-X-DISCONTINUITY
    #EXTINF:1,
    middle.ts
    #EXT-X-CUE-IN
    #EXT-X-DISCONTINUITY
    #EXTINF:1,
    b.ts
    #EXT-X-ENDLIST
    """
    private func editor(_ text: String, cues: Bool = true, paths: Set<String> = []) throws -> VodHLSRendition {
        VodHLSEditor.render(Data(text.utf8), finalURL: origin.appendingPathComponent("index.m3u8"),
                            rules: try .init(authorizedOrigin: origin, honorTimedCuePairs: cues, exactAdSegmentPaths: paths))
    }
    @Test func markedMidrollKeepsEveryProgrammeSegmentAndSequenceNumbers() throws {
        let result = try editor(Self.manifest)
        #expect(result.skippedSegments == 1)
        #expect(result.parts.map(\.firstSequence) == [41,43])
        #expect(result.parts.map(\.sourceStart) == [0,2])
        let text = result.parts.map { String(decoding: $0.playlist, as: UTF8.self) }
        #expect(text[0].contains("#EXT-X-DISCONTINUITY-SEQUENCE:7") && text[1].contains("#EXT-X-DISCONTINUITY-SEQUENCE:9"))
        #expect(text[0].contains("https://fixture.invalid/a.ts") && text[1].contains("https://fixture.invalid/b.ts"))
        #expect(!text.joined().contains("middle.ts"))
        #expect(result.playerTime(for: 1.4) == 1 && result.sourceTime(for: 1) == 2)
        #expect(result.playerTime(for: 2.5) == 1.5 && result.sourceTime(for: 1.5) == 2.5)
    }
    @Test func ordinaryCutsHostNamesAndDurationsAreNeverAdEvidence() throws {
        let clean = Self.manifest.replacingOccurrences(of: "#EXT-X-CUE-OUT:DURATION=1\n", with: "").replacingOccurrences(of:"#EXT-X-CUE-IN\n", with:"")
        #expect(try editor(clean).disposition == .unchanged)
        #expect(try editor(clean.replacingOccurrences(of:"middle.ts", with:"advert-promo.ts")).skippedSegments == 0)
        #expect(try editor(clean, paths:["/middle.ts"]).skippedSegments == 1)
        #expect(try editor(clean.replacingOccurrences(of:"middle.ts", with:"middle.ts?program=1"), paths:["/middle.ts"]).skippedSegments == 0)
        #expect(try editor(Self.manifest,cues:false).skippedSegments == 0)
        #expect(try editor(clean,paths:["/a.ts","/middle.ts","/b.ts"]).disposition == .noProgramme)
    }
    @Test func unsupportedOrAmbiguousHLSAlwaysUsesUnmodifiedOriginal() throws {
        for tag in ["#EXT-X-KEY:METHOD=AES-128,URI=\"k\"","#EXT-X-MAP:URI=\"map.mp4\"","#EXT-X-BYTERANGE:25",
                    "#EXT-X-PROGRAM-DATE-TIME:2026-01-01T00:00:00Z","#EXT-X-GAP","#EXT-X-DATERANGE:ID=\"x\"",
                    "#EXT-X-STREAM-INF:BANDWIDTH=100","#EXT-X-PART:DURATION=1,URI=\"part.ts\""] {
            let r = try editor(Self.manifest.replacingOccurrences(of:"#EXTINF:1,\na.ts", with:tag+"\n#EXTINF:1,\na.ts"))
            #expect(r.disposition == .unsupported && r.parts.isEmpty && r.skippedSegments == 0)
        }
        for v in [Self.manifest.replacingOccurrences(of:"DURATION=1",with:"DURATION=3"),
                  Self.manifest.replacingOccurrences(of:"#EXT-X-CUE-IN\n",with:""),
                  Self.manifest.replacingOccurrences(of:"#EXT-X-CUE-OUT:DURATION=1\n",with:""),
                  Self.manifest.replacingOccurrences(of:"#EXT-X-ENDLIST",with:""),
                  Self.manifest.replacingOccurrences(of:"a.ts",with:"file:///tmp/file.ts"),
                  Self.manifest.replacingOccurrences(of:"a.ts",with:"https://else.invalid/a.ts"),
                  Self.manifest.replacingOccurrences(of:"a.ts",with:"https://u:p@fixture.invalid/a.ts"),
                  Self.manifest.replacingOccurrences(of:"41",with:"9223372036854775807"),
                  Self.manifest.replacingOccurrences(of:"a.ts",with:"00.m3u8")] {
            #expect(try editor(v).parts.isEmpty)
        }
        #expect(try editor(Self.manifest.replacingOccurrences(of:"#EXT-X-INDEPENDENT-SEGMENTS\n",with:"")
            .replacingOccurrences(of:"#EXT-X-DISCONTINUITY\n",with:"")).disposition == .ambiguous)
    }
    @Test func profileRoundtripMultipleEpisodesAndPersistence() throws {
        let scratch = try ArtworkTestSupport.scratchFolder("vod-profiles")
        defer { try? FileManager.default.removeItem(at:scratch) }
        let database = scratch.appendingPathComponent("profiles.sqlite")
        let all = VodPlaybackProfiles(databaseURL:database, enabled:{ _ in true })
        let one = try #require(VodURLCodec.decode(url(1))), two = try #require(VodURLCodec.decode(url(2)))
        let m = VodSkipPoints(introEnd:8,outroStart:52,middle:[.init(start:30,end:33),.init(start:15,end:17)])
        try all.setMarkers(m,for:one.titleKey); try all.setRate(1.4,for:one.titleKey)
        let fresh = VodPlaybackProfiles(databaseURL:database,enabled:{_ in true})
        let points = try fresh.markers(for:two.titleKey)
        #expect(points.middle.map(\.start) == [15,30] && points.introEnd == 8)
        #expect(try fresh.rate(for:"series") == 1.4)
        #expect(try fresh.markers(for:"different") == .init())
        let bytes = try fresh.exportSkipPoints()
        #expect(!String(decoding:bytes,as:UTF8.self).contains("rate"))
        try fresh.clearMarkers(for:"series"); #expect(try fresh.markers(for:"series") == .init())
        #expect(try fresh.importSkipPoints(bytes) == 1)
        #expect(try fresh.markers(for:"series") == points)
        #expect(try fresh.rate(for:"series") == 1.4)
    }
    @Test func malformedImportsAreAtomicAndFeatureOffIsNotAnErase() throws {
        var enabled = Set(VodPlayerFeature.allCases)
        let p = VodPlaybackProfiles(databaseURL:nil,enabled:{enabled.contains($0)})
        let start = VodSkipPoints(introEnd:3,middle:[.init(start:10,end:20)])
        try p.setMarkers(start,for:"t")
        for (version, key2, e) in [(2,"u",VodPlayerError.unsupportedVersion),(1,"../bad",.invalidTitle),(1,"t",.invalidDocument)] {
            let json = #"{"version":V,"entries":[{"titleKey":"t","markers":{"introEnd":8,"middle":[]}},{"titleKey":"K","markers":{"middle":[]}}]}"#
                .replacingOccurrences(of:"V",with:String(version))
                .replacingOccurrences(of:"\"K\"",with:"\"\(key2)\"")
            #expect(throws:e) { try p.importSkipPoints(Data(json.utf8)) }
            #expect(try p.markers(for:"t") == start)
        }
        #expect(throws:VodPlayerError.invalidMarkers) { try p.setMarkers(.init(introEnd:.nan),for:"t") }
        #expect(throws:VodPlayerError.invalidMarkers) { try p.setMarkers(.init(middle:[.init(start:5,end:10),.init(start:6,end:11)]),for:"t") }
        #expect(throws:VodPlayerError.invalidRate) { try p.setRate(.infinity,for:"t") }
        enabled.remove(.midrollSkips)
        try p.clearMarkers(for:"t"); #expect(try p.markers(for:"t").middle.isEmpty)
        #expect(throws:VodPlayerError.disabled) { try p.setMarkers(start,for:"t") }
        enabled.insert(.midrollSkips); #expect(try p.markers(for:"t").middle == start.middle)
        enabled.removeAll(); #expect(throws:VodPlayerError.disabled) { try p.markers(for:"t") }
        #expect(throws:VodPlayerError.disabled) { try p.exportSkipPoints() }
        #expect(throws:VodPlayerError.disabled) { try p.importSkipPoints(Data()) }
    }
    @Test func playerHooksAreGenerationFencedAndHonorPrivateHistory() throws {
        let scratch = try ArtworkTestSupport.scratchFolder("vod-player")
        defer { try? FileManager.default.removeItem(at:scratch) }
        var flags = Set(VodPlayerFeature.allCases), history = true
        let backend = VodPlaybackBackend(databaseURL:scratch.appendingPathComponent("db"),enabled:{flags.contains($0)},historyAllowed:{history})
        try backend.profiles.setMarkers(.init(introEnd:4,outroStart:15,middle:[.init(start:8,end:10)]),for:"series")
        try backend.profiles.setRate(1.5,for:"series")
        func tick(_ t:Double,_ gen:UInt64=1,_ duration:Double=20) -> VodPlaybackBackend.Tick {
            backend.tick(url:url(1),generation:gen,position:t,duration:duration,canSeek:true,currentRate:1)
        }
        #expect(tick(0) == .init(rate:1.5,seek:4))
        #expect(tick(0.5).seek == nil && tick(4).seek == nil)
        #expect(tick(8.1).seek == 10 && tick(15).seek == 20)
        #expect(tick(1,2,3).seek == nil)
        flags.remove(.midrollSkips); #expect(tick(8.1,3).seek == nil)
        flags.remove(.skipPoints); #expect(tick(1,4).seek == nil)
        history = false; backend.rememberUserRate(2,url:url(2)); #expect(try backend.profiles.rate(for:"series") == 2)
        history = true; #expect(try backend.profiles.rate(for:"series") == 1.5)
        flags.removeAll(); #expect(tick(0,5) == .init())
    }
    @Test func noOptionsAtConstructionAndScopedAnimeOnly() throws {
        let none = VodPlaybackBackend(databaseURL:nil)
        #expect(throws:VodPlayerError.disabled) { try none.previewHLS(Data(),at:origin) }
        #expect(throws:VodPlayerError.disabled) { try none.selectAnime4K(.a,for:url(1)) }
        #expect(throws:VodPlayerError.disabled) { try none.setHLSRules([]) }
        let backend = VodPlaybackBackend(databaseURL:nil,enabled:{_ in true})
        var selected: PictureEffectAnimeChain?
        backend.applyAnime = { chain,_ in selected=chain; return true }
        try backend.selectAnime4K(.b,for:url(1)); #expect(selected == .b)
        backend.reset(); #expect(selected == nil)
        #expect(throws:VodPlayerError.notVodPlayback) { try backend.selectAnime4K(.a,for:origin) }
        #expect(throws:VodPlayerError.invalidRule) { try VodHLSRules(authorizedOrigin:URL(string:"https://u:p@fixture.invalid")!) }
        let duplicate = try VodHLSRules(authorizedOrigin:origin)
        #expect(throws:VodPlayerError.invalidRule) { try backend.setHLSRules([duplicate,duplicate]) }
        let entries = MPVShaderLibrary.entries.filter { $0.id.hasPrefix("anime4k") }
        #expect(entries.count == 8)
        for entry in entries {
            let declared = entry.id.hasPrefix("anime4kAutoDownscalePre") ? "Unlicense" : "MIT"
            #expect(entry.license == declared && entry.commit == "7684e9586f8dcc738af08a1cdceb024cc184f426")
            let bytes = try Data(contentsOf: MPVShaderLibrary.resolve(entry.id))
            let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            #expect(hash == entry.sha256 && hash == entry.sourceSHA256)
            if declared == "Unlicense" { #expect(String(decoding: bytes.prefix(1536), as: UTF8.self).contains("unlicense.org")) }
        }
    }
    @Test func animeSelectorFeedsExistingEffectPlannerWithoutChangingGlobalModeOrHDRGuard() async throws {
        let rig = PictureEffectControllerTests.Rig(mode:.smart)
        rig.host.media?.sourceURL = url(1)
        await rig.controller.fileDidOpen()
        #expect(rig.controller.selectVodChain(.b,for:url(1)))
        await rig.controller.waitForIdle()
        #expect(rig.controller.appliedInputs?.mode == .anime && rig.controller.appliedInputs?.animeChain == .b)
        #expect(rig.controller.appliedPlan?.shaders.contains("anime4kRestoreSoftM") == true)
        #expect(rig.controller.settings?.mode == .smart)
        #expect(!rig.controller.selectVodChain(.a,for:url(2)))
        rig.host.media?.isHDR = true
        await rig.controller.fileDidOpen()
        #expect(rig.controller.appliedPlan?.shaders.contains(where:{ $0.hasPrefix("anime4k") }) == false)
        rig.host.media?.sourceURL = url(2)
        await rig.controller.fileDidOpen()
        #expect(rig.controller.appliedInputs?.mode == .smart)
        var settings = PictureEffectSettings(); settings.mode = .custom
        rig.controller.apply(settings:settings); await rig.controller.waitForIdle()
        #expect(!rig.controller.selectVodChain(.c,for:url(2)))
    }

    @Test func hlsRulesPersistOnlyOriginAndHashesAndRespectServerStatus() async throws {
        let scratch = try ArtworkTestSupport.scratchFolder("vod-editor-rules"); defer { try? FileManager.default.removeItem(at:scratch) }
        let database = scratch.appendingPathComponent("editor.sqlite")
        let server = try LoopbackHTTPServer { request in
            if request.path == "/denied.m3u8" { return .init(status:403) }
            return .init(status:404)
        }
        let base = try await server.start(); defer { server.stop() }
        let rule = try VodHLSRules(authorizedOrigin:base,exactAdSegmentPaths:["/my-private-clip.ts"])
        let source = MediaSource(url:base.appendingPathComponent("denied.m3u8"),kind:.url)
        let backend = VodPlaybackBackend(databaseURL:database,enabled:{ _ in true })
        try backend.setHLSRules([rule])
        let fresh = VodPlaybackBackend(databaseURL:database,enabled:{ _ in true })
        #expect(try fresh.hlsRules() == [rule])
        let query = try SQLiteDatabase(path:database.path,readOnly:true)
        let data = try #require(try query.query("SELECT body FROM vod_hls_editor_config").first?["body"]?.dataValue)
        #expect(!String(decoding:data,as:UTF8.self).contains("my-private-clip"))
        #expect(try await VodHLSPlayback.media(source,rules:rule,enabled:{false}) == nil)
        #expect(server.requests.isEmpty)
        #expect(try await fresh.prepareHLS(source) == nil)
        #expect(server.requests.count == 1)
    }

    @Test func staleExplicitLineCannotReintroduceDisabledRemovedOrRepointedSource() throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-current-line"); defer { try? FileManager.default.removeItem(at:folder) }
        let p = FlayerPreferencesStore(fileURL:folder.appendingPathComponent("p.json"))
        let a = VodSource(name:"A",baseURL:origin.appendingPathComponent("a"))
        let b = VodSource(name:"B",baseURL:origin.appendingPathComponent("b"))
        func offer(_ s: VodSource) -> VodOffer {
            .init(source:s,vodID:"id",title:"Fixture",lines:[.init(index:0,name:"manual",episodes:[1,2].map {
                .init(number:$0,label:"E\($0)",streamURL:s.baseURL.appendingPathComponent("\($0).mp4"))
            })],detailLoaded:true)
        }
        let title = VodTitle(id:"fixture",titleKey:"stale",title:"Fixture",year:2025,season:1,offers:[offer(a),offer(b)])
        p.value.vodEnabled = true; p.value.persistHistory = false; p.value.vodSources = [a,b]
        let library = MediaLibrary(databaseURL:folder.appendingPathComponent("lib.sqlite")); defer { library.close() }
        let store = VodStore(preferences:{p},library:library)
        let bLine = VodLineSelection(sourceID:b.id,vodID:"id",lineName:"manual",lineIndex:0)
        let stableTwo = try #require(VodIdentity.stableSource(for:title,episodeNumber:2))
        p.value.vodEnabled = false
        #expect(store.playbackSource(for:title,episode:2,line:bLine) == nil)
        #expect(store.storedItem(for:stableTwo.url) == nil && store.playingTitle == nil)
        p.value.vodEnabled = true
        store.setSourceEnabled(false,id:b.id)
        #expect(store.playbackSource(for:title,episode:2,line:bLine) == nil)
        store.setSourceEnabled(true,id:b.id)
        let one = try #require(store.playbackSource(for:title,episode:1,line:bLine))
        #expect(store.storedItem(for:one.url)?.sourceID == b.id)
        store.removeSource(id:b.id)
        #expect(store.playbackSource(for:title,episode:2,line:bLine) == nil)
        var replacement = b; replacement.baseURL = origin.appendingPathComponent("replacement")
        p.value.vodSources.append(replacement)
        #expect(store.playbackSource(for:title,episode:2,line:bLine) == nil)
        #expect(store.storedItem(for:stableTwo.url) == nil)
        let valid = try #require(store.playbackSource(for:title,episode:2))
        #expect(store.storedItem(for:valid.url)?.sourceID == a.id)
    }

    @Test func shrinkingSourcesNeverReclassifiesAKnownSeriesAsFilm() async throws {
        let scratch = try ArtworkTestSupport.scratchFolder("vod-series-shrink"); defer { try? FileManager.default.removeItem(at: scratch) }
        let p = FlayerPreferencesStore(fileURL: scratch.appendingPathComponent("prefs.json"))
        let single = VodSource(name:"remaining", baseURL:origin.appendingPathComponent("a"))
        let removed = VodSource(name:"removed", baseURL:origin.appendingPathComponent("b"))
        func offer(_ source: VodSource, _ numbers:[Int]) -> VodOffer {
            .init(source:source, vodID:"id", title:"Plain Title", lines:[.init(index:0,name:"line",episodes:numbers.map {
                .init(number:$0,label:"E\($0)",streamURL:origin.appendingPathComponent("\($0).mp4"))
            })],detailLoaded:true)
        }
        p.value.vodEnabled = true; p.value.persistHistory = false; p.value.vodSources = [single]
        let library = MediaLibrary(databaseURL:scratch.appendingPathComponent("library.sqlite")); defer { library.close() }
        let store = VodStore(preferences:{p},library:library)
        let first = VodTitle(id:"t",titleKey:"t",title:"Plain Title",offers:[offer(single,[1]),offer(removed,[1,2])])
        let old = try #require(store.playbackSource(for:first,episode:1))
        #expect(VodURLCodec.decode(old.url)?.episodeNumber == 1 && store.storedItem(for:old.url)?.episode == 1)
        // Only episode two remains on the only enabled source: its missing sibling is not evidence that it is a film.
        let updated = VodTitle(id:"t",titleKey:"t",title:"Plain Title",offers:[offer(single,[2]),offer(removed,[1,2])])
        let candidate = try #require(store.playbackSource(for:updated,episode:2))
        #expect(VodURLCodec.decode(candidate.url)?.episodeNumber == 2)
        let oldID = try #require(VodURLCodec.decode(old.url))
        let next = try #require(await store.nextEpisode(after:oldID,currentURL:old.url,allowed:{true}))
        #expect(next.source()?.url == candidate.url)
    }
    @Test func nextEpisodePeekDoesNotWriteAndRefusesMissingNumbers() async throws {
        let scratch = try ArtworkTestSupport.scratchFolder("vod-next"); defer { try? FileManager.default.removeItem(at:scratch) }
        let prefs = FlayerPreferencesStore(fileURL:scratch.appendingPathComponent("p.json"))
        let a = VodSource(name:"fixture",baseURL:origin)
        prefs.value.vodEnabled = true; prefs.value.vodSources = [a]; prefs.value.persistHistory = false
        let lib = MediaLibrary(databaseURL:scratch.appendingPathComponent("library.sqlite")); defer { lib.close() }
        // A missing successor now asks the source once. No registered reply means a closed, offline failure.
        let store = VodStore(preferences:{prefs},library:lib,client:OptBE3VodProtocol.clientFixture)
        let episodes = [1,2,4].map { VodEpisode(number:$0,label:"E\($0)",streamURL:origin.appendingPathComponent("\($0).mp4")) }
        let title = VodTitle(id:"series", titleKey:"series", title:"Fixture",year:2025,season:1,offers:[
            .init(source:a,vodID:"x",title:"Fixture",lines:[.init(index:0,name:"line",episodes:episodes)],detailLoaded:true)])
        let one = try #require(store.playbackSource(for:title,episode:1))
        let id = try #require(VodURLCodec.decode(one.url))
        var enabled = true
        let next = try #require(await store.nextEpisode(after:id,currentURL:one.url,allowed:{enabled}))
        let future = try #require(VodIdentity.stableSource(for:title,episodeNumber:2))
        #expect(store.storedItem(for:future.url) == nil)
        enabled = false; #expect(next.source() == nil)
        enabled = true; let actual = try #require(next.source()); #expect(actual.url == future.url)
        let second = try #require(VodURLCodec.decode(actual.url))
        #expect(await store.nextEpisode(after:second,currentURL:actual.url,allowed:{true}) == nil)
    }
    @Test func realFFmpegAuthoredVODWithNoAdsIsNeverTrimmed() async throws {
        let dir = try ArtworkTestSupport.scratchFolder("vod-packager"); defer { try? FileManager.default.removeItem(at:dir) }
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg")), index = dir.appendingPathComponent("test.m3u8")
        let run = try await BackendProcess.run(executable:ffmpeg,arguments:["-nostdin","-v","error","-f","lavfi","-i",
            "testsrc2=s=128x80:r=10:d=3","-an","-c:v","libx264","-preset","ultrafast","-g","10","-keyint_min","10",
            "-sc_threshold","0","-hls_time","1","-hls_playlist_type","vod","-hls_flags","independent_segments",
            "-hls_segment_filename",dir.appendingPathComponent("seg_%02d.ts").path,"-f","hls",index.path])
        #expect(run.status == 0)
        let text = try String(contentsOf:index,encoding:.utf8)
        let unmarked = try editor(text)
        #expect(unmarked.disposition == .unchanged && unmarked.skippedSegments == 0)
        let ownerMarked = try editor(text,paths:["/seg_01.ts"])
        #expect(ownerMarked.skippedSegments == 1 && ownerMarked.parts.map(\.firstSequence) == [0,2])
        let kept = ownerMarked.parts.map { String(decoding:$0.playlist,as:UTF8.self) }.joined()
        #expect(kept.contains("seg_00.ts") && kept.contains("seg_02.ts") && !kept.contains("seg_01.ts"))
    }

    @Test func nativeNaturalEOFOpensNextThroughSessionAndRestoresSeriesRate() async throws {
        let scratch = try ArtworkTestSupport.scratchFolder("vod-eof"); defer { try? FileManager.default.removeItem(at:scratch) }
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let file = scratch.appendingPathComponent("fixture.mp4")
        let r = try await BackendProcess.run(executable:ffmpeg,arguments:["-nostdin","-v","error","-f","lavfi","-i",
            "testsrc2=s=128x80:r=15:d=2","-an","-c:v","libx264","-g","15","-preset","ultrafast","-movflags","+faststart",file.path])
        #expect(r.status == 0)
        let video = try Data(contentsOf:file)
        let server = try LoopbackHTTPServer { request in
            if request.path.hasSuffix(".mp4") { return .init(headers:["Content-Type":"video/mp4"],body:video) }
            if request.path.hasSuffix("/api.php/provide/vod/") {
                let host = request.header("host") ?? "127.0.0.1"
                return .json(["code":1,"page":1,"pagecount":1,"limit":1,"total":1,"list":[
                    ["vod_id":"x","vod_name":"NativeFixture","vod_year":"2025","vod_play_from":"line",
                     "vod_play_url":"E1$http://\(host)/one.mp4#E2$http://\(host)/two.mp4"]]])
            }
            return .init(status:404)
        }
        let base = try await server.start(); defer { server.stop() }
        let source = VodSource(name:"fixture",baseURL:base)
        let prefs = FlayerPreferencesStore(fileURL:scratch.appendingPathComponent("prefs.json"))
        prefs.value.vodEnabled = true; prefs.value.persistHistory = false; prefs.value.vodSources = [source]
        let registry = RemoteDriveRegistry(), library = MediaLibrary(databaseURL:scratch.appendingPathComponent("lib.sqlite"),drives:registry)
        var cfg = PlaybackCoordinatorConfiguration(softwareRendering:true,audioEnabled:false,persistHistory:false)
        cfg.autoAdvanceDelay = 0
        let controller = PlaybackCoordinator(configuration:cfg,playlist:PlaylistStore(fileURL:scratch.appendingPathComponent("playlist.json")),library:library)
        controller.drives = registry
        let session = FlayerSession(controller:controller); session.attachedPreferences = prefs
        session.vodPlayerFeatureEnabled = { $0 == .autoNextEpisode || $0 == .seriesRate || $0 == .skipPoints }
        session.vod.register(in:registry)
        let title = VodTitle(id:"fixture",titleKey:"native",title:"NativeFixture",year:2025,season:1,offers:[
            .init(source:source,vodID:"x",title:"NativeFixture",lines:[.init(index:0,name:"line",episodes:[
                .init(number:1,label:"E1",streamURL:base.appendingPathComponent("one.mp4")),
                .init(number:2,label:"E2",streamURL:base.appendingPathComponent("two.mp4"))])],detailLoaded:true)])
        let stable = try #require(session.vod.playbackSource(for:title,episode:1))
        var emitted: [VodPlayerEvent] = []
        session.vodPlayback.onEvent = { emitted.append($0) }
        try session.vodPlayback.profiles.setRate(1.5,for:"native")
        try session.vodPlayback.profiles.setMarkers(.init(introEnd:0.6),for:"native")
        do {
            try await controller.open(.init(source:.url(stable.url),autoplay:true,startTime:0,enginePreference:.mpv))
            var sawNativeRate = false
            for _ in 0..<650 {
                if controller.originalSource?.url == stable.url, abs(controller.model.rate - 1.5) < 0.0001 { sawNativeRate = true }
                if emitted.contains(.advanced(titleKey:"native",episode:2)) { break }
                try await Task.sleep(for:.milliseconds(20))
            }
            #expect(sawNativeRate, "The real player must take the stored series rate, not only persist it")
            #expect(emitted.contains(.advanced(titleKey:"native",episode:2)))
            #expect(emitted.contains { if case .skipRequested(let key,_,let to) = $0 { return key == "native" && to == 0.6 }; return false })
            #expect(controller.originalSource.flatMap { VodURLCodec.decode($0.url) }?.episodeNumber == 2)
            #expect(server.requests.contains { $0.path == "/two.mp4" })
            #expect(try session.vodPlayback.profiles.rate(for:"native") == 1.5)
            await controller.shutdown(); library.close()
        } catch { await controller.shutdown(); library.close(); throw error }
    }

    @Test func generatedTwoPartPresentationDecodesAndNeverRequestsAd() async throws {
        let scratch = try ArtworkTestSupport.scratchFolder("vod-native"); defer { try? FileManager.default.removeItem(at:scratch) }
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let ts = scratch.appendingPathComponent("private-fixture.ts")
        let created = try await BackendProcess.run(executable:ffmpeg,arguments:["-nostdin","-v","error","-f","lavfi","-i","testsrc2=s=128x80:r=10:d=1","-an","-c:v","libx264","-bf","0","-g","10","-preset","ultrafast","-muxdelay","0","-f","mpegts",ts.path])
        #expect(created.status == 0)
        let bytes = try Data(contentsOf:ts)
        let manifest = Self.manifest
        let originServer = try LoopbackHTTPServer { r in
            switch r.path {
            case "/api.php/provide/vod/":
                let host = r.header("host") ?? "127.0.0.1"
                return .json(["code":1,"page":1,"pagecount":1,"limit":1,"total":1,"list":[
                    ["vod_id":"film","vod_name":"Owned Fixture","vod_play_from":"line","vod_play_url":"Film$http://\(host)/index.m3u8"]]])
            case "/index.m3u8": return .init(headers:["Content-Type":"application/vnd.apple.mpegurl"],body:Data(manifest.utf8))
            case "/a.ts","/b.ts": return .init(headers:["Content-Type":"video/mp2t"],body:bytes)
            default: return .init(status:404)
            }
        }
        let origin = try await originServer.start(); defer { originServer.stop() }
        let source = MediaSource(url:origin.appendingPathComponent("index.m3u8"),kind:.url)
        let rules = try VodHLSRules(authorizedOrigin:origin,honorTimedCuePairs:true)
        let lease = try #require(try await VodHLSPlayback.media(source,rules:rules,enabled:{true}))
        #expect(lease.rendition.skippedSegments == 1 && lease.url.pathExtension == "edl")
        // Real libmpv, headless software configuration. Not a string-only test and does not touch installed Flayer.
        let mpv = try MPVBackend(configuration:.init(audioEnabled:false,renderMode:.software,hardwareDecoding:false))
        do {
            _ = try await mpv.load(url:lease.url,autoplay:false)
            try await mpv.waitUntilReady(timeout:6)
            let state = await mpv.playbackSnapshot()
            #expect(abs(state.duration-2) < 0.2 && state.tracks.contains { $0.kind == "video" })
            try await mpv.seek(to:1.4)
            for _ in 0..<200 where !originServer.requests.contains(where:{$0.path=="/b.ts"}) { try await Task.sleep(for:.milliseconds(10)) }
            await mpv.close()
        } catch { await mpv.close(); throw error }
        // The normal FlayerSession -> VOD provider -> PlaybackCoordinator route must use the
        // same editor, keep the external stable identity and publish the actual edit event.
        let prefs = FlayerPreferencesStore(fileURL:scratch.appendingPathComponent("hls-prefs.json"))
        let cms = VodSource(name:"owner",baseURL:origin)
        prefs.value.vodEnabled = true; prefs.value.persistHistory = false; prefs.value.vodSources = [cms]
        let reg = RemoteDriveRegistry(), library = MediaLibrary(databaseURL:scratch.appendingPathComponent("hls.sqlite"),drives:reg)
        let c = PlaybackCoordinator(configuration:.init(softwareRendering:true,audioEnabled:false,persistHistory:false),
                                    playlist:PlaylistStore(fileURL:scratch.appendingPathComponent("hls-queue.json")),library:library)
        c.drives = reg; c.systemProxyApplies = { _ in false } // direct, authorized fixture only; no system network
        let session = FlayerSession(controller:c); session.attachedPreferences = prefs
        session.vodPlayerFeatureEnabled = { $0 == .hlsEdits }; session.vod.register(in:reg)
        try session.vodPlayback.setHLSRules([rules])
        var events: [VodPlayerEvent] = []; session.vodPlayback.onEvent = { events.append($0) }
        let title = VodTitle(id:"fixture",titleKey:"owned",title:"Owned Fixture",offers:[
            .init(source:cms,vodID:"film",title:"Owned Fixture",lines:[.init(index:0,name:"line",episodes:[
                .init(number:1,label:"Film",streamURL:source.url)])],detailLoaded:true)])
        let stable = try #require(session.vod.playbackSource(for:title))
        do {
            try await c.open(.init(source:.url(stable.url),autoplay:false,startTime:0,enginePreference:.mpv))
            #expect(c.originalSource?.url == stable.url && c.item.stage == .ready)
            #expect(c.vodHLSLease?.rendition.skippedSegments == 1 && events.contains(.editedPlaylist(skippedSegments:1)))
            #expect(session.vodSourceSeconds(atPlayerTime:1.5) == 2.5)
            await c.shutdown(); library.close()
        } catch { await c.shutdown(); library.close(); throw error }
        let paths = Set(originServer.requests.map(\.path))
        #expect(paths.contains("/a.ts") && paths.contains("/b.ts") && !paths.contains("/middle.ts"))
        withExtendedLifetime(lease) {}
    }
}
