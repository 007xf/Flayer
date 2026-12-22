import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite("Complete Cinema shelf grids")
struct CinemaShelfScopeGridTests {
    private let gate = "时轨之门", star = "星环战记", sky = "晴空物语", harbor = "雾港的回声" // l10n-ignore

    private func catalog() -> CinemaHomeSnapshot {
        var entries: [CinemaEntry] = []
        let feed = UUID()
        for i in 1...60 {
            let played = Date(timeIntervalSince1970: Double(i))
            let added = Date(timeIntervalSince1970: Double(61 - i))
            let file = "\(gate) \(i)", vod = "\(star) \(i)", creator = "\(sky) \(i)"
            entries.append(CinemaEntry(id: "f\(i)", title: file, isFilm: true, addedAt: added, identityKey: "file-\(i)",
                                       watchProgress: 0.3, lastPlayedAt: played))
            entries.append(CinemaEntry(id: "v\(i)", title: vod, isFilm: true, vod: CinemaVODSnapshot(titleKey: "v\(i)", title: vod, isFilm: true),
                                       addedAt: added))
            entries.append(CinemaEntry(id: "c\(i)", title: creator, category: .creatorVideo,
                                       creator: CinemaCreatorSnapshot(feedID: feed, feedName: sky, itemID: "c\(i)", title: creator,
                                                                     hasMedia: true, canOpenOriginal: false), addedAt: added))
        }
        // An unavailable file with progress must not appear on Continue Watching.
        entries.append(CinemaEntry(id: "unavailable", title: harbor, isFilm: true, isAvailable: false,
                                   addedAt: .distantPast, watchProgress: 0.4, lastPlayedAt: .distantFuture))
        return CinemaCatalogBuilder.build(CinemaCatalogInput(entries: entries))
    }

    @Test func eachOverflowJumpShowsExactlyTheSixtyTitlesOfItsUncutShelf() throws {
        let snap = catalog()
        var input = CinemaPageInput(hasLoadedOnce: true, allTitles: snap.allTitles, filteredTitles: snap.allTitles, shelves: snap.shelves)
        let page = CinemaPageData.make(input)
        for kind in [CinemaShelfKind.continueWatching, .creatorPicks, .vodPicks] {
            let shelf = try #require(snap.shelves.first { $0.kind == kind })
            let row = try #require(page.shelves.first { $0.kind == kind })
            #expect(shelf.titles.count == 60)
            #expect(page.shelfTotalCounts[row.id] == 60 && row.titles.count == 40)
            #expect(CinemaPageRules.showsAll(row, totalCount: 60, visibleCount: 40))
            #expect(!CinemaPageRules.showsAll(row, totalCount: 60, visibleCount: 60))
            let jump = try #require(CinemaPageRules.jump(for: kind))
            input.state = CinemaPageRules.apply(jump, to: CinemaFilterState()).state
            input.filteredTitles = CinemaCatalogBuilder.filtered(snap.allTitles, by: input.state.filter, shelfScope: input.state.shelfScope)
            let grid = CinemaPageData.make(input)
            #expect(grid.showsGrid && grid.state.activeCount == 1 && grid.state.hasChanges && grid.filterMenu.canReset)
            #expect(grid.gridTitles.map(\.id) == shelf.titles.map(\.id))
            #expect(grid.summary.text.contains(CinemaPageRules.shelfTitle(shelf)))
            if kind == .continueWatching {
                #expect(grid.gridTitles.first?.title == "\(gate) 60")
                input.state.filter.sortOrder = .title
                let sorted = CinemaCatalogBuilder.filtered(snap.allTitles, by: input.state.filter, shelfScope: input.state.shelfScope)
                #expect(sorted.count == 60 && sorted.first?.title == "\(gate) 1")
            }
        }
        #expect(CinemaPageRules.jump(for: .other) == nil)
    }

    @Test func disabledCreatorsNeitherOfferANorRetainAPageScope() throws {
        let snap = catalog()
        #expect(CinemaPageRules.jump(for: .creatorPicks, creatorOn: false) == nil)
        let active = CinemaPageRules.apply(try #require(CinemaPageRules.jump(for: .creatorPicks)), to: CinemaFilterState()).state
        let input = CinemaPageInput(hasLoadedOnce: true, allTitles: snap.allTitles, filteredTitles: snap.allTitles,
                                    shelves: snap.shelves, state: active, creatorOn: false)
        let page = CinemaPageData.make(input)
        #expect(!page.showsGrid && !page.state.hasFilter && page.state.shelfScope == nil)
        #expect(!page.shelves.contains { $0.kind == .creatorPicks })
    }

    @Test func picksLookBeyondThePrimaryEntryAndDoNotHideMixedTitles() {
        let file = CinemaEntry(id: "file", title: gate, isFilm: true)
        let vod = CinemaEntry.vod(CinemaVODSnapshot(titleKey: "v", title: gate, isFilm: true))
        let creator = CinemaEntry.creator(CinemaCreatorSnapshot(feedID: UUID(), feedName: sky, itemID: "c", title: gate,
                                                               hasMedia: true, canOpenOriginal: false))
        let mixed = CinemaTitle(id: "mix", title: gate, category: .movie, entries: [file, vod, creator], primaryEntryID: file.id)
        #expect(CinemaCatalogBuilder.matches(mixed, scope: .vodPicks))
        #expect(CinemaCatalogBuilder.matches(mixed, scope: .creatorPicks))
        #expect(!CinemaCatalogBuilder.matches(mixed, scope: .continueWatching))
        #expect(!CinemaPageRules.visible([mixed], creatorOn: false).isEmpty)
    }

    @Test func duplicateShelfIDKeepsTheFirstShelfAndCount() {
        let title = CinemaTitle(id: "a", title: gate, category: .movie, entries: [])
        let first = CinemaShelf(id: "repeated", title: gate, titles: [title], kind: .movies)
        let second = CinemaShelf(id: "repeated", title: star, titles: [title, title], kind: .series)
        let page = CinemaPageData.make(CinemaPageInput(hasLoadedOnce: true, allTitles: [title], shelves: [first, second]))
        #expect(page.shelves == [first] && page.shelfTotalCounts["repeated"] == 1)
    }

    private struct NoVolumes: CinemaVolumeProbing {
        func mountedVolumes() -> [CinemaVolume] { [] }
    }

    @Test func realServiceResetsScopeWithoutChangingEncodedPreferences() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("flayer-ui-scope-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let db = root.appendingPathComponent("library.sqlite")
        let drives = RemoteDriveRegistry()
        let library = MediaLibrary(databaseURL: db, drives: drives)
        defer { library.close() }
        let prefs = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs.json"), mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.vodEnabled = false
        let resolver = CinemaVolumeResolver(probe: NoVolumes())
        let store = try CinemaStore(path: db.path, volumeResolver: resolver, artworkDirectories: library.artworkDirectories)
        try store.addManualEntry(.vod(CinemaVODSnapshot(titleKey: "v1", title: star, isFilm: true)))
        try store.addManualEntry(.creator(CinemaCreatorSnapshot(feedID: UUID(), feedName: sky, itemID: "c1", title: sky,
                                                                 hasMedia: true, canOpenOriginal: false)))
        let posters = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true)
        let artwork = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { false }, isPassive: true,
                                           artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let service = CinemaService(library: library, store: store, volumeResolver: resolver, artwork: artwork, preferencesProvider: { prefs },
                                    drivesProvider: { drives }, mountedSharesProvider: { [] })
        await service.refresh().value
        #expect(service.lastError == nil && service.snapshot.allTitles.count == 2)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let before = try encoder.encode(prefs.value)
        service.setShelfScope(.creatorPicks)
        #expect(service.shelfScope == nil)
        service.setShelfScope(.vodPicks)
        #expect(service.shelfScope == .vodPicks && service.filteredTitles.map(\.title) == [star])
        #expect(try encoder.encode(prefs.value) == before)
        service.resetFilters()
        #expect(service.shelfScope == nil && service.filter == CinemaFilter() && service.filteredTitles.count == 2)
        #expect(try encoder.encode(prefs.value) == before)
    }
}
