import Foundation

// Stage U4 of the drive browser: the rules for keys, menus, typing and big folders (drive-browser spec 1.2, 2.2, 2.5, 7, 8). Pure: no views, no
// clock of its own (sleepers are injected), so every rule can be tested without waiting.

// MARK: - Keys (spec 1.2, 7)

enum DriveKeyboard {
    enum Arrow: Equatable { case left, right, up, down }

    /// The index an arrow key moves the focus to. The grid moves left and right within a row and up and down by the column count (down from a
    /// short last row lands on the last item, as the home wall does); the list (one column) moves up and down only. Nil leaves the focus in place.
    static func move(from index: Int, count: Int, columns: Int, arrow: Arrow) -> Int? {
        guard count > 0, index >= 0, index < count else { return nil }
        let columns = max(columns, 1)
        if columns == 1 {
            switch arrow {
            case .up: return index > 0 ? index - 1 : nil
            case .down: return index + 1 < count ? index + 1 : nil
            case .left, .right: return nil
            }
        }
        switch arrow {
        case .left: return index > 0 ? index - 1 : nil
        case .right: return index + 1 < count ? index + 1 : nil
        case .up: return index - columns >= 0 ? index - columns : nil
        case .down:
            if index + columns < count { return index + columns }
            let lastRowStart = (count - 1) / columns * columns
            return index < lastRowStart ? count - 1 : nil
        }
    }

    /// Where arrow navigation starts when no item holds SwiftUI focus yet (after a mouse click or returning from detail):
    /// the last focused item if it is still listed, otherwise the first item.
    static func startIndex(rememberedID: URL?, in ids: [URL]) -> Int? {
        guard !ids.isEmpty else { return nil }
        if let rememberedID, let index = ids.firstIndex(of: rememberedID) { return index }
        return 0
    }

    /// The keys the browser handles itself while it has key focus (the menu items and the arrows are separate).
    enum Chord: Equatable {
        case returnKey, commandReturn, commandDown, commandUp, commandBracket, backspace, optionCommandF, escape
    }

    /// What a key does. `.closeOverlay` is the window's own Esc: the browser leaves the key alone so that it reaches the router.
    enum Effect: Equatable {
        case openFocused, playFocused, goUp, focusFilter, clearFilter, clearSelection, closeOverlay, nothing
    }

    /// `Return` and `⌘↓` open (a folder enters, a video opens its page); `⌘Return` plays a video and enters a folder; `⌘↑`, `⌘[` and `Backspace`
    /// go up one level; `⌥⌘F` focuses the filter; `Esc` clears the filter, else the selection, else (panel host) closes.
    static func effect(of chord: Chord, focused: DriveItemKind?, filter: String, hasSelection: Bool, host: DriveBrowserHost) -> Effect {
        switch chord {
        case .returnKey, .commandDown: return focused == nil ? .nothing : .openFocused
        case .commandReturn:
            guard let focused else { return .nothing }
            return focused == .subtitle ? .nothing : .playFocused
        case .commandUp, .commandBracket, .backspace: return .goUp
        case .optionCommandF: return .focusFilter
        case .escape:
            if !filter.isEmpty { return .clearFilter }
            if hasSelection { return .clearSelection }
            return host == .overlay ? .closeOverlay : .nothing
        }
    }
}

// MARK: - Menus (spec 2.2, 2.5)

enum DriveMenuAction: Hashable {
    case play, playFromStart, showDetail, copyName, open
    case mark(watched: Bool)
    case playSelection
    case markSelection(watched: Bool)
    case markFolder(watched: Bool)
    case markFolderVideos(watched: Bool)
    case sortField(DriveBrowserSort.Field)
    case sortOrder(ascending: Bool)
    case toggleSubtitles, toggleFrameReading, readPicturesAgain, refresh
    /// Chooses this folder as the place cloud downloads land in (hand-off), or forgets it when it already is.
    case watchForDownloads
    /// 添加到影院 / 从影院移除… (the second asks first).
    case addToCinema, removeFromCinema
}

/// Where an item of the browser stands for the cinema, when its menu has the cinema item at all (nil: no item).
enum DriveCinemaMenuState: Equatable {
    case canAdd
    case isInCinema
}

struct DriveMenuEntry: Equatable, Identifiable {
    enum Role: Equatable {
        case action
        /// A checkmark item (a switch, or one choice of a group): the value is whether the mark shows.
        case checked(Bool)
        case submenu([DriveMenuEntry])
        case divider
    }

    var id: String
    var role: Role
    var title = ""
    var action: DriveMenuAction?
    var isEnabled = true
    var help = ""
}

/// The two menus of the browser as plain entries: the real menus and the pictures of them (a menu cannot be photographed offscreen) are both
/// drawn from these, so they cannot differ.
enum DriveMenus {
    private static func item(_ title: String, _ action: DriveMenuAction, enabled: Bool = true, help: String = "") -> DriveMenuEntry {
        DriveMenuEntry(id: "\(action)", role: .action, title: title, action: action, isEnabled: enabled, help: help)
    }

    private static func check(_ title: String, _ on: Bool, _ action: DriveMenuAction) -> DriveMenuEntry {
        DriveMenuEntry(id: "\(action)", role: .checked(on), title: title, action: action)
    }

    private static func divider(_ index: Int) -> DriveMenuEntry { DriveMenuEntry(id: "divider-\(index)", role: .divider) }

    /// The cinema item of a folder or a video: 添加到影院, or (already there) the removing title of `CinemaMenuItems`.
    private static func cinemaItem(_ state: DriveCinemaMenuState, isFolder: Bool) -> DriveMenuEntry {
        switch state {
        case .canAdd:
            return item(CinemaMenuItems.title(isInCinema: false), .addToCinema, help: DriveCinemaRules.help(isFolder: isFolder))
        case .isInCinema:
            return item(CinemaMenuItems.title(isInCinema: true), .removeFromCinema)
        }
    }

    /// The context menu of an item: a video (or audio file), a selection, a folder, a subtitle file.
    /// `cinema`: nil (the default) leaves the cinema item out; it is never added to a selection or a subtitle file.
    static func context(kind: DriveItemKind, isInSelection: Bool, selectionCount: Int, isResumable: Bool, hasDetail: Bool, isWatched: Bool,
                        historyOn: Bool, cinema: DriveCinemaMenuState? = nil) -> [DriveMenuEntry] {
        let markHelp = historyOn ? "" : FL("记录播放历史已关闭，无法标记")
        switch kind {
        case .folder:
            let help = FL("只包含这个文件夹里的视频，不包含子文件夹")
            var entries = [item(FL("打开"), .open), divider(0),
                           item(FL("将文件夹内全部标记为已看"), .markFolderVideos(watched: true), enabled: historyOn, help: help),
                           item(FL("将文件夹内全部标记为未看"), .markFolderVideos(watched: false), enabled: historyOn, help: help)]
            if let cinema { entries += [divider(1), cinemaItem(cinema, isFolder: true)] }
            return entries
        case .video, .audio:
            if isInSelection {
                let markWatchedTitle = selectionCount == 1 ? FL("标记 1 项为已看") : FL("标记 \(selectionCount) 项为已看")
                let markUnwatchedTitle = selectionCount == 1 ? FL("标记 1 项为未看") : FL("标记 \(selectionCount) 项为未看")
                return [item(FL("播放所选"), .playSelection), divider(0),
                        item(markWatchedTitle, .markSelection(watched: true), enabled: historyOn, help: markHelp),
                        item(markUnwatchedTitle, .markSelection(watched: false), enabled: historyOn, help: markHelp)]
            }
            var entries = [item(FL("播放"), .play)]
            if isResumable { entries.append(item(FL("从头播放"), .playFromStart)) }
            if hasDetail { entries.append(item(FL("查看详情"), .showDetail)) }
            entries.append(divider(0))
            entries.append(item(isWatched ? FL("标记为未看") : FL("标记为已看"), .mark(watched: !isWatched), enabled: historyOn, help: markHelp))
            entries.append(divider(1))
            if let cinema {
                entries.append(cinemaItem(cinema, isFolder: false))
                entries.append(divider(2))
            }
            entries.append(item(FL("拷贝文件名"), .copyName))
            return entries
        case .subtitle:
            return [item(FL("拷贝文件名"), .copyName)]
        }
    }

    /// 更多选项: sort, the switches, marking a whole folder, refresh. The listing entries belong to a folder level; the root and forms only refresh.
    /// `watchesDownloads`: nil leaves the entry out (no cloud hand-off here); otherwise whether this folder is the chosen one.
    static func options(showsListingControls: Bool, sort: DriveBrowserSort, showsSubtitles: Bool, frameReadingDrive: Bool?, hasFailedPictures: Bool,
                        historyOn: Bool, watchesDownloads: Bool? = nil) -> [DriveMenuEntry] {
        guard showsListingControls else { return [item(FL("刷新"), .refresh)] }
        let fields: [(DriveBrowserSort.Field, String)] = [(.name, FL("名称")), (.modified, FL("修改日期")), (.size, FL("大小"))]
        var sortEntries = fields.map { check($0.1, sort.field == $0.0, .sortField($0.0)) }
        sortEntries.append(divider(0))
        sortEntries.append(check(FL("升序"), sort.ascending, .sortOrder(ascending: true)))
        sortEntries.append(check(FL("降序"), !sort.ascending, .sortOrder(ascending: false)))
        var entries = [DriveMenuEntry(id: "sort", role: .submenu(sortEntries), title: FL("排序方式")),
                       check(FL("显示字幕文件"), showsSubtitles, .toggleSubtitles)]
        if let frameReadingDrive { entries.append(check(FL("读取视频画面"), frameReadingDrive, .toggleFrameReading)) }
        if hasFailedPictures { entries.append(item(FL("重新读取画面"), .readPicturesAgain)) }
        entries.append(divider(1))
        let help = historyOn ? "" : FL("记录播放历史已关闭，无法标记")
        entries.append(item(FL("将本文件夹全部标记为已看"), .markFolder(watched: true), enabled: historyOn, help: help))
        entries.append(item(FL("将本文件夹全部标记为未看"), .markFolder(watched: false), enabled: historyOn, help: help))
        if let watchesDownloads { entries.append(check(FL("设为云下载的存放文件夹"), watchesDownloads, .watchForDownloads)) }
        entries.append(divider(2))
        entries.append(item(FL("刷新"), .refresh))
        return entries
    }
}

// MARK: - The filter field: typing is debounced (spec 8)

/// The text the filter field shows and the text the list is filtered by: the list follows 150 ms after the last keystroke. The sleeper is injected.
@MainActor
final class DriveFilterInput: ObservableObject {
    static let delay: Duration = .milliseconds(150)

    @Published private(set) var text = ""
    private let sleep: (Duration) async throws -> Void
    private var commit: (String) -> Void
    private var task: Task<Void, Never>?
    /// Last value emitted by `commit`, so the SwiftUI echo via `sync` does not wipe a subsequent keystroke.
    private var lastCommitted: String?

    init(sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }, commit: @escaping (String) -> Void = { _ in }) {
        self.sleep = sleep; self.commit = commit
    }

    deinit { task?.cancel() }

    func attach(commit: @escaping (String) -> Void) { self.commit = commit }

    /// The user typed: the field shows it at once, the list follows after the delay (a newer keystroke replaces the pending one).
    func edit(_ new: String) {
        guard new != text else { return }
        text = new
        task?.cancel()
        task = Task { [weak self] in
            guard let self else { return }
            do { try await self.sleep(Self.delay) } catch { return }
            guard !Task.isCancelled else { return }
            self.task = nil
            let value = self.text
            self.lastCommitted = value
            self.commit(value)
        }
    }

    /// The filter was changed from outside (cleared by Esc, a level change): the field follows and nothing is pending.
    func sync(_ applied: String) {
        if applied == lastCommitted {
            lastCommitted = nil
            return
        }
        lastCommitted = nil
        task?.cancel(); task = nil
        if text != applied { text = applied }
    }

    var isPending: Bool { task != nil }
}

// MARK: - A folder of thousands: the arrangement runs off the main actor (spec 8)

/// What the arranged list was made from. Equal inputs give the same list.
struct DriveArrangeInput: Equatable, Sendable {
    var filesRevision: Int
    var sort: DriveBrowserSort
    var filter: String
    var showsSubtitles: Bool
    var parentNames: [String] = []
}

enum DriveEntryArranger {
    /// Up to this many entries the list is arranged where it is asked for; more are arranged on a background task.
    static let offMainThreshold = 500

    static func isLarge(_ count: Int) -> Bool { count > offMainThreshold }

    /// Ordered, filtered, subtitle files only when asked for. A large folder runs on a detached task and never on the caller's actor.
    static func arrange(_ entries: [NetworkShareEntry], sort: DriveBrowserSort, filter: String, showsSubtitles: Bool,
                        parents: [String] = []) async -> [NetworkShareEntry] {
        guard isLarge(entries.count) else {
            return DriveBrowserOrdering.visible(entries, sort: sort, filter: filter, showsSubtitles: showsSubtitles, parents: parents)
        }
        return await Task.detached(priority: .userInitiated) {
            DriveBrowserOrdering.visible(entries, sort: sort, filter: filter, showsSubtitles: showsSubtitles, parents: parents)
        }.value
    }
}

// MARK: - The queue never holds more than 60 requests (spec 3.2)

/// A counter of the picture requests a browser has in the service's queue. A tile asks for a slot after it has stayed visible; when 60 are taken it
/// waits (first come first served) and a tile that leaves while waiting gives its place up without ever having asked the service.
@MainActor
final class DriveRequestGate {
    nonisolated static let queueLimit = 60

    let limit: Int
    private(set) var active = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    init(limit: Int = DriveRequestGate.queueLimit) { self.limit = max(limit, 1) }

    var waiting: Int { waiters.count }

    func acquire() async throws {
        try Task.checkCancellation()
        if active < limit, waiters.isEmpty { active += 1; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) } else { waiters.append((id, continuation)) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelWaiter(id) }
        }
    }

    func release() {
        if waiters.isEmpty { active = max(active - 1, 0); return }
        waiters.removeFirst().continuation.resume()
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}
