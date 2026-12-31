import Foundation

/// What the step from a finished save to the player needs from the app. There is no way to save here.
@MainActor struct VodPanSouPlaybackHooks {
    /// The root of the WebDAV server of QuarkFS; nil when it is not set up, or is not the one Flayer knows.
    var base: () -> URL?
    /// Asks the system, never starts QuarkFS.
    var isConnected: () async -> Bool
    /// Whether a file of the drive is open or being opened, paused and finished playback included.
    var hasDriveFileOpen: () -> Bool
    /// Whether an order given now still counts, to be asked later: not when anything else was opened or closed since, or a film was left.
    var openingMark: () -> () -> Bool
    var close: () -> Void
    /// Returns once the readers of the closed file are gone.
    var released: () async -> Void
    var pause: (Duration) async throws -> Void
    var refresh: () async throws -> QuarkFSDirectoryRefresh
    /// Lists a folder of the drive without starting anything; nil when that is not possible now.
    var list: (URL) async -> [NetworkShareEntry]?
    /// Fills the playlist and opens one entry of it.
    var open: ([NetworkShareEntry], Int) -> Void
}

/// Opens a saved video: closes what keeps the old listing alive, has the server read its folders again, and opens the file only once it is
/// listed. A file that was never listed is not opened, because that would start QuarkFS and show an error for a file that is on its way.
@MainActor struct VodPanSouSavePlayer {
    enum End: Equatable { case opened, abandoned, notConnected, missing(serverWasRefreshed: Bool), notReady
        /// The folder could not be read, although the server runs.
        case unread
    }
    static let retryPauses: [Duration] = [.milliseconds(300), .seconds(1), .seconds(2)]
    static let closingPause = Duration.milliseconds(100)

    let hooks: VodPanSouPlaybackHooks

    /// `mayBeUnread` is false only right after a save whose answer said that the server was told to read its folders again.
    func play(_ index: Int, of videos: [VodPanSouSavedVideo], mayBeUnread: Bool) async -> End {
        var isStill = hooks.openingMark()
        func isOurs() -> Bool { !Task.isCancelled && isStill() }

        guard videos.indices.contains(index), let base = hooks.base(), let folder = VodPanSouSavePlan.folder(of: videos[index].path, base: base),
              await hooks.isConnected() else { return isOurs() ? .notConnected : .abandoned }
        guard isOurs() else { return .abandoned }

        var needsRefresh = mayBeUnread
        if hooks.hasDriveFileOpen() {
            hooks.close()
            isStill = hooks.openingMark()
            await hooks.released()
            guard isOurs(), (try? await hooks.pause(Self.closingPause)) != nil, isOurs() else { return .abandoned }
            needsRefresh = true
        }
        var refreshed = false
        if needsRefresh {
            switch await refresh() {
            case .notRunning: return isOurs() ? .notConnected : .abandoned
            case .done(let ok): refreshed = ok
            }
        }
        var mayTryAgain = refreshed || !needsRefresh, unread = 0
        var pauses = Self.retryPauses[...]
        while true {
            guard isOurs() else { return .abandoned }
            let listing = await hooks.list(folder)
            guard isOurs() else { return .abandoned }
            guard let listing else {
                let connected = await hooks.isConnected()
                guard isOurs() else { return .abandoned }
                guard connected else { return .notConnected }
                // The server may still be reading the folder from the drive, and another refresh would make it begin anew. One more look:
                // each may take as long as opening a folder takes.
                unread += 1
                guard unread < 2, let next = pauses.popFirst() else { return .unread }
                guard (try? await hooks.pause(next)) != nil else { return .abandoned }
                continue
            }
            let found = VodPanSouSavePlan.find(videos[index], in: listing, base: base)
            if case .ready(let entry) = found {
                open(index, entry, of: videos, listing: listing, base: base)
                return .opened
            }
            let end: End = found == .notReady ? .notReady : .missing(serverWasRefreshed: refreshed)
            guard mayTryAgain, let next = pauses.popFirst() else { return end }
            guard (try? await hooks.pause(next)) != nil, isOurs() else { return .abandoned }
            switch await refresh() {
            case .notRunning: return isOurs() ? .notConnected : .abandoned
            case .done(let ok):
                refreshed = ok
                mayTryAgain = ok
                guard ok else { return isOurs() ? (found == .notReady ? .notReady : .missing(serverWasRefreshed: false)) : .abandoned }
            }
        }
    }

    private enum Refreshed { case done(Bool), notRunning }
    private func refresh() async -> Refreshed {
        guard let answer = try? await hooks.refresh() else { return .done(false) }
        return answer.webdavRunning ? .done(answer.dirCacheRefreshed) : .notRunning
    }

    /// The playlist holds every video of the save, each with the address its folder listing gave when there was one:
    /// the same file opened from the drive browser then has the same place in the history.
    private func open(_ index: Int, _ entry: NetworkShareEntry, of videos: [VodPanSouSavedVideo], listing: [NetworkShareEntry], base: URL) {
        var queue: [NetworkShareEntry] = [], place = 0
        for (i, video) in videos.enumerated() {
            if i == index { place = queue.count; queue.append(entry); continue }
            if case .ready(let listed) = VodPanSouSavePlan.find(video, in: listing, base: base) { queue.append(listed) }
            else if let made = VodPanSouSavePlan.entry(for: video, base: base) { queue.append(made) }
        }
        hooks.open(queue, place)
    }
}
