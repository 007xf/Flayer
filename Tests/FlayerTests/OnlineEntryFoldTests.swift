import Foundation
import Testing
@testable import Flayer

/// Decision 4: groups that resolved to the same online entry are one Home tile; the winner never depends on play order.
@Suite("Home: two keys, one online entry")
struct OnlineEntryFoldTests {
    private let builder = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in true })
    private let tv = PosterContentFacts(media: .tv, genreIDs: [16])
    private let movie = PosterContentFacts(media: .movie, genreIDs: [])

    private func identity(key: String, title: String = "时轨之门 0", kind: MediaTitleKind = .episode, episode: Int? = 1,
                          locked: Bool = false, provider: String = "tmdb", id: String = "9102", facts: PosterContentFacts?,
                          matched: String? = "时轨之门 0", matchedYear: Int? = 2018, source: ArtworkSource? = .online) -> HomeIdentity {
        // `.nfo` identities keep their key (a `.name` identity of another key is healed from the file name, which would
        // put both files under one key and prove nothing here).
        HomeIdentity(title: title, season: kind == .movie ? nil : 1, episode: episode, kind: kind, seriesKey: key,
                     source: .nfo, userLocked: locked, matchedTitle: matched, matchedYear: matchedYear, artworkSource: source,
                     provider: provider, providerID: id, contentFacts: facts)
    }

    private func row(_ id: Int64, _ path: String, daysAgo: Double, identity: HomeIdentity?, placement: MediaPlacementRecord? = nil) -> HomeMediaRow {
        HomeMediaRow(mediaID: id, url: URL(fileURLWithPath: path), libraryTitle: ((path as NSString).lastPathComponent as NSString).deletingPathExtension,
                     duration: 1440, lastPlayed: HomeFixtures.epoch.addingTimeInterval(-daysAgo * 86_400), resumePosition: 100,
                     identity: identity, placement: placement)
    }

    private func build(_ rows: [HomeMediaRow]) -> HomeModel {
        builder.build(rows: rows.sorted { $0.lastPlayed > $1.lastPlayed })
    }

    private let zero1 = "/Volumes/Drive/动漫/（2011）时轨之门/ 0/【01】【零点的回响】.mkv"
    private let zero2 = "/Volumes/Drive/动漫/（2011）时轨之门/ 0/【02】【闭合曲线的碑文】.mkv"

    /// F3: the locked 0.6.1 key and the automatic 0.6.2 key, one TMDB tv entry.
    private func f3Rows(lockedDaysAgo: Double = 2, automaticDaysAgo: Double = 1) -> [HomeMediaRow] {
        [
            row(1, zero1, daysAgo: lockedDaysAgo, identity: identity(key: "零点的回响", locked: true, facts: tv)),
            row(2, zero2, daysAgo: automaticDaysAgo, identity: identity(key: "时轨之门0", episode: 2, facts: tv)),
        ]
    }

    // MARK: F3

    @Test func f3TwoKeysBecomeOneTileWithBothFiles() throws {
        let model = build(f3Rows())
        #expect(model.allTitles.count == 1)
        let tile = try #require(model.allTitles.first)
        #expect(tile.key == "零点的回响", "the single user-locked group wins")
        #expect(Set(tile.memberKeys) == ["零点的回响", "时轨之门0"])
        #expect(tile.onlineFoldedMemberKeys == ["时轨之门0"])
        #expect(Set(tile.mediaIDs) == [1, 2])
        #expect(tile.isUserLocked, "a folded tile is locked when any member is")
        #expect(tile.displayTitle == "时轨之门 0")
        #expect(tile.caption == .episode(season: 1, episode: 2), "episode 2 was played more recently and is resumable")
    }

    @Test func winnerDoesNotDependOnPlayOrder() throws {
        // Neither group is locked; same dates and sizes. Only the matched title (base match) and the lexical order are left.
        func rows(_ firstDaysAgo: Double, _ secondDaysAgo: Double) -> [HomeMediaRow] {
            [
                row(1, zero1, daysAgo: firstDaysAgo, identity: identity(key: "零点的回响", facts: tv)),
                row(2, zero2, daysAgo: secondDaysAgo, identity: identity(key: "时轨之门0", episode: 2, facts: tv)),
            ]
        }
        var seen = Set<String>()
        for (a, b) in [(2.0, 1.0), (1.0, 2.0), (5.0, 0.1), (0.1, 5.0)] {
            let all = rows(a, b)
            for ordered in [all, all.reversed()] {
                let model = builder.build(rows: ordered.sorted { $0.lastPlayed > $1.lastPlayed })
                #expect(model.allTitles.count == 1)
                let tile = try #require(model.allTitles.first)
                let lead = try #require(tile.artworkItems.first)
                let ownIDs = tile.items.filter { $0.sourceKey == tile.key }.map { Optional($0.id) }
                #expect(ownIDs.contains(lead.mediaID), "the poster run starts from the winner's own files")
                seen.insert("\(tile.key)|\(tile.displayTitle)|\(lead.mediaID)")
            }
        }
        #expect(seen.count == 1, "\(seen)")
        #expect(seen.first?.hasPrefix("时轨之门0|") == true, "the key whose base matches the matched title")
    }

    @Test func aDatedKeyBeatsAnUndatedOneAndMoreItemsBeatFewer() throws {
        let dated = [
            row(1, zero1, daysAgo: 3, identity: identity(key: "零点的回响", facts: tv)),
            row(2, zero2, daysAgo: 2, identity: identity(key: "时轨之门0|2018", episode: 2, facts: tv)),
        ]
        #expect(build(dated).allTitles.first?.key == "时轨之门0|2018")
        // No date, no matching base: more items win, whatever was played last.
        let counted = [
            row(1, "/Volumes/Drive/a/01.mkv", daysAgo: 0.1, identity: identity(key: "alpha", facts: tv, matched: nil, matchedYear: nil)),
            row(2, "/Volumes/Drive/b/01.mkv", daysAgo: 3, identity: identity(key: "beta", episode: 1, facts: tv, matched: nil, matchedYear: nil)),
            row(3, "/Volumes/Drive/b/02.mkv", daysAgo: 4, identity: identity(key: "beta", episode: 2, facts: tv, matched: nil, matchedYear: nil)),
        ]
        let model = build(counted)
        #expect(model.allTitles.count == 1 && model.allTitles.first?.key == "beta")
    }

    @Test func twoLockedSameIDFoldDeterministically() throws {
        func rows(_ a: Double, _ b: Double) -> [HomeMediaRow] {
            [
                row(1, zero1, daysAgo: a, identity: identity(key: "零点的回响", locked: true, facts: tv)),
                row(2, zero2, daysAgo: b, identity: identity(key: "时轨之门0", episode: 2, locked: true, facts: tv)),
            ]
        }
        var keys = Set<String>()
        for (a, b) in [(2.0, 1.0), (1.0, 2.0)] {
            let model = build(rows(a, b))
            #expect(model.allTitles.count == 1)
            keys.insert(model.allTitles[0].key)
            #expect(model.allTitles[0].isUserLocked)
        }
        #expect(keys == ["时轨之门0"], "no single locked group: the base that matches the matched title decides, not play order")
    }

    // MARK: Guards

    @Test func filmNeverFoldsWithSeries() {
        let rows = [
            row(1, "/Volumes/Drive/s/Show S01E01.mkv", daysAgo: 2, identity: identity(key: "时轨之门|2011", title: "时轨之门", id: "42", facts: tv, matched: "时轨之门")),
            row(2, "/Volumes/Drive/f/Show (2011).mkv", daysAgo: 1, identity: identity(key: "雾港的回声|1995", title: "雾港的回声", kind: .movie, episode: nil, id: "42", facts: movie, matched: "雾港的回声")),
        ]
        let model = build(rows)
        #expect(model.allTitles.count == 2)
    }

    @Test func providerDiffers() {
        let rows = [
            row(1, zero1, daysAgo: 2, identity: identity(key: "零点的回响", provider: "tmdb", id: "42", facts: tv)),
            row(2, zero2, daysAgo: 1, identity: identity(key: "时轨之门0", episode: 2, provider: "bangumi", id: "42", facts: tv)),
        ]
        #expect(build(rows).allTitles.count == 2)
    }

    @Test func unknownMediaNeverFolds() {
        // A series by its kind, an online id, but no recorded media kind (no content facts, no match-cache media): not proof enough.
        let rows = [
            row(1, zero1, daysAgo: 2, identity: identity(key: "零点的回响", facts: nil)),
            row(2, zero2, daysAgo: 1, identity: identity(key: "时轨之门0", episode: 2, facts: nil)),
        ]
        #expect(build(rows).allTitles.count == 2)
        // The same rows with a known kind do fold (control).
        let known = [
            row(1, zero1, daysAgo: 2, identity: identity(key: "零点的回响", facts: tv)),
            row(2, zero2, daysAgo: 1, identity: identity(key: "时轨之门0", episode: 2, facts: tv)),
        ]
        #expect(build(known).allTitles.count == 1)
    }

    @Test func standaloneAndFilmPlacementNeverFold() {
        func films(_ role: MediaPlacementRole?) -> [HomeMediaRow] {
            let placement = role.map { MediaPlacementRecord(path: "/Volumes/Drive/b/Echo.mkv", role: $0) }
            return [
                row(1, "/Volumes/Drive/a/Harbor Echo (1995).mkv", daysAgo: 2,
                    identity: identity(key: "harborecho|1995", title: "Harbor Echo", kind: .movie, episode: nil, id: "77", facts: movie, matched: "雾港的回声", matchedYear: 1995)),
                row(2, "/Volumes/Drive/b/Echo.mkv", daysAgo: 1,
                    identity: identity(key: "雾港的回声|1995", title: "雾港的回声", kind: .movie, episode: nil, id: "77", facts: movie, matched: "雾港的回声", matchedYear: 1995),
                    placement: placement),
            ]
        }
        #expect(build(films(nil)).allTitles.count == 1, "control: two copies of one film under two keys are one tile")
        #expect(build(films(.standalone)).allTitles.count == 2)
        #expect(build(films(.film)).allTitles.count == 2)
    }

    @Test func splitUnitNeverFoldsIntoAnchorEvenWithAnchorID() throws {
        let anchor = "晴空物语|2009"
        let decision = SeriesUnitDecision(anchorKey: anchor, season: 2, decision: .split, provider: "tmdb", providerID: "100", media: .tv,
                                          matchedTitle: "晴空物语", matchedYear: 2009, userLocked: false)
        let unitArtwork = HomeUnitArtwork(userLocked: false, artworkSource: .online, provider: "tmdb", providerID: "100",
                                          matchedTitle: "晴空物语", matchedYear: 2009, contentFacts: tv)
        var s2 = row(2, "/Volumes/Drive/动漫/（2009）晴空物语/第二季/Sky Tale 2 [01].mkv", daysAgo: 1,
                     identity: HomeIdentity(title: "晴空物语", season: 2, episode: 1, kind: .episode, seriesKey: anchor, matchedTitle: "晴空物语", matchedYear: 2009,
                                            artworkSource: .online, provider: "tmdb", providerID: "100", contentFacts: tv))
        s2.unitDecision = decision
        s2.unitArtwork = unitArtwork
        let s1 = row(1, "/Volumes/Drive/动漫/（2009）晴空物语/第一季/Sky Tale S1 [01].mkv", daysAgo: 2,
                     identity: HomeIdentity(title: "晴空物语", season: 1, episode: 1, kind: .episode, seriesKey: anchor, matchedTitle: "晴空物语", matchedYear: 2009,
                                            artworkSource: .online, provider: "tmdb", providerID: "100", contentFacts: tv))
        let model = build([s1, s2])
        #expect(Set(model.allTitles.map(\.key)) == [anchor, anchor + "#s2"], "both tiles stay")
        #expect(model.allTitles.allSatisfy { $0.memberKeys.count == 1 })
    }

    @Test func isSeriesGuardBlocksFilmLikeTVUnitFromFoldingWithSeries() {
        // Equal provider ("tmdb"), equal media (.tv), equal providerID ("42"), differing only in `isSeries`.
        let seriesRow = row(1, "/Volumes/Drive/s/Show S01E01.mkv", daysAgo: 2,
                            identity: identity(key: "星环战记|2012", title: "星环战记", kind: .episode, episode: 1, id: "42", facts: tv, matched: "星环战记", matchedYear: 2012))
        var filmLikeTV = row(2, "/Volumes/Drive/s/OVA.mkv", daysAgo: 1,
                             identity: identity(key: "星环战记ova", title: "星环战记 OVA", kind: .episode, episode: 1, id: "42", facts: tv, matched: "星环战记", matchedYear: 2012))
        filmLikeTV.unitRole = "film"
        let model = build([seriesRow, filmLikeTV])
        #expect(model.allTitles.count == 2)
        #expect(model.allTitles.filter { $0.kind == .series }.count == 1)
        #expect(model.allTitles.filter { $0.kind == .film }.count == 1)
    }

    @Test func nonOnlineGeneratedArtworkWithProviderIDNeverFolds() {
        let rows = [
            row(1, zero1, daysAgo: 2, identity: identity(key: "零点的回响", id: "9102", facts: tv, source: .generated)),
            row(2, zero2, daysAgo: 1, identity: identity(key: "时轨之门0", episode: 2, id: "9102", facts: tv, source: .generated)),
        ]
        #expect(build(rows).allTitles.count == 2, "only `.online` artwork participates in Pass 3")
        // One `.online` and one `.generated` carrying the same provider id also stays separate.
        let mixed = [
            row(1, zero1, daysAgo: 2, identity: identity(key: "零点的回响", id: "9102", facts: tv, source: .online)),
            row(2, zero2, daysAgo: 1, identity: identity(key: "时轨之门0", episode: 2, id: "9102", facts: tv, source: .generated)),
        ]
        #expect(build(mixed).allTitles.count == 2)
    }

    @Test func networkKeysNeverFold() throws {
        // 1. Real unaccepted network stream URLs stay under `network-<id>` and never fold with each other or local tiles.
        let strictBuilder = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false })
        let net1 = HomeMediaRow(mediaID: 1, url: URL(string: "https://video.example.invalid/watch?v=1")!, libraryTitle: "晴空物语",
                                duration: 1440, lastPlayed: HomeFixtures.epoch.addingTimeInterval(-86_400), resumePosition: 100,
                                identity: identity(key: "network-1", title: "晴空物语", kind: .movie, episode: nil, locked: true, id: "42", facts: movie, matched: "晴空物语"))
        let net2 = HomeMediaRow(mediaID: 2, url: URL(string: "https://video.example.invalid/watch?v=2")!, libraryTitle: "晴空物语",
                                duration: 1440, lastPlayed: HomeFixtures.epoch.addingTimeInterval(-172_800), resumePosition: 100,
                                identity: identity(key: "network-2", title: "晴空物语", kind: .movie, episode: nil, locked: true, id: "42", facts: movie, matched: "晴空物语"))
        let localSameID = row(3, "/Volumes/Drive/f/Sky.mkv", daysAgo: 3,
                              identity: identity(key: "晴空物语", title: "晴空物语", kind: .movie, episode: nil, id: "42", facts: movie, matched: "晴空物语"))
        let strictModel = strictBuilder.build(rows: [net1, net2, localSameID])
        #expect(Set(strictModel.allTitles.map(\.key)) == ["network-1", "network-2", "晴空物语"])
        #expect(strictModel.allTitles.allSatisfy { $0.memberKeys.count == 1 && $0.onlineFoldedMemberKeys.isEmpty })

        // 2. N4: directly exercise Pass 3's `!isNetworkKey(group.key)` guard when a group with key `network-1` carries
        // active `.online` fold evidence (`tmdb/tv/42`). Control: swapping `network-1` for a non-network key folds into 1 tile.
        let pathA = "/Volumes/Drive/f/SkyA S01E01.mkv"
        let pathB = "/Volumes/Drive/f/SkyB S01E02.mkv"
        func makeFoldPair(firstTargetKey: String) -> HomeModel {
            let first = row(10, pathA, daysAgo: 2,
                            identity: identity(key: "晴空物语甲", title: "晴空物语甲", kind: .episode, episode: 1, id: "42", facts: tv, matched: "晴空物语"),
                            placement: MediaPlacementRecord(path: pathA, role: .episode, seriesKey: firstTargetKey))
            let second = row(11, pathB, daysAgo: 1,
                             identity: identity(key: "晴空物语乙", title: "晴空物语乙", kind: .episode, episode: 2, id: "42", facts: tv, matched: "晴空物语"))
            return build([first, second])
        }
        let guarded = makeFoldPair(firstTargetKey: "network-1")
        #expect(Set(guarded.allTitles.map(\.key)) == ["network-1", "晴空物语乙"], "Pass 3's !isNetworkKey guard blocks folding")
        #expect(guarded.allTitles.allSatisfy { $0.memberKeys.count == 1 && $0.onlineFoldedMemberKeys.isEmpty })

        let control = makeFoldPair(firstTargetKey: "晴空物语丙")
        #expect(control.allTitles.count == 1 && control.allTitles[0].onlineFoldedMemberKeys.count == 1,
                "control confirms identical rows fold when the key is not a network key")
    }

    @Test func absorbedGroupsPass1YearLessKeysStayOutOfWinnersArtworkItems() throws {
        // N3: Group B = 雾港的回声|2015 + Pass-1 undated 雾港的回声; Winner A = 时轨之门|2015 (single locked -> wins Pass 3).
        // B's Pass-1 undated key must NOT be treated as A's year-less key in `artworkItems`, and lock targets remain `[A, B.key]`.
        let rows = [
            row(1, "/Volumes/Drive/时轨之门 (2015)/S01E01.mkv", daysAgo: 3,
                identity: identity(key: "时轨之门|2015", title: "时轨之门", episode: 1, locked: true, id: "501", facts: tv, matched: "时轨之门")),
            row(2, "/Volumes/Drive/雾港的回声 (2015)/S01E02.mkv", daysAgo: 2,
                identity: identity(key: "雾港的回声|2015", title: "雾港的回声", episode: 2, locked: false, id: "501", facts: tv, matched: "时轨之门")),
            row(3, "/Volumes/Drive/雾港的回声 S01E05.mkv", daysAgo: 1,
                identity: identity(key: "雾港的回声", title: "雾港的回声", episode: 5, locked: false, id: "", facts: nil, source: nil)),
        ]
        let model = build(rows)
        #expect(model.allTitles.count == 1)
        let tile = try #require(model.allTitles.first)
        #expect(tile.key == "时轨之门|2015")
        #expect(tile.onlineFoldedMemberKeys == ["雾港的回声|2015"], "lock targets stay [title.key] + onlineFoldedMemberKeys (Ruling 2)")
        #expect(Set(tile.memberKeys) == ["时轨之门|2015", "雾港的回声|2015", "雾港的回声"])
        #expect(tile.absorbedFoldedKeys.contains("雾港的回声"))
        #expect(tile.artworkItems.map { $0.mediaID } == [1], "absorbed group's Pass-1 undated file must never enter winner's artworkItems")
    }

    @Test func aThirdGroupWithTheSameIDFoldsIntoOneOfTheTwoButNeverMixesAnchorAndUnit() throws {
        let anchor = "晴空物语|2009"
        let tvFacts = tv
        func ident(_ key: String, season: Int) -> HomeIdentity {
            HomeIdentity(title: "晴空物语", season: season, episode: 1, kind: .episode, seriesKey: key, matchedTitle: "晴空物语", matchedYear: 2009,
                         artworkSource: .online, provider: "tmdb", providerID: "100", contentFacts: tvFacts)
        }
        var unitRow = row(2, "/Volumes/Drive/动漫/（2009）晴空物语/第二季/Sky Tale 2 [01].mkv", daysAgo: 1, identity: ident(anchor, season: 2))
        unitRow.unitDecision = SeriesUnitDecision(anchorKey: anchor, season: 2, decision: .split, provider: "tmdb", providerID: "100", media: .tv)
        unitRow.unitArtwork = HomeUnitArtwork(artworkSource: .online, provider: "tmdb", providerID: "100", matchedTitle: "晴空物语", matchedYear: 2009, contentFacts: tvFacts)
        let rows = [
            row(1, "/Volumes/Drive/动漫/（2009）晴空物语/第一季/Sky Tale S1 [01].mkv", daysAgo: 3, identity: ident(anchor, season: 1)),
            unitRow,
            row(3, "/Volumes/Drive/其他/Sky Tale.mkv", daysAgo: 0.5, identity: ident("skytale", season: 1)),
        ]
        let model = build(rows)
        #expect(model.allTitles.count == 2)
        let unit = try #require(model.allTitles.first { $0.key == anchor + "#s2" })
        #expect(unit.isSplitUnit && unit.memberKeys == [anchor + "#s2"] && unit.onlineFoldedMemberKeys.isEmpty && unit.mediaIDs == [2])
        let anchorTile = try #require(model.allTitles.first { $0.key == anchor })
        #expect(!anchorTile.isSplitUnit && Set(anchorTile.memberKeys) == [anchor, "skytale"])
        #expect(anchorTile.onlineFoldedMemberKeys == ["skytale"] && Set(anchorTile.mediaIDs) == [1, 3])
    }

    @Test func splitUnitNeverFoldsWithExternalKeyOfSameOnlineIDUnderEitherWinnerOrder() throws {
        let anchor = "晴空物语|2009"
        let unitKey = anchor + "#s2"
        func makeRows(unitLocked: Bool, externalLocked: Bool) -> [HomeMediaRow] {
            var unitRow = row(2, "/Volumes/Drive/动漫/（2009）晴空物语/第二季/Sky Tale 2 [01].mkv", daysAgo: 2,
                              identity: HomeIdentity(title: "晴空物语", season: 2, episode: 1, kind: .episode, seriesKey: anchor,
                                                     source: .nfo, artworkSource: .online, provider: "tmdb", providerID: "100", contentFacts: tv))
            unitRow.unitDecision = SeriesUnitDecision(anchorKey: anchor, season: 2, decision: .split, provider: "tmdb", providerID: "200", media: .tv,
                                                      matchedTitle: "晴空物语2", matchedYear: 2013, userLocked: unitLocked)
            unitRow.unitArtwork = HomeUnitArtwork(userLocked: unitLocked, artworkSource: .online, provider: "tmdb", providerID: "200",
                                                  matchedTitle: "晴空物语2", matchedYear: 2013, contentFacts: tv)
            let external = row(3, "/Volumes/Drive/其他/晴空物语2/01.mkv", daysAgo: 1,
                               identity: identity(key: "晴空物语2|2013", title: "晴空物语2", episode: 1, locked: externalLocked,
                                                  id: "200", facts: tv, matched: "晴空物语2", matchedYear: 2013))
            return [unitRow, external]
        }
        // Order A: split unit is the single locked group (would have been Pass 3 leader if allowed to join).
        let modelA = build(makeRows(unitLocked: true, externalLocked: false))
        #expect(modelA.allTitles.count == 2)
        #expect(Set(modelA.allTitles.map(\.key)) == [unitKey, "晴空物语2|2013"])
        #expect(modelA.allTitles.allSatisfy { $0.memberKeys.count == 1 && $0.onlineFoldedMemberKeys.isEmpty })

        // Order B: external key is the single locked group (would have absorbed the split unit if allowed to join).
        let modelB = build(makeRows(unitLocked: false, externalLocked: true))
        #expect(modelB.allTitles.count == 2)
        #expect(Set(modelB.allTitles.map(\.key)) == [unitKey, "晴空物语2|2013"])
        #expect(modelB.allTitles.allSatisfy { $0.memberKeys.count == 1 && $0.onlineFoldedMemberKeys.isEmpty })
    }

    // MARK: Resolution of a folded key

    @Test func titleForKeyResolvesAbsorbedKey() throws {
        let model = build(f3Rows())
        let tile = try #require(model.title(forKey: "时轨之门0"))
        #expect(tile.key == "零点的回响")
        #expect(model.title(forKey: "零点的回响")?.key == "零点的回响")
        #expect(model.title(forKey: "没有这个") == nil)
    }
}

// MARK: - F3: the cause of the two keys (ArtworkStore.migrate061Identities)

@MainActor
@Suite("F3: the 0.6.1 migration reads a drive path the way everything else does", .serialized)
struct F3MigrationTests {
    private static let drive = "https://dav.example.invalid/"
    private static let zeroFolder = "动漫/（2011）时轨之门/ 0/"
    private static let ep1Name = "【01】【零点的回响】【HEVC 3840×2160 FLAC】.mkv"
    private static let ep2Name = "【02】【闭合曲线的碑文】【HEVC 3840×2160 FLAC】.mkv"

    /// The way the library stores a drive file: the percent-encoded URL string.
    private static func stored(_ name: String) -> String {
        drive + (zeroFolder + name).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!
    }

    private struct Rig {
        let root: URL
        let library: MediaLibrary
        let store: ArtworkStore
    }

    private func rig() throws -> Rig {
        let root = try ArtworkTestSupport.scratchFolder("f3")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let store = try ArtworkStore(databaseURL: library.databaseURL, directories: library.artworkDirectories)
        return Rig(root: root, library: library, store: store)
    }

    private func finish(_ r: Rig) {
        r.store.close()
        r.library.close()
        try? FileManager.default.removeItem(at: r.root)
    }

    private func insertMedia(_ r: Rig, _ path: String) throws -> Int64 {
        let database = try #require(r.library.database)
        let stamp = HomeFixtures.epoch.timeIntervalSince1970
        try database.run("""
            INSERT INTO media (path, title, kind, container, file_size, date_added, date_modified, last_played, play_count, duration, resume_position, watched)
            VALUES (?, ?, 'file', 'mkv', 1, ?, ?, ?, 1, 1440, 100, 0)
            """, [.text(path), .text((path as NSString).lastPathComponent), .real(stamp), .real(stamp), .real(stamp)])
        return database.lastInsertRowID
    }

    @Test func aStoredDriveURLParsesTheSameWithTheURLParserOnly() {
        let url = MediaLibrary.url(fromStored: Self.stored(Self.ep1Name))
        let right = MediaTitleParser.parse(url: url)
        #expect(right.titleKey == "时轨之门0", "parse(url:) decodes the path components")
        #expect(MediaTitleParser.parse(url: MediaLibrary.url(fromStored: Self.stored(Self.ep2Name))).titleKey == "时轨之门0")
        // The old line: the stored string itself as a path. Its components are still percent-encoded, so the key is another one.
        let old = MediaTitleParser.parse(path: Self.stored(Self.ep1Name))
        #expect(old.titleKey != "时轨之门0")
    }

    @Test func migrate061FixesPercentEncodedDriveKeysIdempotently() throws {
        let r = try rig()
        defer { finish(r) }
        let path1 = Self.stored(Self.ep1Name), path2 = Self.stored(Self.ep2Name)
        let id1 = try insertMedia(r, path1), id2 = try insertMedia(r, path2)
        let facts = PosterContentFacts(media: .tv, genreIDs: [16])

        // 0.6.1 state: episode 1 identified under the episode's title, with the hand match locked under that key.
        var old = MediaIdentityRecord(mediaID: id1, parsed: MediaTitleParser.parse(url: MediaLibrary.url(fromStored: path1)))
        old.seriesKey = "零点的回响"; old.kind = .movie; old.season = nil; old.episode = nil; old.title = "零点的回响"
        try r.store.saveIdentity(old)
        // 0.6.2 state: episode 2 under the composite key, with an automatic row on the same online entry.
        try r.store.saveIdentity(MediaIdentityRecord(mediaID: id2, parsed: MediaTitleParser.parse(url: MediaLibrary.url(fromStored: path2))))
        try r.store.lockMatch(key: "零点的回响", provider: "tmdb", providerID: "9102", contentFacts: facts, matchedTitle: "时轨之门 0", matchedYear: 2018)
        let picture = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 6))
        _ = try r.store.store(picture, key: "时轨之门0", source: .online, provider: "tmdb", providerID: "9102", contentFacts: facts,
                              matchedTitle: "时轨之门 0", matchedYear: 2018)
        #expect(r.store.record(forKey: "时轨之门0")?.userLocked == false)
        #expect(r.store.identity(mediaID: id1)?.seriesKey == "零点的回响")

        let first = r.store.migrate061Identities(persistHistory: true)
        #expect(first.migratedLockedEpisodeKeys == 1 && first.copiedLockedArtwork == 1)
        // The lock now sits on the composite key (replacing the automatic row), the old row stays for 0.6.1, episode 1 moved.
        let moved = try #require(r.store.record(forKey: "时轨之门0"))
        #expect(moved.userLocked && moved.providerID == "9102" && moved.matchedTitle == "时轨之门 0")
        let kept = try #require(r.store.record(forKey: "零点的回响"))
        #expect(kept.userLocked && kept.providerID == "9102")
        let identity1 = try #require(r.store.identity(mediaID: id1))
        #expect(identity1.seriesKey == "时轨之门0" && identity1.episode == 1)
        #expect(r.store.identity(mediaID: id2)?.seriesKey == "时轨之门0")

        // Idempotent.
        let second = r.store.migrate061Identities(persistHistory: true)
        #expect(second.migratedLockedEpisodeKeys == 0 && second.copiedLockedArtwork == 0 && second.healedEpisodes == 0)
        #expect(r.store.identity(mediaID: id1)?.seriesKey == "时轨之门0")
        #expect(r.store.record(forKey: "时轨之门0")?.fileName == moved.fileName)

        // And Home now shows one tile with both files.
        let reader = HomeLibraryReader(databaseURL: r.library.databaseURL)
        let model = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in true }).build(rows: reader.rows())
        #expect(model.allTitles.count == 1)
        #expect(Set(model.allTitles[0].mediaIDs) == [id1, id2])
        #expect(model.allTitles[0].key == "时轨之门0" && model.allTitles[0].isUserLocked)
    }

    @Test func historyOffMigratesNothing() throws {
        let r = try rig()
        defer { finish(r) }
        let id1 = try insertMedia(r, Self.stored(Self.ep1Name))
        var old = MediaIdentityRecord(mediaID: id1, parsed: MediaTitleParser.parse(url: MediaLibrary.url(fromStored: Self.stored(Self.ep1Name))))
        old.seriesKey = "零点的回响"
        try r.store.saveIdentity(old)
        let summary = r.store.migrate061Identities(persistHistory: false)
        #expect(summary.migratedLockedEpisodeKeys == 0 && summary.copiedLockedArtwork == 0)
        #expect(r.store.identity(mediaID: id1)?.seriesKey == "零点的回响")
    }
}
