import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

// Stage U4 of the drive browser: keys, menus, typing, the queue cap, a folder of thousands, the tile's layout at the largest text size
// (spec 1.2, 2.5, 3.2, 7, 8, 10 items 3, 8, 9). No real waiting: sleepers are injected.

private let base = "https://drive.example/dav/Library/"

private func entry(_ name: String, _ kind: NetworkShareEntry.Kind = .media, size: Int64? = 1_000_000, modified: Date? = nil) -> NetworkShareEntry {
    NetworkShareEntry(url: URL(string: base + name.replacingOccurrences(of: " ", with: "%20"))!, name: name, kind: kind, size: size, modified: modified)
}

@MainActor private func yieldUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<5_000 { if condition() { return }; await Task.yield() }
    throw MPVBackendError.timedOut
}

@MainActor private final class Sleeper {
    private var waiting: [CheckedContinuation<Void, Error>] = []
    private(set) var requested: [Duration] = []
    func sleep(_ duration: Duration) async throws {
        requested.append(duration)
        try await withCheckedThrowingContinuation { waiting.append($0) }
    }
    func release() { let next = waiting; waiting = []; for item in next { item.resume() } }
}

// MARK: - Keys (spec 1.2, 7; test 8)

@Suite struct DriveKeyboardTests {
    @Test func theGridMovesByRowAndByColumnCountAndStopsAtTheEdges() {
        // 10 items in 4 columns: rows 0-3, 4-7, 8-9.
        #expect(DriveKeyboard.move(from: 5, count: 10, columns: 4, arrow: .right) == 6)
        #expect(DriveKeyboard.move(from: 5, count: 10, columns: 4, arrow: .left) == 4)
        #expect(DriveKeyboard.move(from: 5, count: 10, columns: 4, arrow: .down) == 9)
        #expect(DriveKeyboard.move(from: 5, count: 10, columns: 4, arrow: .up) == 1)
        #expect(DriveKeyboard.move(from: 0, count: 10, columns: 4, arrow: .left) == nil)
        #expect(DriveKeyboard.move(from: 1, count: 10, columns: 4, arrow: .up) == nil, "up from the first row stays")
        #expect(DriveKeyboard.move(from: 9, count: 10, columns: 4, arrow: .right) == nil)
        #expect(DriveKeyboard.move(from: 7, count: 10, columns: 4, arrow: .down) == 9, "down from a column the short last row lacks lands on its last item")
        #expect(DriveKeyboard.move(from: 9, count: 10, columns: 4, arrow: .down) == nil)
    }

    @Test func theListMovesUpAndDownOnlyAndNothingMovesInAnEmptyOrWrongPlace() {
        #expect(DriveKeyboard.move(from: 2, count: 5, columns: 1, arrow: .down) == 3)
        #expect(DriveKeyboard.move(from: 2, count: 5, columns: 1, arrow: .up) == 1)
        #expect(DriveKeyboard.move(from: 2, count: 5, columns: 1, arrow: .left) == nil && DriveKeyboard.move(from: 2, count: 5, columns: 1, arrow: .right) == nil)
        #expect(DriveKeyboard.move(from: 4, count: 5, columns: 1, arrow: .down) == nil)
        #expect(DriveKeyboard.move(from: 0, count: 0, columns: 4, arrow: .right) == nil)
        #expect(DriveKeyboard.move(from: 7, count: 5, columns: 4, arrow: .left) == nil)
        #expect(DriveKeyboard.move(from: 1, count: 5, columns: 0, arrow: .down) == 2, "a width that has not been measured counts as one column")
    }

    @Test func returnAndCommandReturnAndTheWayUpHaveTheirEffects() {
        func effect(_ chord: DriveKeyboard.Chord, _ kind: DriveItemKind?, filter: String = "", selection: Bool = false, host: DriveBrowserHost = .page) -> DriveKeyboard.Effect {
            DriveKeyboard.effect(of: chord, focused: kind, filter: filter, hasSelection: selection, host: host)
        }
        #expect(effect(.returnKey, .video) == .openFocused && effect(.commandDown, .folder) == .openFocused)
        #expect(effect(.returnKey, nil) == .nothing, "no focused item: nothing to open")
        #expect(effect(.commandReturn, .video) == .playFocused && effect(.commandReturn, .audio) == .playFocused)
        #expect(effect(.commandReturn, .folder) == .playFocused, "a folder enters (the click rule turns a double click on a folder into opening it)")
        #expect(effect(.commandReturn, .subtitle) == .nothing)
        for chord in [DriveKeyboard.Chord.commandUp, .commandBracket, .backspace] { #expect(effect(chord, nil) == .goUp && effect(chord, .video) == .goUp) }
        #expect(effect(.optionCommandF, nil) == .focusFilter)
    }

    @Test func escapeClearsTheFilterThenTheSelectionThenClosesOnlyThePanel() {
        func escape(filter: String, selection: Bool, host: DriveBrowserHost) -> DriveKeyboard.Effect {
            DriveKeyboard.effect(of: .escape, focused: .video, filter: filter, hasSelection: selection, host: host)
        }
        #expect(escape(filter: "ep", selection: true, host: .overlay) == .clearFilter, "the filter goes first, even with a selection")
        #expect(escape(filter: "", selection: true, host: .overlay) == .clearSelection)
        #expect(escape(filter: "", selection: false, host: .overlay) == .closeOverlay)
        #expect(escape(filter: "", selection: false, host: .page) == .nothing, "the page has nothing to close")
        #expect(escape(filter: "ep", selection: false, host: .page) == .clearFilter)
    }

    @Test func startIndexPrefersRememberedItemElseFirst() {
        let a = URL(string: base + "a.mp4")!, b = URL(string: base + "b.mp4")!, c = URL(string: base + "c.mp4")!
        #expect(DriveKeyboard.startIndex(rememberedID: b, in: [a, b, c]) == 1)
        #expect(DriveKeyboard.startIndex(rememberedID: c, in: [a, b]) == 0)
        #expect(DriveKeyboard.startIndex(rememberedID: nil, in: [a, b]) == 0)
        #expect(DriveKeyboard.startIndex(rememberedID: a, in: []) == nil)
    }
}

// MARK: - Menus (spec 2.2, 2.5)

@Suite struct DriveMenuTests {
    private func titles(_ entries: [DriveMenuEntry]) -> [String] { entries.filter { $0.role != .divider }.map(\.title) }
    private func context(_ kind: DriveItemKind = .video, selection: Int? = nil, resumable: Bool = false, detail: Bool = true, watched: Bool = false, history: Bool = true) -> [DriveMenuEntry] {
        DriveMenus.context(kind: kind, isInSelection: selection != nil, selectionCount: selection ?? 0, isResumable: resumable, hasDetail: detail, isWatched: watched, historyOn: history)
    }

    @Test func aVideoMenuListsPlayFromStartOnlyWhenResumableAndMarksTheOtherWay() {
        #expect(titles(context()) == [FL("播放"), FL("查看详情"), FL("标记为已看"), FL("拷贝文件名")])
        #expect(titles(context(resumable: true)) == [FL("播放"), FL("从头播放"), FL("查看详情"), FL("标记为已看"), FL("拷贝文件名")])
        #expect(titles(context(detail: false, watched: true)) == [FL("播放"), FL("标记为未看"), FL("拷贝文件名")])
        #expect(context(watched: true).contains { $0.action == .mark(watched: false) } && context().contains { $0.action == .mark(watched: true) })
    }

    @Test func aSelectionMenuActsOnTheSelectionAndAFolderMenuMarksItsDirectVideos() {
        #expect(titles(context(selection: 3)) == [FL("播放所选"), FL("标记 \(3) 项为已看"), FL("标记 \(3) 项为未看")])
        #expect(titles(context(selection: 1)) == [FL("播放所选"), FL("标记 1 项为已看"), FL("标记 1 项为未看")])
        FlayerL10n.$override.withValue(.en) {
            #expect(titles(context(selection: 3)) == ["Play Selected", "Mark 3 Items as Watched", "Mark 3 Items as Unwatched"])
            #expect(titles(context(selection: 1)) == ["Play Selected", "Mark 1 Item as Watched", "Mark 1 Item as Unwatched"])
        }
        let folder = context(.folder)
        #expect(titles(folder) == [FL("打开"), FL("将文件夹内全部标记为已看"), FL("将文件夹内全部标记为未看")])
        #expect(folder.filter { $0.action == .markFolderVideos(watched: true) || $0.action == .markFolderVideos(watched: false) }.allSatisfy { $0.help == FL("只包含这个文件夹里的视频，不包含子文件夹") })
        #expect(titles(context(.subtitle)) == [FL("拷贝文件名")])
    }

    @Test func historyOffDisablesEveryMarkingEntryAndSaysWhy() {
        for entries in [context(history: false), context(selection: 2, history: false), context(.folder, history: false)] {
            let marking = entries.filter { if case .mark = $0.action { return true }; if case .markSelection = $0.action { return true }; if case .markFolderVideos = $0.action { return true }; return false }
            #expect(!marking.isEmpty && marking.allSatisfy { !$0.isEnabled })
        }
        #expect(context(history: false).first { $0.action == .mark(watched: true) }?.help == FL("记录播放历史已关闭，无法标记"))
        #expect(context().filter { $0.role == .action }.allSatisfy { $0.isEnabled })
    }

    @Test func theOptionsMenuFollowsTheSwitchesAndTheFailedPictures() {
        let all = DriveMenus.options(showsListingControls: true, sort: DriveBrowserSort(field: .size, ascending: false), showsSubtitles: true, frameReadingDrive: true,
                                     hasFailedPictures: true, historyOn: true)
        #expect(titles(all) == [FL("排序方式"), FL("显示字幕文件"), FL("读取视频画面"), FL("重新读取画面"), FL("将本文件夹全部标记为已看"), FL("将本文件夹全部标记为未看"), FL("刷新")])
        guard case .submenu(let sort) = all[0].role else { Issue.record("no sort submenu"); return }
        #expect(sort.map(\.role) == [.checked(false), .checked(false), .checked(true), .divider, .checked(false), .checked(true)], "size, descending")
        #expect(all.first { $0.action == .toggleSubtitles }?.role == .checked(true))
        let plain = DriveMenus.options(showsListingControls: true, sort: DriveBrowserSort(), showsSubtitles: false, frameReadingDrive: nil, hasFailedPictures: false, historyOn: false)
        #expect(titles(plain) == [FL("排序方式"), FL("显示字幕文件"), FL("将本文件夹全部标记为已看"), FL("将本文件夹全部标记为未看"), FL("刷新")],
                "no frame switch for a share, no 重新读取画面 without failures")
        #expect(plain.filter { if case .markFolder = $0.action { return true }; return false }.allSatisfy { !$0.isEnabled })
        #expect(titles(DriveMenus.options(showsListingControls: false, sort: DriveBrowserSort(), showsSubtitles: false, frameReadingDrive: nil, hasFailedPictures: false, historyOn: true)) == [FL("刷新")])
    }
}

// MARK: - Typing is debounced (spec 8)

@MainActor @Suite struct DriveFilterInputTests {
    @Test func theListFollowsTheTextOnly150MsAfterTheLastKeystroke() async throws {
        let sleeper = Sleeper()
        var applied: [String] = []
        let input = DriveFilterInput(sleep: { try await sleeper.sleep($0) }, commit: { applied.append($0) })
        input.edit("e")
        try await yieldUntil { sleeper.requested.count == 1 }
        input.edit("ep")
        #expect(input.text == "ep" && applied.isEmpty && input.isPending, "the field shows the typing at once, the list waits")
        try await yieldUntil { sleeper.requested.count == 2 }
        #expect(sleeper.requested == [.milliseconds(150), .milliseconds(150)])
        sleeper.release()
        try await yieldUntil { !applied.isEmpty }
        for _ in 0..<20 { await Task.yield() }
        #expect(applied == ["ep"], "one commit for the whole burst, with the last text")
        #expect(!input.isPending)
    }

    @Test func aChangeFromOutsideReplacesTheTextAndCancelsWhatWasPending() async throws {
        let sleeper = Sleeper()
        var applied: [String] = []
        let input = DriveFilterInput(sleep: { try await sleeper.sleep($0) }, commit: { applied.append($0) })
        input.edit("zzz")
        try await yieldUntil { sleeper.requested.count == 1 }
        input.sync("")
        #expect(input.text == "" && !input.isPending)
        sleeper.release()
        for _ in 0..<50 { await Task.yield() }
        #expect(applied.isEmpty, "Esc cleared the filter: the typed text is not applied afterwards")
        input.edit("")
        #expect(!input.isPending, "an edit that changes nothing schedules nothing")
    }

    @Test func syncIgnoresEchoOfItsOwnDebouncedCommitSoLaterKeystrokesStayIntact() async throws {
        let sleeper = Sleeper()
        var applied: [String] = []
        let input = DriveFilterInput(sleep: { try await sleeper.sleep($0) }, commit: { applied.append($0) })
        input.edit("ab")
        try await yieldUntil { sleeper.requested.count == 1 }
        sleeper.release()
        try await yieldUntil { applied == ["ab"] }
        // User types "c" before SwiftUI's onChange echoes "ab" back to sync(_:).
        input.edit("abc")
        try await yieldUntil { sleeper.requested.count == 2 }
        input.sync("ab")
        #expect(input.text == "abc" && input.isPending, "echo of own commit must not overwrite subsequent keystroke")
        // External reset (e.g. Esc clearing to "") still applies.
        input.sync("")
        #expect(input.text == "" && !input.isPending)
    }
}

// MARK: - At most 60 requests in the queue (spec 3.2; test 3)

@MainActor @Suite struct DriveRequestGateTests {
    @Test func thePlacesAreTakenFirstComeFirstServedAndGivenBackOneByOne() async throws {
        let gate = DriveRequestGate(limit: 2)
        try await gate.acquire(); try await gate.acquire()
        #expect(gate.active == 2)
        var order: [Int] = []
        let first = Task { try await gate.acquire(); order.append(1) }
        try await yieldUntil { gate.waiting == 1 }
        let second = Task { try await gate.acquire(); order.append(2) }
        try await yieldUntil { gate.waiting == 2 }
        gate.release()
        try await yieldUntil { order == [1] }
        gate.release()
        try await yieldUntil { order == [1, 2] }
        #expect(gate.active == 2 && gate.waiting == 0)
        _ = try await (first.value, second.value)
        gate.release(); gate.release()
        #expect(gate.active == 0)
    }

    @Test func aWaiterThatLeavesGivesItsPlaceUpWithoutTakingOne() async throws {
        let gate = DriveRequestGate(limit: 1)
        try await gate.acquire()
        let waiter = Task { try await gate.acquire() }
        try await yieldUntil { gate.waiting == 1 }
        waiter.cancel()
        try await yieldUntil { gate.waiting == 0 }
        await #expect(throws: CancellationError.self) { try await waiter.value }
        gate.release()
        #expect(gate.active == 0, "the cancelled waiter took no place")
        let cancelledBeforeItStarted = Task { withUnsafeCurrentTask { $0?.cancel() }; try await gate.acquire() }
        await #expect(throws: CancellationError.self) { try await cancelledBeforeItStarted.value }
        #expect(gate.active == 0)
    }

    @Test func scrollingThroughTwoThousandFourHundredTilesNeverQueuesMoreThanSixty() async throws {
        let service = FakeDrivePictureService()
        let gate = DriveRequestGate()
        let sleeper = Sleeper()
        let names = (0..<2_400).map { String(format: "Clip %04d.mp4", $0) }
        func request(_ name: String) -> DrivePictureRequest {
            DrivePictureRequest(identity: DriveFileIdentity(source: .remote(driveID: "d"), libraryPath: base + name, size: 1, modified: nil), source: MediaSource(url: URL(string: base + name.replacingOccurrences(of: " ", with: "%20"))!))
        }
        for name in names { service.script(.loading, for: request(name).identity) }
        let tiles = names.map { DriveTilePicture(request: request($0), service: service, sleep: { try await sleeper.sleep($0) }, decode: { _ in nil }, gate: gate) }
        // The fastest scroll there can be: every tile appears and stays for 250 ms.
        for tile in tiles { tile.appear() }
        try await yieldUntil { sleeper.requested.count == names.count }
        sleeper.release()
        try await yieldUntil { service.requests.count == DriveRequestGate.queueLimit }
        for _ in 0..<200 { await Task.yield() }
        #expect(service.requests.count == 60 && gate.active == 60 && gate.waiting == 2_340, "60 in the queue, the rest waits behind the gate")
        // The first 40 leave the screen: their requests are dropped and the next 40 in line take the places, never more than 60 at once.
        for tile in tiles.prefix(40) { tile.disappear() }
        try await yieldUntil { service.requests.count == 100 }
        for _ in 0..<200 { await Task.yield() }
        #expect(service.dropped.count == 40 && gate.active == 60 && gate.waiting == 2_300)
        // Everything leaves: nothing is left in the queue and nobody waits.
        for tile in tiles { tile.disappear() }
        try await yieldUntil { gate.active == 0 && gate.waiting == 0 }
        #expect(service.requests.count == 100, "tiles that left while waiting never reached the service")
    }
}

// MARK: - A folder of 5 000 entries (spec 8)

@MainActor @Suite struct DriveLargeFolderTests {
    private func makeState(files: [NetworkShareEntry]) throws -> NASBrowserState {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-DriveLarge-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let environment = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in }, openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] })
        let state = NASBrowserState(environment: environment, services: .fakes())
        let root = RemoteDriveFolder(url: URL(string: "https://drive.example/dav/")!)
        state.seedForSnapshot(selection: .drive("webdav-home"), path: [.init(title: "Home", target: .remote(root)), .init(title: "Library", target: .remote(RemoteDriveFolder(url: URL(string: base)!)))], files: files)
        return state
    }

    private var fiveThousand: [NetworkShareEntry] {
        var entries = (0..<20).map { entry(String(format: "Folder %02d", $0), .folder, size: nil) }
        entries += (0..<4_960).map { entry(String(format: "Episode %d.mp4", $0 + 1), .media, size: Int64(1_000 + $0), modified: Date(timeIntervalSince1970: Double($0))) }
        entries += (0..<20).map { entry(String(format: "Episode %d.zh.srt", $0 + 1), .subtitle, size: 1_000) }
        return entries
    }

    @Test func aLargeFolderIsNotArrangedWhereItIsAskedForAndLandsAfterTheTaskRuns() async throws {
        let state = try makeState(files: fiveThousand)
        let sort = DriveBrowserSort()
        #expect(DriveEntryArranger.isLarge(5_000) && !DriveEntryArranger.isLarge(500))
        #expect(state.visibleEntries(sort: sort, showsSubtitles: false).isEmpty, "nothing was sorted on the asking actor")
        #expect(state.isArranging(sort: sort, showsSubtitles: false))
        await state.arrange(sort: sort, showsSubtitles: false)
        let arranged = state.visibleEntries(sort: sort, showsSubtitles: false)
        #expect(!state.isArranging(sort: sort, showsSubtitles: false))
        #expect(arranged.count == 4_980, "20 folders and 4 960 videos, the 20 subtitle files hidden")
        #expect(arranged.prefix(20).allSatisfy { $0.kind == .folder } && arranged[20].name == "Episode 1.mp4" && arranged[29].name == "Episode 10.mp4", "folders first, then natural order: 2 before 10")
        #expect(arranged == DriveBrowserOrdering.visible(fiveThousand, sort: sort, filter: "", showsSubtitles: false), "the same list the small-folder path gives")
    }

    @Test func aFilterAndASortChangeArrangeAgainAndAStaleResultIsDropped() async throws {
        let state = try makeState(files: fiveThousand)
        let sort = DriveBrowserSort()
        await state.arrange(sort: sort, showsSubtitles: false)
        state.filter = "episode 49"
        #expect(state.isArranging(sort: sort, showsSubtitles: false))
        #expect(state.visibleEntries(sort: sort, showsSubtitles: false).count == 4_980, "the last arrangement stays on screen until the new one lands")
        await state.arrange(sort: sort, showsSubtitles: false)
        let filtered = state.visibleEntries(sort: sort, showsSubtitles: false)
        #expect(filtered.count == 72 && filtered.allSatisfy { $0.name.lowercased().contains("episode 49") }, "Episode 49, 490-499 and 4900-4960")
        state.filter = ""
        let newest = DriveBrowserSort(field: .size, ascending: false)
        await state.arrange(sort: newest, showsSubtitles: true)
        #expect(state.visibleEntries(sort: newest, showsSubtitles: true).first?.kind == .folder)
        // The inputs moved on while an arrangement was running: its result is not kept.
        state.filter = "episode 7"
        let before = state.arrangedRevision
        let stale = Task { await state.arrange(sort: sort, showsSubtitles: false) }
        await Task.yield()   // the arrangement is running on its background task; this actor is free
        state.filter = "zzz"
        await stale.value
        #expect(state.arrangedRevision == before && state.isArranging(sort: sort, showsSubtitles: false))
    }

    @Test func aSmallFolderIsArrangedAtOnceWithoutATask() throws {
        let state = try makeState(files: Array(fiveThousand.prefix(400)))
        let entries = state.visibleEntries(sort: DriveBrowserSort(), showsSubtitles: false)
        #expect(entries.count == 400 && !state.isArranging(sort: DriveBrowserSort(), showsSubtitles: false))
    }

    @Test func switchingFromOneLargeFolderToAnotherNeverShowsTheEarlierFoldersEntries() async throws {
        let state = try makeState(files: fiveThousand)
        let sort = DriveBrowserSort()
        await state.arrange(sort: sort, showsSubtitles: false)
        #expect(state.visibleEntries(sort: sort, showsSubtitles: false).count == 4_980)
        // Folder B replaces files with a different large listing (new filesRevision).
        let folderB = (0..<1_000).map { entry(String(format: "Other %04d.mp4", $0 + 1), .media) }
        let root = RemoteDriveFolder(url: URL(string: "https://drive.example/dav/")!)
        state.seedForSnapshot(selection: .drive("webdav-home"),
                              path: [.init(title: "Home", target: .remote(root)), .init(title: "Other", target: .remote(RemoteDriveFolder(url: URL(string: "https://drive.example/dav/Other/")!)))],
                              files: folderB)
        #expect(state.visibleEntries(sort: sort, showsSubtitles: false).isEmpty, "must never show Folder A entries while Folder B is arranging")
        #expect(state.isArranging(sort: sort, showsSubtitles: false))
        await state.arrange(sort: sort, showsSubtitles: false)
        #expect(state.visibleEntries(sort: sort, showsSubtitles: false).count == 1_000)
    }
}

// MARK: - A tile's text never overlaps its caption at the largest text size (spec 7; test 9)

@MainActor @Suite struct DriveTileLayoutTests {
    private final class Box { var pictures: [String: CGRect] = [:]; var titles: [String: CGRect] = [:]; var cells: [String: CGRect] = [:] }

    private func measure(_ item: DriveItemData, scale: CGFloat) -> (picture: CGRect, title: CGRect, cell: CGRect)? {
        let box = Box()
        let tile = DriveGridTileBody(item: item, state: .generated(.frameReadingOff), image: nil, context: DriveItemContext(seed: "Deep Sea"))
            .environment(\.flayerReportPosterFrames, true)
            .environment(\.flayerTextScale, scale)
            .onPreferenceChange(FlayerPosterPictureFrameKey.self) { box.pictures = $0 }
            .onPreferenceChange(FlayerPosterTitleFrameKey.self) { box.titles = $0 }
            .onPreferenceChange(FlayerPosterCellFrameKey.self) { box.cells = $0 }
            .frame(width: 192 * scale, height: 400, alignment: .topLeading)
            .flayerHostedRoot()
        let host = NSHostingView(rootView: AnyView(tile))
        host.frame = NSRect(x: 0, y: 0, width: 192 * scale, height: 400)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        window.contentView = nil
        window.close()
        guard let picture = box.pictures[item.title], let title = box.titles[item.title], let cell = box.cells[item.title] else { return nil }
        return (picture, title, cell)
    }

    @Test func aTwoLineTitleKeepsItsRoomAndTheCaptionSitsBelowItAtTextScale1Point6() throws {
        let longName = "Deep Sea S01E03 - The Descent Below The Last Charted Light, Extended Cut With Commentary.2160p.WEB-DL.mkv"
        let withCaption = DriveItemData.make(entry: entry(longName, size: 1_900_000_000), episode: nil, episodeTitle: nil, watch: nil, folder: nil)
        let withoutCaption = DriveItemData.make(entry: entry(longName, size: nil), episode: nil, episodeTitle: nil, watch: nil, folder: nil)
        try #require(withCaption.caption != nil && withoutCaption.caption == nil)
        for scale in [1.0, 1.6] as [CGFloat] {
            let tall = try #require(measure(withCaption, scale: scale)), bare = try #require(measure(withoutCaption, scale: scale))
            let line = FlayerFit.nsFont(.cardTitle, scale: scale).boundingRectForFont.height
            #expect(tall.title.height >= line * 1.8, "the title takes two lines at scale \(scale) (\(tall.title.height) high, one line is \(line))")
            #expect(tall.title.minY >= tall.picture.maxY - 0.5, "the title starts under the picture")
            let captionRoom = tall.cell.maxY - tall.title.maxY
            let captionLine = FlayerFit.nsFont(.cardCaption, scale: scale).boundingRectForFont.height
            #expect(captionRoom >= captionLine, "the caption has its own line under the title at scale \(scale): \(captionRoom) of \(captionLine)")
            #expect(tall.cell.height > bare.cell.height + captionLine * 0.8, "the caption adds its height to the cell instead of overlapping the title")
            #expect(abs(tall.title.height - bare.title.height) < 0.5, "the caption does not change the title's size")
        }
    }
}
