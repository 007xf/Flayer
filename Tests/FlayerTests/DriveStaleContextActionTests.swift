import Foundation
import Testing
@testable import Flayer

/// The context-menu side of the stale-action rules (spec 6.5, L6): what a menu action does when the list moved on after the menu was built.
extension DriveStaleActionTests {
    private static let ctxBase = "https://drive.example/dav/Deep%20Sea/S01/"

    private func entry(_ name: String, _ kind: NetworkShareEntry.Kind = .media, size: Int64? = 1_000_000) -> NetworkShareEntry {
        NetworkShareEntry(url: URL(string: Self.ctxBase + name.replacingOccurrences(of: " ", with: "%20"))!, name: name, kind: kind, size: size, modified: nil)
    }

    private final class CtxRecorder {
        var stale = 0
        var copied: [String] = []
        var added: [DriveCinemaTarget] = []
        var removed: [String] = []
        var opened: [FlayerOpenRequest] = []
        var details: [String] = []
        var hooks: DriveContextHooks {
            DriveContextHooks(showStale: { self.stale += 1 }, copy: { self.copied.append($0) }, addToCinema: { self.added.append($0) },
                              removeFromCinema: { _, name in self.removed.append(name) })
        }
    }

    @MainActor private struct CtxRig {
        let state: NASBrowserState
        let watch: FakeDriveWatchStore
        let log: CtxRecorder
        let folder: URL

        init(files: [NetworkShareEntry]) throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-DriveStale-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let log = CtxRecorder()
            let environment = NASBrowserEnvironment(
                mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: folder.appendingPathComponent("queue.json")),
                open: { log.opened.append($0) }, openItem: { _, _ in }, loadSubtitle: { _ in },
                makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
                probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] })
            watch = FakeDriveWatchStore()
            state = NASBrowserState(environment: environment, services: .fakes(watch: watch))
            self.log = log
            seed(files)
            state.recordsHistory = { true }
            state.openDetail = { log.details.append($0.name) }
        }

        func seed(_ files: [NetworkShareEntry]) {
            let root = RemoteDriveFolder(url: URL(string: "https://drive.example/dav/")!)
            let current = RemoteDriveFolder(url: URL(string: "https://drive.example/dav/Deep%20Sea/S01/")!)
            state.seedForSnapshot(selection: .drive("webdav-home"), path: [.init(title: "Home", target: .remote(root)), .init(title: "S01", target: .remote(current))], files: files)
        }

        func run(_ action: DriveMenuAction, _ target: NetworkShareEntry, in entries: [NetworkShareEntry]) {
            state.runContextAction(action, entry: target, in: entries, mediaIsOpen: false, hooks: log.hooks)
        }

        func clean() { try? FileManager.default.removeItem(at: folder) }
    }

    // MARK: The verdict

    @Test func theVerdictTableFollowsTheSpec() {
        let single: [DriveMenuAction] = [.open, .play, .playFromStart, .showDetail, .mark(watched: true), .markFolderVideos(watched: false), .addToCinema, .removeFromCinema]
        for action in single {
            #expect(DriveStaleActionRules.verdict(action, isCurrent: true, listedName: "a", selectionIsEmpty: true) == .run, "\(action)")
            #expect(DriveStaleActionRules.verdict(action, isCurrent: false, listedName: "a", selectionIsEmpty: false) == .stale, "\(action)")
        }
        for action in [DriveMenuAction.playSelection, .markSelection(watched: true)] {
            #expect(DriveStaleActionRules.verdict(action, isCurrent: false, listedName: nil, selectionIsEmpty: false) == .run, "\(action)")
            #expect(DriveStaleActionRules.verdict(action, isCurrent: true, listedName: "a", selectionIsEmpty: true) == .stale, "\(action)")
        }
        #expect(DriveStaleActionRules.verdict(.copyName, isCurrent: false, listedName: "New.mp4", selectionIsEmpty: true) == .copy("New.mp4"))
        #expect(DriveStaleActionRules.verdict(.copyName, isCurrent: true, listedName: nil, selectionIsEmpty: true) == .stale, "the row left the list")
    }

    // MARK: Through the browser

    @Test func everySideEffectActionOnAChangedRowDoesNothingAndSaysSo() async throws {
        let video = entry("Deep Sea S01E01.mp4"), folder = entry("Extras", .folder, size: nil)
        let rig = try CtxRig(files: [folder, video])
        defer { rig.clean() }
        // The listing refreshed behind the open menu: the same address, a different size.
        let changedVideo = entry("Deep Sea S01E01.mp4", size: 2_000_000), changedFolder = NetworkShareEntry(url: folder.url, name: "Extras", kind: .folder, size: nil, modified: Date(timeIntervalSince1970: 5))
        rig.seed([changedFolder, changedVideo])
        let actions: [(DriveMenuAction, NetworkShareEntry)] = [
            (.open, video), (.play, video), (.playFromStart, video), (.showDetail, video), (.mark(watched: true), video),
            (.markFolderVideos(watched: true), folder), (.addToCinema, video), (.removeFromCinema, folder),
        ]
        for (action, target) in actions { rig.run(action, target, in: [changedFolder, changedVideo]) }
        for _ in 0..<50 { await Task.yield() }
        #expect(rig.log.stale == actions.count, "each one said so")
        #expect(rig.log.opened.isEmpty && rig.log.details.isEmpty && rig.log.added.isEmpty && rig.log.removed.isEmpty, "none of them reached its effect")
        #expect(rig.watch.marks.isEmpty, "no call to the watch store")
        #expect(rig.log.copied.isEmpty)
    }

    @Test func aRowThatIsStillTheSameRunsAndItsNeighbourChangingDoesNotStopIt() async throws {
        let video = entry("Deep Sea S01E01.mp4"), neighbour = entry("Deep Sea S01E02.mp4")
        let rig = try CtxRig(files: [video, neighbour])
        defer { rig.clean() }
        let changedNeighbour = entry("Deep Sea S01E02.mp4", size: 5)
        rig.seed([video, changedNeighbour])
        rig.run(.showDetail, video, in: [video, changedNeighbour])
        rig.run(.mark(watched: true), video, in: [video, changedNeighbour])
        try await ctxYieldUntil { !rig.watch.marks.isEmpty }
        #expect(rig.log.stale == 0 && rig.log.details == ["Deep Sea S01E01.mp4"])
        #expect(rig.watch.marks.count == 1 && rig.watch.marks[0].paths == [video.url.absoluteString])
        rig.run(.addToCinema, video, in: [video, changedNeighbour])
        #expect(rig.log.added == [.remoteFile(driveID: "webdav-home", entry: video)])
        rig.run(.showDetail, neighbour, in: [video, changedNeighbour])
        #expect(rig.log.stale == 1, "the neighbour that changed is the stale one")
    }

    @Test func copyNameTakesTheNameListedNowAndAGoneRowCopiesNothing() throws {
        let old = entry("Deep Sea S01E01.mp4"), other = entry("Deep Sea S01E02.mp4")
        let rig = try CtxRig(files: [old, other])
        defer { rig.clean() }
        let renamed = NetworkShareEntry(url: old.url, name: "Deep Sea S01E01 (fixed).mp4", kind: .media, size: old.size, modified: nil)
        rig.seed([renamed, other])
        rig.run(.copyName, old, in: [renamed, other])
        #expect(rig.log.copied == ["Deep Sea S01E01 (fixed).mp4"] && rig.log.stale == 0)
        rig.run(.copyName, other, in: [renamed, other])
        #expect(rig.log.copied.last == "Deep Sea S01E02.mp4", "an unchanged neighbour copies its own name")
        rig.seed([other])
        rig.run(.copyName, old, in: [other])
        #expect(rig.log.copied.count == 2 && rig.log.stale == 1, "the row is no longer listed: nothing is copied and the person is told")
    }

    @Test func selectionActionsRunOnWhatIsStillSelectedAndListed() async throws {
        let a = entry("Deep Sea S01E01.mp4"), b = entry("Deep Sea S01E02.mp4")
        let rig = try CtxRig(files: [a, b])
        defer { rig.clean() }
        rig.run(.markSelection(watched: true), a, in: [a, b])
        #expect(rig.log.stale == 1, "nothing is selected")
        rig.state.click(a, command: true, shift: false, clickCount: 1, in: [a, b], mediaIsOpen: false)
        rig.run(.markSelection(watched: true), a, in: [a, b])
        try await ctxYieldUntil { !rig.watch.marks.isEmpty }
        #expect(rig.log.stale == 1 && rig.watch.marks[0].paths == [a.url.absoluteString])
    }

    @Test func theNoticeIsTheSpecifiedSentence() {
        #expect(DriveStaleActionRules.notice == FL("这一项已更新，请重新选择"))
        FlayerL10n.$override.withValue(.en) { #expect(DriveStaleActionRules.notice == "This item has changed. Please choose it again.") }
    }
}

@MainActor private func ctxYieldUntil(_ condition: () -> Bool) async throws {
    if await wait(until: condition) { return }
    throw MPVBackendError.timedOut
}
