import Foundation

/// What the saves of a session need from the app.
@MainActor struct VodPanSouSaveHooks {
    var service: () -> (any QuarkFSSaveServing)?
    var client: () throws -> VodPanSouClient
    /// The folder chosen last, for whatever account.
    var rememberedFolder: () -> VodPanSouDestination?
    var rememberFolder: (VodPanSouDestination?) -> Void
    /// The three windows. Each returns nil, or `cancelled`, when the user closes it.
    var askPasscode: (_ wrong: Bool) async -> String?
    var chooseFolder: (_ root: VodPanSouDestination, _ remembered: VodPanSouDestination?, any QuarkFSSaveServing) async -> VodPanSouFolderChoice
    var confirm: (VodPanSouSaveReview) async -> VodPanSouSaveDecision?
    /// Tells the user about a save whose row is not on the screen. `mustBeSeen` is false for a save that went as it should.
    var notify: (_ text: String, _ mustBeSeen: Bool) -> Void
    var hasMediaOpen: () -> Bool
    var size: (Int64) -> String
    /// Clears a name of links and of the given passcodes; the second text stands in for one that cannot be shown.
    var display: (String, [String], String) -> String
    var playback: VodPanSouPlaybackHooks
    /// Closed, not just in the Dock or hidden.
    var isPlayerClosed: () -> Bool = { false }
    /// Has a closure called whenever the player window closes.
    var onPlayerClose: (@escaping () -> Void) -> Void = { _ in }
}

/// The saves of one session, in memory only. They belong to the session and not to the page: a save takes minutes, and a page that is left
/// must not take the answer with it, or the user would save the same share again.
///
/// One save at a time. `transferAfterUserConfirmation` is called in one place, for the click on 转存 in the window that is open now.
/// Nothing here sends a save twice, whatever the answer was.
@MainActor @Observable final class VodPanSouSaveCenter: @MainActor VodPanSouRedacted {
    private enum Past: Equatable { case none, saved(String), uncertain }
    private struct Finished {
        let share: VodPanSouSavedShare
        let folder: VodPanSouDestination
        let videos: [VodPanSouSavedVideo]
        let rows: [VodPanSouSavedCard.SavedVideoRow]
        var isOpening = false
        var problem: String?
    }
    private enum State { case checking, asking, saving, stopped(VodPanSouSaveNotice), saved(Finished) }
    private struct Record {
        var state: State?
        /// What became of the share in this run. 知道了 does not clear it.
        var past = Past.none
        /// Typed by the user and accepted by QuarkFS while looking at the share; kept until Flayer quits.
        var passcode: String?
        var lastUsed = 0
    }
    /// What VoiceOver says; `number` grows with each text.
    struct SaveAnnouncement: Equatable { var number = 0; var text = "" }

    private var records: [URL: Record] = [:]
    /// The one save that is under way.
    private var current: (id: UUID, url: URL)?
    private(set) var speech = SaveAnnouncement()
    @ObservationIgnored private let hooks: VodPanSouSaveHooks
    @ObservationIgnored private(set) var work: Task<Void, Never>?
    @ObservationIgnored private var page: (scope: VodPanSouScope, shows: (URL) -> Bool)?
    @ObservationIgnored private(set) var opening: (id: UUID, url: URL, task: Task<Void, Never>)?
    @ObservationIgnored private var clock = 0
    /// One of the three windows is open: the next step is the user's.
    @ObservationIgnored private var isAsking = false
    /// The user has clicked 转存 in the confirmation of the save that is under way.
    @ObservationIgnored private var hasConfirmed = false
    static let limit = 50

    init(hooks: VodPanSouSaveHooks) {
        self.hooks = hooks
        hooks.onPlayerClose { [weak self] in self?.playerClosed() }
    }

    // MARK: What a row shows

    func stage(of url: URL) -> VodPanSouSaveStage? {
        switch records[url]?.state {
        case nil: nil
        case .checking: .checking
        case .asking: .asking
        case .saving: .saving
        case .stopped(let notice): .stopped(notice)
        case .saved(let done): .saved(card(done))
        }
    }
    private func card(_ done: Finished) -> VodPanSouSavedCard {
        .init(message: done.isOpening ? VodPanSouSaveText.opening : done.problem ?? Self.summary(done),
              notes: done.share.skippedItems > 0 ? [VodPanSouSaveText.skipped(done.share.skippedItems)] : [],
              videos: done.rows, isOpening: done.isOpening)
    }
    private static func summary(_ done: Finished) -> String {
        if done.share.items.isEmpty { return VodPanSouSaveText.savedWithoutFiles }
        let isComplete = done.share.listing == .complete
        if done.videos.isEmpty { return isComplete ? VodPanSouSaveText.savedWithoutVideo : VodPanSouSaveText.savedWithoutFullList }
        return isComplete ? VodPanSouSaveText.saved(to: done.folder.spoken) : VodPanSouSaveText.savedInPart
    }

    /// The share with a typed passcode that QuarkFS accepted while looking at it; otherwise the share as delivered.
    func shareForHandOff(_ share: VodPanSouShare) -> VodPanSouShare {
        guard let typed = records[share.url]?.passcode,
              let with = VodPanSouShare(share.url.absoluteString, extractionCode: typed) else { return share }
        return with
    }

    /// The share whose window is open, or that is being sent. No other can be started until that has ended.
    var busyURL: URL? {
        guard let current else { return nil }
        switch records[current.url]?.state {
        case .asking, .saving: return current.url
        case nil, .checking, .stopped, .saved: return nil
        }
    }

    // MARK: The page

    /// `shows` tells whether the page has a row for a share right now.
    func pageAppeared(_ scope: VodPanSouScope, shows: @escaping (URL) -> Bool) { page = (scope, shows) }
    func pageLeft(_ scope: VodPanSouScope) {
        guard page?.scope == scope else { return }
        page = nil
        cancelChecking()
        // A slow drive can take a minute to list a folder. No player may open over what the user has gone to since.
        cancelOpening()
    }
    /// The page replaces its results, or has none any more.
    func resultsLeft() { cancelChecking() }
    /// The page is told nothing and is still there when the window comes back, so it is not forgotten here. Only what was sent goes on:
    /// without the player window no other window and no video may open by itself. An open window of the save stays: a click on 转存 there
    /// still counts.
    private func playerClosed() {
        cancelOpening()
        guard let current, !isAsking else { return }
        switch records[current.url]?.state {
        case .checking, .asking: endWithoutPlayer()
        case nil, .saving, .stopped, .saved: break
        }
    }
    /// Nobody can be asked any more. A save that was never confirmed goes as if it was cancelled; after that the row says that nothing was saved.
    private func endWithoutPlayer() {
        guard let url = current?.url else { return }
        giveUp()
        guard hasConfirmed else { return }
        let notice = VodPanSouSaveText.playerWasClosed
        set(.stopped(notice), for: url)
        say(notice.message)
        hooks.notify(VodPanSouSaveText.stoppedElsewhere, true)
    }

    // MARK: What the user does

    /// 转存…, and 换个文件夹… with `choosingFolder`. `title` is clear of links and passcodes.
    /// Returns whether it was started.
    @discardableResult func start(_ result: VodPanSouResult, title: String, choosingFolder: Bool = false) -> Bool {
        let url = result.id
        if let current {
            guard current.url != url, case .checking? = records[current.url]?.state else { return false }
            cancelChecking()
        }
        var refused: VodPanSouSaveNotice?
        switch records[url]?.state {
        case nil: break
        case .stopped(let notice) where !notice.isUncertain: refused = choosingFolder ? notice : nil
        case .stopped, .checking, .asking, .saving, .saved: return false
        }
        let id = UUID(), started = page?.scope, openingMark = hooks.playback.openingMark
        current = (id, url)
        hasConfirmed = false
        set(.checking, for: url)
        work = Task {
            var isStill: (() -> Bool)?
            let ending = await walk(id, result, title: title, choosingFolder: choosingFolder) { isStill = openingMark() }
            // Cancelled while QuarkFS was being asked: another save may be under way by now.
            guard current?.id == id else { return }
            current = nil
            // The page can stay while the row goes: another search, or a search service that ended the sign-in. Or the whole window is closed.
            let isHere = !hooks.isPlayerClosed() && page.map { $0.scope == started && $0.shows(url) } ?? false
            switch ending {
            case .dropped: set(refused.map(State.stopped), for: url)
            case .stopped(let notice):
                if notice.isUncertain { records[url]?.past = .uncertain }
                set(.stopped(notice), for: url)
                say(notice.message)
                if !isHere { hooks.notify(notice.isUncertain ? notice.message : VodPanSouSaveText.stoppedElsewhere, true) }
            case .saved(let share, let folder, let seen):
                let done = finished(share, folder, passcodes: [result.share.extractionCode, records[url]?.passcode].compactMap { $0 })
                records[url]?.past = .saved(folder.spoken)
                set(.saved(done), for: url)
                say(Self.summary(done))
                if !isHere {
                    if share.items.isEmpty { hooks.notify(VodPanSouSaveText.savedWithoutFiles, true) } else { hooks.notify(VodPanSouSaveText.savedElsewhere, false) }
                }
                // The first of an incomplete list need not be the first of the share, and where the window could not list everything it said
                // that nothing will play. Without the connection it did not say that what is open now will be closed.
                // Whoever opened something else meanwhile, or is waiting for another saved video, keeps that.
                else if !seen.share.truncated, seen.isConnected || !hooks.hasMediaOpen(), share.listing == .complete, !done.videos.isEmpty,
                        opening == nil, isStill?() == true { open(0, of: url, mayBeUnread: !share.directoryRefreshed) }
            }
        }
        return true
    }

    /// 取消 while QuarkFS is being asked. An open window is closed by the user, and a save that was sent cannot be taken back.
    func cancelChecking() {
        guard let current, case .checking? = records[current.url]?.state else { return }
        giveUp()
    }
    private func giveUp() {
        guard let current else { return }
        self.current = nil
        work?.cancel()
        set(nil, for: current.url)
    }

    /// 知道了.
    func dismiss(_ url: URL) {
        switch records[url]?.state {
        case .stopped, .saved: break
        case nil, .checking, .asking, .saving: return
        }
        if opening?.url == url { cancelOpening() }
        set(nil, for: url)
    }

    /// 播放, for one of the listed videos.
    func play(_ index: Int, of url: URL) { open(index, of: url, mayBeUnread: true) }

    // MARK: One save

    private enum Ending {
        /// The user closed a window.
        case dropped
        case stopped(VodPanSouSaveNotice)
        case saved(VodPanSouSavedShare, VodPanSouDestination, Seen)
    }
    private struct Halt: Error { let notice: VodPanSouSaveNotice }

    private func walk(_ id: UUID, _ result: VodPanSouResult, title: String, choosingFolder: Bool, confirmed: () -> Void) async -> Ending {
        let url = result.id
        var share = result.share, isLate = false, mustChoose = choosingFolder
        var typedPasscode = records[url]?.passcode
        if let typed = typedPasscode, let with = VodPanSouShare(url.absoluteString, extractionCode: typed) { share = with }
        while true {
            // Given up before this began, or while a passcode was typed: the row must not come back.
            guard current?.id == id else { return .dropped }
            set(.checking, for: url)
            var moment = VodPanSouSaveMoment.looking
            do {
                let seen = try await look(id, at: share, typedPasscode: typedPasscode)
                guard current?.id == id else { return .dropped }
                let selection = VodPanSouResult(share: share, title: title, source: nil, sourceDate: nil, sizeBytes: nil, sizeText: nil, session: result.session)
                let remembered = hooks.rememberedFolder().flatMap { $0.accountID == seen.account ? $0 : nil }
                var folder: VodPanSouDestination
                if let remembered, !mustChoose { folder = remembered } else {
                    switch await chooseFolder(id, url, seen, remembered: remembered) {
                    case .chosen(let chosen): folder = chosen
                    case .cancelled: return .dropped
                    case .stopped(let notice): return .stopped(notice)
                    }
                    mustChoose = false
                }
                while true {
                    // QuarkFS has opened the share, whatever the search service says of it, and looks again before it saves. Said here and not
                    // after the look: the folder window may have been open for minutes.
                    await seen.client.noteOpened(share)
                    let ticket = try await seen.client.prepareTransfer(selection, to: folder, expectedTopLevelItems: seen.share.topLevelItemCount)
                    guard current?.id == id else { return .dropped }
                    set(.asking, for: url)
                    let review = review(title: title, share: share, seen, folder: folder, isLate: isLate, past: records[url]?.past ?? .none)
                    let decision = await asking { await hooks.confirm(review) }
                    guard let decision else { return .dropped }
                    if decision == .changeFolder {
                        switch await chooseFolder(id, url, seen, remembered: folder) {
                        case .chosen(let chosen): folder = chosen
                        case .cancelled: break
                        case .stopped(let notice): return .stopped(notice)
                        }
                        continue
                    }
                    moment = .saving
                    hasConfirmed = true
                    confirmed()
                    set(.saving, for: url)
                    say(FL("正在转存，可能要几分钟。这时不要退出 Flayer 和 QuarkFS。"))
                    let saved = try await seen.client.transferAfterUserConfirmation(ticket, reviewedShare: selection.id, reviewedDestination: folder)
                    return .saved(saved, folder, seen)
                }
            } catch let halt as Halt { return .stopped(halt.notice) }
            catch {
                guard current?.id == id else { return .dropped }
                if case .refused(let refusal)? = error as? QuarkFSSaveError {
                    switch refusal {
                    case .accountChanged, .destinationMissing: hooks.rememberFolder(nil)
                    case .passcodeWrong:
                        records[url]?.passcode = nil
                        typedPasscode = nil
                    default: break
                    }
                }
                switch VodPanSouSaveText.verdict(error, moment, size: hooks.size) {
                case .stop(let notice): return .stopped(notice)
                case .confirmAgain: isLate = true
                case .askPasscode(let wrong):
                    if wrong {
                        records[url]?.passcode = nil
                        typedPasscode = nil
                    }
                    set(.asking, for: url)
                    guard let code = await asking({ await hooks.askPasscode(wrong) }), let with = VodPanSouShare(url.absoluteString, extractionCode: code) else { return .dropped }
                    typedPasscode = code
                    share = with
                }
            }
        }
    }

    private struct Seen {
        let service: any QuarkFSSaveServing
        let client: VodPanSouClient
        let account: String
        let share: QuarkFSShareInspection
        let isConnected: Bool
    }
    /// Reads only. Whatever keeps the share from being saved is said here, before any window opens.
    private func look(_ id: UUID, at share: VodPanSouShare, typedPasscode: String?) async throws -> Seen {
        guard let service = hooks.service() else { throw QuarkFSSaveError.unavailable(.notInstalled) }
        let status = try await service.status()
        guard status.signedIn else { throw Halt(notice: VodPanSouSaveText.signedOut) }
        guard status.credentialUnavailable != true, let account = status.accountId, !account.isEmpty else { throw Halt(notice: VodPanSouSaveText.signInUnreadable) }
        try Task.checkCancellation()
        let seen = try await service.inspect(share, accountID: account)
        if current?.id == id, let typedPasscode { records[share.url]?.passcode = typedPasscode }
        guard seen.saveable else { throw Halt(notice: VodPanSouSaveText.notSaveable(seen.notSaveableReason)) }
        guard seen.hasEnoughSpace != false else {
            throw Halt(notice: VodPanSouSaveText.noSpace(required: seen.totalSizeBytes, free: seen.freeBytes, size: hooks.size))
        }
        let client = try hooks.client()
        return .init(service: service, client: client, account: account, share: seen, isConnected: status.webdavRunning)
    }

    private func chooseFolder(_ id: UUID, _ url: URL, _ seen: Seen, remembered: VodPanSouDestination?) async -> VodPanSouFolderChoice {
        guard let root = try? VodPanSouDestination.root(accountID: seen.account) else { return .stopped(VodPanSouSaveText.signInUnreadable) }
        set(.asking, for: url)
        let choice = await asking { await hooks.chooseFolder(root, remembered, seen.service) } ?? .cancelled
        if case .chosen(let folder) = choice { hooks.rememberFolder(folder) }
        return choice
    }
    /// Every window of a save opens here: none without the player window, which may have closed under the window before.
    private func asking<Answer>(_ window: () async -> Answer?) async -> Answer? {
        guard !hooks.isPlayerClosed() else {
            endWithoutPlayer()
            return nil
        }
        isAsking = true
        defer { isAsking = false }
        return await window()
    }

    private func review(title: String, share: VodPanSouShare, _ seen: Seen, folder: VodPanSouDestination, isLate: Bool, past: Past) -> VodPanSouSaveReview {
        let facts = seen.share, size = hooks.size(facts.totalSizeBytes)
        let name = hooks.display(facts.title ?? "", [share.extractionCode].compactMap { $0 }, "")
        var warnings: [String] = []
        switch past {
        case .uncertain: warnings.append(VodPanSouSaveText.wasUncertain)
        case .saved(let place): warnings.append(VodPanSouSaveText.wasSaved(to: place))
        case .none: break
        }
        if isLate { warnings.append(VodPanSouSaveText.tookTooLong) }
        if !seen.isConnected { warnings.append(VodPanSouSaveText.connectionIsOff) }
        if facts.hasEnoughSpace == nil { warnings.append(VodPanSouSaveText.spaceIsUnknown) }
        var notes = [VodPanSouSaveText.savesAll]
        if facts.truncated { notes = [VodPanSouSaveText.savesAllWithoutPlaying] }
        // The warning says what playing takes.
        else if !seen.isConnected { notes = [VodPanSouSaveText.savesAllForNow] }
        else if hooks.hasMediaOpen() { notes.append(VodPanSouSaveText.closesCurrent) }
        let fileCount = facts.truncated ? FL("至少 \(facts.fileCount) 个") : facts.fileCount == 1 ? FL("1 个", context: "file") : FL("\(facts.fileCount) 个")
        return .init(title: title, subtitle: name.isEmpty || name == title ? FL("夸克网盘分享") : name,
                     fileCount: fileCount,
                     totalSize: facts.truncated ? FL("至少 \(verbatim: size)") : size, location: folder.spoken, freeSpace: hooks.size(facts.freeBytes),
                     warnings: warnings, notes: notes)
    }

    private func finished(_ share: VodPanSouSavedShare, _ folder: VodPanSouDestination, passcodes: [String]) -> Finished {
        let videos = VodPanSouSavePlan.videos(share, in: folder)
        return .init(share: share, folder: folder, videos: videos, rows: videos.enumerated().map { place, video in
            .init(id: place, name: hooks.display(video.relativePath, passcodes, FL("视频 \(place + 1)")), detail: hooks.size(video.sizeBytes))
        })
    }

    // MARK: Playing

    private func open(_ index: Int, of url: URL, mayBeUnread: Bool) {
        guard case .saved(let done)? = records[url]?.state, done.videos.indices.contains(index) else { return }
        cancelOpening()
        let id = UUID(), player = VodPanSouSavePlayer(hooks: hooks.playback)
        updateOpening(url, true, problem: nil)
        opening = (id, url, Task {
            let end = await player.play(index, of: done.videos, mayBeUnread: mayBeUnread)
            guard opening?.id == id else { return }
            opening = nil
            let problem = Self.problem(end)
            updateOpening(url, false, problem: problem)
            if let problem { say(problem) }
        })
    }
    private func cancelOpening() {
        guard let opening else { return }
        opening.task.cancel()
        self.opening = nil
        updateOpening(opening.url, false, problem: nil)
    }
    private func updateOpening(_ url: URL, _ isOpening: Bool, problem: String?) {
        guard case .saved(var done)? = records[url]?.state else { return }
        done.isOpening = isOpening
        done.problem = problem
        records[url]?.state = .saved(done)
    }
    private static func problem(_ end: VodPanSouSavePlayer.End) -> String? {
        switch end {
        case .opened, .abandoned: nil
        case .notConnected: VodPanSouSaveText.connectionNeeded
        case .missing(serverWasRefreshed: true): VodPanSouSaveText.keptByAnotherReader
        case .missing(serverWasRefreshed: false): VodPanSouSaveText.notThereYet
        case .notReady: VodPanSouSaveText.notPlayableYet
        case .unread: VodPanSouSaveText.notThereYet
        }
    }

    // MARK: Records

    private func say(_ text: String) { speech = .init(number: speech.number + 1, text: text) }

    private func set(_ state: State?, for url: URL) {
        clock += 1
        var record = records[url] ?? Record()
        record.state = state
        record.lastUsed = clock
        records[url] = record
        // What was saved, or may have been, is never forgotten: the next confirmation has to say so.
        while records.count > Self.limit {
            guard let oldest = records.filter({ $0.value.state == nil && $0.value.past == .none }).min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key
            else { return }
            records.removeValue(forKey: oldest)
        }
    }
}
