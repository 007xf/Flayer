import SwiftUI

extension FlayerMetrics {
    static let vodPanSouFilterWidth: CGFloat = 220
    static let vodPanSouRowMinHeight: CGFloat = 56
    static let vodPanSouSkeletonRows = 6
    static let vodPanSouResultLimit = 50
}

// MARK: - D8/D9 value snapshots. The URL is a private lookup key, not a label, tooltip or accessibility value.

struct VodPanSouRowModel: Equatable, Identifiable {
    var id: URL
    var title: String
    var detail: String
    var validity: VodPanSouValidity?
    var isChecking: Bool
    var phase: VodPanSouHandoffPhase
    /// QuarkFS is on this Mac, so the row offers 转存… first.
    var offersSave = false
    /// Nil while no save of this share was started, and after 知道了.
    var save: VodPanSouSaveStage?
    /// Another share is being saved. One at a time.
    var isSavingAnother = false

    var canHandOff: Bool { validity != .bad && phase != .confirming && allowsNewStart }
    /// What the search service thinks of the link does not matter here: QuarkFS looks at the share itself.
    var canSave: Bool { offersSave && phase != .confirming && !isSavingAnother && allowsNewStart }
    /// A save that is under way, done or uncertain comes to its end first.
    private var allowsNewStart: Bool {
        switch save {
        case nil: true
        case .stopped(let notice): !notice.isUncertain
        case .checking, .asking, .saving, .saved: false
        }
    }
    var saveTitle: String {
        switch save {
        case .checking: VodPanSouRules.lookingTitle
        case .asking: VodPanSouRules.waitingTitle
        case .saving: VodPanSouRules.savingTitle
        case nil, .stopped, .saved: VodPanSouRules.saveTitle
        }
    }
    /// Why 转存… cannot be clicked, where the title does not say it.
    var saveObstacle: String? {
        switch save {
        case .checking, .asking, .saving: nil
        case .stopped(let notice) where notice.isUncertain: FL("先点“知道了”")
        case .saved: FL("先点“知道了”")
        case nil, .stopped: isSavingAnother ? FL("正在转存另一个分享") : nil
        }
    }
    /// The buttons under a save that was stopped, in this order. The link may not be one for the manual way.
    var remedies: [VodPanSouSaveNotice.Remedy] {
        guard case .stopped(let notice) = save else { return [] }
        return notice.remedies.filter {
            switch $0 {
            case .handOff: canHandOff
            case .changeFolder: canSave
            default: true
            }
        }
    }
    var handoffTitle: String { phase == .confirming ? VodPanSouRules.waitingTitle : VodPanSouRules.handoffTitle }
    var status: String {
        if isChecking { return VodPanSouRules.checkingTitle }
        return validity.flatMap { VodPanSouRules.badge($0)?.text } ?? ""
    }
}

enum VodPanSouHandoffPhase: Equatable {
    case idle, confirming, watching, notWatching, candidates([VodPanSouCandidate]), confirmed(name: String), stopped, failed(String)

    var message: String {
        switch self {
        case .idle: return ""
        case .confirming: return FL("请在确认窗口里核对后继续。")
        case .watching: return FL("已交给夸克。在夸克里保存好后，新出现的文件会列在这里。")
        case .notWatching: return FL("已交给夸克。Flayer 没有在留意网盘文件夹，保存好的文件不会出现在这里。")
        case .candidates: return FL("夸克网盘里出现了新文件，选一个播放：")
        case .confirmed(let name): return FL("已确认：\(verbatim: name)")
        case .stopped: return FL("已停止等待新文件。如果你已在夸克里保存了视频，可以在“NAS 与媒体库”里找到。")
        case .failed(let message): return message
        }
    }
}

struct VodPanSouCandidate: Equatable, Identifiable {
    var id: UUID
    var name: String
    var detail: String
}

struct VodPanSouHandoffRecord: Equatable {
    var requestID: UUID?
    var handedOff = false
    var failure: String?
    var ignored: Set<UUID> = []
}

enum VodPanSouPhase: Equatable {
    case unconfigured, connecting, signedOut, searching(slow: Bool), results, empty(filtered: Bool, hiddenCount: Int?)
    case failed(VodPanSouErrorPresentation), offline
}

struct VodPanSouErrorPresentation: Equatable {
    enum Action: Equatable { case settings, retry }
    var symbol: String
    var title: String
    var message: String
    var actions: [Action] = []
    var focusInclude = false
    var retrySilently = false
    var inline = false
}

struct VodPanSouTabData: Equatable {
    var query: String
    var include = ""
    var exclude = ""
    var includeError: String?
    var excludeError: String?
    var phase: VodPanSouPhase = .connecting
    var rows: [VodPanSouRowModel] = []
    var truncated = false
    var checkUnsupported = false
    var checkRateLimited = false
    var offlineWithResults = false
    var showSkeleton = false
    var focusRequest = 0
    var resultAnnouncement = 0
    /// QuarkFS is on this Mac.
    var offersSave = false
    var saveSpeech = VodPanSouSaveCenter.SaveAnnouncement()

    var showsKeywords: Bool { phase != .unconfigured && phase != .signedOut }
    var candidateIDs: Set<UUID> {
        var ids: Set<UUID> = []
        for row in rows {
            if case .candidates(let choices) = row.phase { ids.formUnion(choices.map(\.id)) }
        }
        return ids
    }
}

struct VodPanSouActions {
    var open: () -> Void = {}
    var search: () -> Void = {}
    var setInclude: (String) -> Void = { _ in }
    var setExclude: (String) -> Void = { _ in }
    var clearKeywords: () -> Void = {}
    var openSettings: () -> Void = {}
    var checkRows: ([URL]) -> Void = { _ in }
    var hideRow: (URL) -> Void = { _ in }
    var recheck: (URL) -> Void = { _ in }
    var retryChecks: () -> Void = {}
    var handOff: (URL) -> Void = { _ in }
    var choose: (URL, UUID) -> Void = { _, _ in }
    var notThese: (URL) -> Void = { _ in }
    var stopWaiting: (URL) -> Void = { _ in }
    var playConfirmed: (URL) -> Void = { _ in }
    /// The page came or went, or Flayer is in front again.
    var appeared: () -> Void = {}
    var left: () -> Void = {}
    /// 转存…. Nothing is saved before the user confirms it in a window.
    var save: (URL) -> Void = { _ in }
    /// 换个文件夹….
    var changeSaveFolder: (URL) -> Void = { _ in }
    /// 取消, while QuarkFS is being asked.
    var cancelSave: () -> Void = {}
    /// 知道了.
    var dismissSave: (URL) -> Void = { _ in }
    /// 重新搜索.
    var searchAgain: (URL) -> Void = { _ in }
    /// 播放, for the video with this number.
    var playSaved: (URL, Int) -> Void = { _, _ in }
}

enum VodPanSouKeywordError: Error, Equatable {
    case tooMany, tooLong, invalid
    var message: String {
        switch self {
        case .tooMany: return FL("最多 12 个关键词。")
        case .tooLong: return FL("每个关键词最多 32 个汉字或 96 个英文字母。")
        case .invalid: return VodPanSouError.invalidInput.localizedDescription
        }
    }
}

enum VodPanSouRules {
    static var handoffTitle: String { FL("交给夸克保存…") }
    static var waitingTitle: String { FL("正在等待确认") }
    static var checkingTitle: String { FL("正在检查链接…") }
    static var saveTitle: String { FL("转存…") }
    static var lookingTitle: String { FL("正在查看…") }
    static var savingTitle: String { FL("正在转存…") }

    /// Include the existing VStack spacing and the standard empty-state inset in the tab-to-icon gap.
    static func fullPageStateTopAdjustment(_ data: VodPanSouTabData) -> CGFloat {
        switch data.phase {
        case .unconfigured, .signedOut, .empty, .offline:
            break
        case .failed(let issue) where !issue.inline:
            break
        default:
            return 0
        }
        let sectionSpacing = data.showsKeywords ? FlayerSpace.md : FlayerSpace.lg
        return FlayerSpace.xxl - sectionSpacing - FlayerSpace.xl
    }
    static func escapeKeyword(_ value: String, composing: Bool, clear: () -> Void, focusTabs: () -> Void) -> KeyPress.Result {
        guard !composing else { return .ignored }
        if value.isEmpty { focusTabs() } else { clear() }
        return .handled
    }

    static func keywords(_ text: String) -> Result<[String], VodPanSouKeywordError> {
        var seen = Set<String>(), words: [String] = []
        for part in text.split(whereSeparator: { $0.isWhitespace || ",，、".contains($0) }) { // l10n-ignore
            guard part.utf8.count <= 96 else { return .failure(.tooLong) }
            guard !part.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return .failure(.invalid) }
            if seen.insert(part.lowercased()).inserted { words.append(String(part)) }
            if words.count > 12 { return .failure(.tooMany) }
        }
        return .success(words)
    }

    static func issue(_ text: String) -> String? {
        if case .failure(let issue) = keywords(text) { return issue.message }
        return nil
    }

    static func badge(_ validity: VodPanSouValidity) -> (text: String, tone: FlayerBadge.Tone)? {
        switch validity {
        case .ok: return (FL("有效"), .success)
        case .bad: return (FL("已失效"), .warning)
        case .locked: return (FL("需要提取码"), .warning)
        case .uncertain: return (FL("无法判断"), .neutral)
        case .unsupported: return nil
        }
    }

    /// A server can echo the original link or password in an otherwise innocuous title, size or folder name.
    /// Drop that field completely, including its tooltip, instead of trying to mask parts of a malformed URL.
    static func display(_ text: String, secrets: [String], fallback: String = "") -> String {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let decoded = value.removingPercentEncoding ?? value
        let folded = decoded.folding(options: [.widthInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        guard !value.isEmpty, !decoded.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !(["http", "://", "www.", "pwd=", "password=", HandoffRecogniser.shareHost] + secrets).contains(where: {
                  !$0.isEmpty && (folded.localizedCaseInsensitiveContains($0) || value.localizedCaseInsensitiveContains($0))
              }) else { return fallback }
        return value
    }

    static func detail(_ result: VodPanSouResult, now: Date, secrets: [String] = []) -> String {
        var parts: [String] = []
        if result.share.extractionCode != nil { parts.append(FL("含提取码")) }
        if let date = result.sourceDate {
            let label = date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: FlayerL10n.locale))
            parts.append(FL("发布于 \(verbatim: label)"))
        }
        if let bytes = result.sizeBytes, bytes >= 0 {
            parts.append(FlayerFileFacts.size(bytes))
        } else if let supplied = result.sizeText {
            let size = display(supplied, secrets: secrets + [result.share.extractionCode ?? ""])
            if !size.isEmpty { parts.append(size) }
        }
        return parts.joined(separator: " · ")
    }

    static func row(_ result: VodPanSouResult, check: VodPanSouCheck?, checking: Bool, phase: VodPanSouHandoffPhase,
                    now: Date, secrets: [String] = []) -> VodPanSouRowModel {
        let title = display(result.title, secrets: secrets + [result.share.extractionCode ?? ""], fallback: FL("网盘资源"))
        let validity = check?.url == result.id ? check?.displayState(at: now) : nil
        return .init(id: result.id, title: title, detail: detail(result, now: now, secrets: secrets),
                     validity: validity == .unsupported ? nil : validity, isChecking: checking, phase: phase)
    }

    static func presentation(_ e: VodPanSouError, alreadyRetried: Bool = false) -> VodPanSouErrorPresentation {
        var p = VodPanSouErrorPresentation(symbol: "exclamationmark.triangle", title: FL("无法搜索网盘资源"),
                                          message: e.localizedDescription, actions: [.retry])
        switch e {
        case .disabled: return .init(symbol: "", title: "", message: "")
        case .invalidEndpoint:
            return .init(symbol: "link", title: FL("还没有设置 PanSou 服务"),
                         message: FL("网盘资源只连接你自己部署的 PanSou 服务。在设置的“影视 › 网盘资源”里填写服务地址。"), actions: [.settings])
        case .invalidInput: return .init(symbol: "", title: "", message: e.localizedDescription, focusInclude: true, inline: true)
        case .unauthenticated:
            return .init(symbol: "lock", title: FL("需要登录 PanSou 服务"),
                         message: FL("这个 PanSou 服务开启了登录。在设置的“影视 › 网盘资源”里登录后再搜索。"), actions: [.settings])
        case .network:
            return .init(symbol: "wifi.exclamationmark", title: FL("当前无法连接网络"), message: FL("连上网络后再试。"), actions: [.retry])
        case .responseTooLarge: p.focusInclude = true
        case .redirectRefused: p.actions = [.settings, .retry]
        case .forbidden, .credentialUnavailable: p.actions = [.settings]
        case .staleSession: p.retrySilently = !alreadyRetried
        case .unsupportedWrite, .writeOutcomeUnknown: p.message = VodPanSouError.invalidResponse.localizedDescription
        case .invalidResponse, .rateLimited, .timeout, .server, .invalidLink, .linkLocked, .noSpace, .confirmationRequired, .invalidDestination: break
        }
        return p
    }

    static func checkBatches(visible: [URL], checked: Set<URL>) -> [[URL]] {
        var seen = checked
        let urls = visible.filter { seen.insert($0).inserted }
        return stride(from: 0, to: urls.count, by: 32).map { Array(urls[$0..<min($0 + 32, urls.count)]) }
    }

    /// Only an outcome (or journal success) of this very UUID can reveal cloud arrivals. A cancelled or evicted
    /// request has no outcome, which is not evidence of a failure or of a file having arrived.
    @MainActor static func handoffPhase(_ record: VodPanSouHandoffRecord, awaitingConfirmation: Bool, outcome: HandoffOutcome?,
                                       cancelled: Bool, candidates: [HandoffArrival], ignored: Set<UUID>, confirmed: HandoffArrival?,
                                       watchingCloud: Bool, hasCloudFolder: Bool, remindsWhenDownloaded: Bool, secrets: [String] = []) -> VodPanSouHandoffPhase {
        if cancelled { return .idle }
        let fallback = FL("无法交给夸克保存。请重试。")
        switch outcome {
        case .failed(let error): return .failed(display(error.message, secrets: secrets, fallback: fallback))
        case .noApplicationFound(let message): return .failed(display(message, secrets: secrets, fallback: fallback))
        case .handedOff: break
        case nil:
            if let failure = record.failure { return .failed(display(failure, secrets: secrets, fallback: fallback)) }
            if awaitingConfirmation { return .confirming }
            if !record.handedOff { return .idle }
        }
        func name(_ file: HandoffArrival) -> String {
            HandoffDownloadNotice.shortened(display(file.name, secrets: secrets, fallback: FL("网盘资源")))
        }
        if let confirmed, confirmed.place == .cloud { return .confirmed(name: name(confirmed)) }
        let choices: [VodPanSouCandidate] = candidates.compactMap { file in
            guard file.place == .cloud, !ignored.contains(file.id), !record.ignored.contains(file.id) else { return nil }
            let folder = display(file.folderName, secrets: secrets)
            let size = file.size.map(FlayerFileFacts.size) ?? ""
            return .init(id: file.id, name: name(file), detail: [folder, size].filter { !$0.isEmpty }.joined(separator: " · "))
        }
        if !choices.isEmpty { return .candidates(choices) }
        if !hasCloudFolder || !remindsWhenDownloaded { return .notWatching }
        return watchingCloud ? .watching : .stopped
    }
}

// MARK: - Live operations (the session owns the client; this object owns only the lifetime of one detail).

struct VodPanSouScope: Equatable {
    let titleKey: String
    let revision: Int
}

/// Run the service preflight before the first search, not when the detail opens. Re-check the owner on both
/// sides of every suspension; even a transport which ignores cancellation cannot reassign an old answer.
@MainActor enum VodPanSouLookup {
    static func search(_ connection: VodPanSouConnection, query: String, filter: VodPanSouFilter,
                       active: () -> Bool, searching: () -> Void) async throws -> VodPanSouPage {
        func requireCurrent() throws {
            guard !Task.isCancelled, active() else { throw CancellationError() }
        }
        var retried = false
        while true {
            try requireCurrent()
            do {
                let client = try connection.client()
                if connection.health == nil {
                    await connection.test()
                    try requireCurrent()
                    if let error = connection.lastError { throw error }
                    guard connection.health != nil else { throw VodPanSouError.staleSession }
                } else if connection.authState == nil {
                    await connection.refreshAuthState()
                    try requireCurrent()
                    if connection.authState == nil { throw connection.lastError ?? VodPanSouError.credentialUnavailable }
                }
                guard connection.authState != .signedOut else { throw VodPanSouError.unauthenticated }
                searching()
                let page = try await client.search(title: query, filter: filter, limit: FlayerMetrics.vodPanSouResultLimit)
                try requireCurrent()
                return page
            } catch let error as VodPanSouError {
                try requireCurrent()
                if error == .staleSession && !retried {
                    retried = true
                    await connection.refreshAuthState()
                    continue
                }
                if error == .unauthenticated { await connection.refreshAuthState() }
                throw error
            }
        }
    }
}

@MainActor @Observable final class VodPanSouOperations {
    private(set) var scope: VodPanSouScope?
    private var data = VodPanSouTabData(query: "")
    private var results: [VodPanSouResult] = []
    private var checks: [URL: VodPanSouCheck] = [:]
    private var checking = Set<URL>()
    private var records: [URL: VodPanSouHandoffRecord] = [:]
    private var secrets: [String] = []
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var visible = Set<URL>()
    @ObservationIgnored private var manual = Set<URL>()
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var debounce: Task<Void, Never>?
    @ObservationIgnored private var batchTask: Task<Void, Never>?

    private func cancelWork() {
        generation = UUID()
        searchTask?.cancel(); searchTask = nil
        timer?.cancel(); timer = nil
        debounce?.cancel(); debounce = nil
        batchTask?.cancel(); batchTask = nil
        visible.removeAll()
        manual.removeAll()
        checking.removeAll()
    }

    func reset() {
        cancelWork()
        scope = nil
        data = .init(query: "")
        results.removeAll()
        checks.removeAll()
        records.removeAll()
        secrets.removeAll()
    }

    private func matches(_ key: VodPanSouScope, _ session: FlayerSession) -> Bool {
        let prefs = session.attachedPreferences ?? .shared
        return prefs.value.allowsVod(.panSou) && prefs.vodPanSouRevision == key.revision && session.vod.selectedTitle?.titleKey == key.titleKey
    }

    func authState(_ session: FlayerSession, key: VodPanSouScope?) -> VodPanSouAuthState? {
        guard let key, scope == key else { return nil }
        return session.vodPanSou.authState
    }

    func authenticationChanged(_ state: VodPanSouAuthState?, session: FlayerSession, key: VodPanSouScope?) {
        guard let key, scope == key, matches(key, session) else { return }
        if state == .signedOut {
            // A failed preflight can also publish a signed-out local snapshot. Keep its network error visible.
            if session.vodPanSou.health == nil && results.isEmpty { return }
            fail(.unauthenticated, session: session)
        } else if state != nil && data.phase == .signedOut {
            search(session: session, key: key)
        }
    }

    private func handoff(_ url: URL, session: FlayerSession) -> VodPanSouHandoffPhase {
        guard var record = records[url] else { return .idle }
        guard let id = record.requestID else { return record.failure.map { .failed($0) } ?? .idle }
        let entry = session.panSouHandoffs.entry(id)
        let outcome = session.handoff.outcome(for: id)
        switch entry?.phase {
        case .handedOff: record.handedOff = true
        case .failed(let message): record.failure = message
        case .noClient: record.failure = FL("没有找到能保存分享链接的网盘软件")
        case .awaitingConfirmation, .cancelled, nil: break
        }
        let watcher = session.handoffArrivals
        return VodPanSouRules.handoffPhase(record, awaitingConfirmation: entry?.phase == .awaitingConfirmation, outcome: outcome,
                                          cancelled: entry?.phase == .cancelled, candidates: watcher.cloudCandidates(for: id),
                                          ignored: entry?.rejectedArrivals ?? [], confirmed: watcher.cloudArrival(for: id),
                                          watchingCloud: watcher.isWatchingCloud, hasCloudFolder: watcher.cloudFolder != nil,
                                          remindsWhenDownloaded: (session.attachedPreferences ?? .shared).value.handoffRemindsWhenDownloaded,
                                          secrets: secrets)
    }

    func model(session: FlayerSession, key: VodPanSouScope, query: String) -> VodPanSouTabData {
        let saves = session.panSouSaves, busy = saves.busyURL
        // On every way out: a number that fell back to 0 would make VoiceOver say an old text again with the next results.
        var value = scope == key ? data : .init(query: query)
        if value.phase == .results, session.vodPanSou.authState == .signedOut { value = .init(query: query, phase: .signedOut) }
        value.saveSpeech = saves.speech
        guard scope == key, value.phase == .results else { return value }
        let now = Date()
        value.rows = results.map { result in
            var row = VodPanSouRules.row(result, check: value.checkUnsupported ? nil : checks[result.id], checking: checking.contains(result.id),
                                         phase: handoff(result.id, session: session), now: now, secrets: secrets)
            row.offersSave = value.offersSave
            row.save = saves.stage(of: result.id)
            row.isSavingAnother = busy != nil && busy != result.id
            return row
        }
        return value
    }

    func actions(session: FlayerSession, key: VodPanSouScope, query: String) -> VodPanSouActions {
        var actions = VodPanSouActions()
        let active: () -> Bool = { self.scope == key && self.matches(key, session) }
        actions.open = {
            guard self.scope != key, self.matches(key, session) else { return }
            if let old = self.scope { session.panSouSaves.pageLeft(old) }
            self.reset()
            self.scope = key
            self.data.query = query
            self.pageAppeared(session: session, key: key)
            self.search(session: session, key: key)
        }
        actions.setInclude = {
            guard active() else { return }
            self.data.include = $0
            self.data.includeError = VodPanSouRules.issue($0)
        }
        actions.setExclude = {
            guard active() else { return }
            self.data.exclude = $0
            self.data.excludeError = VodPanSouRules.issue($0)
        }
        actions.search = { if active() { self.search(session: session, key: key) } }
        actions.clearKeywords = {
            guard active() else { return }
            self.data.include = ""; self.data.exclude = ""
            self.search(session: session, key: key)
        }
        actions.appeared = { if active() { self.pageAppeared(session: session, key: key) } }
        actions.left = { session.panSouSaves.pageLeft(key) }
        func startSaving(_ url: URL, choosingFolder: Bool) {
            guard active(), self.data.phase == .results, self.data.offersSave, self.handoff(url, session: session) != .confirming,
                  let result = self.results.first(where: { $0.id == url }) else { return }
            guard session.panSouSaves.start(result, title: self.title(of: result), choosingFolder: choosingFolder) else { return }
            // The notice of an earlier hand-over would stand in the same place.
            if self.records[url] != nil { Self.stopWaiting(record: &self.records[url], session: session) }
        }
        actions.save = { startSaving($0, choosingFolder: false) }
        actions.changeSaveFolder = { startSaving($0, choosingFolder: true) }
        actions.cancelSave = { session.panSouSaves.cancelChecking() }
        actions.dismissSave = { session.panSouSaves.dismiss($0) }
        actions.searchAgain = { url in
            guard active() else { return }
            session.panSouSaves.dismiss(url)
            self.search(session: session, key: key)
        }
        actions.playSaved = { if active() { session.panSouSaves.play($1, of: $0) } }
        actions.openSettings = {
            guard active() else { return }
            FlayerSettingsWindowController.show(page: .vod, focus: .vod(.panSou), session: session)
        }
        actions.checkRows = { ids in
            guard active(), self.data.phase == .results else { return }
            self.visible.formUnion(ids)
            self.scheduleChecks(session: session, key: key)
        }
        actions.hideRow = { if active() { self.visible.remove($0) } }
        actions.recheck = { id in
            guard active(), !self.checking.contains(id), !self.data.checkUnsupported else { return }
            self.data.checkRateLimited = false
            self.manual.insert(id)
            self.scheduleChecks(session: session, key: key)
        }
        actions.retryChecks = {
            guard active() else { return }
            self.data.checkRateLimited = false
            self.scheduleChecks(session: session, key: key)
        }
        actions.handOff = { url in
            guard active(), self.data.phase == .results, session.vodPanSou.authState != .signedOut,
                  self.checks[url]?.displayState(at: Date()) != .bad,
                  self.handoff(url, session: session) != .confirming,
                  let result = self.results.first(where: { $0.id == url }) else { return }
            switch session.panSouSaves.stage(of: url) {
            case nil: break
            case .stopped(let notice) where !notice.isUncertain: session.panSouSaves.dismiss(url)
            case .checking, .asking, .saving, .stopped, .saved: return
            }
            // PanSouHandoffLog retains the supplied title for other surfaces. Supply the same safe label used here.
            let share = session.panSouSaves.shareForHandOff(result.share)
            let item = VodPanSouResult(share: share, title: self.title(of: result, extraSecrets: [share.extractionCode].compactMap { $0 }),
                                       source: nil, sourceDate: nil, sizeBytes: nil, sizeText: nil, session: result.session)
            do {
                let id = try session.handOffPanSou(item)
                self.records[url] = .init(requestID: id)
            } catch {
                let message = (error as? VodPanSouError) == .disabled ? FL("请先开启“网盘资源”。") : FL("无法交给夸克保存。请重试。")
                self.records[url] = .init(requestID: nil, failure: message)
            }
        }
        actions.choose = { url, arrivalID in
            guard active(), let id = self.records[url]?.requestID,
                  case .candidates(let available) = self.handoff(url, session: session), available.contains(where: { $0.id == arrivalID }) else { return }
            let watcher = session.handoffArrivals
            guard watcher.confirmCloudArrival(arrivalID, for: id), let chosen = watcher.cloudArrival(for: id), chosen.id == arrivalID else { return }
            watcher.play(chosen)
        }
        actions.notThese = { url in
            guard active(), case .candidates(let choices) = self.handoff(url, session: session) else { return }
            Self.rejectCandidates(choices.map(\.id), record: &self.records[url], in: session.panSouHandoffs)
        }
        actions.stopWaiting = { url in
            guard active() else { return }
            Self.stopWaiting(record: &self.records[url], session: session)
        }
        actions.playConfirmed = { url in
            guard active(), let id = self.records[url]?.requestID, let file = session.handoffArrivals.cloudArrival(for: id) else { return }
            session.handoffArrivals.play(file)
        }
        return actions
    }

    /// The title without anything that could be a link or a passcode.
    private func title(of result: VodPanSouResult, extraSecrets: [String] = []) -> String {
        VodPanSouRules.display(result.title, secrets: secrets + [result.share.extractionCode ?? ""] + extraSecrets, fallback: FL("网盘资源"))
    }

    private func pageAppeared(session: FlayerSession, key: VodPanSouScope) {
        session.panSouSaves.pageAppeared(key) { [weak self, weak session] url in
            guard let self, let session else { return false }
            return data.phase == .results && session.vodPanSou.authState != .signedOut && results.contains { $0.id == url }
        }
        lookForQuarkFS(session)
    }
    /// Neither starts QuarkFS nor connects to it.
    private func lookForQuarkFS(_ session: FlayerSession) {
        let isInstalled = session.vodPanSou.saveService?.isInstalled ?? false
        if data.offersSave != isInstalled { data.offersSave = isInstalled }
    }

    static func stopWaiting(record: inout VodPanSouHandoffRecord?, session: FlayerSession) {
        if let id = record?.requestID {
            session.handoffArrivals.cancelPanSouRequest(id)
            if session.panSouHandoffs.entry(id)?.phase == .handedOff {
                session.panSouHandoffs.setPhase(.cancelled, for: id)
            }
        }
        record = nil
    }

    static func rejectCandidates(_ candidateIDs: [UUID], record: inout VodPanSouHandoffRecord?, in handoffs: PanSouHandoffLog) {
        let rejected = Set(candidateIDs)
        if let id = record?.requestID {
            handoffs.reject(rejected, for: id)
        }
        record?.ignored.formUnion(rejected)
    }

    private func search(session: FlayerSession, key: VodPanSouScope) {
        data.includeError = VodPanSouRules.issue(data.include)
        data.excludeError = VodPanSouRules.issue(data.exclude)
        guard case .success(let include) = VodPanSouRules.keywords(data.include),
              case .success(let exclude) = VodPanSouRules.keywords(data.exclude) else { return }
        cancelWork()
        session.panSouSaves.resultsLeft()
        let mine = generation
        let query = data.query
        let prefs = session.attachedPreferences ?? .shared
        guard let endpoint = prefs.value.vodPanSouEndpoint else { fail(.invalidEndpoint, session: session); return }
        let connection = session.vodPanSou
        data.phase = connection.health == nil ? .connecting : .searching(slow: false)
        data.showSkeleton = false
        data.offlineWithResults = false
        let active = { self.generation == mine && self.scope == key && self.matches(key, session) }
        timer = Task { @MainActor in
            for step in VodSearchClock.schedule {
                if step.delay > .zero { try? await Task.sleep(for: step.delay) }
                guard !Task.isCancelled, active() else { return }
                self.data.showSkeleton = step.phase != .quiet
                if step.phase == .slow { self.data.phase = .searching(slow: true) }
            }
        }
        searchTask = Task { @MainActor in
            defer {
                if self.generation == mine {
                    self.timer?.cancel(); self.timer = nil; self.searchTask = nil
                }
            }
            do {
                let page = try await VodPanSouLookup.search(connection, query: query, filter: .init(include: include, exclude: exclude),
                                                          active: active, searching: {
                    if self.data.phase != .searching(slow: true) { self.data.phase = .searching(slow: false) }
                })
                guard !Task.isCancelled, active(), connection.authState != .signedOut else { return }
                self.results = page.results
                self.secrets = page.results.compactMap { $0.share.extractionCode } + [endpoint.baseURL.host ?? ""]
                self.checks.removeAll()
                self.data.checkRateLimited = false
                self.data.checkUnsupported = false
                self.data.truncated = page.truncated
                self.lookForQuarkFS(session)
                self.data.phase = page.results.isEmpty ? .empty(filtered: !include.isEmpty || !exclude.isEmpty, hiddenCount: nil) : .results
                self.data.resultAnnouncement &+= 1
            } catch {
                guard !Task.isCancelled, active(), !(error is CancellationError) else { return }
                self.fail(error as? VodPanSouError ?? .network, session: session)
            }
        }
    }

    private func fail(_ error: VodPanSouError, session: FlayerSession) {
        let p = VodPanSouRules.presentation(error, alreadyRetried: true)
        defer { if data.phase != .results { session.panSouSaves.resultsLeft() } }
        switch error {
        case .disabled: reset()
        case .invalidEndpoint, .unauthenticated:
            let key = scope, query = data.query, offersSave = data.offersSave
            reset()
            scope = key
            data = .init(query: query, phase: error == .invalidEndpoint ? .unconfigured : .signedOut)
            data.offersSave = offersSave
        case .invalidInput:
            data.includeError = p.message
            data.phase = results.isEmpty ? .failed(p) : .results
        case .network:
            data.offlineWithResults = !results.isEmpty
            data.phase = results.isEmpty ? .offline : .results
        default: data.phase = .failed(p)
        }
        if p.focusInclude { data.focusRequest &+= 1 }
    }

    /// Visibility changes come in clusters during scrolling. Do not send all search results as a consequence
    /// of SwiftUI prebuilding rows. One batch at a time; a new search invalidates even the in-flight batch.
    private func scheduleChecks(session: FlayerSession, key: VodPanSouScope) {
        guard !data.checkRateLimited && !data.checkUnsupported && !data.offlineWithResults && data.phase == .results else { return }
        let mine = generation
        debounce?.cancel()
        debounce = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard !Task.isCancelled, self.generation == mine, self.matches(key, session), self.batchTask == nil else { return }
            self.debounce = nil
            self.batchTask = Task { @MainActor in await self.checkVisible(session: session, key: key, generation: mine) }
        }
    }

    private func checkVisible(session: FlayerSession, key: VodPanSouScope, generation mine: UUID) async {
        defer {
            if generation == mine { checking.removeAll(); batchTask = nil }
        }
        while generation == mine, !Task.isCancelled, matches(key, session), !data.checkRateLimited, !data.checkUnsupported {
            let ids = results.map(\.id).filter { visible.contains($0) || manual.contains($0) }
            guard let batch = VodPanSouRules.checkBatches(visible: ids, checked: Set(checks.keys).subtracting(manual)).first else { break }
            checking = Set(batch)
            manual.subtract(checking)
            let rows = results.filter { checking.contains($0.id) }
            do {
                let answer = try await session.vodPanSou.client().checkVisible(rows)
                guard !Task.isCancelled, generation == mine, matches(key, session) else { return }
                if answer.contains(where: { $0.state == .unsupported }) {
                    checks.removeAll(); data.checkUnsupported = true
                    return
                }
                for check in answer where checking.contains(check.url) { checks[check.url] = check }
                checking.removeAll()
                guard answer.count == rows.count else { return }
            } catch {
                guard !Task.isCancelled, generation == mine, matches(key, session) else { return }
                switch error as? VodPanSouError {
                case .rateLimited: data.checkRateLimited = true
                case .unauthenticated: fail(.unauthenticated, session: session)
                case .disabled: fail(.disabled, session: session)
                default: break
                }
                return
            }
        }
    }
}

// MARK: - Presentation

struct VodPanSouTab: View {
    let data: VodPanSouTabData
    let actions: VodPanSouActions
    let compact: Bool
    let revision: Int
    let focusTabs: () -> Void
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            if data.showsKeywords { keywords }
            content
                .padding(.top, VodPanSouRules.fullPageStateTopAdjustment(data))
                .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.phase)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: revision) { if !Task.isCancelled { actions.open() } }
        .onAppear { actions.appeared() }
        .onDisappear { actions.left() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in actions.appeared() }
        .onChange(of: data.saveSpeech.number) { AccessibilityNotification.Announcement(data.saveSpeech.text).post() }
        .onChange(of: data.resultAnnouncement) {
            guard data.resultAnnouncement != 0 else { return }
            let label = data.rows.isEmpty ? FL("没有找到网盘资源") : FL("找到 \(data.rows.count) 个网盘资源")
            AccessibilityNotification.Announcement(label).post()
        }
        .onChange(of: data.candidateIDs) { old, new in
            if !new.isSubset(of: old) { AccessibilityNotification.Announcement(FL("夸克网盘里出现了新文件")).post() }
        }
    }

    private var keywords: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            Text(FL("按片名“\(verbatim: data.query)”搜索夸克分享链接")).flayerFont(.roomBody)
                .foregroundStyle(FlayerPalette.textPrimary).fixedSize(horizontal: false, vertical: true)
            if compact {
                field(including: true)
                field(including: false)
                hint
            } else {
                HStack(alignment: .top, spacing: FlayerSpace.sm) {
                    field(including: true).frame(width: FlayerMetrics.vodPanSouFilterWidth)
                    field(including: false).frame(width: FlayerMetrics.vodPanSouFilterWidth)
                    hint.frame(minHeight: FlayerMetrics.compactFieldHeight, alignment: .leading)
                }
            }
            if data.offersSave {
                caption(FL("点“转存…”可以把分享存到你的夸克网盘并直接播放，每次都会先请你确认。"))
            } else {
                caption(FL("这里只列出分享链接，Flayer 不会写入你的网盘。点“交给夸克保存…”后，由你在夸克里保存；文件出现后，Flayer 会请你确认再播放。"))
                caption(FL("装上 QuarkFS 并允许播放器转存后，可以在这里直接存到你的夸克网盘。"))
            }
        }
    }

    private var hint: some View { caption(FL("用空格分开，最多 12 个")) }

    private func caption(_ text: String) -> some View { VodPanSouCaption(text: text) }

    private func field(including: Bool) -> some View {
        let title = including ? FL("包含关键词") : FL("排除关键词")
        let value = including ? data.include : data.exclude
        let error = including ? data.includeError : data.excludeError
        let update = including ? actions.setInclude : actions.setExclude
        return VStack(alignment: .leading, spacing: FlayerSpace.xs) {
            FlayerField(placeholder: title, text: Binding(get: { value }, set: update), minHeight: FlayerMetrics.compactFieldHeight,
                        isInvalid: error != nil, onSubmit: actions.search, focusRequest: including ? data.focusRequest : 0)
                .accessibilityLabel(title)
                .accessibilityHint(FL("用空格分开，最多 12 个"))
                .accessibilityValue([value, error ?? ""].filter { !$0.isEmpty }.joined(separator: ", "))
                .onKeyPress(.escape) {
                    VodPanSouRules.escapeKeyword(value, composing: FlayerInputOwnership.composingForCurrentEvent,
                                                clear: { update("") }, focusTabs: focusTabs)
                }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").flayerFont(.roomCaption).foregroundStyle(FlayerPalette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch data.phase {
        case .unconfigured: errorState(VodPanSouRules.presentation(.invalidEndpoint))
        case .signedOut: errorState(VodPanSouRules.presentation(.unauthenticated))
        case .offline: errorState(VodPanSouRules.presentation(.network))
        case .failed(let issue):
            if !issue.inline { errorState(issue) }
        case .connecting:
            if data.showSkeleton { skeleton }
        case .searching(let slow):
            if slow { caption(FL("PanSou 服务响应较慢，还在等待…")) }
            if data.showSkeleton { skeleton }
        case .empty(let filtered, let hiddenCount):
            if filtered {
                pageState(FlayerEmptyState(symbol: "line.3.horizontal.decrease", title: FL("没有符合关键词的结果"),
                                           message: hiddenCount.map { FL("有 \($0) 条结果被关键词过滤掉了。") } ?? FL("可以换一组关键词。"),
                                           actionTitle: FL("清除关键词"), action: actions.clearKeywords, scale: .small))
            } else {
                pageState(FlayerEmptyState(symbol: "link", title: FL("没有找到网盘资源"),
                                           message: FL("PanSou 服务没有返回这部片的夸克分享链接。可以换个关键词，或稍后再试。"), scale: .small))
            }
        case .results: resultList
        }
    }

    private func errorState(_ p: VodPanSouErrorPresentation) -> some View {
        func label(_ a: VodPanSouErrorPresentation.Action) -> String { a == .settings ? FL("打开设置…") : FL("重试") }
        func action(_ a: VodPanSouErrorPresentation.Action) -> () -> Void { a == .settings ? actions.openSettings : actions.search }
        let primary = p.actions.first, secondary = p.actions.dropFirst().first
        return pageState(FlayerEmptyState(symbol: p.symbol, title: p.title, message: p.message,
                                          actionTitle: primary.map(label), action: primary.map(action), scale: .small,
                                          secondActionTitle: secondary.map(label), secondAction: secondary.map(action)))
    }

    private func pageState(_ state: FlayerEmptyState) -> some View {
        state.fixedSize(horizontal: false, vertical: true)
    }

    private var skeleton: some View {
        VStack(spacing: 0) {
            ForEach(0..<FlayerMetrics.vodPanSouSkeletonRows, id: \.self) { index in
                HStack(spacing: FlayerSpace.md) {
                    VodPanSouLinkGlyph().hidden()
                    VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                        bar(index.isMultiple(of: 2) ? 0.78 : 0.65)
                        bar(0.4)
                    }
                    bar(1).frame(width: FlayerMetrics.vodReasonFactsMinWidth / 2)
                }
                .frame(minHeight: FlayerMetrics.vodPanSouRowMinHeight)
            }
        }
        .accessibilityHidden(true)
    }

    private func bar(_ fraction: CGFloat) -> some View {
        GeometryReader { proxy in
            RoundedRectangle(cornerRadius: FlayerRadius.xxs, style: .continuous)
                .fill(FlayerPalette.quietFill).frame(width: proxy.size.width * fraction)
        }
        .frame(height: FlayerMetrics.vodSkeletonBarHeight)
    }

    private var resultList: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            if data.offlineWithResults {
                FlayerInlineNotice(text: FL("当前无法连接网络。显示的是上次的结果。"), actions: [.init(title: FL("重试"), action: actions.search)])
            }
            if data.checkUnsupported {
                FlayerInlineNotice(text: FL("这个 PanSou 服务不支持检查链接，结果没有标出是否有效。"))
            } else if data.checkRateLimited && !data.offlineWithResults {
                FlayerInlineNotice(text: FL("检查链接的请求太多，稍后再试。"), actions: [.init(title: FL("重试"), action: actions.retryChecks)])
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(data.rows) { row in
                    VodPanSouResultRow(row: row, actions: actions, compact: compact, canCheck: !data.checkUnsupported && !data.offlineWithResults)
                        .onScrollVisibilityChange(threshold: 0.01) { visible in
                            if visible { actions.checkRows([row.id]) } else { actions.hideRow(row.id) }
                        }
                        .onDisappear { actions.hideRow(row.id) }
                }
            }
            // The glyphs stand under the words above them; the band of light begins before them.
            .padding(.horizontal, -RoomMetrics.beamLead)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(FL("网盘资源结果"))
            if data.truncated { caption(FL("只显示前 \(FlayerMetrics.vodPanSouResultLimit) 条结果。可以用关键词缩小范围。")) }
        }
    }
}

private struct VodPanSouLinkGlyph: View {
    var body: some View {
        Image(systemName: "link").font(.flayerGlyph(15)).foregroundStyle(FlayerPalette.textSecondary)
            .frame(height: FlayerMetrics.rowButton).accessibilityHidden(true)
    }
}

/// The symbol is absent during confirmation, but the row still reserves the usual symbol and both localized titles.
struct VodPanSouHandoffButton: View {
    let row: VodPanSouRowModel
    let action: () -> Void

    var body: some View {
        let button = VodPanSouSlotButton(title: row.handoffTitle, titles: [VodPanSouRules.handoffTitle, VodPanSouRules.waitingTitle],
                                         symbol: "arrow.up.forward.app", showsSymbol: row.phase != .confirming,
                                         isEnabled: row.canHandOff, action: action)
        if row.validity == .bad {
            button.help(FL("这个链接已失效")).accessibilityHint(FL("这个链接已失效"))
        } else { button }
    }
}

private struct VodPanSouResultRow: View {
    let row: VodPanSouRowModel
    let actions: VodPanSouActions
    let compact: Bool
    let canCheck: Bool

    @StateObject private var hovered = FlayerLocal(false)
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .top, spacing: FlayerSpace.md) {
            VodPanSouLinkGlyph()
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                if compact { compactRow } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: FlayerSpace.sm) {
                            labels.frame(minWidth: FlayerMetrics.vodReasonFactsMinWidth, idealWidth: FlayerMetrics.vodReasonFactsMinWidth,
                                         maxWidth: .infinity, alignment: .leading)
                            badgeColumn
                            mainButton
                        }
                        compactRow
                    }
                }
                stageArea.transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: row.phase)
            .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: row.save)
        }
        .padding(.vertical, FlayerSpace.gap).padding(.horizontal, RoomMetrics.beamLead)
        .frame(maxWidth: .infinity, minHeight: FlayerMetrics.vodPanSouRowMinHeight, alignment: .leading)
        .background { if hovered.value { RoomBeam(strength: RoomPalette.hoverBeam) } }
        .onHover { hovered.value = $0 }
        .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: hovered.value)
        .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: row.validity)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .contextMenu {
            ForEach(Array(VodPanSouRowParts.menu(of: row, canCheck: canCheck).enumerated()), id: \.offset) { _, item in menuItem(item) }
        }
    }

    @ViewBuilder private func menuItem(_ item: VodPanSouRowParts.MenuItem) -> some View {
        switch item {
        case .save(let isEnabled): Button(VodPanSouRules.saveTitle) { actions.save(row.id) }.disabled(!isEnabled)
        case .handOff(let isEnabled): Button(VodPanSouRules.handoffTitle) { actions.handOff(row.id) }.disabled(!isEnabled)
        case .divider: Divider()
        case .recheck: Button(FL("重新检查链接")) { actions.recheck(row.id) }
        }
    }

    private var compactRow: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xs) {
            VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                title
                HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) { badge; details }
            }
            .accessibilityElement(children: .ignore).accessibilityLabel(row.title).accessibilityValue(spokenValue)
            mainButton
        }
    }

    private var spokenValue: String { [row.status, row.detail].filter { !$0.isEmpty }.joined(separator: ", ") }

    private var labels: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xs) { title; details }
            .accessibilityElement(children: .ignore).accessibilityLabel(row.title).accessibilityValue(spokenValue)
    }

    private var title: some View {
        Text(row.title).flayerFont(.roomLine).foregroundStyle(FlayerPalette.textPrimary)
            .lineLimit(1).truncationMode(.tail).flayerFullText(row.title)
    }

    @ViewBuilder private var details: some View {
        if !row.detail.isEmpty { caption(row.detail) }
    }

    @ViewBuilder private var badge: some View {
        if row.isChecking { caption(row.status).accessibilityHidden(true) }
        else if let validity = row.validity, let model = VodPanSouRules.badge(validity) {
            FlayerBadge(text: model.text, tone: model.tone).accessibilityHidden(true)
        }
    }

    private var badgeColumn: some View {
        ZStack(alignment: .leading) {
            caption(VodPanSouRules.checkingTitle).hidden().accessibilityHidden(true)
            ForEach([VodPanSouValidity.ok, .bad, .locked, .uncertain], id: \.self) { validity in
                if let model = VodPanSouRules.badge(validity) {
                    FlayerBadge(text: model.text, tone: model.tone).hidden().accessibilityHidden(true)
                }
            }
            badge
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder private var mainButton: some View {
        switch VodPanSouRowParts.button(of: row) {
        case .save: VodPanSouSaveButton(row: row) { actions.save(row.id) }
        case .handOff: VodPanSouHandoffButton(row: row) { actions.handOff(row.id) }
        }
    }

    @ViewBuilder private var stageArea: some View {
        switch VodPanSouRowParts.stage(of: row) {
        case .save: VodPanSouSaveStageView(row: row, actions: actions)
        case .handOff: stage
        }
    }

    private func caption(_ message: String) -> some View { VodPanSouCaption(text: message) }

    private func pill(_ label: String, prominent: Bool = false, action: @escaping () -> Void) -> some View {
        VodPanSouPill(label: label, prominent: prominent, action: action)
    }

    private var acknowledge: some View { pill(FL("知道了")) { actions.stopWaiting(row.id) } }
    private var stop: some View { pill(FL("不再等待")) { actions.stopWaiting(row.id) } }

    @ViewBuilder private var stage: some View {
        let message = row.phase.message
        switch row.phase {
        case .idle: EmptyView()
        case .confirming: caption(message)
        case .watching:
            VodPanSouAccessory {
                HStack(spacing: FlayerSpace.sm) { VodBusySpinner().accessibilityHidden(true); caption(message) }
            } controls: { stop }
        case .notWatching:
            caption(message)
            caption(FL("想让 Flayer 发现它：在“NAS 与媒体库”里打开夸克网盘的文件夹，在“…”菜单里选“设为云下载的存放文件夹”。"))
            acknowledge.frame(maxWidth: .infinity, alignment: .trailing)
        case .stopped:
            VodPanSouAccessory { caption(message) } controls: { acknowledge }
        case .failed:
            VodPanSouAccessory {
                Label(message, systemImage: "exclamationmark.triangle.fill").flayerFont(.roomCaption).foregroundStyle(FlayerPalette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            } controls: {
                HStack(spacing: FlayerSpace.sm) {
                    if row.canHandOff { pill(FL("重试")) { actions.handOff(row.id) } }
                    acknowledge
                }
            }
        case .confirmed:
            VodPanSouAccessory {
                Label(message, systemImage: "checkmark.circle.fill").flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            } controls: { pill(FL("播放")) { actions.playConfirmed(row.id) } }
        case .candidates(let choices):
            caption(message)
            candidateList(choices)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: FlayerSpace.sm) { reject; stop }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .trailing, spacing: FlayerSpace.sm) { reject; stop }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var reject: some View { pill(FL("都不是")) { actions.notThese(row.id) } }

    private func candidateList(_ choices: [VodPanSouCandidate]) -> some View {
        VodPanSouCandidateCard {
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                ForEach(choices) { item in
                    VodPanSouAccessory {
                        VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                            Text(item.name).flayerFont(.roomBody).foregroundStyle(FlayerPalette.textPrimary)
                                .lineLimit(1).truncationMode(.middle).flayerFullText(item.name)
                            if !item.detail.isEmpty { caption(item.detail) }
                        }
                        .accessibilityElement(children: .ignore).accessibilityLabel(item.name).accessibilityValue(item.detail)
                    } controls: {
                        pill(FL("就是这个，播放"), prominent: true) { actions.choose(row.id, item.id) }
                    }
                }
            }
        }
    }
}

/// The inset list occupies the whole column, even when every row has stacked at a narrow width. It has no ground of its own; an edge
/// only where the user asked for more contrast.
struct VodPanSouCandidateCard<Content: View>: View {
    var padding: CGFloat = FlayerSpace.sm
    @ViewBuilder var content: Content
    @Environment(\.flayerIncreaseContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: FlayerRadius.sm, style: .continuous)
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipShape(shape)
            .overlay {
                if contrast { shape.strokeBorder(FlayerPalette.hairline, lineWidth: 1) }
            }
    }
}
