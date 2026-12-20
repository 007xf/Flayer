import Foundation
import Testing
@testable import Flayer

@Suite("VOD identity through the media library and Home")
struct VodIdentityPipelineTests {
    private static func makeRawURL(key: String, episode: Int, displayName: String, withStopContainer: Bool) throws -> URL {
        var components = URLComponents()
        components.scheme = "flayer-vod"
        components.host = "title"
        components.path = withStopContainer
            ? "/\(key)/\(episode)/media/\(displayName)"
            : "/\(key)/\(episode)/\(displayName)"
        return try #require(components.url)
    }

    @MainActor @Test func stableURLsPersistGroupAndResumeThroughHome() throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-identity")
        defer { try? FileManager.default.removeItem(at: folder) }
        let databaseURL = folder.appendingPathComponent("library.sqlite")
        let itemStore = VodItemStore(databaseURL: databaseURL)
        defer { itemStore.close() }
        let registry = RemoteDriveRegistry()
        registry.setProviders([VodDriveProvider(itemStore: itemStore, sources: { [] })], for: .vod)
        let library = MediaLibrary(databaseURL: databaseURL, drives: registry)
        defer { library.close() }

        let fixtures: [(title: String, year: Int?, episode: Int?, isFilm: Bool, position: Double)] = [
            ("时轨之门", nil, 2, false, 0.0),
            ("雾港的回声", 2019, nil, true, 41.0),
            ("时轨之门", nil, 3, false, 103.0),
            ("时轨之门", nil, 4, false, 0.0),
        ]
        var urls: [URL] = []
        for fixture in fixtures {
            let built = try #require(VodIdentity.stableSource(
                title: fixture.title,
                year: fixture.year,
                episodeNumber: fixture.episode,
                isFilm: fixture.isFilm
            ))
            let url = built.url
            urls.append(url)
            let expectedName = VodIdentity.displayName(
                title: fixture.title,
                year: fixture.year,
                episodeNumber: fixture.episode,
                isFilm: fixture.isFilm
            )
            #expect(url.lastPathComponent == expectedName)

            var source = try #require(MediaPersistence.source(forURL: url, drives: registry))
            source.title = expectedName
            source.headers = ["Referer": "https://example.invalid/"]
            let persisted = try #require(MediaPersistence.source(source))
            let resume = try #require(MediaPersistence.resumeSource(source))
            #expect(persisted.url == url && persisted.driveID == VodIdentity.driveID && persisted.headers.isEmpty)
            #expect(resume == persisted)
            library.notePlaybackOpened(source: source, resumeSource: resume)
            library.saveResumePosition(source: resume, seconds: fixture.position, duration: 1_200)
            #expect(library.resumePosition(for: resume) == (fixture.position > 0 ? fixture.position : nil))
        }

        let reader = HomeLibraryReader(databaseURL: databaseURL)
        defer { reader.close() }
        let rows = reader.rows()
        #expect(Set(rows.map(\.url)) == Set(urls))
        #expect(Set(library.recentItems.map(\.url)) == Set(urls))

        let model = HomeModelBuilder(fileExists: { _ in false }, acceptsRemote: { @Sendable in registry.owns($0) }).build(rows: rows)
        #expect(model.allTitles.count == 2)
        #expect(Set(model.allTitles.flatMap(\.items).map(\.url)) == Set(urls))
        let series = try #require(model.allTitles.first { $0.kind == .series })
        #expect(series.displayTitle == "时轨之门")
        #expect(Set(series.items.compactMap(\.episode)) == [2, 3, 4])
        #expect(series.resumeItem.url == urls[2] && series.resumeItem.episode == 3)
        #expect(series.resumeStartTime == 103)
        #expect(model.hero?.key == series.key)

        let film = try #require(model.allTitles.first { $0.kind == .film })
        #expect(film.displayTitle == "雾港的回声" && film.year == 2019)
        #expect(film.items.count == 1 && film.resumeItem.url == urls[1] && film.resumeItem.episode == nil)
        #expect(film.resumeStartTime == 41)
        #expect(model.continueWatching.map(\.key) == [film.key])
    }

    @MainActor @Test func stopContainerProtectsNumericSpecialAndYearDistinctTitles() throws {
        // Without `/media/`, numeric-only titles like "86 第03集" or "300" are considered opaque leaves
        // by MediaTitleParser and inherit `<titleKey>/<episodeNumber>` as parent context.
        let bareNumericURL = try Self.makeRawURL(key: "f7d12ed8a4", episode: 3, displayName: "86 第03集", withStopContainer: false)
        let bareParsed = MediaTitleParser.parse(path: bareNumericURL.path)
        #expect(bareParsed.title != "86", "Bare 3-segment path leaks titleKey/episode into numeric titles: got \(bareParsed.title)")

        // With production VodIdentity.stableSource + VodDriveProvider (`/media/` stop-container),
        // numeric titles, year-distinct series, seasons, year-in-title, and special chars all survive HomeModelBuilder.
        let folder = try ArtworkTestSupport.scratchFolder("vod-identity-edge")
        defer { try? FileManager.default.removeItem(at: folder) }
        let databaseURL = folder.appendingPathComponent("library.sqlite")
        let itemStore = VodItemStore(databaseURL: databaseURL)
        defer { itemStore.close() }
        let registry = RemoteDriveRegistry()
        registry.setProviders([VodDriveProvider(itemStore: itemStore, sources: { [] })], for: .vod)
        let library = MediaLibrary(databaseURL: databaseURL, drives: registry)
        defer { library.close() }

        let cases: [(title: String, year: Int?, episode: Int?, isFilm: Bool, position: Double)] = [
            ("86", nil, 3, false, 120),
            ("86", nil, 100, false, 0),
            ("300", nil, nil, true, 50),
            ("晴空物语", nil, nil, true, 0),
            ("时轨之门", 2020, 1, false, 60),
            ("时轨之门 (2024)", 2024, 2, false, 75),
            ("星环战记 第2季", 2024, 5, false, 90),
            ("A/B 100% #2? (Special)", 2023, 1, false, 30),
        ]
        var urls: [URL] = []
        for item in cases {
            let built = try #require(VodIdentity.stableSource(
                title: item.title,
                year: item.year,
                episodeNumber: item.episode,
                isFilm: item.isFilm
            ))
            let url = built.url
            urls.append(url)
            var source = try #require(MediaPersistence.source(forURL: url, drives: registry))
            source.title = built.title
            let resume = try #require(MediaPersistence.resumeSource(source))
            library.notePlaybackOpened(source: source, resumeSource: resume)
            library.saveResumePosition(source: resume, seconds: item.position, duration: 1_500)
        }

        let reader = HomeLibraryReader(databaseURL: databaseURL)
        defer { reader.close() }
        let rows = reader.rows()
        #expect(rows.count == cases.count)

        let model = HomeModelBuilder(fileExists: { _ in false }, acceptsRemote: { @Sendable in registry.owns($0) }).build(rows: rows)
        #expect(model.allTitles.count == 7)

        let numericSeries = try #require(model.allTitles.first { $0.displayTitle == "86" })
        #expect(numericSeries.kind == .series)
        #expect(Set(numericSeries.items.compactMap(\.episode)) == [3, 100])
        #expect(numericSeries.resumeItem.episode == 3 && numericSeries.resumeStartTime == 120)

        let numericFilm = try #require(model.allTitles.first { $0.displayTitle == "300" })
        #expect(numericFilm.kind == .film && numericFilm.year == nil)

        let plainFilm = try #require(model.allTitles.first { $0.displayTitle == "晴空物语" })
        #expect(plainFilm.kind == .film && plainFilm.year == nil)

        let series2020 = try #require(model.allTitles.first { $0.displayTitle == "时轨之门" && $0.year == 2020 })
        let series2024 = try #require(model.allTitles.first { $0.displayTitle == "时轨之门" && $0.year == 2024 })
        #expect(series2020.key != series2024.key)
        #expect(series2020.kind == .series && series2024.kind == .series)
        #expect(series2020.resumeItem.episode == 1 && series2024.resumeItem.episode == 2)

        let seasonSeries = try #require(model.allTitles.first { $0.displayTitle == "星环战记" })
        #expect(seasonSeries.kind == .series && seasonSeries.year == 2024)
        #expect(seasonSeries.resumeItem.season == 2 && seasonSeries.resumeItem.episode == 5)

        let specialSeries = try #require(model.allTitles.first { $0.year == 2023 })
        #expect(specialSeries.kind == .series && specialSeries.resumeItem.episode == 1 && specialSeries.resumeStartTime == 30)
    }

    @Test func urlCodecRoundTripsGeneratedIdentities() throws {
        let seed: UInt64 = ProcessInfo.processInfo.environment["FLAYER_PROP_SEED"].flatMap(UInt64.init) ?? 0x564F_4455_524C
        var rng = VodTestLCG(seed: seed)
        let titles = ["时轨之门", "星环战记", "晴空物语", "雾港的回声", "86", "300", "Signal 100% #2?", "A & B (Special)"]
        var filmCount = 0
        var seriesCount = 0
        var withYearCount = 0
        var withoutYearCount = 0
        var titleHits = Array(repeating: 0, count: titles.count)

        for iteration in 0..<250 {
            let titleIdx = rng.nextInt(upperBound: titles.count)
            titleHits[titleIdx] += 1
            let baseTitle = titles[titleIdx]
            let hasYear = rng.nextBool()
            if hasYear { withYearCount += 1 } else { withoutYearCount += 1 }
            let year: Int? = hasYear ? (1980 + rng.nextInt(upperBound: 50)) : nil
            let isFilm = rng.nextBool()
            if isFilm { filmCount += 1 } else { seriesCount += 1 }
            let episode = isFilm ? 0 : (1 + rng.nextInt(upperBound: 150))
            let key = VodIdentity.titleKey(title: baseTitle, year: year)
            let display = VodIdentity.displayName(title: baseTitle, year: year, episodeNumber: isFilm ? nil : episode, isFilm: isFilm)
            let identity = VodStableIdentity(titleKey: key, episodeNumber: episode, displayName: display)

            let encoded = try #require(VodURLCodec.encode(identity), "seed=\(seed) iter=\(iteration) identity=\(identity)")
            let decoded = try #require(VodURLCodec.decode(encoded), "seed=\(seed) iter=\(iteration) url=\(encoded)")
            #expect(decoded == identity, "seed=\(seed) iter=\(iteration) identity=\(identity) decoded=\(decoded)")
            let reencoded = try #require(VodURLCodec.encode(decoded), "seed=\(seed) iter=\(iteration)")
            #expect(reencoded == encoded, "seed=\(seed) iter=\(iteration) url=\(encoded)")
            // Persistence gate accepts every generated URL when marked with driveID = "vod".
            var source = MediaSource(url: encoded, kind: .url, title: display)
            source.driveID = VodIdentity.driveID
            let persisted = try #require(MediaPersistence.source(source), "seed=\(seed) iter=\(iteration) url=\(encoded)")
            #expect(persisted.url == encoded && persisted.driveID == VodIdentity.driveID)
        }

        // Guard against PRNG correlation/parity bugs leaving major input classes untested.
        #expect(filmCount > 0 && seriesCount > 0, "seed=\(seed) films=\(filmCount) series=\(seriesCount)")
        #expect(withYearCount > 0 && withoutYearCount > 0, "seed=\(seed) withYear=\(withYearCount) withoutYear=\(withoutYearCount)")
        #expect(titleHits.allSatisfy { $0 > 0 }, "seed=\(seed) titleHits=\(titleHits)")

        // Symmetric episode upper bound (999_999_999 succeeds, 1_000_000_000 rejected on encode).
        let maxEp = VodStableIdentity(titleKey: "abcdef012345", episodeNumber: VodURLCodec.maxEpisodeNumber, displayName: "时轨之门")
        let maxEncoded = try #require(VodURLCodec.encode(maxEp))
        #expect(VodURLCodec.decode(maxEncoded) == maxEp)
        #expect(VodURLCodec.encode(.init(titleKey: "abcdef012345", episodeNumber: VodURLCodec.maxEpisodeNumber + 1, displayName: "时轨之门")) == nil)

        // Invalid inputs are rejected cleanly.
        #expect(VodURLCodec.encode(.init(titleKey: "", episodeNumber: 1, displayName: "时轨之门")) == nil)
        #expect(VodURLCodec.encode(.init(titleKey: "abc/def", episodeNumber: 1, displayName: "时轨之门")) == nil)
        #expect(VodURLCodec.encode(.init(titleKey: "abcdef012345", episodeNumber: -1, displayName: "时轨之门")) == nil)
        #expect(VodURLCodec.encode(.init(titleKey: "abcdef012345", episodeNumber: 1, displayName: "a/b")) == nil)
        #expect(VodURLCodec.encode(.init(titleKey: "abcdef012345", episodeNumber: 1, displayName: "..")) == nil)
        #expect(VodURLCodec.decode(URL(string: "https://example.invalid/abcdef012345/1/media/test")!) == nil)
        #expect(VodURLCodec.decode(URL(string: "flayer-vod://title/abcdef012345/1/media/test?x=1")!) == nil)
        #expect(VodURLCodec.decode(URL(string: "flayer-vod://title/abcdef012345/1/media/test#frag")!) == nil)
        #expect(VodURLCodec.decode(URL(string: "flayer-vod://user@title/abcdef012345/1/media/test")!) == nil)
        #expect(VodURLCodec.decode(URL(string: "flayer-vod://title/abcdef012345/01/media/test")!) == nil)
    }
}

/// Seeded SplitMix64 generator for property tests (full-width bit mixing, no low-bit parity lock).
struct VodTestLCG {
    var state: UInt64
    init(seed: UInt64) { self.state = seed }
    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func nextInt(upperBound: Int) -> Int {
        guard upperBound > 0 else { return 0 }
        return Int(nextUInt64() % UInt64(upperBound))
    }
    mutating func nextBool() -> Bool { (nextUInt64() >> 63) == 1 }
}
