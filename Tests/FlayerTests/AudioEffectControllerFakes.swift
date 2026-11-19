import Foundation
import Testing
@testable import Flayer

// Fakes for the audio-effect controller's outside world: the player (with a real `AudioFilterChain` behind it, so bypass and
// replace mean what they mean in the application), the clock, the surround capability and the device source.

@MainActor
final class FakeAudioEffectHost: AudioEffectHost, AudioEffectHintReceiving {
    let coreObject = NSObject()
    var useCore = true
    var coreIdentity: ObjectIdentifier? { useCore ? ObjectIdentifier(coreObject) : nil }
    var playback = AudioEffectPlayback(hasMedia: true, phase: .playing, engine: .mpv, audioTrack: "1", audioChannels: 6, isLive: false,
                                       sourceURL: URL(fileURLWithPath: "/media/film.mkv"))
    var passthrough = false
    var userChannelsAutomatic = true
    var selectedOutputUID: String?
    var content: AudioContentFacts? = AudioContentFacts(channelCount: 6, layoutName: "5.1", kind: .film, kindSource: .tmdb)
    var sample: AudioMeterSample?
    var failNextApply = false
    var failCommands = false

    private(set) var chain = AudioFilterChain()
    private(set) var applied: [(changes: AudioChainChanges, live: Bool)] = []
    private(set) var commands: [(label: AudioChainLabel, command: String, argument: String)] = []
    private(set) var channels: [AudioChannelRequest?] = []
    private(set) var terms: [AudioDelayTerms] = []
    private(set) var announced: [(text: String, symbol: String?)] = []
    private(set) var meterReads = 0
    private(set) var resets = 0
    private(set) var suppressed: Bool?
    private(set) var genres: [[String]] = []
    var handler: (@MainActor () -> Void)?
    var observing: Bool { handler != nil }

    func contentFacts() async -> AudioContentFacts? { content }

    func apply(_ changes: AudioChainChanges, live: Bool) async throws -> [AudioChainLabel: AudioChainRemoval] {
        applied.append((changes, live))
        if failNextApply { failNextApply = false; throw FlayerError(category: .unsupportedFormat, message: "refused") }
        var removals: [AudioChainLabel: AudioChainRemoval] = [:]
        for label in changes.remove { removals[label] = chain.remove(label, live: live) }
        for (label, graph) in changes.graphs { chain.set(label, graph: graph) }
        return removals
    }

    func resetChain() { resets += 1; chain = AudioFilterChain() }

    func command(_ label: AudioChainLabel, command: String, argument: String, target: String?) async throws {
        if failCommands { throw FlayerError(category: .unsupportedFormat, message: "refused") }
        commands.append((label, command, argument))
    }

    func meterSample() async -> AudioMeterSample? { meterReads += 1; return sample }
    func setChannels(_ request: AudioChannelRequest?) async { channels.append(request) }
    func setDelayTerms(_ terms: AudioDelayTerms) async { self.terms.append(terms) }
    func setLegacyNormalizerSuppressed(_ suppressed: Bool) { self.suppressed = suppressed }
    func announce(_ text: String, symbol: String?) { announced.append((text, symbol)) }
    func observePlayback(_ handler: @escaping @MainActor () -> Void) { self.handler = handler }
    func stopObserving() { handler = nil }
    func noteMediaServerGenres(_ names: [String], media url: URL?) { genres.append(names) }
    func notePosterFacts(_ facts: PosterContentFacts, media url: URL?) {}

    /// The player's state moved: the model changes, then the observation fires.
    func change(_ edit: (inout AudioEffectPlayback) -> Void) { edit(&playback); handler?() }

    var labels: [AudioChainLabel] { chain.ordered.map(\.label) }
    var activeLabels: [AudioChainLabel] { chain.ordered.filter { !$0.bypassed }.map(\.label) }
    func graph(_ label: AudioChainLabel) -> String? { chain[label]?.graph }
}

@MainActor
final class FakeAudioEffectClock: AudioEffectScheduling {
    private(set) var now: TimeInterval = 1000
    private var timers: [(id: Int, due: TimeInterval, work: @MainActor () -> Void)] = []
    private var next = 0
    var pending: Int { timers.count }

    func schedule(after seconds: TimeInterval, _ work: @escaping @MainActor () -> Void) -> AudioEffectTimer {
        next += 1
        let id = next
        timers.append((id, now + max(0, seconds), work))
        return AudioEffectTimer(cancel: { MainActor.assumeIsolated { [weak self] in self?.timers.removeAll { $0.id == id } } })
    }

    /// Moves time forward, firing timers in order; after each one the controller finishes what it queued (so the timer it sets next is in).
    func advance(by seconds: TimeInterval, _ controller: AudioEffectController) async {
        let target = now + seconds
        while let first = timers.filter({ $0.due <= target }).min(by: { $0.due < $1.due }) {
            timers.removeAll { $0.id == first.id }
            now = max(now, first.due)
            first.work()
            await controller.waitForIdle()
        }
        now = target
    }
}

@MainActor
final class FakeSurround: AudioSurroundProviding {
    var provider = AudioSurroundProvider.unavailable
    /// How often the controller reported a refusal; the fake gives itself up like the production provider does.
    private(set) var refusals = 0
    /// What the dry run says; `preflights` records what it was asked.
    var preflightPasses = true
    /// The helper could not run at all (wins over `preflightPasses`).
    var preflightCouldNotRun = false
    private(set) var preflights: [(graph: String, channels: Int, sampleRate: Int)] = []
    func preflight(graph: String, channels: Int, sampleRate: Int) async -> AudioSurroundPreflight.Outcome {
        preflights.append((graph, channels, sampleRate))
        if preflightCouldNotRun { return .couldNotRun }
        return preflightPasses ? .passed : .failed
    }
    func reportRefusal() -> Bool {
        refusals += 1
        guard provider != .unavailable else { return false }
        provider = .unavailable
        return true
    }
}

/// Everything a controller test needs, wired like the application.
@MainActor
struct AudioRig {
    let host = FakeAudioEffectHost()
    let source: FakeAudioDeviceSource
    let settle = ManualSettle()
    let monitor: AudioDeviceMonitor
    let memory = AudioDeviceMemoryStore(load: { nil }, save: { _ in })
    let clock = FakeAudioEffectClock()
    let surround = FakeSurround()
    let controller: AudioEffectController
    let log = SettingsLog()

    @MainActor final class SettingsLog { var values: [AudioEffectSettings] = [] }

    static let speakers = AudioDeviceReading.fake("uid-speakers", "MacBook Speakers", .builtIn, source: .internalSpeaker)
    static let airPods = AudioDeviceReading.fake("uid-airpods", "AirPods Pro", .bluetooth, maker: "Apple Inc.", model: "AirPods Pro")
    static let jack = AudioDeviceReading.fake("uid-jack", "Headphones", .builtIn, source: .headphones)
    static let tv = AudioDeviceReading.fake("uid-tv", "LG TV", .hdmi, channels: 8)
    static let airPlay = AudioDeviceReading.fake("uid-airplay", "Living Room", .airPlay)

    static let film51 = AudioContentFacts(channelCount: 6, layoutName: "5.1", kind: .film, kindSource: .tmdb)
    static let stereo = AudioContentFacts(channelCount: 2, layoutName: "stereo", kind: .series, kindSource: .tmdb)
    static let liveStereo = AudioContentFacts(channelCount: 2, layoutName: "stereo", isLive: true, isOnlineVideo: true)

    init(device: AudioDeviceReading? = AudioRig.speakers, settings: AudioEffectSettings? = AudioEffectSettings(), attach: Bool = true) {
        source = FakeAudioDeviceSource(device)
        monitor = AudioDeviceMonitor(source: source, settleTime: 1.5, sleep: settle.sleeper)
        controller = AudioEffectController(host: host, monitor: monitor, memory: memory, scheduler: clock, surround: surround)
        let log = self.log
        controller.onSettingsChange = { log.values.append($0) }
        if attach, let settings {
            controller.apply(settings: settings)
            controller.start()
        }
    }

    /// An open that finished, as the media command service reports it.
    func open(_ content: AudioContentFacts? = AudioRig.film51, live: Bool = false, phase: AudioEffectPlayback.Phase = .playing) async {
        host.content = content
        host.playback.isLive = live
        host.playback.phase = phase
        host.playback.audioChannels = content?.channelCount
        host.playback.sourceURL = URL(fileURLWithPath: "/media/" + UUID().uuidString + ".mkv")
        await controller.fileDidOpen()
        await controller.waitForIdle()
    }

    /// The default output device changed and settled.
    func switchDevice(to device: AudioDeviceReading) async {
        source.current = device
        source.emit(.defaultDeviceChanged)
        #expect(await AudioTestSupport.wait(timeout: 60) { settle.waiting >= 1 })
        settle.releaseAll()
        #expect(await AudioTestSupport.wait(timeout: 60) { monitor.current == device })
        await controller.waitForIdle()
    }

    func settled() async { await controller.waitForIdle() }

    var labels: [AudioChainLabel] { host.labels }
}
