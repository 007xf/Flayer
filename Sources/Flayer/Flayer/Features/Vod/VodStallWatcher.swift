import Foundation
import Observation

// Observe the current item, phase and reopen gates. The only clock runs during an eligible stall.
// The actual line change uses the same VodStore as the menu.

/// When a stall has gone on long enough to leave the line.
struct VodStallTracker: Equatable {
    /// How long the video must buffer without a break before the player leaves the line.
    static let threshold: TimeInterval = 5

    private(set) var stalledSince: Date?
    /// The stall that has been dealt with (switched, or nothing to switch to): the next decision waits for another full threshold.
    private var lastDecision: Date?

    /// Feeds one look at the player. Returns true when the line should be left now.
    mutating func observe(isVodPlayback: Bool, isBuffering: Bool, isSwitching: Bool, now: Date) -> Bool {
        guard isVodPlayback, isBuffering, !isSwitching else {
            stalledSince = nil
            lastDecision = nil
            return false
        }
        let start = lastDecision ?? stalledSince ?? now
        if stalledSince == nil { stalledSince = now }
        guard now.timeIntervalSince(start) > Self.threshold else { return false }
        lastDecision = now
        return true
    }

    /// The playback is something else, or the stall ended.
    mutating func reset() {
        stalledSince = nil
        lastDecision = nil
    }
}

enum VodStallRules {
    /// The line to move to: another playable line that carries the episode that plays, the best measured speed first, the lines that
    /// were not measured after them in configured order. Lines already left during this stretch of playback (`tried`) are not chosen again.
    static func nextLine(title: VodTitle, probes: [VodLineSelection: VodLineProbeResult], current: VodLineSelection?, tried: Set<VodLineSelection>,
                         episode: Int, record: VodItemRecord? = nil, eligible: Set<VodLineSelection>? = nil) -> VodLineSelection? {
        let currentEpisode = VodFollowCatalog.currentEpisode(in: title, line: current, position: episode, record: record)
        let season = title.season ?? VodNormalizedTitle.parse(title.title).season
        // Single pass in configured order: first wins ties, measured lines beat unmeasured ones.
        var winner: VodLineSelection?
        var bestSpeed = -Double.infinity
        for offer in title.offers {
            for line in offer.lines where !line.episodes.isEmpty {
                let selection = VodDetailRules.selection(offer, line)
                guard eligible?.contains(selection) != false, selection != current,
                      !tried.contains(selection), probes[selection]?.canAttemptPlayback != false,
                      episode <= 0 || VodFollowCatalog.switchedEpisode(in: line, current: currentEpisode,
                          position: currentEpisode?.number ?? episode, season: season) != nil else { continue }
                let measured = probes[selection]?.measuredBytesPerSecond
                let speed = measured.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? -Double.infinity
                if winner == nil || speed > bestSpeed { winner = selection; bestSpeed = speed }
            }
        }
        return winner
    }
}

extension VodLinePlayback {
    /// The video has stalled for long enough: moves to the next line and says so; with no other line to go to, says that.
    @MainActor @discardableResult static func leaveStalledLine(session: FlayerSession, tried: inout Set<VodLineSelection>) -> Bool {
        let store = session.vod
        guard store.isEnabled, let url = session.model.media?.sourceURL, let identity = VodURLCodec.decode(url),
              let title = store.titleForPlayback(url: url) else { return false }
        let record = store.storedItem(for: url)
        let current = VodLineMenuRules.current(title: title, record: record, chosen: store.chosenLine(for: title))
        if let current { tried.insert(current) }
        let probes = store.probeResultsByTitleKey[title.titleKey] ?? [:]
        // Apply the normal automatic gates before comparing speeds. Episode matching below
        // is by label and can legitimately select a shorter or differently ordered line.
        let eligible = Set(store.decisions(for: title, episode: nil, honorManual: false).filter(\.eligible).compactMap(\.line))
        guard let next = VodStallRules.nextLine(title: title, probes: probes, current: current, tried: tried,
                                               episode: identity.episodeNumber, record: record, eligible: eligible) else {
            let shown = VodLineMenuRules.osd(.nothingToSwitchTo)
            session.ui.showOSD(shown.text, symbol: shown.symbol)
            return false
        }
        // Avoid retrying the same failed candidate when the previous line is recovered.
        tried.insert(next)
        let before = VodLineMenuRules.name(of: current, in: title)
        let named = VodLineMenuRules.name(of: next, in: title)
        let accepted = store.switchLine(next, for: title, reopenIfPlaying: true, automaticFallback: true) { [weak session] success in
            guard let session, showsControls(session: session) else { return }
            let outcome: VodLineSwitchOutcome
            if success, let named { outcome = .automatic(named) }
            else if let before { outcome = .failed(before) }
            else { outcome = .nothingToSwitchTo }
            let shown = VodLineMenuRules.osd(outcome)
            session.ui.showOSD(shown.text, symbol: shown.symbol)
        }
        if accepted, session.controller.userWantsPlayback, let current {
            store.recordPlaybackFault(for: url, sourceID: current.sourceID, cause: .stall)
        }
        return accepted
    }
}

/// An ordinary startup must reach playing before buffering counts as a stall.
struct VodStallEligibility {
    private(set) var path: URL?
    private(set) var hasPlayed = false
    private var spentAt: UInt64?
    var exhausted: Bool { spentAt != nil }

    mutating func update(path newPath: URL?, phase: FlayerPhase, active: Bool, progress: UInt64 = 0) -> Bool {
        if path != newPath { path = newPath; hasPlayed = false; spentAt = nil }
        guard path != nil else { return false }
        if let spentAt, progress != spentAt { self.spentAt = nil }
        switch phase {
        case .playing: hasPlayed = true; return false
        case .buffering: return active && hasPlayed && !exhausted
        case .paused, .opening, .loading, .ended, .idle, .failed:
            hasPlayed = false; return false
        }
    }

    mutating func afterSeek() { hasPlayed = false }
    mutating func noAlternatives(at progress: UInt64 = 0) { spentAt = progress }
}

/// Reuses the session's existing media/phase observation. Nothing wakes when browsing,
/// playing normally, paused, opening, disabled, or when all alternatives are exhausted.
@MainActor final class VodStallWatcher {
    private var deadline: Task<Void, Never>?
    private var tracker = VodStallTracker()
    private var state = VodStallEligibility()
    private var tried = Set<VodLineSelection>()
    private var suppressedGeneration: UInt64?
    func ignoreReopenFailure(generation: UInt64) { suppressedGeneration = generation }

    /// Only a terminal open/resolve outcome, never a transient player error or a seek/pause.
    /// The requested stable item remains available even when a failed open cleared model.media.
    func reportOpenFailure(session: FlayerSession, error: FlayerError) {
        let c = session.controller
        guard c.item.stage == .failed, c.userWantsPlayback, c.generation != suppressedGeneration,
              [FlayerError.Category.network, .timeout, .decoderFailure, .unsupportedFormat].contains(error.category),
              case .url(let url)? = c.lastOpenRequest?.source, VodURLCodec.decode(url) != nil,
              let row = session.vod.storedItem(for: url) else { return }
        session.vod.recordPlaybackFault(for: url, sourceID: row.sourceID, cause: .openFailure)
    }

    private struct PlaybackConfirmation: Equatable {
        let url: URL
        let sourceID: UUID
        let generation: UInt64
        let progress: UInt64
    }
    private var waitingForProgress: PlaybackConfirmation?

    /// Only arm this one-shot observation for an actual VOD source with a playback fault.
    /// A seek's projected playing phase alone must not clear a fault; the coordinator's
    /// progress revision advances only for consecutive forward transport samples.
    private func observeRecovery(session: FlayerSession, url: URL?) {
        guard let url, session.model.phase == .playing, session.controller.userWantsPlayback,
              !session.controller.hasOpenInFlight, !session.vod.isSwitchingLine,
              session.vod.supplyOptions.healthEnabled,
              let sourceID = session.vod.storedItem(for: url)?.sourceID,
              session.vod.sourceHealth[sourceID]?.playback != nil else { waitingForProgress = nil; return }
        let confirmation = PlaybackConfirmation(url: url, sourceID: sourceID, generation: session.controller.generation,
                                               progress: session.controller.playbackProgressRevision)
        if let previous = waitingForProgress, previous.url == url, previous.sourceID == sourceID,
           previous.generation == confirmation.generation {
            if previous.progress != confirmation.progress {
                waitingForProgress = nil
                session.vod.confirmedPlayback(sourceID: sourceID)
            }
            return
        }
        waitingForProgress = confirmation
        armProgress(session: session, confirmation: confirmation)
    }

    private func armProgress(session: FlayerSession, confirmation: PlaybackConfirmation) {
        withObservationTracking { _ = session.model.position } onChange: { [weak self, weak session] in
            Task { @MainActor in
                guard let self, let session, self.waitingForProgress == confirmation else { return }
                if session.controller.playbackProgressRevision == confirmation.progress {
                    self.armProgress(session: session, confirmation: confirmation)
                } else {
                    self.observeRecovery(session: session, url: session.model.media?.sourceURL)
                }
            }
        }
    }

    func start(session: FlayerSession) {
        observeGates(session: session)
        sync(session: session)
    }

    // The last phase update can precede the open/switch task's return. Recheck even
    // if buffering never changes again. No polling and no strong hold on the session.
    private func observeGates(session: FlayerSession) {
        withObservationTracking {
            _ = session.controller.hasOpenInFlight
            _ = session.vod.isSwitchingLine
        } onChange: { [weak self, weak session] in
            Task { @MainActor in
                guard let self, let session else { return }
                self.observeGates(session: session)
                self.sync(session: session)
            }
        }
    }

    func afterSeek(session: FlayerSession) {
        stopTimer()
        // A seek in an ongoing stall restarts its grace period, not its eligibility
        // or its spent attempt. Other phases establish their own eligibility again.
        if case .buffering = session.model.phase {} else { state.afterSeek() }
        sync(session: session)
    }
    private func stopTimer() {
        deadline?.cancel()
        deadline = nil
        tracker.reset()
    }
    deinit { deadline?.cancel() }

    func sync(session: FlayerSession) {
        let store = session.vod
        let raw = session.model.media?.sourceURL
        let path = store.isEnabled && VodLineMenuRules.isVodPlayback(url: raw) ? raw : nil
        if case .failed(let e) = session.model.phase, !store.isSwitchingLine { reportOpenFailure(session: session, error: e) }
        observeRecovery(session: session, url: path)
        // During a controlled reopen the model can transiently have no media. Keep the tried
        // set across that gap, but never carry it to a different stable episode.
        if store.isSwitchingLine && path == nil { stopTimer(); return }
        if state.path != path { stopTimer(); tried.removeAll() }
        let intent = session.controller.userWantsPlayback
        let active = intent && !store.isSwitchingLine && !session.controller.hasOpenInFlight
        let progress = session.controller.playbackProgressRevision
        guard state.update(path: path, phase: session.model.phase, active: active, progress: progress) else { stopTimer(); return }
        let now = Date(timeIntervalSinceReferenceDate: session.controller.playbackClock())
        if tracker.observe(isVodPlayback: true, isBuffering: true, isSwitching: false, now: now) {
            stopTimer()
            // Even an accepted switch can return to the old line. Wait for actual
            // playback before this stretch of buffering can trigger another switch.
            state.noAlternatives(at: progress)
            VodLinePlayback.leaveStalledLine(session: session, tried: &tried)
            return
        }
        guard deadline == nil else { return }
        deadline = Task { @MainActor [weak self, weak session] in
            do { try await Task.sleep(for: .milliseconds(5_050)) } catch { return }
            guard let self, let session, !Task.isCancelled else { return }
            self.deadline = nil
            self.sync(session: session)
        }
    }
}
