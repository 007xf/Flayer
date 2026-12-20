import Foundation
import Observation

/// A verified automatic selection for this playback only. No stream URL or provider item ID leaves the store.
public struct VodLinePromotion: Equatable, Sendable {
    public let titleKey: String
    public let episode: Int
    public let sourceID: UUID
    public let lineName: String
    public let height: Int
}

/// The resolver can fall back to a different line when a provider's playlist changes between
/// choosing and opening. Resolve against the real episode and line before accepting the upgrade.
@MainActor final class VodLinePromotionAttempt {
    let url: URL
    let selection: VodLineSelection
    let episode: Int
    let season: Int?
    var claimed = false
    private(set) var verified = false

    init(url: URL, selection: VodLineSelection, episode: Int, season: Int?) {
        self.url = url
        self.selection = selection
        self.episode = episode
        self.season = season
    }

    func verify(record: VodItemRecord, line: VodPlayLine, episode actual: VodEpisode) {
        verified = record.path == url.absoluteString && record.sourceID == selection.sourceID
            && record.vodID == selection.vodID && record.line == selection.lineName
            && line.name == selection.lineName && line.index == selection.lineIndex
            && record.episode == episode && actual.number == episode
            && VodFollowCatalog.logical(actual, season: season) == episode
    }
}

/// Track only the promotion, not the player's high-frequency timing/skip internals.
@MainActor @Observable private final class VodLinePromotionState {
    var value: VodLinePromotion?
}

public enum VodPlayerEvent: Equatable, Sendable {
    case skipRequested(titleKey: String, from: Double, to: Double)
    case advanced(titleKey: String, episode: Int)
    case editedPlaylist(skippedSegments: Int)
    case hlsNotApplied(reason: VodHLSDisposition)
    case profileError(VodPlayerError)
    case animeSelection(PictureEffectAnimeChain?)
    case skipUndoAvailable(VodSkipUndo)
    /// Retire only the matching notice; adjacent skips have independent windows.
    case skipUndoEnded(id: UUID)
}

/// Programme seconds (the player's clock after any advertising edits), as for the series marks.
public struct VodSkipUndo: Equatable, Sendable {
    public let id: UUID
    public let titleKey: String
    public let from: Double
    public let to: Double
    public let windowSeconds: TimeInterval
    public let isTerminal: Bool
}

/// One per session. A real source URL is only ever used transiently by the authorized manifest reader.
/// The only persisted identifiers are canonical Flayer title keys. All options default off.
@MainActor public final class VodPlaybackBackend {
    public var onEvent: @MainActor (VodPlayerEvent) -> Void = { _ in }
    weak var promotionStore: VodStore?
    private let promotion = VodLinePromotionState()

    /// Observe once per playback generation. Ranking, probing, and preparing a source alone never publish.
    public var currentLinePromotion: VodLinePromotion? {
        guard let signal = promotion.value, promotionStore?.allowsLinePromotion(signal) == true else { return nil }
        return signal
    }

    func confirmLinePromotion(_ attempt: VodLinePromotionAttempt, observedHeight: Int?) {
        // Invalid or late confirmations must not clear a newer generation's verified signal.
        if let signal = promotionStore?.confirmedLinePromotion(attempt, observedHeight: observedHeight) {
            promotion.value = signal
        }
    }
    private let gate: VodPlaybackProfiles.Gate
    private let persisted: VodPlaybackProfiles
    private let volatile: VodPlaybackProfiles
    private let historyAllowed: @MainActor () -> Bool
    public var profiles: VodPlaybackProfiles { historyAllowed() ? persisted : volatile }
    private var rules: [VodHLSRules] = []
    private var rulesLoadedHistory: Bool?
    private var automaticSettings: (history: Bool, value: VodHLSAutomaticThresholds)?
    public func hlsRules() throws -> [VodHLSRules] {
        guard gate(.hlsEdits) else { throw VodPlayerError.disabled }
        let history = historyAllowed()
        if rulesLoadedHistory != history { rules = try profiles.storedHLSRules(); rulesLoadedHistory = history }
        return rules
    }
    private var sampled: (URL, UInt64, VodStableIdentity)?
    private var rateApplied = false
    private var markerState: (rev: UInt64, middle: Bool, privateHistory: Bool, markers: VodSkipPoints)?
    private var tried: Set<Double> = []
    /// A tick proposes a single interval. Coalesce duplicate samples only until the
    /// coordinator consumes the proposal; a refusal is not a traversal.
    private var proposed: (interval: VodMarkerInterval, from: Double, duration: Double)?
    private var animeForURL: URL?
    public private(set) var selectedAnime4K: PictureEffectAnimeChain?
    var validateAnime: (@MainActor (PictureEffectAnimeChain?, URL) -> VodPlayerError?)?
    var skipClock: any PictureEffectScheduling = LivePictureEffectScheduler()
    private var pending: [ActiveSkip] = []
    var skipPreferences: (@MainActor () -> FlayerPreferencesStore?)?
    private weak var observedSkipPlayers: NSHashTable<VodPlaybackBackend>?
    var activeMarkContext: (@MainActor () -> (url: URL, generation: UInt64, programmeTime: Double)?)?
    var resolveNext: (@MainActor (URL) async -> VodNextEpisode?)?
    var hlsRulesChanged: (@MainActor () -> Void)?
    var applyAnime: (@MainActor (PictureEffectAnimeChain?, URL) -> Bool)?

    public init(databaseURL: URL?, enabled: @escaping VodPlaybackProfiles.Gate = { _ in false },
                historyAllowed: @escaping @MainActor () -> Bool = { true }) {
        gate = enabled; self.historyAllowed = historyAllowed
        persisted = VodPlaybackProfiles(databaseURL: databaseURL, enabled: enabled)
        volatile = VodPlaybackProfiles(databaseURL: nil, enabled: enabled)
        persisted.onMarkersSet = { [weak self] key, points in
            self?.protectCurrentMark(points, for: key, history: true)
        }
        volatile.onMarkersSet = { [weak self] key, points in
            self?.protectCurrentMark(points, for: key, history: false)
        }
    }
    public func enabled(_ feature: VodPlayerFeature) -> Bool { gate(feature) }
    public func setHLSRules(_ rules: [VodHLSRules]) throws {
        guard gate(.hlsEdits) else { throw VodPlayerError.disabled }
        guard rules.count <= 64, rules.allSatisfy({ $0.automaticThresholds == nil }),
              !rules.indices.contains(where: { i in rules[..<i].contains(where: { $0.admits(rules[i].origin) }) }) else { throw VodPlayerError.invalidRule }
        guard try hlsRules() != rules else { return }
        try profiles.storeHLSRules(rules)
        self.rules = rules; rulesLoadedHistory = historyAllowed(); hlsRulesChanged?()
    }
    public func hlsAutomaticThresholds() throws -> VodHLSAutomaticThresholds {
        guard gate(.hlsEdits) else { throw VodPlayerError.disabled }
        let history = historyAllowed()
        if let cached = automaticSettings, cached.history == history { return cached.value }
        let value = try profiles.storedHLSAutomaticThresholds()
        automaticSettings = (history, value)
        return value
    }
    public func setHLSAutomaticThresholds(_ value: VodHLSAutomaticThresholds) throws {
        // Check the row rather than the playback cache: even a reset to a previously
        // cached value must repair a corrupt row. Do not mask gate or storage errors.
        let history = historyAllowed()
        let active = history ? persisted : volatile
        do {
            if try active.storedHLSAutomaticThresholds() == value {
                automaticSettings = (history, value)
                return
            }
        } catch VodPlayerError.invalidDocument {
            // The replacement has already passed the thresholds' validating initializer.
        }
        try active.storeHLSAutomaticThresholds(value)
        automaticSettings = (history, value)
        hlsRulesChanged?()
    }
    private func effectiveHLSRule(for url: URL) throws -> VodHLSRules {
        if let explicit = try hlsRules().first(where: { $0.admits(url) }) { return explicit }
        return try .automatic(for: url, thresholds: hlsAutomaticThresholds())
    }
    func isHLSRuleActive(_ rule: VodHLSRules) -> Bool {
        (try? effectiveHLSRule(for: rule.origin)) == rule
    }
    /// Network-free inspection uses the same opt-in policy and editor as playback.
    public func previewHLS(_ data: Data, at finalURL: URL) throws -> VodHLSRendition {
        let rule = try effectiveHLSRule(for: finalURL)
        return VodHLSEditor.render(data, finalURL: finalURL, rules: rule)
    }
    func prepareHLS(_ source: MediaSource) async throws -> VodHLSPlaybackLease? {
        guard gate(.hlsEdits), source.url.pathExtension.lowercased() == "m3u8" else { return nil }
        try Task.checkCancellation()
        guard let rule = try? effectiveHLSRule(for: source.url) else {
            onEvent(.hlsNotApplied(reason: .unsupported))
            return nil
        }
        let enabled: @MainActor @Sendable () -> Bool = { [weak self] in self?.isHLSRuleActive(rule) == true }
        do {
            let attempt = try await VodHLSPlayback.attempt(source, rules: rule, enabled: enabled)
            try Task.checkCancellation()
            guard enabled() else { return nil }
            if attempt.lease == nil { onEvent(.hlsNotApplied(reason: attempt.disposition)) }
            return attempt.lease
        } catch is CancellationError { throw CancellationError() }
        catch {
            try Task.checkCancellation()
            if enabled() { onEvent(.hlsNotApplied(reason: .unsupported)) }
            return nil // Optional optimization must not break original playback.
        }
    }
    public func selectAnime4K(_ chain: PictureEffectAnimeChain?, for current: URL) throws {
        guard gate(.anime4K) else { throw VodPlayerError.disabled }
        guard VodURLCodec.isVodURL(current) else { throw VodPlayerError.notVodPlayback }
        if let reason = validateAnime?(chain, current) { throw reason }
        guard applyAnime?(chain, current) == true else { throw VodPlayerError.effectsUnavailable }
        guard chain != selectedAnime4K || (chain != nil && animeForURL != current) else { return }
        animeForURL = chain == nil ? nil : current
        selectedAnime4K = chain
        onEvent(.animeSelection(chain))
    }
    func didClearAnime(for url: URL) {
        guard animeForURL == url else { return }
        animeForURL = nil
        selectedAnime4K = nil
        onEvent(.animeSelection(nil))
    }
    private func clearAnime() {
        guard let url = animeForURL else { return }
        _ = applyAnime?(nil, url)
        didClearAnime(for: url) // Also handles a renderer that has already gone away.
    }
    func reset() {
        if promotion.value != nil { promotion.value = nil }
        sampled = nil; markerState = nil; rateApplied = false; tried = []
        cancelSkipUndo()
        clearAnime()
    }
    /// Changing a feature is not the start of a new episode. Do not re-arm watched intervals.
    func refreshFeatures() {
        if promotion.value != nil, currentLinePromotion == nil { promotion.value = nil }
        proposed = nil
        skipPermissionsDidChange()
        rateApplied = false
        clearAnime()
        if !gate(.skipPoints) || markerState?.privateHistory == historyAllowed() { markerState = nil }
    }
    /// The inspector can mark a paused item before the first playing tick. Sample the
    /// programme clock synchronously at save time instead of guessing from a future seek.
    private func protectCurrentMark(_ points: VodSkipPoints, for key: String, history: Bool) {
        guard historyAllowed() == history, let context = activeMarkContext?(),
              let id = VodURLCodec.decode(context.url), id.titleKey == key, context.programmeTime.isFinite else { return }
        if sampled?.0 != context.url || sampled?.1 != context.generation {
            cancelSkipUndo()
            sampled = (context.url, context.generation, id)
            markerState = nil; rateApplied = false; tried = []
        }
        protectChanges(points, from: markerState?.markers ?? .init(), at: context.programmeTime)
        // Force a canonical reload on the next tick without treating a manual move
        // between this save and that tick as a new mark at the destination.
        markerState = nil
    }

    private func protectChanges(_ fresh: VodSkipPoints, from old: VodSkipPoints, at position: Double) {
        if let end = fresh.introEnd, end != old.introEnd, position < end { tried.insert(0) }
        if let start = fresh.outroStart, start != old.outroStart, position >= start { tried.insert(start) }
        for interval in fresh.middle where interval.start <= position && position < interval.end
            && !old.middle.contains(interval) { tried.insert(interval.start) }
    }

    struct Tick: Equatable { var rate: Double?; var seek: Double? }
    /// One playback-generation token fences restore and traversal. Once skipped, an interval can be manually rewound and watched.
    func tick(url: URL, generation: UInt64, position: Double, duration: Double, canSeek: Bool, currentRate: Double) -> Tick {
        var tick = Tick()
        if let active = animeForURL, active != url || !gate(.anime4K) { clearAnime() }
        if let sampled, sampled.0 != url || sampled.1 != generation {
            cancelSkipUndo()
            self.sampled = nil
        }
        if !gate(.skipPoints) {
            markerState = nil
            cancelSkipUndo(releaseEnd: true)
            guard gate(.seriesRate) else { return tick }
        }
        let id: VodStableIdentity
        if let cached = sampled, cached.0 == url, cached.1 == generation { id = cached.2 }
        else {
            guard let decoded = VodURLCodec.decode(url) else { return tick }
            id = decoded; sampled = (url, generation, id); markerState = nil; rateApplied = false; tried = []
        }
        let key = id.titleKey
        if id.episodeNumber > 0, gate(.seriesRate), !rateApplied {
            rateApplied = true
            do { let speed = try profiles.rate(for: key) ?? 1; if abs(currentRate-speed) > 0.00001 { tick.rate = speed } }
            catch { onEvent(.profileError(.storageUnavailable)) }
        }
        guard gate(.skipPoints) else { return tick }
        guard canSeek, position.isFinite, duration.isFinite, position >= 0, duration > 0, position < duration else { return tick }
        let mid = gate(.midrollSkips), privacy = !historyAllowed(), rev = profiles.revision
        if markerState?.rev != rev || markerState?.middle != mid || markerState?.privateHistory != privacy {
            proposed = nil
            do {
                let fresh = try profiles.markers(for: key)
                // A mark made during this episode is not a request to leave the current
                // passage. A change elsewhere in the database must not re-arm an undo.
                if let prior = markerState, prior.privateHistory == privacy, prior.rev != rev {
                    protectChanges(fresh, from: prior.markers, at: position)
                }
                markerState = (rev, mid, privacy, fresh)
            } catch { markerState = (rev, mid, privacy, .init()); onEvent(.profileError(.storageUnavailable)) }
        }
        guard let markers = markerState?.markers else { return tick }
        // Do not create a copy of the interval array on every native time-position update.
        // Never skip the entirety of a shorter episode or clamp an overlong segment onto its end.
        let hit: VodMarkerInterval?
        if let end = markers.introEnd, end < duration, position < end, !tried.contains(0) { hit = .init(start: 0, end: end) }
        else if let start = markers.outroStart, position >= start, !tried.contains(start) { hit = .init(start: start, end: duration) }
        else { hit = markers.middle.first { $0.start <= position && position < $0.end && $0.end <= duration && !tried.contains($0.start) } }
        if hit != proposed?.interval {
            proposed = hit.map { ($0, position, duration) }
            tick.seek = hit?.end
        }
        return tick
    }
    func rememberUserRate(_ rate: Double, url: URL) {
        guard gate(.seriesRate), let id = VodURLCodec.decode(url), id.episodeNumber > 0 else { return }
        do { try profiles.setRate(rate, for: id.titleKey); rateApplied = true }
        catch { onEvent(.profileError(.storageUnavailable)) }
    }
    func next(after url: URL) async -> VodNextEpisode? {
        guard gate(.autoNextEpisode), let id = VodURLCodec.decode(url), id.episodeNumber > 0 else { return nil }
        let value = await resolveNext?(url)
        return gate(.autoNextEpisode) ? value : nil
    }
}

extension VodPlaybackBackend {
    enum SkipAction: Equatable {
        case seek(Double), undo(Double), releaseEnd
    }

    private struct ActiveSkip {
        let notice: VodSkipUndo
        let intervalStart: Double
        var announced = false
        let deadline: TimeInterval
        let isMiddle: Bool
        let historyAllowed: Bool
        let markers: VodSkipPoints
        let revision: UInt64
        let timer: PictureEffectTimer
        let send: @MainActor (SkipAction) -> Bool
    }

    /// Adjacent intervals can both be skipped within five seconds. Each notice keeps its
    /// full window; using one invalidates the remaining notices from the old playhead.
    public var pendingSkipUndo: VodSkipUndo? {
        pending.last { $0.announced && skipClock.now < $0.deadline && allows($0) }?.notice
    }

    private func allows(_ skip: ActiveSkip) -> Bool {
        gate(.skipPoints) && (!skip.isMiddle || gate(.midrollSkips)) && historyAllowed() == skip.historyAllowed
    }

    var defersPlaybackEnd: Bool { !pending.isEmpty }

    @discardableResult public func undoSkip(_ id: UUID) -> Bool {
        guard let skip = pending.first(where: { $0.notice.id == id && $0.announced }),
              skipClock.now < skip.deadline, allows(skip) else { return false }
        guard skip.send(.undo(skip.notice.from)) else { return false }
        cancelSkipUndo()
        return true
    }

    /// Track the table we actually joined, including a session's implicit shared store.
    private func observeSkipSwitches() {
        let players = pending.isEmpty ? nil : skipPreferences?()?.skipUndoPlayers
        guard players !== observedSkipPlayers else { return }
        observedSkipPlayers?.remove(self)
        observedSkipPlayers = players
        players?.add(self)
    }

    /// Rebind even if the new store still permits every window. Closing a middle
    /// window must not release an adjacent outro's held end or restart its clock.
    func skipPermissionsDidChange() {
        guard !pending.isEmpty else { return }
        let cancelled = pending.filter { !allows($0) }
        if !cancelled.isEmpty {
            let ids = Set(cancelled.map { $0.notice.id })
            pending.removeAll { ids.contains($0.notice.id) }
        }
        observeSkipSwitches()
        finishCancelledSkips(cancelled, releaseEnd: pending.isEmpty)
    }

    func cancelSkipUndo(releaseEnd: Bool = false) {
        proposed = nil
        guard !pending.isEmpty else { return }
        // Detach before callbacks: a synchronous observer can reset or cancel again.
        let cancelled = pending
        pending.removeAll()
        observeSkipSwitches()
        finishCancelledSkips(cancelled, releaseEnd: releaseEnd)
    }

    private func finishCancelledSkips(_ cancelled: [ActiveSkip], releaseEnd: Bool) {
        guard let last = cancelled.last else { return }
        cancelled.forEach { $0.timer.cancel() }
        if releaseEnd { _ = last.send(.releaseEnd) }
        for skip in cancelled where skip.announced { onEvent(.skipUndoEnded(id: skip.notice.id)) }
    }

    /// Called only for a successful planner hit. The coordinator fences every transport
    /// action by generation and URL, including timers and a later undo from the interface.
    func beginSkip(url: URL, generation: UInt64, from: Double, to: Double, duration: Double,
                   send: @escaping @MainActor (SkipAction) -> Bool) {
        guard let sampled, sampled.0 == url, sampled.1 == generation,
              let plan = proposed, plan.from == from, plan.interval.end == to, plan.duration == duration else { return }
        proposed = nil
        guard gate(.skipPoints), let state = markerState, state.rev == profiles.revision,
              state.privateHistory != historyAllowed(), !tried.contains(plan.interval.start) else { return }
        let middle = state.markers.middle.contains(plan.interval)
        guard !middle || gate(.midrollSkips) else { return }
        let notice = VodSkipUndo(id: UUID(), titleKey: sampled.2.titleKey, from: from, to: to,
                                 windowSeconds: 5, isTerminal: to >= duration)
        // For an outro, leave the current picture playing until the deadline. Even a
        // natural EOF before the deadline must wait for the user's decision.
        guard notice.isTerminal || send(.seek(to)) else { return }
        let deadline = skipClock.now + notice.windowSeconds
        let timer = skipClock.schedule(after: notice.windowSeconds) { [weak self] in
            self?.expireSkip(notice.id)
        }
        pending.append(.init(notice: notice, intervalStart: plan.interval.start, deadline: deadline, isMiddle: middle,
                             historyAllowed: !state.privateHistory, markers: state.markers, revision: state.rev,
                             timer: timer, send: send))
        tried.insert(plan.interval.start)
        observeSkipSwitches()
        onEvent(.skipRequested(titleKey: notice.titleKey, from: from, to: to))
        // A listener may have switched items or cancelled during skipRequested.
        guard let index = pending.firstIndex(where: { $0.notice.id == notice.id }) else { return }
        pending[index].announced = true
        onEvent(.skipUndoAvailable(notice))
    }

    private func expireSkip(_ id: UUID) {
        guard let index = pending.firstIndex(where: { $0.notice.id == id }) else { return }
        let skip = pending.remove(at: index)
        observeSkipSwitches()
        if skip.notice.isTerminal, allows(skip) {
            // Do not seek on a removed or changed marker during the countdown.
            if skip.revision == profiles.revision || (try? profiles.markers(for: skip.notice.titleKey)) == skip.markers {
                // Only a later playing sample can arm a new window after a refused
                // terminal seek. A manual cancellation or undo never reaches here.
                if !skip.send(.seek(skip.notice.to)) { tried.remove(skip.intervalStart) }
            }
        }
        // Releasing EOF may synchronously deliver another sample. End this ID
        // before a refused seek can be re-announced with a fresh window.
        if skip.announced { onEvent(.skipUndoEnded(id: id)) }
        if pending.isEmpty { _ = skip.send(.releaseEnd) }
    }
}

struct VodNextEpisode {
    let titleKey: String
    /// The number on the end card and the playlist slot in the stable address can differ.
    let number: Int
    let position: Int
    let name: String
    let source: @MainActor () -> MediaSource?
}

extension PlaybackCoordinator {
    func sampleVodPlayback() {
        guard let backend = vodPlayer, let url = originalSource?.url, url.scheme == VodURLCodec.scheme,
              item.stage == .ready, model.phase == .playing, !isLiveTransport, !captureService.hasActiveJobs,
              model.abLoop.start == nil, model.abLoop.end == nil, let duration = model.duration,
              acceptVodPlaybackSample(position: model.position, duration: duration) else { return }
        let token = generation, position = model.position
        let tick = backend.tick(url: url, generation: token, position: position, duration: duration,
                                canSeek: model.capabilities.canSeek, currentRate: model.rate)
        guard token == generation, originalSource?.url == url else { return }
        if let rate = tick.rate { setPlaybackRate(rate, rememberForVod: false) }
        if let seekTarget = tick.seek {
            backend.beginSkip(url: url, generation: token, from: position, to: seekTarget, duration: duration) {
                [weak self, weak backend] action in
                guard let self, let backend, self.vodPlayer === backend, self.generation == token,
                      self.originalSource?.url == url, self.item.stage == .ready else { return false }
                return self.applyVodSkip(action)
            }
        }
    }
}
