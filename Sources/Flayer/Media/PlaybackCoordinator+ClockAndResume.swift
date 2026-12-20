import Foundation
import FlayerDomainRules

/// UI and decoder positions use player seconds. Persisted positions and new open requests
/// use source seconds. Without an edit both clocks are identical.
struct PlaybackTimeMapping {
    let rendition: VodHLSRendition?

    func playerTime(forSource seconds: Double) -> Double { rendition?.playerTime(for: seconds) ?? seconds }
    func sourceTime(forPlayer seconds: Double) -> Double { rendition?.sourceTime(for: seconds) ?? seconds }
    func sourceDuration(playerDuration: Double?) -> Double? { rendition?.sourceDuration ?? playerDuration }
}

extension PlaybackCoordinator {
    var playbackTimes: PlaybackTimeMapping { .init(rendition: vodHLSLease?.rendition) }

    func vodSourceSeconds(atPlayerTime seconds: Double) -> Double { playbackTimes.sourceTime(forPlayer: seconds) }

    func resumeSource(for source: MediaSource, opened: Bool = false) -> MediaSource? {
        guard !isLiveTransport, liveResolution?.room.isLive != true else { return nil }
        if let offline = offlineSelection, offline.original == source.url {
            return (try? offline.logicalSource(in: library, drives: drives)).flatMap { MediaPersistence.resumeSource($0) }
        }
        if opened, !source.isLocalFile {
            guard let duration = model.duration, duration.isFinite, duration > 0, model.capabilities.canSeek else { return nil }
        }
        return MediaPersistence.resumeSource(source, webVideoURL: liveResolution?.room.pageURL)
    }
    func openingPosition(for request: FlayerOpenRequest, source: MediaSource) -> Double? {
        if let explicit = request.startTime { return explicit }
        if let choice = offlineSelection, choice.original == source.url {
            return configuration.persistHistory ? library.item(id: choice.identity.mediaID)?.resumePosition : nil
        }
        if source.isLocalFile { return library.resumePosition(for: source.url) }
        guard configuration.persistHistory, configuration.automaticallyResumeNetworkPlayback,
              let saved = resumeSource(for: source) else { return nil }
        let savedPosition = library.resumePosition(for: saved, legacyURL: source.url)
        let plan = PlaybackOpenPlan.resolve(
            generation: PlaybackGenerationToken(rawValue: generation),
            explicitStartTime: nil,
            savedResumePosition: savedPosition,
            duration: nil,
            resumeEnabled: configuration.automaticallyResumeNetworkPlayback,
            persistHistory: configuration.persistHistory,
            isLive: isLiveTransport || liveResolution?.room.isLive == true,
            autoplay: request.autoplay
        )
        return plan.startReason == .resumed ? plan.effectiveStartTime : nil
    }

    /// Writes the resume position now (quit); nothing while history recording is off.
    func flushResumePosition() { saveResume(force: true) }
    func saveResume(force: Bool = false) {
        guard configuration.persistHistory,
              let activeResumedGeneration = resumedGeneration,
              PlaybackGenerationToken(rawValue: activeResumedGeneration).isCurrent(
                  relativeTo: PlaybackGenerationToken(rawValue: generation)
              ),
              resumeHistoryRevision == library.historyRevision,
              force || Date().timeIntervalSince(lastResumeSave) >= 5, let source = originalSource,
              let saved = resumeSource(for: source, opened: true), model.position.isFinite, model.position > 1 else { return }
        if let offline = offlineSelection, (try? offline.logicalSource(in: library, drives: drives)) == nil { return }
        // A finished file starts from the beginning next time.
        let finished = model.phase == .ended
            || PlaybackOpenPlan.isWithinFinishMargin(position: model.position, duration: model.duration)
        library.saveResumePosition(source: saved, seconds: finished ? 0 : vodSourceSeconds(atPlayerTime: model.position),
                                   duration: playbackTimes.sourceDuration(playerDuration: model.duration))
        lastResumeSave = Date()
    }
}
