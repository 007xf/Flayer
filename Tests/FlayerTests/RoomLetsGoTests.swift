import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// A page or a tile that is closed leaves the memory with everything it holds. One that hands an object of its own (its click resolver, its memo) a closure
/// that calls a method of the view keeps itself, its model and all its pictures for as long as the application runs.
@Suite("What is closed is let go", .serialized)
@MainActor struct RoomLetsGoTests {
    /// Whether something only the view holds is gone once the window is closed.
    private func isLetGo(_ size: CGSize = CGSize(width: 900, height: 600), _ view: (NSImage) throws -> some View) async throws -> Bool {
        weak var held: NSImage?
        do {
            let object = NSImage(size: NSSize(width: 4, height: 4))
            held = object
            let stage = await RoomPageStage(try view(object), size: size)
            await stage.settle(20)
            #expect(held != nil)
            stage.close()
        }
        for _ in 0..<400 where held != nil {
            autoreleasepool { _ = RunLoop.main.run(mode: .default, before: .distantPast) }
            try await Task.sleep(for: .milliseconds(5))
        }
        return held == nil
    }

    private func withHome(_ run: (FlayerHomeService) async throws -> Void) async throws {
        let rig = try HomeLibraryRig(label: "lets-go"); defer { rig.finish() }
        try await run(FlayerHomeService(library: rig.library, preferences: FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json")), online: nil,
                                        builder: HomeFixtures.builder, isPassive: true))
    }

    private var files: [TitleDetailFile] {
        (1...12).map { TitleDetailFile(id: $0, url: URL(string: "https://drive.invalid/S01/E\($0).mkv")!, title: "时轨之门", season: 1, episode: Int($0), duration: 1800, watched: false) } // l10n-ignore
    }

    @Test func thePageOfATitle() async throws {
        let fixture = try PlayerChromeFixture(), title = HomeFixtures.title("时轨之门.mkv") // l10n-ignore
        defer { withExtendedLifetime(fixture) {} }
        let local = TitleDetailLocal(titleKey: title.key, displayTitle: title.displayTitle, kind: .series, files: files)
        let isGone = try await isLetGo { held in
            TitleDetailScreen(session: fixture.session, title: title, layout: HomeLayout.frame(windowWidth: 900), height: 600,
                              fixture: TitleDetailFixture(local: local, frames: [files[0].url: held], drives: RemoteDriveRegistry()), selectPage: { _ in _ = held })
        }
        #expect(isGone)
    }

    @Test func thePageOfAFileOnADrive() async throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        defer { withExtendedLifetime(fixture) {} }
        let local = TitleDetailLocal(titleKey: "fixture-drive", displayTitle: "时轨之门", kind: .series, files: files, pinnedFileID: 1, isDrive: true) // l10n-ignore
        let state = NASBrowserState(environment: NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: session.controller.playlist, open: { _ in }, openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "fixture") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] }))
        state.snapshotDetailFixture = TitleDetailFixture(local: local, drives: RemoteDriveRegistry())
        let entry = NetworkShareEntry(url: files[0].url, name: files[0].url.lastPathComponent, kind: .media, size: nil, modified: nil)
        let output = DriveTitleDetailSource.Output(local: local, driveName: "Drive", folderTitle: "时轨之门", sizes: [:], entries: [1: entry], sidecars: [], query: nil, season: 1, // l10n-ignore
                                                   posterSeed: "fixture", posterTitle: local.displayTitle)
        let level = DriveDetailLevel(entry: entry, binding: DriveDetailBinding(output: output, historyOn: { false }))
        let isGone = try await isLetGo { held in
            DriveDetailScreen(session: session, state: state, level: level, host: .page,
                              home: DriveHomeChrome(layout: HomeLayout.frame(windowWidth: 900, sidebarHidden: true), page: .drives, selectPage: { _ in _ = held }), size: CGSize(width: 900, height: 600))
        }
        #expect(isGone)
    }

    @Test func thePostersOfTheHomePage() async throws {
        try await withHome { home in
            let title = HomeFixtures.title("One.mkv")
            let wall = try await isLetGo { held in HomeTile(title: title, home: home, perform: { _, _ in _ = held }).frame(width: 160) }
            let recents = try await isLetGo { held in
                RecentsTile(row: RecentsRow(title), compact: false, captionLines: 1, art: RecentsArt(posters: home.posters), home: home, canAddToSeries: false,
                            perform: { _, _ in _ = held }, openDetail: { _, _ in }).frame(width: 240)
            }
            let still = try await isLetGo { held in Still(title: title, home: home, held: held) }
            #expect([wall, recents, still] == [true, true, true], "the wall, what was played last, and to go on watching")
        }
    }

    @Test func thePostersOfTheCinema() async throws {
        var entry = CinemaEntry(id: "one", sourceID: "s", title: "One", isFilm: true, category: .movie, stableURL: URL(fileURLWithPath: "/fixture/one.mkv", isDirectory: false))
        entry.availability = CinemaAvailability.available
        let title = CinemaTitle(id: "one", title: "One", year: 2014, category: .movie, entries: [entry], primaryEntryID: "one", watchProgress: nil)
        let isGone = try await isLetGo { held in
            var actions = CinemaPageActions()
            actions.play = { _, _ in _ = held }
            return CinemaTile(title: title, surface: .wall, artwork: CinemaArtwork(), actions: actions).frame(width: 160)
        }
        #expect(isGone)
    }

    /// Its search field stands in the window's top row, away from the page, and the page tells it what to do: that must not lead back to the page.
    @Test func thePageOfTheOnlineFilms() async throws {
        let page = try await isLetGo { held in
            var actions = VodPageActions()
            actions.open = { _ in _ = held }
            return VodPageBody(data: VodPageData(enabledSourceCount: 1), draft: .constant(""), search: VodSearchModel(), posters: { _ in nil }, actions: actions)
        }
        let fixture = try PlayerChromeFixture(), layout = HomeLayout.frame(windowWidth: 900)
        defer { withExtendedLifetime(fixture) {} }
        // The whole section with the page as it is in the window: what the page is told to do leads through both.
        let section = try await isLetGo { held in VodSectionView(session: fixture.session, layout: layout, page: .vod, selectPage: { _ in _ = held }) }
        #expect([page, section] == [true, true], "the page, and the section with the field")
    }

    private struct Still: View {
        let title: HomeTitle, home: FlayerHomeService, held: NSImage
        @FocusState private var key: String?
        @StateObject private var pending = FlayerLocal<String?>(nil)

        var body: some View {
            HomeStripPoster(title: title, isCurrent: false, home: home, choose: { [held] _ in _ = held }, perform: { _, _ in }, openDetail: { _ in }, selection: $key, pendingFocus: pending)
        }
    }
}
