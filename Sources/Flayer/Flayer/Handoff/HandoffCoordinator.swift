import Foundation
import Observation

/// What the confirmation panel shows for one recognised item.
struct HandoffRequest: Identifiable, Equatable, Sendable {
    let id: UUID
    let item: HandoffItem
    let origin: HandoffOrigin
    /// The cleaned `dn` name of a magnet link, the file name of a torrent file, nil for a share link.
    var displayName: String? { item.displayName }
    /// The applications the item can go to, best first. Empty never reaches a panel (see `HandoffOutcome.noApplicationFound`).
    let candidates: [HandoffTarget]
    /// The candidate the panel starts on.
    let preselected: HandoffTarget?
    /// The panel can hide the remember choice; only this file can set the provenance.
    fileprivate(set) var isPanSou = false
    /// In-memory boundary for automatic copies; two pastes may arrive before the queue drains.
    fileprivate var inputID: UUID?

    init(id: UUID, item: HandoffItem, origin: HandoffOrigin, candidates: [HandoffTarget], preselected: HandoffTarget?) {
        self.id = id
        self.item = item
        self.origin = origin
        self.candidates = candidates
        self.preselected = preselected
    }

    /// An extraction code to show beside a share link (the panel may mask it); nil otherwise.
    var extractionCode: String? {
        if case .shareLink(let share) = item { return share.extractionCode }
        return nil
    }

    /// What the user must do after the hand-off, for the panel and for the outcome: where to paste, where to drag the file.
    func instruction(for target: HandoffTarget) -> String {
        HandoffInstructions.text(for: item, target: target)
    }

}

/// How a hand-off ended. Views show the text and nothing else; no value carries a link, a hash or a code.
public enum HandoffOutcome: Equatable, Sendable {
    /// Passed on. `instruction` says what the user does next ("copied; paste it under cloud download").
    case handedOff(application: String, instruction: String)
    /// No application can take it. Flayer installs nothing.
    case noApplicationFound(message: String)
    case failed(FlayerError)
}

enum HandoffInstructions {
    static func text(for item: HandoffItem, target: HandoffTarget) -> String {
        let name = target.displayName
        switch (item.kind, target.method) {
        case (.magnet, .openDirectly), (.torrentFile, .openDirectly):
            return FL("已交给“\(verbatim: name)”，请在其中确认添加下载。")
        case (.magnet, _):
            return FL("已复制磁力链接并打开“\(verbatim: name)”。请在“云下载”或“添加链接”里粘贴。")
        case (.torrentFile, _) where target.kind == .bitTorrentClient:
            return FL("已在访达中选中该文件并打开“\(verbatim: name)”。请把文件拖进该应用的窗口。")
        case (.torrentFile, _):
            return FL("已在访达中选中该文件并打开“\(verbatim: name)”。请把文件拖进其“云下载”。")
        case (.shareLink, _):
            if case .shareLink(let share) = item, let code = share.extractionCode, !code.isEmpty {
                return FL("已复制链接（含提取码）并打开“\(verbatim: name)”。请在其中打开链接，点“保存到网盘”。")
            }
            return FL("已复制链接并打开“\(verbatim: name)”。请在其中打开链接，点“保存到网盘”。")
        }
    }

    static var nothingFound: String {
        FL("没有找到能处理磁力链接或 .torrent 文件的应用。Flayer 不会为你安装任何软件。")
    }
}

/// The only thing the hand-off's views talk to. Owned by the session; create it with the live seam in the app and the fake in tests.
///
/// Flow: `submit` recognised items → for each one either a `pending` request for the confirmation panel, or an immediate
/// hand-off (skip-confirmation stored, request from inside the app, the stored application is available), or the
/// "nothing found" outcome. The panel calls `confirm(target:rememberChoice:)` or `cancel()`. Requests that arrive while one is
/// pending wait in order (`queuedCount`).
///
/// A request from outside the app (`HandoffOrigin.external`) always shows the panel, whatever the stored preference says.
///
/// Nothing about an item is ever written to disk or to a log. The preferences store receives only the application's bundle
/// identifier and the skip flag when the user ticks "do this without asking next time".
@MainActor
@Observable
public final class HandoffCoordinator {
    /// The request waiting for the user, if any.
    private(set) var pending: HandoffRequest?
    /// The result of the latest hand-off or failed attempt; views show it and may set it back to nil.
    var lastOutcome: HandoffOutcome?

    /// Session-only receipts for the last 50 request IDs, independent of the global OSD.
    /// A confirmed batch shares its hand-off outcome. No links, extraction codes or items.
    private var recentOutcomes: [(id: UUID, result: HandoffOutcome)] = []

    /// Returns nil for pending, cancelled, unknown or evicted requests. A successful
    /// hand-off does not mean the external app saved anything to the cloud.
    public func outcome(for requestID: UUID) -> HandoffOutcome? {
        recentOutcomes.last { $0.id == requestID }?.result
    }

    private func record(_ result: HandoffOutcome, for requests: [HandoffRequest]) {
        let limit = HandoffArrivalWatcher.maximumArrivals
        let added = requests.suffix(limit).map { (id: $0.id, result: result) }
        recentOutcomes = Array(recentOutcomes.suffix(limit - added.count)) + added
        lastOutcome = result
    }

    /// Requests behind `pending`.
    var queuedCount: Int { queue.count }
    /// Requests the user has not answered yet: the pending one, the ones behind it and the ones the "no application" panel still shows.
    var waitingCount: Int { queue.count + (pending == nil ? 0 : 1) + unhandled.count }
    /// Requests for which no application was found. The panel shows them in its "no application" state; its one action is
    /// `resolveUnhandled()` (copy the links, or show the files in Finder) and `dismissUnhandled()` closes it.
    private(set) var unhandled: [HandoffRequest] = []

    @ObservationIgnored private let system: any HandoffSystem
    @ObservationIgnored private let targets: HandoffTargets
    @ObservationIgnored private let preferences: FlayerPreferencesStore
    @ObservationIgnored private var queue: [HandoffRequest] = []
    @ObservationIgnored private var drainTask: Task<Void, Never>?
    /// Prepares a bounded cloud snapshot. The returned action is for a successful hand-off only.
    typealias StartCloudWatch = @MainActor () -> Void
    @ObservationIgnored var prepareCloudWatch: (@MainActor (HandoffTarget) async -> StartCloudWatch?)?
    /// Called after a successful hand-off, with the item's kind and the target.
    @ObservationIgnored var didHandOff: (@MainActor (HandoffItem.Kind, HandoffTarget) -> Void)?
    /// E2 / R3: only confirmed PanSou IDs, after the cloud-watch callback and
    /// outcome recording. Preserve the session's existing watcher hookup when observing.
    @ObservationIgnored public var didHandOffPanSou: (@MainActor ([UUID]) -> Void)?
    /// Called after a hand-off that ran without the panel (the stored "without asking" choice), with its outcome: the place for the
    /// one-line message that tells the user it happened.
    @ObservationIgnored var didHandOffWithoutAsking: (@MainActor (HandoffOutcome, HandoffItem.Kind, HandoffTarget) -> Void)?

    init(system: any HandoffSystem, targets: HandoffTargets? = nil, preferences: FlayerPreferencesStore? = nil) {
        self.system = system
        self.targets = targets ?? HandoffTargets(system: system)
        self.preferences = preferences ?? FlayerPreferencesStore.shared
    }

    /// The preferences store the coordinator reads and writes (for tests that set the stored choice).
    var preferencesForTesting: FlayerPreferencesStore { preferences }

    /// The system seam in use (for tests that check no live one is behind a render session).
    var systemForTesting: any HandoffSystem { system }

    /// Whether the cloud mode is available now: the helper is installed and the cloud client resolves.
    /// Pass this to `HandoffRecogniser.recognise(in:cloudAvailable:)` so that share links are recognised only then.
    var cloudAvailable: Bool { targets.cloudAvailable }

    /// The applications that take magnet links, best first: the choices of the settings. Asks the system, so call it when a page opens.
    func magnetApplications() -> [HandoffTarget] { targets.magnetCandidates() }

    /// The cloud client's name while the cloud mode is available; nil otherwise.
    var cloudApplicationName: String? { targets.cloudClient()?.displayName }

    /// Whether the interface language makes the cloud client the automatic choice (when it is available).
    var automaticPrefersCloud: Bool { targets.prefersCloudByLanguage() && targets.cloudAvailable }

    /// Recognises magnet links and, when the cloud mode is available, share links in `text`. Empty when there are none.
    func recognise(in text: String) -> [HandoffItem] {
        HandoffRecogniser.recognise(in: text, cloudAvailable: targets.cloudAvailable)
    }

    /// Hands items to the user's application, asking first unless the stored choice allows going straight on.
    func submit(_ items: [HandoffItem], origin: HandoffOrigin) {
        let inputID = UUID()
        for item in items { _ = enqueue(item, origin: origin, isPanSou: false, inputID: inputID) }
        advance()
    }

    /// A search result is external input, even if the stored preference skips in-app confirmations.
    /// Keep the validated share ID intact: parsing prose again can truncate '-' or '_' in a valid ID.
    func submitPanSou(_ share: VodPanSouShare) throws -> HandoffRequest {
        guard preferences.value.allowsVod(.panSou) else { throw VodPanSouError.disabled }
        let link = HandoffShareLink(link: share.url.absoluteString, shareID: share.url.lastPathComponent,
                                    extractionCode: share.extractionCode)
        let request = enqueue(.shareLink(link), origin: .external, isPanSou: true)
        advance()
        return request
    }

    /// Runs the hand-off of the pending request to `target`, which must be one of its candidates, and shows the next request.
    /// With `rememberChoice` the application and "without asking next time" are stored in the preferences.
    @discardableResult
    func confirm(target: HandoffTarget, rememberChoice: Bool) async -> HandoffOutcome? {
        guard let request = pending, let chosen = request.candidates.first(where: { $0.id == target.id }) else { return nil }
        return await confirmRequests([request], target: chosen, rememberChoice: rememberChoice)
    }

    /// The pending request and the requests right behind it that the same choice settles: same kind, same origin, and the chosen
    /// application is one of their candidates. A paste with several links is one panel and one hand-off.
    var pendingBatch: [HandoffRequest] {
        guard let first = pending else { return [] }
        return [first] + queue.filter {
            $0.item.kind == first.item.kind && $0.origin == first.origin && $0.isPanSou == first.isPanSou
        }
    }

    /// `confirm`, for the whole `pendingBatch` at once: the requests that can go to `target` are handed over together (copied
    /// links are joined on the pasteboard, so that the last one does not replace the others).
    /// `shown` are the ids of the requests the panel listed when it opened. Only those are handed over: a request that arrived
    /// while the panel was open was never shown, so it stays queued and gets its own panel. Without `shown` the current batch is used.
    @discardableResult
    func confirmBatch(target: HandoffTarget, rememberChoice: Bool, shown: [UUID]? = nil) async -> HandoffOutcome? {
        guard let request = pending, let chosen = request.candidates.first(where: { $0.id == target.id }) else { return nil }
        let shownIDs = shown.map(Set.init)
        if request.isPanSou, let shownIDs, !shownIDs.contains(request.id) { return nil }
        let members = pendingBatch.dropFirst().filter { member in
            (shownIDs?.contains(member.id) ?? true) && member.candidates.contains { $0.id == chosen.id }
        }
        let memberIDs = Set(members.map(\.id))
        queue.removeAll { memberIDs.contains($0.id) }
        return await confirmRequests([request] + members, target: chosen, rememberChoice: rememberChoice)
    }

    private func confirmRequests(_ requests: [HandoffRequest], target: HandoffTarget,
                                 rememberChoice: Bool) async -> HandoffOutcome? {
        guard let first = requests.first else { return nil }
        pending = nil
        defer { advance() }
        // Opt-out while the confirmation panel was open must not copy anything or launch the client.
        guard !first.isPanSou || preferences.value.allowsVod(.panSou) else { return nil }
        // Both single and batch confirmations come through here, even from older panels.
        if rememberChoice, requests.allSatisfy({ $0.origin == .inApp && !$0.isPanSou }) { remember(target) }
        let startWatch = await prepareCloudWatch?(target)
        // The user may have switched off PanSou while the snapshot was pending.
        guard !first.isPanSou || preferences.value.allowsVod(.panSou) else { return nil }
        let outcome = await run(requests.map(\.item), target: target, startWatch: startWatch)
        record(outcome, for: requests)
        if first.isPanSou, case .handedOff = outcome, target.kind == .cloudDrive,
           preferences.value.allowsVod(.panSou) {
            didHandOffPanSou?(requests.map(\.id))
        }
        return outcome
    }

    /// `cancel`, for the whole batch the panel showed (`shown`; the current `pendingBatch` without it). A request that arrived
    /// while the panel was open was not shown and is kept.
    func cancelBatch(shown: [UUID]? = nil) {
        let ids = shown.map(Set.init) ?? Set(pendingBatch.map(\.id))
        queue.removeAll { ids.contains($0.id) }
        pending = nil
        advance()
    }

    /// What the "no application" panel offers instead: the magnet links and share links go to the pasteboard, the `.torrent` files
    /// are shown in Finder. Clears the panel.
    @discardableResult
    func resolveUnhandled() -> HandoffOutcome? {
        let requests = unhandled.filter { !$0.isPanSou || preferences.value.allowsVod(.panSou) }
        unhandled = []
        guard !requests.isEmpty else { return nil }
        let items = requests.map(\.item)
        let texts = items.compactMap(Self.pasteboardText)
        if !texts.isEmpty { system.copyToPasteboard(texts.joined(separator: "\n")) }
        let files = items.compactMap { item -> URL? in if case .torrentFile(let file) = item { return file }; return nil }
        if !files.isEmpty { system.reveal(files) }
        return .noApplicationFound(message: HandoffInstructions.nothingFound)
    }

    /// Closes the "no application" panel without doing anything.
    func dismissUnhandled() { unhandled = [] }

    /// Returns when no automatic hand-off is running (tests and callers that must see `lastOutcome`).
    func waitUntilIdle() async {
        while let task = drainTask { await task.value }
    }

    /// Dismisses the pending request without doing anything and shows the next one.
    func cancel() {
        pending = nil
        advance()
    }

    // MARK: Internals

    /// Stores the application and "without asking next time". An explicit mode that asks for the other kind of application is
    /// changed to match, or the stored choice would be ignored (and the next hand-off would ask again).
    private func remember(_ chosen: HandoffTarget) {
        preferences.value.handoffApplicationBundleID = chosen.bundleIdentifier
        preferences.value.handoffSkipConfirmation = true
        // Automatic counts as what it resolves to now (the settings picker shows the same), so a stored application of the other
        // kind makes the mode explicit instead of leaving the picker and the hand-off disagreeing.
        let asked = HandoffTargets.kind(of: preferences.value.handoffMode) ?? (automaticPrefersCloud ? .cloudDrive : .bitTorrentClient)
        if asked != chosen.kind {
            preferences.value.handoffMode = chosen.kind == .cloudDrive ? .cloud : .local
        }
    }

    private func enqueue(_ item: HandoffItem, origin: HandoffOrigin, isPanSou: Bool, inputID: UUID? = nil) -> HandoffRequest {
        let candidates = targets.candidates(for: item)
        let settings = preferences.value
        let preselected = candidates.isEmpty ? nil : targets.preselected(
            from: candidates, mode: settings.handoffMode, chosenBundleIdentifier: settings.handoffApplicationBundleID)
        var request = HandoffRequest(id: UUID(), item: item, origin: origin, candidates: candidates, preselected: preselected)
        request.isPanSou = isPanSou
        request.inputID = inputID
        if candidates.isEmpty {
            record(.noApplicationFound(message: HandoffInstructions.nothingFound), for: [request])
            unhandled.append(request)
        } else {
            queue.append(request)
        }
        return request
    }

    /// Shows the next request, or runs the ones the stored choice lets through. Re-entered only after `pending` is cleared.
    private func advance() {
        guard pending == nil, drainTask == nil, !queue.isEmpty else { return }
        // A request that has to be asked about is shown at once; only the ones that run by themselves wait for the task.
        if let first = queue.first, !(allowsWithoutAsking(first) && first.preselected != nil) {
            pending = queue.removeFirst()
            return
        }
        drainTask = Task { [weak self] in
            guard let self else { return }
            await self.drain()
            self.drainTask = nil
            // A request that arrived while the last automatic hand-off ran.
            if self.pending == nil, !self.queue.isEmpty { self.advance() }
        }
    }

    private func drain() async {
        while pending == nil, !queue.isEmpty {
            let request = queue.removeFirst()
            if allowsWithoutAsking(request), let target = request.preselected {
                // Copies from this input may straddle a direct open or a reveal. Leave those in order
                // and never look past a request that must be confirmed (including any external input).
                var batch = [request]
                if target.method == .copyAndOpen {
                    let more = queue.prefix {
                        $0.inputID == request.inputID && allowsWithoutAsking($0)
                    }.filter { $0.preselected == target }
                    if !more.isEmpty {
                        batch.append(contentsOf: more)
                        let ids = Set(more.map(\.id))
                        queue.removeAll { ids.contains($0.id) }
                    }
                }
                let startWatch = await prepareCloudWatch?(target)
                let outcome = await run(batch.map(\.item), target: target, startWatch: startWatch)
                record(outcome, for: batch)
                didHandOffWithoutAsking?(outcome, request.item.kind, target)
            } else {
                pending = request
            }
        }
    }

    private func allowsWithoutAsking(_ request: HandoffRequest) -> Bool {
        let settings = preferences.value
        guard settings.handoffSkipConfirmation, request.origin == .inApp, let preselected = request.preselected else { return false }
        // The stored application is gone: the hand-off would go somewhere the user did not choose.
        if let chosen = settings.handoffApplicationBundleID { return preselected.bundleIdentifier == chosen }
        return true
    }

    /// Does the hand-off of `items` (one or a single paste for the same application) to `target`. Never throws: a failure becomes `.failed` with a
    /// message that names no link.
    private func run(_ items: [HandoffItem], target: HandoffTarget, startWatch: StartCloudWatch?) async -> HandoffOutcome {
        guard let first = items.first else { return .failed(FlayerError(category: .internalError, message: "")) }
        do {
            try await perform(items, target: target)
            startWatch?()
            let outcome = HandoffOutcome.handedOff(application: target.displayName,
                                                   instruction: HandoffInstructions.text(for: first, target: target))
            didHandOff?(first.kind, target)
            return outcome
        } catch {
            return .failed(FlayerError(category: .internalError,
                                       message: FL("无法交给“\(verbatim: target.displayName)”。请确认它已安装，然后重试。")))
        }
    }

    /// The text that goes to the pasteboard for an item the user pastes into the application; nil for a file.
    static func pasteboardText(_ item: HandoffItem) -> String? {
        switch item {
        case .magnet(let magnet): return magnet.link
        case .torrentFile: return nil
        case .shareLink(let share):
            var text = share.link
            if let code = share.extractionCode, !code.isEmpty {
                text += "\n提取码：" + code  // l10n-ignore: the label the cloud application itself recognises
            }
            return text
        }
    }

    private func perform(_ items: [HandoffItem], target: HandoffTarget) async throws {
        switch target.method {
        case .openDirectly:
            for item in items {
                switch item {
                case .magnet(let magnet):
                    if let url = URL(string: magnet.link) {
                        try await system.open([url], withApplicationAt: target.applicationURL)
                    } else {
                        // The system will not take this text as a URL: the user pastes it instead.
                        system.copyToPasteboard(magnet.link)
                        try await system.openApplication(at: target.applicationURL)
                    }
                case .torrentFile(let file):
                    try await system.open([file], withApplicationAt: target.applicationURL)
                case .shareLink:
                    break
                }
            }
        case .copyAndOpen:
            // One copy for the whole batch: a second copy would replace the first.
            system.copyToPasteboard(items.compactMap(Self.pasteboardText).joined(separator: "\n"))
            try await system.openApplication(at: target.applicationURL)
        case .revealAndOpen:
            let files = items.compactMap { item -> URL? in if case .torrentFile(let file) = item { return file }; return nil }
            if !files.isEmpty { system.reveal(files) }
            try await system.openApplication(at: target.applicationURL)
        }
    }
}
