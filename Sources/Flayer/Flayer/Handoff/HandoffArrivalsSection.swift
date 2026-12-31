import SwiftUI

/// The home screen's notices of downloads that finished in the watched folders.
struct HandoffArrivalsSection: View {
    let session: FlayerSession

    var body: some View {
        HandoffCloudCandidateLive(session: session)
    }
}

private let cloudFixtureKey = FlayerSessionSlotKey<HandoffCandidatePrompt>("shell-home.cloudCandidate")

extension FlayerSession {
    /// Render samples only: no polling, active watch, request registration or playback.
    var snapshotCloudCandidate: HandoffCandidatePrompt? {
        get { slots.value(for: cloudFixtureKey) }
        set { slots.set(newValue, for: cloudFixtureKey) }
    }
}

struct HandoffCloudCandidateNotice: View {
    struct Actions {
        var confirm: (UUID) -> Void = { _ in }
        var choose: () -> Void = {}
        var reject: () -> Void = {}
    }

    let prompt: HandoffCandidatePrompt
    var actions = Actions()

    var body: FlayerInlineNotice? {
        guard let first = prompt.candidates.first else { return nil }
        return FlayerInlineNotice(text: HandoffCandidateRules.text(for: prompt), actions: prompt.candidates.count == 1
                ? [FlayerNoticeAction(title: FL("就是这个，播放"), isPrimary: true) { actions.confirm(first.id) },
                   FlayerNoticeAction(title: FL("不是"), action: actions.reject)]
                : [FlayerNoticeAction(title: FL("选择…"), action: actions.choose),
                   FlayerNoticeAction(title: FL("忽略"), action: actions.reject)])
    }
}

extension HandoffCandidateRules {
    static func enabled(_ preferences: FlayerPreferences) -> Bool {
        preferences.allowsVod(.panSou) && preferences.handoffRemindsWhenDownloaded
    }

    /// Confirm the very request and video the user saw, never the current first row. The watcher's authoritative lookup is the
    /// only source of a URL to open; a stale button or a stale sheet can neither play a replacement nor consume a new arrival.
    @discardableResult
    static func play(_ id: UUID, for prompt: HandoffCandidatePrompt, log: PanSouHandoffLog, watcher: HandoffArrivalWatcher) -> Bool {
        guard prompt.candidates.contains(where: { $0.id == id }),
              let entry = log.entry(prompt.requestID), entry.phase == .handedOff, !entry.rejectedArrivals.contains(id),
              watcher.confirmCloudArrival(id, for: prompt.requestID),
              let video = watcher.cloudArrival(for: prompt.requestID), video.id == id else { return false }
        watcher.play(video)
        return true
    }
}

/// The only reader of the session. Ordinary arrivals remain available even when the cloud-share feature is turned off.
struct HandoffCloudCandidateLive: View {
    let session: FlayerSession
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @StateObject private var stale = FlayerLocal(false)
    @StateObject private var chooser = FlayerLocal<Choice?>(nil)

    @MainActor private final class Choice {
        var finish: ((UUID?) -> Void)?
    }

    private var watcher: HandoffArrivalWatcher { session.handoffArrivals }
    private var enabled: Bool { HandoffCandidateRules.enabled((session.attachedPreferences ?? FlayerPreferencesStore.shared).value) }
    private var active: Bool { enabled && watcher.isWatchingCloud }

    var partition: HandoffCandidateRules.Partition {
        guard enabled else { return .init() }
        if let fixture = session.snapshotCloudCandidate {
            return .init(prompt: fixture, candidateIDs: Set(fixture.candidates.map(\.id)))
        }
        guard watcher.isWatchingCloud else { return .init() }
        return HandoffCandidateRules.partition(entries: session.panSouHandoffs.entries, candidates: watcher.cloudCandidates(for:))
    }

    var body: some View {
        let split = partition
        let showError = active && stale.value
        let plain = HandoffCandidateRules.plainArrivals(watcher.arrivals, excluding: split.candidateIDs)
        Group {
            if showError {
                FlayerInlineNotice(text: HandoffCandidateRules.staleText, actions: [
                    FlayerNoticeAction(title: FL("知道了")) { stale.value = false },
                ])
                .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            } else if let prompt = split.prompt {
                HandoffCloudCandidateNotice(prompt: prompt, actions: actions(for: prompt))
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
            if !plain.isEmpty {
                HandoffDownloadNotice(watcher: watcher, excluding: split.candidateIDs)
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: split.prompt?.requestID)
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: plain.isEmpty)
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: showError)
        .onChange(of: split) { stale.value = false }
        .onChange(of: active) { if !active { cancelChoice(); stale.value = false } }
    }

    private func actions(for prompt: HandoffCandidatePrompt) -> HandoffCloudCandidateNotice.Actions {
        guard session.snapshotCloudCandidate == nil else { return .init() }
        return .init(confirm: { confirm($0, for: prompt) }, choose: { choose(prompt) }, reject: {
            guard active else { return }
            session.panSouHandoffs.reject(Set(prompt.candidates.map(\.id)), for: prompt.requestID)
        })
    }

    private func confirm(_ id: UUID, for prompt: HandoffCandidatePrompt) {
        guard active else { return }
        stale.value = !HandoffCandidateRules.play(id, for: prompt, log: session.panSouHandoffs, watcher: watcher)
    }

    private func cancelChoice() {
        let old = chooser.value
        chooser.value = nil
        old?.finish?(nil)
        old?.finish = nil
    }

    private func choose(_ prompt: HandoffCandidatePrompt) {
        guard active, chooser.value == nil else { return }
        let choice = Choice()
        chooser.value = choice
        Task { @MainActor in
            guard chooser.value === choice else { return }
            guard active else { cancelChoice(); return }
            let selected: UUID? = await FlayerDialog.run(window: session.window, width: FlayerMetrics.dialogWidth) { finish in
                HandoffCandidatePresentation(prompt: prompt, active: { active && chooser.value === choice }, finish: finish)
                    .onAppear { choice.finish = finish }
            }
            choice.finish = nil
            guard chooser.value === choice else { return }
            chooser.value = nil
            if let selected { confirm(selected, for: prompt) }
        }
    }
}

/// A sheet has its own view tree. Observe the switch and watch in that tree as well, even if the last home notice just disappeared.
private struct HandoffCandidatePresentation: View {
    let prompt: HandoffCandidatePrompt
    let active: @MainActor () -> Bool
    let finish: (UUID?) -> Void

    var body: some View {
        HandoffCandidateDialog(prompt: prompt, finish: finish)
            .onChange(of: active(), initial: true) { if !active() { finish(nil) } }
    }
}
