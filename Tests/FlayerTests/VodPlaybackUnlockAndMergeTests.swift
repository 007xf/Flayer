import Foundation
import Testing
@testable import Flayer

@Suite("VOD playback unlock, cross-source detail lookup, and all-media charts")
@MainActor
struct VodPlaybackUnlockAndMergeTests {
    private static func makeStore(sources: [VodSource] = []) throws -> (VodStore, FlayerPreferencesStore, MediaLibrary, URL) {
        let folder = try ArtworkTestSupport.scratchFolder("vod-unlock-merge")
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        prefs.value.vodEnabled = true
        prefs.value.vodSources = sources
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("lib.sqlite"))
        let store = VodStore(
            preferences: { prefs },
            library: library,
            client: VodCMSClient(timeout: 5),
            probe: VodProbe(perLineTimeout: 1, maxSampleBytes: 4096),
            automaticSourceMaintenance: false
        )
        return (store, prefs, library, folder)
    }

    @Test func fallbackPlayUnlocksWhenAllLinesFailProbeButStillHonorsSourceGates() async throws {
        let server = try LoopbackHTTPServer { _ in
            .text("<!DOCTYPE html><html><body>not video</body></html>", type: "text/html")
        }
        let base = try await server.start()
        defer { server.stop() }

        let source = VodSource(name: "示例源 A", baseURL: base, enabled: true)  // l10n-ignore
        let (store, prefs, library, folder) = try Self.makeStore(sources: [source])
        defer {
            library.close()
            store.itemStore.close()
            try? FileManager.default.removeItem(at: folder)
        }

        let line = VodPlayLine(
            index: 0,
            name: "alpha_m3u8",
            episodes: [
                VodEpisode(number: 1, label: "第01集", streamURL: base.appendingPathComponent("ep1.m3u8")),  // l10n-ignore
                VodEpisode(number: 2, label: "第02集", streamURL: base.appendingPathComponent("ep2.m3u8")),  // l10n-ignore
            ]
        )
        let offer = VodOffer(source: source, vodID: "42", title: "时轨之门", year: 2025, lines: [line], detailLoaded: true)  // l10n-ignore
        let title = VodTitle(id: "m:t|s0|2025", titleKey: VodIdentity.titleKey(title: "时轨之门", year: 2025), title: "时轨之门", year: 2025, offers: [offer])  // l10n-ignore

        await store.probeLines(for: title, forceRefresh: true).value
        let data = store.detailData(for: title, watch: .empty)
        #expect(VodDetailRules.hasNoPlayableLine(data))
        #expect(VodDetailRules.canFallbackPlay(data))
        #expect(store.playbackSource(for: title, episode: 1) == nil)

        // Explicit fallback yields a stable flayer-vod:// MediaSource while source is enabled.
        let unlocked = try #require(store.playbackSourceAllowingUnverified(for: title, episode: 1))
        #expect(unlocked.url.scheme == VodURLCodec.scheme)

        // Empty lines never offer fallback play.
        let emptyOffer = VodOffer(source: source, vodID: "99", title: "空片", year: 2025, lines: [], detailLoaded: true)  // l10n-ignore
        let emptyTitle = VodTitle(id: "m:e|s0|2025", titleKey: "empty0000001", title: "空片", year: 2025, offers: [emptyOffer])  // l10n-ignore
        let emptyData = store.detailData(for: emptyTitle, watch: .empty)
        #expect(!VodDetailRules.canFallbackPlay(emptyData))
        #expect(store.playbackSourceAllowingUnverified(for: emptyTitle, episode: 1) == nil)

        // Disabling VOD master or removing the source still blocks fallback play.
        store.isEnabled = false
        #expect(store.playbackSourceAllowingUnverified(for: title, episode: 1) == nil)
        store.isEnabled = true
        prefs.value.vodSources = []
        store.configurationChanged()
        #expect(store.playbackSourceAllowingUnverified(for: title, episode: 1) == nil)
    }

    @Test func findMoreSourcesMergesMatchingUndatedOfferFromOtherEnabledSources() async throws {
        let serverA = try LoopbackHTTPServer { _ in
            .json(["code": 1, "page": 1, "pagecount": 1, "limit": 20, "total": 0, "list": []])
        }
        let serverB = try LoopbackHTTPServer { req in
            if req.query["ac"] == "videolist" {
                return .json([
                    "code": 1, "page": 1, "pagecount": 1, "limit": 20, "total": 2,
                    "list": [
                        [
                            "vod_id": "77",
                            "vod_name": "時軌之門 第二季",  // l10n-ignore
                            "vod_year": "",
                            "vod_play_from": "beta_m3u8",
                            "vod_play_url": "第01集$https://cdn-b.example.invalid/ep1.m3u8",  // l10n-ignore
                        ],
                        [
                            "vod_id": "78",
                            "vod_name": "时轨之门 第一季",  // l10n-ignore
                            "vod_year": "2024",
                            "vod_play_from": "beta_m3u8",
                            "vod_play_url": "第01集$https://cdn-b.example.invalid/s1.m3u8",  // l10n-ignore
                        ],
                    ],
                ])
            }
            return .notFound
        }
        let baseA = try await serverA.start()
        let baseB = try await serverB.start()
        defer { serverA.stop(); serverB.stop() }

        let sourceA = VodSource(name: "示例源 A", baseURL: baseA, enabled: true)  // l10n-ignore
        let sourceB = VodSource(name: "示例源 B", baseURL: baseB, enabled: true)  // l10n-ignore
        let (store, _, library, folder) = try Self.makeStore(sources: [sourceA, sourceB])
        defer {
            library.close()
            store.itemStore.close()
            try? FileManager.default.removeItem(at: folder)
        }

        let lineA = VodPlayLine(index: 0, name: "alpha_m3u8", episodes: [
            VodEpisode(number: 1, label: "第01集", streamURL: URL(string: "https://cdn-a.example.invalid/ep1.m3u8")!),  // l10n-ignore
        ])
        let offerA = VodOffer(source: sourceA, vodID: "10", title: "时轨之门 第二季", year: 2025, lines: [lineA], detailLoaded: true)  // l10n-ignore
        let initial = VodTitle(
            id: "m:t|s2|2025",
            titleKey: VodIdentity.titleKey(title: "时轨之门 第二季", year: 2025),  // l10n-ignore
            title: "时轨之门 第二季",  // l10n-ignore
            year: 2025,
            season: 2,
            offers: [offerA]
        )

        await store.openDetail(for: initial, autoProbe: false).value
        let beforeData = store.detailData(for: try #require(store.selectedTitle), watch: .empty)
        #expect(VodDetailRules.canFindMoreSources(beforeData))
        #expect(beforeData.otherEnabledSourceCount == 1)

        await store.findMoreSources(for: try #require(store.selectedTitle)).value
        let updated = try #require(store.selectedTitle)
        #expect(updated.offers.map(\.source.id) == [sourceA.id, sourceB.id])
        #expect(updated.offers.count == 2)
        #expect(updated.offers[1].vodID == "77", "Season 1 offer must not merge into Season 2")

        let afterData = store.detailData(for: updated, watch: .empty)
        #expect(!VodDetailRules.canFindMoreSources(afterData))
    }

    @Test func tmdbChartParsingBuildsMoviesTVAndVarietyAndDropsAdultOrUnsafePosters() throws {
        let moviePayload = try JSONSerialization.data(withJSONObject: [
            "results": [
                [
                    "id": 101,
                    "title": "雾港的回声",  // l10n-ignore
                    "original_title": "Echoes of Fog Harbor",
                    "release_date": "2026-03-15",
                    "poster_path": "/poster101.jpg",
                    "vote_average": 8.4,
                    "adult": false,
                ],
                [
                    "id": 102,
                    "title": "跳过项",  // l10n-ignore
                    "adult": true,
                ],
                [
                    "id": 103,
                    "title": "无图电影",  // l10n-ignore
                    "original_title": "无图电影",  // l10n-ignore
                    "release_date": "2025-11-01",
                    "poster_path": "https://evil.example.invalid/x.jpg",
                    "vote_average": 0,
                ],
            ],
        ])
        let movies = try VodBangumiCharts.parse(moviePayload, kind: .movies)
        #expect(movies.count == 2)
        #expect(movies[0].id == 101 && movies[0].title == "雾港的回声" && movies[0].year == 2026)  // l10n-ignore
        #expect(movies[0].posterURL?.absoluteString == "https://image.tmdb.org/t/p/w500/poster101.jpg")
        #expect(movies[0].score == 8.4)
        #expect(movies[1].id == 103 && movies[1].posterURL == nil && movies[1].score == nil)

        let tvPayload = try JSONSerialization.data(withJSONObject: [
            "results": [
                [
                    "id": 201,
                    "name": "星环剧集",  // l10n-ignore
                    "original_name": "Star Ring",
                    "first_air_date": "2025-09-01",
                    "poster_path": "/tv201.jpg",
                    "vote_average": 7.9,
                ],
            ],
        ])
        let tv = try VodBangumiCharts.parse(tvPayload, kind: .tvSeries)
        let variety = try VodBangumiCharts.parse(tvPayload, kind: .variety)
        #expect(tv.count == 1 && tv[0].title == "星环剧集" && tv[0].year == 2025)  // l10n-ignore
        #expect(variety.count == 1 && variety[0].posterURL?.host == "image.tmdb.org")

        #expect(throws: VodFollowError.limit) {
            _ = try VodBangumiCharts.parse(Data(count: 2_097_153), kind: .movies)
        }
    }

    @Test func animeOnlyChartsOptionAndFiveShelfStatePreserveEntriesAndAttribution() throws {
        let decodedDefault = try JSONDecoder().decode(VodSupplyOptions.self, from: Data("{}".utf8))
        #expect(decodedDefault.animeOnlyCharts == false)

        var custom = VodSupplyOptions()
        custom.animeOnlyCharts = true
        let roundTripped = try JSONDecoder().decode(VodSupplyOptions.self, from: JSONEncoder().encode(custom))
        #expect(roundTripped.animeOnlyCharts == true)

        let now = Date(timeIntervalSince1970: 1_797_206_400)
        let movieEntry = VodChartEntry(id: 7, title: "电影甲", originalTitle: "Movie A", year: 2026, weekday: nil)  // l10n-ignore
        let tvEntry = VodChartEntry(id: 7, title: "剧集甲", originalTitle: "Drama A", year: 2026, weekday: nil)  // l10n-ignore
        let varietyEntry = VodChartEntry(id: 7, title: "综艺甲", originalTitle: "Variety A", year: 2026, weekday: nil)  // l10n-ignore
        let animeEntry = VodChartEntry(id: 7, title: "番剧甲", originalTitle: "Anime A", year: 2026, weekday: 3)  // l10n-ignore

        var state = VodChartsState(today: 3, animeOnly: false)
        let reqAll = VodChartsRequest(weekday: 3, animeOnly: false)
        state.begin(reqAll)
        state.publishAll(
            calendar: VodChartPage(entries: [animeEntry], fetchedAt: now),
            popular: VodChartPage(entries: [animeEntry], fetchedAt: now),
            movies: VodChartPage(entries: [movieEntry], fetchedAt: now),
            tvSeries: VodChartPage(entries: [tvEntry], fetchedAt: now),
            variety: VodChartPage(entries: [varietyEntry], fetchedAt: now),
            for: reqAll,
            current: reqAll
        )
        #expect(state.data.hasPages && state.data.hasMediaShelves && state.data.hasAnimeShelves)
        #expect(VodChartsRules.attribution(for: state.data) == FL("数据来自 TMDB 与 Bangumi。"))
        #expect(state.entry(for: try #require(state.data.movies?.first)) == movieEntry)
        #expect(state.entry(for: try #require(state.data.tvSeries?.first)) == tvEntry)
        #expect(state.entry(for: try #require(state.data.variety?.first)) == varietyEntry)
        #expect(state.entry(for: try #require(state.data.calendar?.first)) == animeEntry)

        // Switching to anime-only mode hides TMDB shelves and uses Bangumi-only attribution.
        let reqAnime = reqAll.next(.initial, animeOnly: true)
        state.begin(reqAnime)
        state.publishAll(
            calendar: VodChartPage(entries: [animeEntry], fetchedAt: now),
            popular: VodChartPage(entries: [animeEntry], fetchedAt: now),
            movies: VodChartPage(entries: [movieEntry], fetchedAt: now),
            tvSeries: VodChartPage(entries: [tvEntry], fetchedAt: now),
            variety: VodChartPage(entries: [varietyEntry], fetchedAt: now),
            for: reqAnime,
            current: reqAnime
        )
        #expect(state.data.animeOnly == true)
        #expect(state.data.movies == nil && state.data.tvSeries == nil && state.data.variety == nil)
        #expect(VodChartsRules.attribution(for: state.data) == FL("数据来自 Bangumi，只包含动画。"))
        #expect(VodChartsRules.notice(.unavailable, now: now, animeOnly: false) == FL("无法载入热门榜单，请稍后重试。"))
    }

    @Test func encryptedHLSLineAllowsPlaybackWithWarningLabelAndRanksBelowConfirmedPlayable() async throws {
        let server = try LoopbackHTTPServer { req in
            switch req.path {
            case "/enc.m3u8":
                return .text("#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-KEY:METHOD=AES-128,URI=\"k.key\"\n#EXTINF:4,\nenc.seg")
            case "/enc.seg":
                return .init(status: 200, headers: ["Content-Type": "application/octet-stream"], body: Data(repeating: 0xE3, count: 1024))
            case "/clear.mp4":
                return .init(status: 200, headers: ["Content-Type": "video/mp4"], body: Data(repeating: 0x00, count: 1024))
            case "/broken.m3u8":
                return .text("<html>denied</html>", type: "text/html")
            default:
                return .notFound
            }
        }
        let base = try await server.start()
        defer { server.stop() }

        let source = VodSource(name: "示例源 A", baseURL: base, enabled: true)  // l10n-ignore
        let (store, prefs, library, folder) = try Self.makeStore(sources: [source])
        defer {
            library.close()
            store.itemStore.close()
            try? FileManager.default.removeItem(at: folder)
        }
        prefs.value.vodSupply.options.explanationsEnabled = true

        // 1. Encrypted AES-128 line alone: unblocked for playback, honest warning status (never ready/green).
        let encLine = VodPlayLine(index: 0, name: "enc_m3u8", episodes: [
            VodEpisode(number: 1, label: "第01集", streamURL: base.appendingPathComponent("enc.m3u8")),  // l10n-ignore
        ])
        let encSelection = VodLineSelection(sourceID: source.id, vodID: "51", lineName: "enc_m3u8", lineIndex: 0)
        let encOffer = VodOffer(source: source, vodID: "51", title: "密流物语", year: 2026, lines: [encLine], detailLoaded: true)  // l10n-ignore
        let encTitle = VodTitle(id: "m:enc|s0|2026", titleKey: VodIdentity.titleKey(title: "密流物语", year: 2026), title: "密流物语", year: 2026, offers: [encOffer])  // l10n-ignore

        await store.probeLines(for: encTitle, forceRefresh: true).value
        let probed = try #require(store.probeResultsByTitleKey[encTitle.titleKey]?[encSelection])
        #expect(!probed.playable)
        #expect(probed.requiresPlaybackVerification)
        #expect(probed.canAttemptPlayback)

        var data = store.detailData(for: encTitle, watch: .empty)
        #expect(!VodDetailRules.hasNoPlayableLine(data))
        #expect(VodDetailRules.buttons(data).isEnabled)
        #expect(store.chosenLine(for: encTitle) == encSelection)
        #expect(store.playbackSource(for: encTitle, episode: 1)?.url.scheme == VodURLCodec.scheme)

        let status = VodDetailRules.status(for: encLine, result: probed, total: 1, isProbing: false)
        #expect(status.state == .warning)
        #expect(status.text.contains(FL("待播放验证")))
        #expect(status.warnings.contains(FL("待播放验证")))
        #expect(status.help == FL("加密流，需实际播放确认"))

        let menuSections = VodLineMenuRules.sections(of: encTitle, probes: data.probes)
        #expect(menuSections.first?.lines.first?.isPlayable == true)

        VodLineReasonRules.fill(&data, store: store, episode: 1)
        let reasons = try #require(VodLineReasonRules.model(for: data, episode: 1))
        #expect(reasons.ranked.count == 1)
        #expect(reasons.ranked[0].facts.contains(FL("待播放验证")))

        // 2. When a confirmed clear line exists alongside an encrypted line and a failed line,
        //    confirmed playable wins over requiresPlaybackVerification, which wins over failed.
        let clearLine = VodPlayLine(index: 1, name: "clear_mp4", episodes: [
            VodEpisode(number: 1, label: "第01集", streamURL: base.appendingPathComponent("clear.mp4")),  // l10n-ignore
        ])
        let brokenLine = VodPlayLine(index: 2, name: "broken_m3u8", episodes: [
            VodEpisode(number: 1, label: "第01集", streamURL: base.appendingPathComponent("broken.m3u8")),  // l10n-ignore
        ])
        let mixedOffer = VodOffer(source: source, vodID: "52", title: "多线物语", year: 2026, lines: [brokenLine, encLine, clearLine], detailLoaded: true)  // l10n-ignore
        let mixedTitle = VodTitle(id: "m:mix|s0|2026", titleKey: VodIdentity.titleKey(title: "多线物语", year: 2026), title: "多线物语", year: 2026, offers: [mixedOffer])  // l10n-ignore

        await store.probeLines(for: mixedTitle, forceRefresh: true).value
        let clearSel = VodLineSelection(sourceID: source.id, vodID: "52", lineName: "clear_mp4", lineIndex: 1)
        let encSel2 = VodLineSelection(sourceID: source.id, vodID: "52", lineName: "enc_m3u8", lineIndex: 0)
        let brokenSel = VodLineSelection(sourceID: source.id, vodID: "52", lineName: "broken_m3u8", lineIndex: 2)
        let ranked = store.rankedProbeResults(for: mixedTitle).map(\.selection)
        #expect(ranked == [clearSel, encSel2, brokenSel])
        #expect(store.chosenLine(for: mixedTitle) == clearSel)
    }
}
