import AppKit
import SwiftUI

extension FlayerMetrics {
    /// The width of the confirmation that takes a folder or a video out of the cinema.
    static let driveRemoveConfirmWidth: CGFloat = 480
}

/// What a context-menu item of the drive browser adds to the cinema or removes from it.
enum DriveCinemaTarget: Equatable {
    case localFolder(URL)
    case localFile(URL)
    case remoteFolder(driveID: String, url: URL, itemID: String?, name: String?)
    case remoteFile(driveID: String, entry: NetworkShareEntry)

    var isFolder: Bool {
        switch self {
        case .localFolder, .remoteFolder: return true
        case .localFile, .remoteFile: return false
        }
    }
}

/// The part of the cinema the menu reads: nothing here scans or writes.
struct DriveCinemaSnapshot {
    var sources: [CinemaSource] = []
    var entries: [CinemaEntry] = []
    var connectable: [CinemaConnectableDrive] = []
}

/// Where an item stands in the cinema (spec 6.3): which sources or entries stand for it, and the kind of its remote source.
struct DriveCinemaResolution: Equatable {
    var kind: CinemaSourceKind?
    var sourceIDs: [String] = []
    var entryIDs: [String] = []

    var isInCinema: Bool { !sourceIDs.isEmpty || !entryIDs.isEmpty }
    var state: DriveCinemaMenuState { isInCinema ? .isInCinema : .canAdd }
}

enum DriveCinemaRules {
    /// The target an item of the list stands for: a folder, or a video (not a subtitle file, an audio file or a selection).
    static func target(for entry: NetworkShareEntry, kind: DriveItemKind, driveID: String?) -> DriveCinemaTarget? {
        guard kind == .folder || kind == .video else { return nil }
        if entry.url.isFileURL { return kind == .folder ? .localFolder(entry.url) : .localFile(entry.url) }
        guard let driveID else { return nil }
        return kind == .folder ? .remoteFolder(driveID: driveID, url: entry.url, itemID: entry.itemID, name: entry.name)
                               : .remoteFile(driveID: driveID, entry: entry)
    }

    private static let localKinds: Set<CinemaSourceKind> = [.localFolder, .removableVolume, .mountedShare]

    /// Where the item stands. nil: the item cannot be mapped to a source of the cinema, so the menu has no such item.
    /// `localSource` is `CinemaVolumeResolver().source(for:)` (nil when it throws); `stableURL` is the provider's stable address of a video.
    static func resolve(_ target: DriveCinemaTarget, in snapshot: DriveCinemaSnapshot, localSource: (URL) -> CinemaSource?,
                        stableURL: (NetworkShareEntry) -> URL?) -> DriveCinemaResolution? {
        switch target {
        case .localFolder(let url):
            guard let wanted = localSource(url), localKinds.contains(wanted.kind) else { return nil }
            let ids = snapshot.sources.filter {
                localKinds.contains($0.kind) && $0.kind == wanted.kind && $0.volumeUUID == wanted.volumeUUID && $0.path == wanted.path
            }.map(\.id)
            return DriveCinemaResolution(kind: wanted.kind, sourceIDs: ids)
        case .localFile(let url):
            let wanted = url.standardizedFileURL
            let ids = snapshot.entries.filter { $0.stableURL?.standardizedFileURL == wanted }.map(\.id)
            return DriveCinemaResolution(kind: nil, entryIDs: ids)
        case .remoteFolder(let driveID, let url, _, _):
            guard let kind = snapshot.connectable.first(where: { $0.id == driveID })?.kind, kind.isRemote else { return nil }
            let ids = snapshot.sources.filter { $0.kind == kind && $0.shareID == driveID && $0.path == url.absoluteString }.map(\.id)
            return DriveCinemaResolution(kind: kind, sourceIDs: ids)
        case .remoteFile(let driveID, let entry):
            guard let kind = snapshot.connectable.first(where: { $0.id == driveID })?.kind, kind.isRemote,
                  let stable = stableURL(entry) else { return nil }
            let ids = snapshot.entries.filter { $0.stableURL == stable }.map(\.id)
            return DriveCinemaResolution(kind: kind, entryIDs: ids)
        }
    }

    /// Whether the menu has the cinema item at all: the cinema switch (with its master) is on, and the item can be mapped.
    static func offers(cinemaOn: Bool, resolution: DriveCinemaResolution?) -> DriveCinemaMenuState? {
        cinemaOn ? resolution?.state : nil
    }

    /// The state of the menu item of `target`, read when a menu opens. `actions` is built only when the cinema switch (with its master) is on, so a
    /// switched-off cinema is never touched and its service never created.
    @MainActor static func menuState(preferences: FlayerPreferences, target: DriveCinemaTarget?, actions: () -> DriveCinemaActions) -> DriveCinemaMenuState? {
        guard preferences.allowsLocal(.cinema), let target else { return nil }
        return actions().menuState(target)
    }

    /// The text of the confirmation (spec 6.4).
    static func removeTitle(name: String) -> String { FL("从影院移除“\(verbatim: name)”？") }

    static func removeMessage(isFolder: Bool) -> String {
        isFolder ? FL("影院不再扫描这个文件夹，来自它的影片会从影院移除。文件夹和里面的文件不会被删除。")
                 : FL("影院里不再显示这部影片。文件本身不会被删除。")
    }

    /// The text under the menu item, on hover.
    static func help(isFolder: Bool) -> String {
        isFolder ? FL("把这个文件夹加为影院的来源") : FL("把这个视频加到影院")
    }
}

/// What the actions need from the cinema. Tests pass fakes; `live` passes the session's service.
@MainActor
struct DriveCinemaBackend {
    var snapshot: () -> DriveCinemaSnapshot
    var localSource: (URL) -> CinemaSource?
    var stableURL: (NetworkShareEntry) -> URL?
    /// Each add returns the id of the source it made or found (a file: nil).
    var addLocalFolder: (URL) async throws -> String
    var addRemoteFolder: (_ driveID: String, _ kind: CinemaSourceKind, _ url: URL, _ itemID: String?, _ name: String?) async throws -> String
    var addLocalFile: (URL) async throws -> Void
    var addRemoteFile: (_ driveID: String, _ kind: CinemaSourceKind, _ entry: NetworkShareEntry) async throws -> Void
    /// Starts a scan and returns at once.
    var scan: (String) -> Void
    var removeSource: (String) async throws -> Void
    var removeEntry: (String) async throws -> Void
    var clearNotice: () -> Void
}

/// The two actions of the menu and what the person is told (spec 6.4). The notices go through `show`.
@MainActor
struct DriveCinemaActions {
    let backend: DriveCinemaBackend
    var show: (_ text: String, _ symbol: String) -> Void

    /// The state of an item's menu entry, or nil when it has none.
    func menuState(_ target: DriveCinemaTarget) -> DriveCinemaMenuState? {
        DriveCinemaRules.resolve(target, in: backend.snapshot(), localSource: backend.localSource, stableURL: backend.stableURL)?.state
    }

    /// 添加到影院: no confirmation (it can be undone). A folder is added and its scan starts without being waited for.
    func add(_ target: DriveCinemaTarget) async {
        do {
            guard let resolution = DriveCinemaRules.resolve(target, in: backend.snapshot(), localSource: backend.localSource,
                                                            stableURL: backend.stableURL) else { throw CinemaError.sourceUnavailable }
            switch target {
            case .localFolder(let url): backend.scan(try await backend.addLocalFolder(url))
            case .remoteFolder(let driveID, let url, let itemID, let name):
                guard let kind = resolution.kind else { throw CinemaError.sourceUnavailable }
                backend.scan(try await backend.addRemoteFolder(driveID, kind, url, itemID, name))
            case .localFile(let url): try await backend.addLocalFile(url)
            case .remoteFile(let driveID, let entry):
                guard let kind = resolution.kind else { throw CinemaError.sourceUnavailable }
                try await backend.addRemoteFile(driveID, kind, entry)
            }
            show(FL("已添加到影院"), "checkmark")
            backend.clearNotice()
        } catch {
            show(error.localizedDescription, "exclamationmark.triangle")
        }
    }

    /// 从影院移除, after the confirmation: the sources that stand for the folder, or every entry that stands for the video.
    func remove(_ target: DriveCinemaTarget) async {
        do {
            guard let resolution = DriveCinemaRules.resolve(target, in: backend.snapshot(), localSource: backend.localSource,
                                                            stableURL: backend.stableURL) else { throw CinemaError.sourceUnavailable }
            for id in resolution.sourceIDs { try await backend.removeSource(id) }
            for id in resolution.entryIDs { try await backend.removeEntry(id) }
            show(FL("已从影院移除"), "checkmark")
        } catch {
            show(error.localizedDescription, "exclamationmark.triangle")
        }
    }
}

extension DriveCinemaBackend {
    /// The backend over a session. Building it creates the cinema service, so it is built only when the cinema switch is on.
    static func live(session: FlayerSession, state: NASBrowserState) -> DriveCinemaBackend {
        let cinema = session.cinema
        return DriveCinemaBackend(
            snapshot: { DriveCinemaSnapshot(sources: cinema.sources, entries: cinema.snapshot.allTitles.flatMap(\.entries), connectable: cinema.connectableDrives) },
            localSource: { try? CinemaVolumeResolver().source(for: $0.standardizedFileURL) },
            stableURL: { [weak state] entry in
                guard let state, let services = state.services, let folder = state.currentFolderRef else { return nil }
                return services.listing.stableSource(for: entry, in: folder)?.url
            },
            addLocalFolder: { try await cinema.addLocalOrUSBFolder($0, scanImmediately: false).id },
            addRemoteFolder: { driveID, kind, url, itemID, name in
                try await cinema.addRemoteDriveSource(driveID: driveID, kind: kind, folderURL: url, itemID: itemID, name: name, scanImmediately: false).id
            },
            addLocalFile: { _ = try await cinema.addLocalFile($0) },
            addRemoteFile: { driveID, kind, entry in _ = try await cinema.addRemoteFile(driveID: driveID, kind: kind, entry: entry) },
            scan: { id in Task { await cinema.scanSource(id: id) } },
            removeSource: { try await cinema.removeSource(id: $0) },
            removeEntry: { try await cinema.removeEntry(id: $0) },
            clearNotice: { cinema.clearLastNotice() })
    }
}

extension DriveCinemaActions {
    /// The actions over a session, telling the person on the OSD.
    static func live(session: FlayerSession, state: NASBrowserState) -> DriveCinemaActions {
        DriveCinemaActions(backend: .live(session: session, state: state), show: { [weak session] text, symbol in session?.ui.showOSD(text, symbol: symbol) })
    }
}

// MARK: - Removal confirmation

/// The confirmation of a removal: it names the item and says that nothing on disk is deleted.
struct DriveRemoveFromCinemaConfirm: View {
    let name: String
    let isFolder: Bool
    let finish: (Bool) -> Void

    var body: some View {
        FlayerDialogFrame(title: DriveCinemaRules.removeTitle(name: name), symbol: "popcorn",
                          message: DriveCinemaRules.removeMessage(isFolder: isFolder),
                          confirmTitle: FL("从影院移除"), isDestructive: true,
                          onCancel: { finish(false) }, onConfirm: { finish(true) }) { EmptyView() }
    }
}

extension DriveCinemaActions {
    /// Asks, then removes. A cancelled question changes nothing.
    @MainActor static func confirmAndRemove(_ target: DriveCinemaTarget, name: String, session: FlayerSession, state: NASBrowserState) {
        guard (session.attachedPreferences ?? .shared).value.allowsLocal(.cinema) else { return }
        Task { @MainActor in
            let confirmed: Bool? = await FlayerDialog.run(window: session.window, width: FlayerMetrics.driveRemoveConfirmWidth) { finish in
                DriveRemoveFromCinemaConfirm(name: name, isFolder: target.isFolder, finish: { finish($0) })
            }
            guard confirmed == true else { return }
            await DriveCinemaActions.live(session: session, state: state).remove(target)
        }
    }
}

// MARK: - The dispatch of a context-menu action (L6)

/// What a context-menu action does once the list may have moved on since the menu was built (spec 6.5).
enum DriveStaleActionVerdict: Equatable {
    case run
    /// The row is no longer the one the menu was built for: nothing runs; the OSD says so.
    case stale
    /// "拷贝文件名" takes the name of the row as it is now.
    case copy(String)
}

enum DriveStaleActionRules {
    static var notice: String { FL("这一项已更新，请重新选择") }

    /// `isCurrent`: the row the menu was built for is still in the list unchanged. `listedName`: the name of that row now (nil: it left).
    /// `selectionIsEmpty`: the selection actions have nothing left to act on.
    static func verdict(_ action: DriveMenuAction, isCurrent: Bool, listedName: String?, selectionIsEmpty: Bool) -> DriveStaleActionVerdict {
        switch action {
        case .open, .play, .playFromStart, .showDetail, .mark, .markFolderVideos, .addToCinema, .removeFromCinema:
            return isCurrent ? .run : .stale
        case .playSelection, .markSelection:
            return selectionIsEmpty ? .stale : .run
        case .copyName:
            return listedName.map { .copy($0) } ?? .stale
        default:
            return .run
        }
    }
}

/// The effects of a context-menu action that are not the browser's own: what the person is told, the pasteboard, the cinema.
struct DriveContextHooks {
    var showStale: () -> Void = {}
    var copy: (String) -> Void = { _ in }
    var addToCinema: (DriveCinemaTarget) -> Void = { _ in }
    var removeFromCinema: (_ target: DriveCinemaTarget, _ name: String) -> Void = { _, _ in }
}

extension NASBrowserState {
    /// Runs the action of a context menu (spec 6.5): the menu was built for `entry` some time ago, so nothing runs unless that row is still
    /// in the list as it was. A selection action runs only on what is still selected and listed. 拷贝文件名 takes the name now listed.
    func runContextAction(_ action: DriveMenuAction, entry: NetworkShareEntry, in entries: [NetworkShareEntry], mediaIsOpen: Bool,
                          hooks: DriveContextHooks) {
        let verdict = DriveStaleActionRules.verdict(action, isCurrent: isCurrentActionEntry(entry), listedName: listedEntry(for: entry.id)?.name,
                                                    selectionIsEmpty: selectedEntries(in: entries).isEmpty)
        switch verdict {
        case .stale: hooks.showStale(); return
        case .copy(let name): hooks.copy(name); return
        case .run: break
        }
        switch action {
        case .open: click(entry, command: false, shift: false, clickCount: 1, in: entries, mediaIsOpen: mediaIsOpen)
        case .play: playQueue(entry, queue: entries, fromStart: false)
        case .playFromStart: playFromStart(entry, queue: entries)
        case .showDetail: openDetail?(entry)
        case .mark(let watched): mark([entry], watched: watched)
        case .playSelection: playSelection(in: entries)
        case .markSelection(let watched): markSelection(in: entries, watched: watched)
        case .markFolderVideos(let watched): markVideos(inFolder: entry, watched: watched)
        case .addToCinema, .removeFromCinema:
            guard let target = DriveCinemaRules.target(for: entry, kind: DriveItemKind(entry), driveID: currentFolderRef?.source.driveID) else { return }
            if action == .addToCinema { hooks.addToCinema(target) } else { hooks.removeFromCinema(target, entry.name) }
        default: break
        }
    }
}
