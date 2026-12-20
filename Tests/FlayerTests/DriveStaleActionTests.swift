import Foundation
import Testing
@testable import Flayer

// All URLs are inert. Even remote resolution and folder listing go through in-memory fakes.
@MainActor @Suite struct DriveStaleActionTests {
    @MainActor private final class Events {
        var opens: [FlayerOpenRequest] = []
        var details: [NetworkShareEntry] = []
        var subtitles: [URL] = []
        var dismissals = 0
        var resolved: [NetworkShareEntry] = []
        var onResolve: (() -> Void)?

        func resolve(_ entry: NetworkShareEntry) {
            resolved.append(entry)
            let callback = onResolve
            onResolve = nil
            callback?()
        }
    }

    private struct Remote: RemoteDriveProvider {
        let id = "quarkfs"
        let displayName = "Fixture"
        let rootFolder = RemoteDriveFolder(url: URL(string: "https://drive.invalid/fixture/")!)
        let events: Events
        func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] { throw CancellationError() }
        func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL { throw CancellationError() }
        func ownership(of url: URL) -> Int? { url.host == "drive.invalid" ? 1 : nil }
        func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource {
            await events.resolve(entry)
            return stableSource(for: entry)
        }
    }

    @MainActor private struct Rig {
        let state: NASBrowserState
        let playlist: PlaylistStore
        let events: Events
        let watch = FakeDriveWatchStore()
        let listing = FakeDriveListing()
        let root: URL

        init(remote: Bool = false) {
            let events = Events(), drive = Remote(events: events)
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let playlist = PlaylistStore(fileURL: scratch.appendingPathComponent("queue.json"), preferences: nil, persistHistory: false)
            let environment = NASBrowserEnvironment(
                mounter: NetFSShareMounter(), playlist: playlist, open: { events.opens.append($0) },
                openItem: { _, _ in }, loadSubtitle: { events.subtitles.append($0) },
                makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
                probe: { _ in throw CancellationError() }, dismiss: { events.dismissals += 1 },
                mountedVolumes: { [] }, drives: { [drive] }, sleep: { _ in throw CancellationError() })
            self.events = events
            self.playlist = playlist
            self.root = remote ? drive.rootFolder.url : scratch
            state = NASBrowserState(environment: environment, services: .fakes(listing: listing, watch: watch))
            state.recordsHistory = { true }
            state.openDetail = { events.details.append($0) }
        }

        func seed(_ rows: [NetworkShareEntry], loading: Bool = false) {
            let place: NASBrowserState.Place = root.isFileURL ? .volume(root) : .drive("quarkfs")
            let target: NASBrowserState.Target = root.isFileURL ? .folder(root) : .remote(RemoteDriveFolder(url: root))
            state.seedForSnapshot(selection: place, path: [.init(title: "Fixture", target: target)], files: rows, loading: loading)
        }

        func row(_ path: String, kind: NetworkShareEntry.Kind = .media, change: String = "") -> NetworkShareEntry {
            var row = NetworkShareEntry(url: root.appendingPathComponent(path, isDirectory: false),
                                        name: change == "name" ? "renamed.mkv" : path, kind: kind,
                                        size: change == "size" ? 101 : 100,
                                        modified: Date(timeIntervalSince1970: change == "modified" ? 101 : 100))
            row.itemID = change == "itemID" ? "other" : nil
            row.etag = change == "etag" ? "v2" : "v1"
            row.helperFrameScope = .verified(change == "helper" ? "second" : "first")
            if change == "listing" { row.helperFrameScope = .listing(UUID()) }
            if change == "noScope" { row.helperFrameScope = nil }
            return row
        }
    }

    private func until(_ done: () -> Bool) async throws {
        if await wait(until: done) { return }
        throw MPVBackendError.timedOut
    }

    @Test(arguments: ["removed", "folder", "subtitle", "name", "size", "modified", "itemID", "etag", "helper", "listing", "noScope"])
    func deferredActionsCannotTargetASuccessor(_ change: String) async throws {
        let rig = Rig(), state = rig.state
        let old = rig.row("Old.mkv"), kept = rig.row("Kept.mkv")
        rig.seed([old, kept])
        let kind: NetworkShareEntry.Kind = change == "folder" ? .folder : (change == "subtitle" ? .subtitle : .media)
        let next = rig.row("Old.mkv", kind: kind, change: change)
        rig.seed(change == "removed" ? [kept] : [next, kept])
        state.selectAll(in: state.files)
        state.setFocusedID(kept.id)
        let selected = state.itemSelection

        state.play(old)
        state.playQueue(old, queue: [old, kept], fromStart: false)
        state.playFromStart(old, queue: [old, kept])
        state.playSelection(in: [old])
        state.activate(old)
        state.click(old, command: false, shift: false, clickCount: 1, in: [old], mediaIsOpen: false, fromMouse: true)
        state.click(old, command: false, shift: false, clickCount: 2, in: [old], mediaIsOpen: false)
        state.click(old, command: true, shift: false, clickCount: 1, in: [old], mediaIsOpen: false)
        state.mark([old], watched: true)
        state.markSelection(in: [old], watched: true)
        #expect(state.focusedID == kept.id && state.itemSelection == selected)
        #expect(rig.events.opens.isEmpty && rig.events.details.isEmpty && rig.events.dismissals == 0)
        #expect(rig.playlist.items.isEmpty && rig.events.subtitles.isEmpty)
        #expect(state.selectedEntries(in: [old, kept]) == [kept])

        state.mark([kept], watched: false)
        try await until { rig.watch.marks.contains { !$0.watched } }
        #expect(rig.watch.marks.count == 1)
        #expect(rig.watch.marks.first?.paths == [kept.url.standardizedFileURL.path])
    }

    @Test func mixedQueuesAndMarksRetainOnlyUnchangedNeighboursInCallerOrder() async throws {
        let rig = Rig(), state = rig.state
        let old = rig.row("A.mkv"), next = rig.row("A.mkv", change: "etag"), removed = rig.row("Gone.mkv")
        let b = rig.row("B.mkv"), c = rig.row("C.mp3"), subtitle = rig.row("C.srt", kind: .subtitle)
        let captured = [old, c, removed, subtitle, b]
        rig.seed(captured)
        // The refresh lands after the synchronous call, before its main-actor task can write.
        state.mark(captured, watched: true)
        rig.seed([next, b, c, subtitle])
        try await until { !rig.watch.marks.isEmpty }
        let expectedPaths = [c, b].map { $0.url.standardizedFileURL.path }
        #expect(rig.watch.marks.first?.paths == expectedPaths)
        state.selectAll(in: state.files)
        state.markSelection(in: captured, watched: false)
        try await until { rig.watch.marks.count == 2 }
        #expect(rig.watch.marks.last?.paths == expectedPaths && rig.watch.marks.last?.watched == false)

        state.playQueue(b, queue: captured, fromStart: false)
        #expect(rig.playlist.items.map(\.url) == [c.url, b.url] && rig.playlist.currentIndex == 1)
        state.selectAll(in: state.files)
        state.playSelection(in: captured)
        #expect(rig.playlist.items.map(\.url) == [c.url, b.url] && rig.playlist.currentIndex == 0)
        state.playFromStart(next)
        #expect(rig.events.opens.count == 3 && rig.events.opens.last?.startTime == 0)
        #expect(rig.playlist.items.map(\.url) == [next.url, b.url, c.url])
        state.click(next, command: false, shift: false, clickCount: 1, in: state.files, mediaIsOpen: false)
        #expect(rig.events.details == [next])
    }

    @Test func removingTheLastRowDoesNotEnableStandaloneQueues() {
        let rig = Rig(), state = rig.state
        let item = rig.row("Last.mkv")
        state.playQueue(item, queue: [item], fromStart: false)
        #expect(rig.events.opens.count == 1)
        rig.seed([item])
        rig.seed([])
        state.play(item, queue: [item])
        state.playQueue(item, queue: [item], fromStart: false)
        state.playFromStart(item, queue: [item])
        #expect(rig.events.opens.count == 1 && rig.events.dismissals == 1)
    }

    @Test func staleFoldersAndSubtitlesDoNotNavigateListOrLoad() async throws {
        let rig = Rig(), state = rig.state
        let old = rig.row("Season", kind: .folder), next = rig.row("Season", kind: .folder, change: "itemID")
        let subtitle = rig.row("Old.srt", kind: .subtitle)
        let child = rig.row("Season/Episode.mkv")
        rig.listing.setEntries([child], for: next.url)
        rig.seed([old, subtitle])
        state.markVideos(inFolder: old, watched: true)
        rig.seed([next])
        state.click(old, command: false, shift: false, clickCount: 1, in: [old], mediaIsOpen: true)
        state.click(subtitle, command: false, shift: false, clickCount: 1, in: [subtitle], mediaIsOpen: true)
        state.markVideos(inFolder: old, watched: true)
        #expect(state.path.count == 1 && rig.events.subtitles.isEmpty)
        state.markVideos(inFolder: next, watched: true)
        try await until { state.folderFacts[next.url]?.allWatched == true }
        #expect(rig.listing.listed.count == 1 && rig.listing.listed.first?.itemID == next.itemID)
        #expect(rig.watch.marks.count == 1 && rig.watch.marks.first?.paths == [child.url.standardizedFileURL.path])
    }

    @Test func remoteActionsCheckBothBeforeAndAfterResolution() async throws {
        let rig = Rig(remote: true), state = rig.state
        let old = rig.row("Old.mkv"), next = rig.row("Old.mkv", change: "helper"), kept = rig.row("Kept.mkv")
        rig.seed([old, kept])
        rig.events.onResolve = { rig.seed([next, kept], loading: true) }
        state.playQueue(old, queue: [old], fromStart: false)
        try await until { !state.loading }
        #expect(rig.events.resolved == [old] && rig.events.opens.isEmpty && rig.playlist.items.isEmpty)
        state.playFromStart(old, queue: [old, kept])
        #expect(!state.loading)
        state.playQueue(kept, queue: [old, kept], fromStart: false)
        try await until { !state.loading }
        #expect(rig.events.resolved == [old, kept])
        #expect(rig.events.opens.count == 1 && rig.playlist.items.map(\.url) == [kept.url])
    }
}
