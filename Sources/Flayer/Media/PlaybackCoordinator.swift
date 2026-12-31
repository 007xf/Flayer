import AppKit
import AVFoundation
import Combine
import ImageIO
import Observation
import os
import UniformTypeIdentifiers

public enum SimilarFilesPolicy: String, Codable, Sendable { case selected, similar, all }

@MainActor @Observable
public final class FlayerHoldPlaybackState {
    public fileprivate(set) var direction: FlayerHoldDirection?
}

public struct PlaybackCoordinatorConfiguration {
    /// nil selects by media: compatible HDR sources use AVFoundation, other sources use mpv.
    public var defaultEngine: FlayerEngineKind?
    public var softwareRendering: Bool
    public var audioEnabled: Bool
    public var hardwareDecoding: Bool
    public var persistHistory: Bool
    public var autoReuseTranscripts = true
    /// The existing resume preference for implicit network opens. Explicit start times take precedence.
    public var automaticallyResumeNetworkPlayback = true
    public var playbackRangeStorageURL: URL?
    /// Select a subtitle track after opening when the file marks none as default (classic behaviour).
    public var autoSelectSubtitles = true
    /// ISO 639 codes in preference order (both 639-1 and 639-2 forms are matched).
    public var preferredSubtitleLanguages: [String] = ["zh", "chi", "zho", "chs", "cht", "en", "eng"]
    public var preferredAudioLanguages: [String] = []
    public var rememberSeriesTracks = false
    /// 设置 › 账号: borrow the Google sign-in of the user's own browser for YouTube addresses (off unless confirmed).
    public var googleBrowserLogin = GoogleBrowserLoginSetting.off
    /// 相似文件操作: what else joins the playlist when a single local file is opened.
    public var similarFiles: SimilarFilesPolicy = .similar
    /// Proxy for network media connections, including resolved live streams.
    /// Live webpage resolution keeps its ordinary system-proxy URLSession.
    public var httpProxy: String?
    /// Extra mpv (non-lavfi) video filter appended after the composed lavfi chain, e.g. vapoursynth.
    public var extraMPVVideoFilter: String?
    /// Seconds the ended card counts down before the next queue item opens (0 = at once).
    public var autoAdvanceDelay: TimeInterval = 0
    /// 画质预设 for mpv: the backend starts with it; later changes go through setVideoQuality.
    public var videoQuality: MPVVideoQualityPreset = .high
    /// What this Mac decodes in hardware; tests inject other machines.
    public var decoderCapabilities: FlayerDecoderCapabilities = .current
    /// HDR 原生显示: HDR may be presented with EDR. Off sends HDR to mpv's SDR tone mapping (Dolby Vision excepted).
    public var hdrNativeDisplay = true
    /// Experimental mpv EDR output on a float framebuffer; read when the mpv backend is created.
    public var mpvEDROutput = false
    /// mpv's diagnostic log for this coordinator's backend, as FLAYER_MPV_LOG_FILE would set it for the
    /// whole process. Read when the mpv backend is created.
    public var mpvLogFile: String?
    /// Tests: route against this display instead of the window's screen.
    public var displayCapabilityOverride: HDRDisplayCapability?
    /// Tie-breaks between equal-tier live/web renditions (codec, hardware decode, HDR). Resolution
    /// also applies hardwareDecoding, the HDR output and preferredAudioLanguages (see liveRankingOptions).
    public var liveRanking = LiveRankingOptions()
    /// 网页视频默认清晰度: the quality a non-live web video starts at until a quality is picked
    /// in its menu (see `selectWebQuality`).
    public var webVideoQuality: WebVideoQualityChoice = .automatic
    public init(defaultEngine: FlayerEngineKind? = nil, softwareRendering: Bool = false,
                audioEnabled: Bool = true, hardwareDecoding: Bool = true, persistHistory: Bool = true,
                playbackRangeStorageURL: URL? = PlaybackRangeController.defaultStorageURL) {
        self.defaultEngine = defaultEngine; self.softwareRendering = softwareRendering
        self.audioEnabled = audioEnabled; self.hardwareDecoding = hardwareDecoding; self.persistHistory = persistHistory
        self.playbackRangeStorageURL = playbackRangeStorageURL
    }
}

/// One generation, one most recent list: never remap every chapter for an unrelated position tick.
/// The backend normally shares array storage; equal values in a new buffer are correct as well.
struct MPVModelChapterProjection {
    private var source: [MPVChapter] = []
    private var result: [FlayerChapter] = []

    mutating func chapters(for native: [MPVChapter]) -> [FlayerChapter] {
        if native != source {
            source = native
            result = native.map { FlayerChapter(id: $0.id, title: $0.title, start: $0.time) }
        }
        return result
    }
}

/// The only frontend-facing playback owner. Both engine instances remain private;
/// every open/switch stops the other engine before it can make sound.
@MainActor
public final class PlaybackCoordinator: FlayerPlayerControlling {
    public let model = FlayerPlayerModel()
    public let videoView: NSView
    public let events: AsyncStream<FlayerEvent>
    public let playlist: PlaylistStore
    public let library: MediaLibrary
    var readMeterMounts: @Sendable () -> [NetworkShareBrowser.MountedVolumeInfo] = NetworkShareBrowser.systemMounts
    public var configuration: PlaybackCoordinatorConfiguration {
        didSet {
            if configuration.persistHistory != oldValue.persistHistory || configuration.rememberSeriesTracks != oldValue.rememberSeriesTracks {
                seriesContext?.invalidate(); seriesContext=nil
            }
            if configuration.persistHistory != oldValue.persistHistory {
                playlist.persistHistory = configuration.persistHistory
                if !configuration.persistHistory { invalidateArtworkPlaybackCapture() }
                library.setArtworkFrameWorkEnabledIfOpen(configuration.persistHistory)
            }
            if configuration.persistHistory != oldValue.persistHistory
                || configuration.playbackRangeStorageURL != oldValue.playbackRangeStorageURL {
                playbackRanges.setStorageURL(configuration.persistHistory ? configuration.playbackRangeStorageURL : nil)
            }
            if configuration.persistHistory != oldValue.persistHistory || configuration.audioEnabled != oldValue.audioEnabled {
                reconcileNowPlaying()
            }
            // The player's history gate reads this configuration, not the store that
            // initiated the change. Notify only after the new mode is in effect.
            if configuration.persistHistory != oldValue.persistHistory {
                vodPlayer?.skipPermissionsDidChange()
            }
        }
    }
    public private(set) var mpv: MPVBackend?
    /// The engine before a film adopts it as `mpv`.
    let enginePreparation = MPVEnginePreparation()
    public let avEngine: PlaybackEngine
    public private(set) var originalSource: MediaSource?
    /// What the address being opened is (from the link classifier), set before the opening phase starts. The phase enum is
    /// part of the contract and cannot carry it; the progress label reads it beside the phase.
    public private(set) var openingAddressKind: LinkKind?
    /// Existing provider text, visible only to the interactive open that owns this resolution.
    public private(set) var openingNote: String?
    public private(set) var generation: UInt64 = 0 {
        // Native loads for a quality switch share this open. A new open invalidates its outstanding picture writers.
        didSet {
            auxiliaryOpeningFence.cancel(); auxiliaryOpeningFence = MPVPropertyTransactionFence()
            legacyVideoFence?.cancel()
            if legacyVideoPending { videoAdjustments = appliedVideoAdjustments; legacyVideoRevision &+= 1 }
            legacyVideoPending = false; pendingLegacyDeinterlaceIntent = nil
        }
    }
    public let item = PlaybackItemState()
    /// Which open has shown its first picture (see `firstFramePresented`).
    let firstFrame = PlaybackFirstFrame()
    /// The open whose engine plays from the wanted position. From then on every state of the engine starts the wait for the picture
    /// when none runs (`ensureFirstFrameWatch`), so that a stream replaced, refused or cancelled in between cannot leave a film covered.
    private var firstFrameOpen: UInt64?
    /// What the wait that runs belongs to: mpv's load or the system engine's item.
    private var firstFrameNative: UInt64?
    private var firstFrameAVItem: ObjectIdentifier?
    private var firstFrameRevision: UInt64 = 0
    private let firstFrameWork = PlaybackFirstFrameWork()
    private var firstFrameClockSample: (revision: UInt64, origin: Double, last: Double)?
    /// Test observation of real clock samples, after the presentation decision.
    var firstFrameClockObserver: ((Double, Double) -> Void)?
    var firstFrameDisplayEnvironment = MPVDisplayEnvironment()
    var beforeFirstFrameWait: (@MainActor (MPVBackend, UInt64) async -> Void)?
    typealias PictureDelivery = @MainActor @Sendable () async -> Void
    var deliverFirstFrameSwap: @Sendable (@escaping PictureDelivery) -> Void = { delivery in Task { await delivery() } }
    var firstFrameLayerReady: @MainActor (AVPlayerLayer) -> Bool = { $0.isReadyForDisplay }
    var observeFirstFrameLayer: @MainActor (AVPlayerLayer, @escaping @Sendable () -> Void) -> NSKeyValueObservation = { layer, notify in
        layer.observe(\.isReadyForDisplay, options: [.initial, .new]) { _, _ in notify() }
    }
    var firstFrameDrawDeadlineArmed: Bool { firstFrameWork.deadline != nil }
    var firstFrameCoverIsVisible: Bool { container.coverIsVisible }
    /// Keep the coordinator and decoder machinery non-observable. Only the small set of
    /// tokens projected by the player indicators needs tracking.
    @MainActor @Observable fileprivate final class IndicatorTokens {
        var series: SeriesTrackContext?
        var followAfterPause: UInt64?
        var timeshift: UInt64?
        var returning: UInt64?
        var opening = false
    }
    private let indicatorTokens = IndicatorTokens()
    var seriesContext: SeriesTrackContext? {
        get { indicatorTokens.series }
        set { indicatorTokens.series = newValue }
    }
    /// Read-only: resolving a key or loading the database is the playback path's job.
    public var isSeriesTrackMemoryActive: Bool {
        guard let context = seriesContext, context.key != nil else { return false }
        return currentSeriesScope(context)
    }
    var seriesOpenHistoryRevision: UInt64 = 0
    var seriesGlobalAudioFence = MPVPropertyTransactionFence()
    var seriesManualKinds: Set<FlayerTrackKind> = []
    var seriesRegisteredKeys: [URL: SeriesTrackKey] = [:]
    var vodPlayer: VodPlaybackBackend?
    var vodHLSLease: VodHLSPlaybackLease?
    var onItemGenerationChanged: (@MainActor (_ reopeningSameFile: Bool) -> Void)?
    /// A committed new source; opening, failing or reopening an item is not a change.
    var onNewItemOpened: (@MainActor (URL) -> Void)?
    // The error card keeps the attempted source even when no item was ever opened.
    private var lastPublishedItemURL: URL?
    /// The most recent non-append open request, so a failed open can be retried
    /// even though model.media was already cleared.
    public private(set) var lastOpenRequest: FlayerOpenRequest?
    /// Tests only: runs once when a failed open starts cleaning up, before the engine is stopped,
    /// so a test can supersede the open at exactly that point.
    var willCleanUpFailedOpen: (@MainActor () -> Void)?
    /// Tests can deliver a native event between readiness and final acceptance.
    var willCommitOpen: (@MainActor () -> Void)?
    /// Durations only; never includes source URLs, credentials or subtitle text.
    public private(set) var lastOpenPhaseSeconds: [String: Double] = [:]
    public var commandHandler: ((FlayerCommandID) -> Bool)?
    var onArtworkPlaybackSourceChanged: (@MainActor (URL?) -> Void)?
    var onArtworkPlaybackOpened: (@MainActor (URL) -> Void)?
    var onArtworkPlaybackFrame: (@MainActor (URL, RGBFrame, Int) -> Void)?
    /// Extra lavfi fragments contributed by catalog features (3D output, image
    /// processing, audio effects). Keyed by an ordering label such as "50-image";
    /// composed after the base adjustment filters, never replacing them.
    public internal(set) var auxiliaryVideoFilters: [String: String] = [:]
    /// Called on natural end of a non-live item, before automatic advance.
    /// Argument: true when the queue has no further item. Return true to stop
    /// automatic advance (the handler performed its own end action).
    var onVodSubscriptionPlayback: (@MainActor (URL, Bool, Int?) -> Void)?
    public var onPlaybackFinished: (@MainActor (_ queueFinished: Bool) -> Bool)?
    /// The countdown shown before an automatic advance; the frontend observes it.
    public let autoAdvance = PlaybackAutoAdvance()
    /// How HDR is presented now (EDR or tone mapped, and why); the badge observes it.
    public let hdrPresentation = FlayerHDRPresentation()
    /// What the current open's automatic engine choice was based on; nil when the engine was explicit.
    private var automaticRouting: PlaybackRoutingInput?
    /// HDR signalling of what the active engine plays (mpv: video-params and track-list).
    private var sourceHDR = HDRMetadata()
    var readHDREligibility: @MainActor () -> Bool = { AVPlayer.eligibleForHDRPlayback }
    private var cachedHDREligibility: Bool?
    /// EDR transfer mpv's colour targets were last written for; nil while they hold the user's values.
    private var appliedEDRLayer: MPVLayerOutput?
    private var noticedGeneration: (adjustments: UInt64?, dolbyVision: UInt64?) = (nil, nil)
    private var browserCookieNoticeGeneration: UInt64?
    /// Tests only: runs before AVFoundation starts, so a test can make the system engine fail.
    var willStartAVFoundation: (@MainActor () throws -> Void)?
    /// Tests can inspect the inputs to either network engine or script a load failure.
    var willLoadNetworkMedia: (@MainActor (FlayerEngineKind, MediaSource) throws -> Void)?
    /// Tests only: runs after the last await preceding engine load and immediately before `reauthorizeForEngine`.
    var willHandOffToEngine: (@MainActor (FlayerEngineKind) -> Void)?
    /// Tests only: runs when the routing probe has returned, so a test can start a newer open at that point.
    var didProbeRouting: (@MainActor () async -> Void)?
    /// Tests only: an engine that can suspend at load and record subtitle attachment.
    var scriptedEngineOpen: (@MainActor (FlayerEngineKind, MediaSource) async throws -> Void)?
    /// Test-only switch: routes automatic selection to AVFoundation so tests can exercise the inner-catch fallback branch.
    var forceAutomaticAVFoundationForTesting = false
    var scriptedWebCandidateLoad: (@MainActor (LiveStreamCandidate) async throws -> Void)?
    var scriptedSubtitleAttach: (@MainActor (URL) throws -> Bool)?
    var willWaitToAttachTranscription: (@MainActor () -> Void)?
    /// What the AirPlay control offers for the current media, and whether AirPlay video is active.
    public let route = PlaybackRouteState()
    public internal(set) var auxiliaryAudioFilters: [String: String] = [:]
    /// The labelled instances beside the anonymous base graph (see `AudioFilterChain`).
    public internal(set) var audioChain = AudioFilterChain()
    /// The device and filter terms of `audio-delay` (`PlaybackAudioDelay.swift`) and the user's own part of it.
    var audioDelayTerms = AudioDelayTerms()
    var userAudioDelay = 0.0
    /// Set once the legacy 音量标准化 toggle has migrated into the audio-effect loudness choice: the base graph then never
    /// carries its own normaliser (one loudness owner).
    var legacyNormalizerSuppressed = false
    /// Every writer of the `af` property holds this from composing the value to writing it.
    let audioFilterGate = SerialGate()
    var audioChainEpoch: UInt64 = 0
    var scriptedAudioFilterWrite: (@MainActor (String) async throws -> Void)?
    /// 无缝播放 › 预读: the next local queue item waits in mpv's playlist so
    /// prefetch-playlist opens it before the current file ends. The coordinator
    /// still owns end-of-file: mpv never advances by itself, and open() adopts it.
    var preloadsNextItem = false {
        didSet {
            guard preloadsNextItem != oldValue else { return }
            // Follow queue edits only while preload is on; otherwise playlist changes cost nothing.
            if preloadsNextItem {
                preloadSubscription = playlist.objectWillChange
                    .sink { [weak self] _ in Task { @MainActor [weak self] in self?.refreshNativePreload() } }
            } else {
                preloadSubscription = nil
            }
            refreshNativePreload()
        }
    }
    private var preloadSubscription: AnyCancellable?
    private var preloadTask: Task<Void, Never>?
    /// True from the first preload request until a clear has completed; while it is false
    /// and preload is off, playlist changes cost nothing (no task, no native property reads).
    private var nativePreloadMayExist = false
    /// Native generation of the finished file left loaded while open() adopts the
    /// preloaded entry; every exit path stops exactly that file if the switch did not happen.
    private var preloadHandoff: UInt64?
    public var commandState: ((FlayerCommandID) -> FlayerCommandState?)?
    public private(set) var commandRuntime: CommandCatalogRuntime?
    private let container: CoordinatorVideoContainer
    private let continuation: AsyncStream<FlayerEvent>.Continuation
    private typealias PreparedOpen = (source: MediaSource, historyRevision: UInt64, promotion: VodLinePromotionAttempt?)
    private var openTask: Task<PreparedOpen, Error>? {
        didSet {
            let opening = openTask != nil
            if opening != (oldValue != nil) { indicatorTokens.opening = opening }
        }
    }
    var hasOpenInFlight: Bool { indicatorTokens.opening }
    private var openingPlaybackIntent: PlaybackOpenIntent?
    private var openingHasCurrentEngine = false
    public let holdPlayback = FlayerHoldPlaybackState()
    private var holdOperation: Task<Void, Never>?
    private var holdCleanup: Task<Void, Never>?
    private var activeHold: PlaybackHold?
    var hasPlaybackHold: Bool { holdPlayback.direction != nil || holdCleanup != nil }
    private var liveLoadInProgress = 0
    // A user pause follows the current broadcast on resume. A deliberate DVR seek is an
    // exception: continue at the selected point until the user explicitly rejoins live.
    private var followLiveAfterPause: UInt64? {
        get { indicatorTokens.followAfterPause }
        set { indicatorTokens.followAfterPause = newValue }
    }
    private var manualLiveTimeshift: UInt64? {
        get { indicatorTokens.timeshift }
        set { indicatorTokens.timeshift = newValue }
    }
    private var returningToLive: UInt64? {
        get { indicatorTokens.returning }
        set { indicatorTokens.returning = newValue }
    }

    public var isReturningToLive: Bool {
        isLiveTransport && returningToLive == generation
    }

    /// Use the actual seekable tail, never a file duration. Local buffer size can be
    /// smaller than the DVR window and is not a measure of distance to the live edge.
    public var isBehindLiveEdge: Bool {
        guard isLiveTransport, !isReturningToLive else { return false }
        if followLiveAfterPause == generation { return true }
        let window = model.seekableRange, position = model.position
        guard FlayerScrubPlanner.liveBufferLead(seekableRange: window, cacheSeconds: nil, position: position) != nil
        else { return manualLiveTimeshift == generation }
        return !FlayerScrubPlanner.reachedLiveEdge(seekableRange: window, cacheSeconds: nil, position: position)
    }
    private var lastSeekRefusal: (reason: FlayerSeekRefusal, generation: UInt64, time: TimeInterval)?
    var playbackClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// A projected "playing" phase can be just a seek mask. Only consecutive moving
    /// transport samples release an exhausted stall, never a seek target on its own.
    private(set) var playbackProgressRevision: UInt64 = 0
    private var playingSample: Double?
    private func projectPosition(_ position: Double, advancing: Bool) {
        if !advancing || !userWantsPlayback || hasOpenInFlight {
            playingSample = nil
        } else if position.isFinite, position != model.position {
            if let playingSample, position > playingSample { playbackProgressRevision &+= 1 }
            playingSample = position
        }
        if model.position != position { model.position = position }
    }
    /// AV hardware capability, independent of the clock and of completion delivery.
    var nativeReverseAvailable: (AVPlayerItem) -> Bool = { $0.canPlayFastReverse }
    private var eventTask: Task<Void, Never>?
    private var commandTasks: [UUID: Task<Void, Never>] = [:]
    private var cancellables = Set<AnyCancellable>()
    private var systemItemObservation: NSKeyValueObservation?
    private var presentationSizeObservation: NSKeyValueObservation?
    /// mpv's load that another stream replaces within the same open: its late snapshots say nothing about the picture any more.
    private var replacedNativeGeneration: UInt64?
    private var decodedOrientation: (open: UInt64, native: UInt64, portrait: Bool)?
    /// A property of the film, not of the picture shown. Reject old loads (even a reopen of the same URL).
    var sourceIsPortrait: Bool? {
        if model.engine == .avfoundation {
            // The system composition turns and crops *inside* the fixed presentation canvas (VideoEffectPipeline).
            guard item.stage != .resolving, originalSource?.isImage == false, avEngine.currentSource != nil,
                  let size = avEngine.player.currentItem?.presentationSize, size.width > 0, size.height > 0 else { return nil }
            return size.height > size.width
        }
        guard let value = decodedOrientation, value.open == generation, value.native == nativeGeneration,
              value.native != replacedNativeGeneration, model.engine == .mpv else { return nil }
        return value.portrait
    }
    private var mpvChapters = MPVModelChapterProjection()
    private var mpvSourceFrameRate = MPVSourceFrameRate()
    private var didReadChapters = false
    private var nativeGeneration: UInt64? {
        didSet { if nativeGeneration != oldValue { mpvChapters = .init(); mpvSourceFrameRate.reset() } }
    }
    private(set) var liveResolution: LiveRoomResolution?
    public let liveHTTPSession = LiveHTTPSession()
    public lazy var liveBrowserSessions = LiveBrowserSessionStore(httpSession: liveHTTPSession)
    /// Set before opening Douyin. The frontend owns layout; no host means an
    /// explicit dependency failure and no page or window is created.
    public weak var douyinDanmakuPresentationHost: (any DouyinWebDanmakuPresentationHost)?
    /// Tests replace it with one whose site adapters return local renditions.
    lazy var liveResolver = NativeLiveResolver(session: liveHTTPSession, cookieProvider: liveBrowserSessions)
    private var activeLiveCandidate: LiveStreamCandidate?
    /// Quality menu of the open non-live web video (YouTube, Bilibili VOD and other resolved pages).
    public let webQuality = PlaybackWebQuality()
    /// The quality last picked in that menu. Later web videos prefer it over the default; in memory only.
    /// Internal so tests can check that changing the default forgets it.
    var webQualityChoice: WebVideoQualityChoice?
    /// Bumped by every quality switch: a newer switch supersedes one in progress.
    private var webQualityRevision: UInt64 = 0
    /// What the switch in progress carries over, by open generation. A switch that supersedes it
    /// carries the same: the stream it would read from may already be half replaced.
    private var webQualityCarry: (generation: UInt64, state: WebQualityCarryOver)?
    /// A seek made during the switch in progress, by open generation; the new stream starts there.
    private var webQualityPendingSeek: (generation: UInt64, seconds: Double)?
    /// What a switch that failed together with its fallback carried, by open generation: mpv no longer
    /// holds that stream, so picking a quality again restores this instead of reading the failed player.
    private var webQualityLostCarry: (generation: UInt64, state: WebQualityCarryOver)?
    /// The quality the open of that generation started at. The menu is published when the open has
    /// finished: until then there is no stream a pick could replace.
    private var webQualityAtOpen: (generation: UInt64, choice: WebVideoQualityChoice)?
    /// The generation whose video still counts as ended after a quality switch: it had ended when the
    /// switch took over its stream and no Play or seek has moved it since. The new stream loads at its
    /// end, where the engine reports it paused (or playing), not ended.
    private var webQualityEndedAfterSwitch: UInt64?
    /// Whether mpv plays the stream the menus list during an mpv quality switch: the stream being replaced
    /// until the switch adopts the new one (`restoreWebCandidate`). Until then track choices are recorded
    /// for the switch to select; afterwards they go to mpv as well.
    private var webQualityTracksAdopted = false
    /// Tests only: runs when a quality switch has handed the new stream to the engine, before it is
    /// made ready and restored, so a test can supersede the switch at exactly that point.
    var webQualityWillRestore: (@MainActor () async -> Void)?
    /// Tests only: runs when a quality switch has its stream playing, before it records the new quality.
    var webQualityWillCommit: (@MainActor () async -> Void)?
    /// Tests only: runs when a quality switch on mpv has selected the tracks it carries in the new stream,
    /// before it adopts that stream (from then on the model lists the new stream).
    var webQualityWillAdopt: (@MainActor () async -> Void)?
    private var liveWatchdog: Task<Void, Never>?
    private var retryBudget = LiveRetryBudget()
    private var liveRecoveryEpisode: LiveRecoveryEpisode?
    private var lastLiveRecovery = -Double.infinity
    private var liveHealth = LiveWatchdogState()
    private var liveSwitchRevision: UInt64 = 0
    private var liveTimeOrigin = (wall: Date(), uptime: ProcessInfo.processInfo.systemUptime)
    private func liveElapsedDate() -> Date { liveTimeOrigin.wall.addingTimeInterval(playbackClock() - liveTimeOrigin.uptime) }
    private var danmakuStreamClaimed = false
    private var livePolicy: FlayerLiveQualityPolicy = .best
    private(set) var userWantsPlayback = false {
        didSet {
            openingPlaybackIntent?.update(userWantsPlayback)
            if webQuality.playsAfterSwitch != userWantsPlayback { webQuality.playsAfterSwitch = userWantsPlayback }
            if model.engine == .mpv, !isLiveTransport, !firstFramePresented {
                bufferStatus.setOpeningReadPaused(generation: generation, paused: !userWantsPlayback)
            }
        }
    }
    private var danmakuConnector: (any LiveDanmakuConnector)?
    private var preferredLiveVariant: String?
    var lastResumeSave = Date.distantPast
    private(set) var resumedGeneration: UInt64?
    private(set) var resumeHistoryRevision: UInt64?
    private var endedGeneration: UInt64?
    // Consuming an undo dismisses the notice synchronously, but native EOF
    // notifications can still be in flight while the return seek is restoring.
    private struct VodUndoRestore {
        let id: UUID
        let target: Double
        var timeout: PictureEffectTimer?
    }
    private var vodUndoRestore: VodUndoRestore?
    private let artworkCapture = PlaybackArtworkCapture()
    private var liveHistoryPicture: LiveHistoryPicture?
    // The current visit's durable receipt survives a terminal engine event until close/next open.
    private var liveHistoryPrivacyVisit: LiveHistoryPicture?
    private var liveHistoryPrivacyEpoch: UInt64 = 0
    var liveLastFrame: @MainActor (MPVBackend, UInt64) async -> RGBFrame? = { core, native in
        await core.artworkFrame(expectedGeneration: native, minimumPosition: 0)
    }
    let liveRoomStreamer = LiveRoomStreamer()
    var liveCoverFetch: LiveRoomPicture.Fetch = LiveRoomPicture.fetch
    var livePictureEncode: LiveRoomPicture.Encode = LiveRoomPicture.encodeFrame
    var liveFrameDeadline: LiveLeavingFrame.Deadline = { try await Task.sleep(for: .milliseconds(150)) }
    private(set) var lastLivePictureTask: Task<Void, Never>?
    /// Observes an accepted frame after its durable-write task has been queued; does not await that task.
    var acceptedLiveEarlyFrame: (@MainActor (URL) -> Void)?
    private var artworkPlaybackSource: URL?
    private var artworkCaptureDisabledGeneration: UInt64?
    private var virtualSources: [URL: MediaSource] = [:]
    private var creatorMediaHandle: URL?
    /// Subtitles that come with every open of a registered virtual source (media server stream), loaded unselected.
    private var virtualSubtitles: [URL: (urls: [URL], languages: [URL: String])] = [:]
    /// Launch titles and request headers per URL (see `PlaybackSourceOverride`); in memory only.
    private var sourceOverrides: [URL: PlaybackSourceOverride] = [:]
    private var titleOverride: String?
    private var subtitleSelectionRevision: UInt64 = 0
    private var openingSubtitleSelection: (revision: UInt64, fence: MPVPropertyTransactionFence)?
    private var manuallyAttachedSubtitleFiles: [URL: Int] = [:]
    /// Subtitles that travel with the open of this generation (drag and drop, command line, engine switch).
    private var pendingExternalSubtitles: (token: UInt64, urls: [URL], select: Bool, languages: [URL: String])?
    /// Subtitles held back while the system engine plays (Dolby Vision); a switch to mpv in this generation loads them.
    private var transcriptionFiles: [TranscriptionScratchFiles] = []
    private var discoveredSubtitlesTask: Task<Void, Never>?
    /// The persistent transcript cache the transcription paths read and publish to; tests give it their own folder.
    var transcriptCache: FlayerTranscriptCache = .shared
    private var externalSubtitlePaths: [FlayerTrackID: URL] = [:]
    private var generatedTranslations: [URL: AISubtitleTrackResult] = [:]
    private var previousAIPrimary: (playback: UInt64, native: UInt64, selections: [URL: Int])?
    /// The generation for which the "transcript is held for mpv" notice was shown (once per opened item).
    private var heldTranscriptNoticeGeneration: UInt64?
    private var subtitlesAwaitingMPV: (generation: UInt64, urls: [URL])?
    /// Subtitles that came with the last batch of files, by media file (see `setBatchSubtitles`).
    private var batchSubtitles: [String: [URL]] = [:]
    /// True until the current subtitle style has been written to the mpv core (a new core, or a change made without one).
    private var subtitleStyleStale = true
    /// The style write in flight; the next one waits for it, so the newest style is written last.
    private var subtitleStyleWrite: Task<Void, Error>?
    /// The command-defaults store when none was passed and history is not persisted: in memory, never a preferences domain.
    var commandDefaultsFallback: UserDefaults?
    private var bookIDs: [UUID: Int64] = [:]
    private var videoAdjustments = FlayerVideoAdjustments()
    private var audioSettings = FlayerAudioSettings()
    private var appliedVideoAdjustments = FlayerVideoAdjustments()
    private var appliedAudioSettings = FlayerAudioSettings()
    /// What the current mpv core was last given. A new core starts at the defaults; a core that was idle while the
    /// system engine played (or that did not exist yet when the stored settings were pushed) is brought up to date
    /// by `syncAudioSettings(to:)` before the next file loads.
    private var coreAudioSettings = FlayerAudioSettings()
    private var legacyVideoRevision: UInt64 = 0
    private var legacyAudioRevision: UInt64 = 0
    private var legacyVideoFence: MPVPropertyTransactionFence?
    private var legacyAudioFence: MPVPropertyTransactionFence?
    private let legacyPropertyNamespace = UUID().uuidString
    private let videoFilterGate = SerialGate()
    private var auxiliaryVideoRevision: UInt64 = 0
    private var auxiliaryOpeningFence = MPVPropertyTransactionFence()
    private var legacyVideoPending = false
    private var legacyAudioPending = false
    private var pendingLegacyDeinterlaceIntent: Bool?
    var hasPendingLegacyAdjustments: Bool { legacyVideoPending || legacyAudioPending }
    public var currentVideoAdjustments: FlayerVideoAdjustments { videoAdjustments }
    public var currentAudioSettings: FlayerAudioSettings { audioSettings }
    private let effects = VideoEffectPipeline()
    private let audioProcessor = AudioProcessor()
    public lazy var captureService = PlaybackCaptureController(owner: self)
    public lazy var navigation = PlaybackNavigationController(owner: self)
    public lazy var timeline = PlaybackTimelineController(owner: self)
    public lazy var subtitleEditing = PlaybackSubtitleEditingController(owner: self)
    public lazy var playbackRanges = PlaybackRangeController(owner: self, storageURL: configuration.persistHistory ? configuration.playbackRangeStorageURL : nil)
    public lazy var advancedMedia = PlaybackAdvancedMedia(controller: self)
    private let liveStartupPolicy = MPVLiveStartupPolicy()
    var thumbnails = PlaybackThumbnailService()
    /// The persistent byte cache for remote files. nil (tests, the renderer) plays every source directly;
    /// the application's preferences store sets the shared cache.
    var remoteCache: RemoteMediaCache?
    /// How the cache learns a direct file's length and validator; tests point it at their loopback server.
    var remoteCacheProbeTransport = RemoteCacheHTTPTransport.live()
    /// Deadline for a drive file's Depth-0 PROPFIND version check (15 s; web and direct-URL probes keep 5 s).
    var driveVersionDeadline: Duration = RemoteCacheRouting.driveVersionDeadline
    /// Deadline for web rendition and direct-URL metadata probes (5 s).
    var remoteCacheMetadataDeadline: Duration = RemoteCacheRouting.metadataDeadline
    /// Stall age asked of the cache when the AVFoundation engine failed with a timeout. Its open gives up
    /// after about 20 s, before the fetcher's 30 s `playerStallAge` (libmpv keeps that default).
    nonisolated static let avFoundationStallAge: TimeInterval = 15
    var avFoundationStallAgeForOpen: TimeInterval = PlaybackCoordinator.avFoundationStallAge
    /// Cache state of the current item (fraction and byte ranges on disk) for the interface.
    let remoteCacheStatus = RemoteCacheItemStatus()
    /// Non-contract buffer telemetry (forward bytes, read speed, bitrate estimate) and buffer-ahead state.
    public let bufferStatus = PlaybackBufferState()
    /// Active byte-cache fetcher for the current generation, used to update its read-ahead horizon.
    weak var remoteCacheFetcher: RemoteRangeFetcher?
    var remoteCacheFetcherGeneration: UInt64?
    var lastAppliedReadAhead: RemotePlaybackReadAhead?
    var bufferAheadTask: Task<Bool, Never>?
    var bufferAheadRequestID: UUID?
    // Actor messages sent by independent Tasks have no arrival-order guarantee.
    var remoteReadAheadControlTask: Task<Void, Never>?
    /// Whether playback was running when "buffer ahead, then play" paused it: 取消 and a seek during the wait give it back.
    var bufferAheadResumesPlayback = false
    /// False while history recording is off: the byte cache then writes nothing and keeps no read-ahead horizon.
    var remoteCacheHistoryRecording = true
    var bufferAheadRestore: (waitID: UUID, fetcher: RemoteRangeFetcher, previous: RemotePlaybackReadAhead?)?
    /// When mpv's forward budget was last read for the buffer state: once per item, and again at the start of every stall (the budget is
    /// refined once the file is loaded).
    var forwardBudgetProbe: (generation: UInt64, buffering: Bool)?
    /// The current item's registrations with the cache (PlaybackCoordinator+RemoteCache.swift).
    var remoteCacheRoute: RemoteCacheRoute?
    var remoteCacheProgressTask: Task<Void, Never>?
    /// All in-flight releases of cache registrations, removed when each finishes; shutdown and tests await them.
    var pendingRemoteCacheReleases: [UUID: Task<Void, Never>] = [:]
    /// The latest release of registrations (kept in sync with pendingRemoteCacheReleases).
    var remoteCacheRelease: Task<Void, Never>?
    /// Serializes configure / history-switch / clear calls to the cache actor so rapid changes apply in order.
    var remoteCacheControlTask: Task<Void, Never>?
    // Standalone players accept commands; a session supplies its live transition state.
    var allowsSystemPlaybackCommand: @MainActor () -> Bool = { true }
    private var nowPlaying: (any PlaybackNowPlayingRegistration)?
    private let makeNowPlaying: @MainActor (PlaybackCoordinator) -> any PlaybackNowPlayingRegistration
    private var hasShutDown = false
    /// An open may revive a dormant player, never one whose shutdowns are still draining.
    private var shutdownsInFlight = 0
    private func reconcileNowPlaying() {
        if !hasShutDown && configuration.persistHistory && configuration.audioEnabled {
            if nowPlaying == nil { nowPlaying = makeNowPlaying(self) }
        } else {
            nowPlaying?.stop(); nowPlaying = nil
        }
    }
    private lazy var pictureInPicture = PlaybackPictureInPictureBridge(owner: self)
    private var subtitleExporter: EmbeddedSubtitleExporter?
    private var activeTranslationService: FlayerTranslationController?
    public var translationService: FlayerTranslationController {
        if let activeTranslationService { return activeTranslationService }
        let service = FlayerTranslationController(model: model,
            configuration: .init(cacheDirectory: library.subtitleCaches.translations),
            exportTrack: { [weak self] track in
                guard let self else { throw CancellationError() }
                return try await self.exportSubtitleTrack(track)
            },
            loadOutput: { [weak self] url in
                guard let self else { throw CancellationError() }
                if !(try await self.loadTranscriptionSubtitle(url, for: self.generation)) {
                    throw FlayerError(category: .unsupportedFormat, message: FL("系统内核不显示外挂字幕；改用 mpv 内核即可加载"))
                }
            },
            playbackItem: item)
        service.retainStagedSources = { [weak self] in self?.transcriptionFiles ?? [] }
        service.recordOutput = { [weak self] url, source, language, engine, ownerGeneration, stagingFolder in
            guard let self else { throw CancellationError() }
            let record = try self.transcriptCache.recordTranslation(at: url, source: source, language: language, engine: engine,
                                                                    stagingFolder: stagingFolder)
            if self.generation == ownerGeneration,
               self.transcriptCache.result(at: url, stagingFolders: self.transcriptionFiles.map(\.folder)) == nil {
                self.generatedTranslations[url.resolvingSymlinksInPath()] = .init(record: record, fileName: url.lastPathComponent,
                                                                                  fromCache: false, canDelete: false)
            }
        }
        activeTranslationService = service
        return service
    }

    public convenience init(configuration: PlaybackCoordinatorConfiguration = .init(),
                avEngine: PlaybackEngine? = nil, playlist: PlaylistStore? = nil, library: MediaLibrary? = nil,
                commandDefaults: UserDefaults? = nil) {
        self.init(configuration: configuration, avEngine: avEngine, playlist: playlist, library: library,
                  commandDefaults: commandDefaults, installsCommandRuntime: true)
    }

    init(configuration: PlaybackCoordinatorConfiguration, avEngine: PlaybackEngine? = nil,
         playlist: PlaylistStore?, library: MediaLibrary?, commandDefaults: UserDefaults? = nil,
         installsCommandRuntime: Bool,
         makeNowPlaying: @escaping @MainActor (PlaybackCoordinator) -> any PlaybackNowPlayingRegistration = { PlaybackNowPlayingController(controller: $0) }) {
        self.makeNowPlaying = makeNowPlaying
        self.configuration = configuration
        self.avEngine = avEngine ?? PlaybackEngine()
        self.playlist = playlist ?? PlaylistStore(persistHistory: configuration.persistHistory)
        self.playlist.persistHistory = configuration.persistHistory
        self.library = library ?? MediaLibrary()
        let stream = AsyncStream<FlayerEvent>.makeStream(bufferingPolicy: .bufferingNewest(64))
        self.events = stream.stream; self.continuation = stream.continuation
        self.container = CoordinatorVideoContainer(player: self.avEngine.player)
        self.videoView = container
        self.container.onDisplayChange = { [weak self] invalidatesEligibility in
            guard let self else { return }
            if invalidatesEligibility { self.cachedHDREligibility = nil }
            self.refreshHDRPresentation()
        }
        self.avEngine.configureFFmpeg(enabled: false, path: "")
        self.audioProcessor.attach(to: self.avEngine.player)
        bindAVFoundation()
        // The coordinator owns playlist repeat/advance for both engines.
        self.avEngine.repeatMode = .none
        self.avEngine.onEnded = { [weak self] in self?.applyAVFoundation(); self?.handlePlaybackEnded() }
        self.playlist.onRequestPlay = { [weak self] source in self?.requestOpen(.init(source: .url(source.url))) }
        reconcileNowPlaying()
        if installsCommandRuntime, let catalog = try? CommandCatalog() {
            let resolvedCommandDefaults: UserDefaults
            if let commandDefaults { resolvedCommandDefaults = commandDefaults }
            else if configuration.persistHistory { resolvedCommandDefaults = .standard }
            else {
                let transient = FlayerInMemoryDefaults()
                commandDefaultsFallback = transient
                resolvedCommandDefaults = transient
            }
            let runtime = CommandCatalogRuntime(controller: self, catalog: catalog,
                readVideoAdjustments: { [weak self] in self?.currentVideoAdjustments ?? .init() },
                readAudioSettings: { [weak self] in self?.currentAudioSettings ?? .init() })
            runtime.rangeServices = playbackRanges
            runtime.captureServices = captureService
            runtime.navigationServices = navigation
            runtime.timelineServices = timeline
            runtime.subtitleEditingServices = subtitleEditing
            runtime.advancedMediaServices = advancedMedia
            runtime.playlistServices = .init(playlist: self.playlist, library: self.library, currentSource: { [weak self] in self?.originalSource })
            runtime.mediaIdentity = { [weak self] in String(self?.generation ?? 0) }
            runtime.subtitleSelectionIdentity = { [weak self] in String(self?.subtitleSelectionRevision ?? 0) }
            runtime.mpvServices = CommandMPVServices(coordinator: self)
            runtime.videoService = FlayerVideoCommandService(coordinator: self, defaults: resolvedCommandDefaults)
            runtime.mediaService = FlayerMediaCommandService(coordinator: self, defaults: resolvedCommandDefaults)
            runtime.systemService = FlayerSystemCommandService(coordinator: self, defaults: resolvedCommandDefaults)
            runtime.messageHandler = { [weak self] in self?.emit(.message($0, symbol: nil)) }
            runtime.secondarySubtitleLoader = { [weak self] url in
                guard let self else { throw FlayerError(category: .unsupportedFormat, message: FL("次字幕需要 mpv 内核")) }
                self.noteSubtitleSelection()
                // As addExternalTrack: the subtitle goes to the stream a quality switch leaves playing.
                try await self.waitForWebQualitySwitch()
                guard self.model.engine == .mpv, let core = self.mpv else { throw FlayerError(category: .unsupportedFormat, message: FL("次字幕需要 mpv 内核")) }
                try await self.loadManualSubtitle(url, on: core, secondary: true)
            }
            commandRuntime = runtime
            commandHandler = { runtime.perform($0) }; commandState = { runtime.state(of: $0) }
            runtime.errorHandler = { [weak self] in self?.emit(.error($0)) }
        }
    }

    public convenience init(app: AppState, configuration: PlaybackCoordinatorConfiguration = .init()) {
        self.init(configuration: configuration, avEngine: app.playback, playlist: app.playlist, library: app.library)
        // The coordinator records history for both engines (configuration.persistHistory); AppState's
        // own bookkeeping on the shared system engine stands down.
        app.recordsPlaybackHistory = false
    }

    deinit {
        // firstFrameWork's own deinit retires its waiter, timer, renderer observation and KVO.
        openTask?.cancel(); discoveredSubtitlesTask?.cancel(); eventTask?.cancel(); liveWatchdog?.cancel(); continuation.finish()
        holdOperation?.cancel(); bufferAheadTask?.cancel()
    }

    // Logical source and physical backing are separate. Only a store-issued verified lease may
    // populate this slot; no API accepts an arbitrary replacement URL for another library row.
    private(set) var offlineSelection: OfflinePlaybackSelection?

    /// A genuine title fallback to the same logical URL must not retry the failed offline copy.
    func discardFailedTitleCopy(for url: URL) {
        if item.stage == .failed, offlineSelection?.original == url { offlineSelection = nil }
    }
    private var offlineOwner: PlaybackGenerationLease<OfflinePlaybackBacking>?
    private var offlineBacking: OfflinePlaybackBacking? { offlineOwner?.resource(for: generation) }

    /// Detach synchronously, before suspending to stop the engine or release its backing.
    private func takeOfflineOwner() -> PlaybackGenerationLease<OfflinePlaybackBacking>? {
        defer { offlineOwner = nil }
        return offlineOwner
    }
    private var offlineRetirement: Task<Void, Never>?

    public func openOfflineEpisode(_ identity: OfflineEpisodeIdentity, using store: OfflineEpisodeService,
                                   autoplay: Bool = true, startTime: Double? = nil,
                                   enginePreference: FlayerEngineKind? = nil) async throws {
        let selection = try OfflinePlaybackSelection(identity, in: library, store: store)
        try await open(.init(source: .url(selection.original), autoplay: autoplay, startTime: startTime,
                             enginePreference: enginePreference), airPlayHandoff: false, offline: selection)
    }

    public func open(_ request: FlayerOpenRequest) async throws {
        try await open(request, airPlayHandoff: false)
    }

    private func open(_ request: FlayerOpenRequest, airPlayHandoff: Bool, expectedGeneration: UInt64? = nil,
                      subtitles: [URL] = [], selecting: Bool = true, languages: [URL: String] = [:],
                      offline explicitOffline: OfflinePlaybackSelection? = nil) async throws {
        try Task.checkCancellation()
        if let expectedGeneration { try check(expectedGeneration) }
        guard shutdownsInFlight == 0 else { throw CancellationError() }
        if request.appendToPlaylist {
            let appended = try await sources(for: request.source, expandSimilar: false).compactMap(persistableSource)
            try Task.checkCancellation()
            if let expectedGeneration { try check(expectedGeneration) }
            guard shutdownsInFlight == 0 else { throw CancellationError() }
            playlist.add(contentsOf: appended)
            return
        }
        if let handle = creatorMediaHandle {
            if Self.reopens(request.source, current: handle) || Self.reopens(request.source, current: virtualSources[handle]?.url) {
                guard !mpvDiagnosticLogIsOn() else { throw CreatorFeedError.privateDiagnostics }
            } else {
                virtualSources.removeValue(forKey:handle); creatorMediaHandle = nil
            }
        }
        if hasShutDown { hasShutDown = false; reconcileNowPlaying() }
        let previousHold = finishHoldPlayback(resume: false, commitRewind: false)
        discoveredSubtitlesTask?.cancel(); discoveredSubtitlesTask = nil
        lastOpenRequest = request
        autoAdvance.cancel()
        timeline.willOpen(request.source)
        saveResume(force: true)
        let offline = explicitOffline ?? offlineSelection.flatMap { Self.reopens(request.source, current: $0.original) ? $0 : nil }
        offlineSelection = offline
        cancelPendingCommands(); advancedMedia.cancel(); liveStartupPolicy.cancel(); subtitleEditing.cancel()
        openTask?.cancel()
        liveRoomStreamer.cancel()
        finishLiveHistoryPicture()
        liveHistoryPrivacyVisit = nil
        resetFirstFrame()
        artworkCapture.reset()
        generation &+= 1
        pictureInPicture.stop()
        let token = generation
        // Install the carry atomically with THIS open's generation, never in a slot
        // for the next open that a different request could consume while suspended.
        pendingExternalSubtitles = subtitles.isEmpty ? nil : (token, subtitles, selecting, languages)
        defer { if pendingExternalSubtitles?.token == token { pendingExternalSubtitles = nil } }
        item.begin(generation: token)
        let previousSourceURL = originalSource?.url
        let pending = subtitles
        // An engine switch can explicitly bring a staged subtitle into the next open.
        let retiringFiles = resetItemState(carrying: pending, reopeningSameFile: Self.reopens(request.source, current: previousSourceURL))
        defer { withExtendedLifetime(retiringFiles) {} }
        openingSubtitleSelection = (subtitleSelectionRevision, MPVPropertyTransactionFence())
        openingPlaybackIntent = PlaybackOpenIntent(autoplay: request.autoplay)
        openingHasCurrentEngine = false
        userWantsPlayback = request.autoplay
        let operation = Task { [weak self] in
            guard let self else { throw CancellationError() }
            await self.thumbnails.cancelRequests(olderThan: token)
            await previousHold?.value
            return try await self.performOpen(request, token: token, airPlayHandoff: airPlayHandoff, offline: offline)
        }
        openTask = operation
        do {
            let prepared = try await withTaskCancellationHandler(operation: { try await operation.value }, onCancel: { operation.cancel() })
            try check(token)
            await finishOpeningPlaybackIntent()
            try check(token)
            if model.engine == .mpv, let core = mpv, let native = nativeGeneration {
                let snapshot = await core.playbackSnapshot()
                try check(token)
                if native == nativeGeneration, snapshot.generation == native, snapshot.state == .failed {
                    throw FlayerError(category: .decoderFailure, message: FL("媒体播放失败"), recoveries: [.retry, .switchEngine(.avfoundation)])
                }
            }
            willCommitOpen?()
            try check(token)
            if case .failed(let failure) = model.phase { throw failure }
            // The AV notification is projected on a later run loop. Consult the current engine
            // as well. A normal end, including one during the final hop, is still a valid open.
            if model.engine == .avfoundation, avEngine.currentSource != nil {
                if case .failed = avEngine.state { throw Self.avPlaybackFailure }
                if avEngine.player.currentItem?.status == .failed { throw Self.avPlaybackFailure }
            }
            openTask = nil
            commitOpen(prepared, request: request, token: token)
            if item.stage == .ready, let url = originalSource?.url, url != lastPublishedItemURL {
                lastPublishedItemURL = url
                onNewItemOpened?(url)
            }
            if let opened = webQualityAtOpen, opened.generation == token, let resolution = liveResolution {
                webQuality.publish(resolution, choice: opened.choice, playing: activeLiveCandidate, options: liveRankingOptions)
            }
            webQualityAtOpen = nil
            refreshNativePreload()
            refreshHDRPresentation()
            if offline == nil { scheduleDiscoveredSubtitles(token: token) }
            announceBrowserCookieReadFailure(liveResolution?.browserCookieReadFailure, token: token)
            if model.phase == .ended { handlePlaybackEnded() }
            else { reopenCachedAVFoundationForAirPlay() }
        } catch {
            // Superseded by a newer open or a close (also while the engine stops below): the
            // failure no longer describes what is playing, so callers see a cancellation.
            guard generation == token else { throw CancellationError() }
            liveRoomStreamer.cancel()
            resetFirstFrame()
            pictureInPicture.stop()
            if let hook = willCleanUpFailedOpen { willCleanUpFailedOpen = nil; hook() }
            artworkCapture.reset()
            openTask = nil
            await finishOpeningPlaybackIntent()
            // A newer open that started during the hop must not have its engine unloaded.
            guard generation == token else { throw CancellationError() }
            avEngine.unload()
            if let core = mpv, let nativeGeneration { _ = await core.stopIfGeneration(nativeGeneration) }
            else if let core = mpv, let preloadHandoff { _ = await core.stopIfGeneration(preloadHandoff) }
            guard generation == token else { throw CancellationError() }
            preloadHandoff = nil
            setArtworkPlaybackSource(nil)
            resetWebQuality()
            dropRemoteCacheRoute()
            bufferStatus.reset() // a failed first load may have had no native callback to retire its meter
            let retiring = takeOfflineOwner()
            if let retiring { await retiring.invalidate(); guard generation == token else { throw CancellationError() } }
            let failure = Self.openFailure(mapError(error), request: request)
            // The source stays: the error card's engine switch reopens it. The item stage (.failed) gates everything else.
            liveResolution = nil; nativeGeneration = nil
            firstFrame.setDisplaySize(nil)
            if failure.category == .cancelled { item.clear(generation: token); model.phase = .idle }
            else { item.setStage(.failed); model.phase = .failed(failure); emit(.error(failure)) }
            throw mapError(error)
        }
    }

    private func performOpen(_ request: FlayerOpenRequest, token: UInt64, airPlayHandoff: Bool,
                             offline: OfflinePlaybackSelection?) async throws -> PreparedOpen {
        let historyRevision = library.historyRevision
        var phases: [String: Double] = [:]
        var previous = ProcessInfo.processInfo.systemUptime
        func mark(_ phase: String) {
            let now = ProcessInfo.processInfo.systemUptime
            phases[phase] = now - previous; previous = now
        }
        defer { if generation == token { lastOpenPhaseSeconds = phases } }
        try check(token)
        await captureService.playbackWillChange()
        try check(token)
        liveWatchdog?.cancel(); liveWatchdog = nil; activeLiveCandidate = nil; retryBudget.reset(); liveRecoveryEpisode = nil
        liveSwitchRevision &+= 1; preferredLiveVariant = nil
        liveTimeOrigin = (Date(), playbackClock())
        lastLiveRecovery = -.infinity; danmakuStreamClaimed = false
        let previousDanmaku = danmakuConnector
        danmakuConnector = nil
        if let previousDanmaku { await previousDanmaku.close() }
        try check(token)
        livePolicy = request.livePolicy
        route.willOpen()
        avEngine.unload()
        // An automatic advance onto the preloaded file keeps mpv's queue intact; load() switches to it.
        var adoptsPreload = false
        if offline == nil, offlineOwner == nil, case .url(let next) = request.source, virtualSources[next] == nil, nativeGeneration != nil,
           (request.enginePreference ?? configuration.defaultEngine) == .mpv, let core = mpv {
            adoptsPreload = await core.isPreloaded(next)
        }
        preloadHandoff = adoptsPreload ? nativeGeneration : nil
        if let core = mpv, !adoptsPreload { try await core.stop() }
        try check(token)
        // Previous engines have released the file, including on same-item engine switches.
        if let retiring = takeOfflineOwner() { await retiring.invalidate(); try check(token) }
        setArtworkPlaybackSource(nil)
        nativeGeneration = nil; originalSource = nil; liveResolution = nil; resetWebQuality()
        dropRemoteCacheRoute()
        titleOverride = nil
        model.phase = .opening(.probingMedia)
        model.media = nil; model.live = nil; model.position = 0; model.duration = nil
        model.seekableRange = nil; model.bufferedRanges = []; model.capabilities = .init()
        model.tracks = []; model.selectedTracks = [:]; model.secondarySubtitle = nil
        model.bookmarks = []; model.chapters = []; didReadChapters = false; model.abLoop = .init(); model.stats = nil
        var sources: [MediaSource]
        if let offline {
            let backing = try await offline.acquire(in: library)
            let owner = PlaybackGenerationLease(generation: token, resource: backing) { await $0.release() }
            do { try check(token); sources = [try offline.logicalSource(in: library, drives: drives)] }
            catch { await owner.invalidate(); throw error }
            offlineOwner = owner
        } else {
            sources = try await self.sources(for: request.source)
            try check(token)
        }
        mark("prepare")
        // A single opened file stays the one that plays even when its siblings join the playlist.
        var requested: URL?
        if case .files(let urls) = request.source, urls.count == 1 { requested = urls[0] }
        guard var source = requested.flatMap({ url in sources.first { $0.url.standardizedFileURL == url.standardizedFileURL } }) ?? sources.first else {
            throw FlayerError(category: .fileNotFound, message: FL("没有找到可播放的媒体"))
        }
        // A platform's short link (b23.tv, v.douyin.com) is resolved once, before anything is queued or remembered,
        // so the queue and the history hold the page it leads to.
        if offline == nil, !source.url.isFileURL, source.kind != .virtual, case .shortLink = LinkClassifier.classify(source.url) {
            let page = try await liveResolver.expandShortLink(source.url)
            try check(token)
            source.url = page
            sources = [source]
        }
        if offline == nil, source.driveID != nil, !source.url.isFileURL, source.kind != .virtual, !drives.owns(source.url) {
            throw FlayerError(category: .fileNotFound, message: FL("这个网盘已不再配置，请重新添加后再试"))
        }
        guard !source.url.isFileURL || FileManager.default.fileExists(atPath: source.url.path) else {
            throw FlayerError(category: .fileNotFound, message: FL("媒体文件不存在"), recoveries: [.retry])
        }
        // A verified known library row may represent a direct-file origin that is not a
        // generic persistable playlist URL. Keep its original identity in the in-memory queue.
        let persistable = offline != nil ? sources.compactMap { MediaPersistence.resumeSource($0) } : sources.compactMap(persistableSource)
        originalSource = source
        if !source.isImage { setArtworkPlaybackSource(persistableSource(source)?.url) }
        titleOverride = offline == nil ? (source.kind == .virtual ? nil : sourceOverrides[Self.overrideKey(source.url)]?.title) : source.displayTitle
        if persistable.count > 1 { playlist.load(sources: persistable) }
        else { playlist.add(contentsOf: persistable.filter { source in !playlist.items.contains { $0.url == source.url } }) }
        if let current = persistable.first(where: { $0.url == source.url }) ?? persistable.first { playlist.setCurrent(current) }
        if source.isImage {
            publishKnownItem(source)
            guard let image = NSImage(contentsOf: source.url) else { throw FlayerError(category: .unsupportedFormat, message: FL("无法读取图片")) }
            container.showImage(image)
            firstFrame.mark(token)
            firstFrame.setDisplaySize(image.size)
            model.media = .init(title: source.displayTitle, sourceURL: source.url, isStillImage: true,
                                engine: .avfoundation, renderer: "CALayer")
            model.engine = .avfoundation; model.phase = .paused; model.capabilities = .init()
            item.setStage(.ready)
            return (source, historyRevision, nil)
        }
        var playable = offlineBacking.map { MediaSource(url: $0.lease.mediaURL, kind: .file, title: source.displayTitle) } ?? source
        let linePromotion = offline == nil ? vodPlayer?.promotionStore?.beginLinePromotion(for: source.url) : nil
        var webCacheHit = false
        var webOptions: LiveRankingOptions?
        var webCacheRevision: UInt64?
        func useWebResolution(_ incoming: LiveRoomResolution) {
            let result = liveRoomStreamer.applying(to: incoming)
            var selected = result.selected
            webQualityAtOpen = nil
            if result.room.isLive != true {
                let choice = webQualityChoice ?? configuration.webVideoQuality
                selected = WebVideoQualityCatalog.candidate(for: choice, in: result, options: liveRankingOptions)
                webQualityAtOpen = (token, choice)
            }
            liveResolution = result; activeLiveCandidate = selected
            playable = Self.webPlayable(selected, of: result)
            model.live = result.room.isLive == true ? result.toFlayerState(hasDouyinPresentationHost: douyinDanmakuPresentationHost != nil) : nil
            if result.room.isLive == true { danmakuConnector = makeLiveDanmakuConnector(for: result.room) }
        }
        if offline == nil, !source.url.isFileURL, source.kind != .virtual, !drives.owns(source.url), NativeLiveResolver.shouldResolveWebpage(source.url) {
            openingAddressKind = LinkClassifier.classify(source.url)
            model.phase = .opening(.detectingPlatform)
            model.phase = .opening(.resolvingRoom)
            let options = liveRankingOptions
            webOptions = options
            let result: LiveRoomResolution
            // A web video lists every rendition for its quality menu; the live policy caps live rooms only.
            let cache = library.webResolutionCache
            webCacheRevision = cache.revision
            var cached: LiveRoomResolution?
            if cache.lookup(page: source.url, options: options, allowDisk: configuration.persistHistory) != nil,
               await liveResolver.mayReuseWebResolution(for: source.url, options: options) {
                try check(token)
                // Revalidate after the cookie-store await, but don't reread disk. The first lookup
                // already populated memory; eviction/removal/expiry must now be a miss.
                cached = cache.lookup(page: source.url, options: options, allowDisk: false)
            }
            try check(token)
            if let cached {
                result = cached; webCacheHit = true
            } else {
                do { result = try await liveResolver.resolve(url: source.url, policy: request.livePolicy, options: options, nonLivePolicy: .best) }
                catch where Self.isTransientLiveFailure(error) && ProcessInfo.processInfo.systemUptime - previous < 4 {
                    // Room APIs and CDNs occasionally drop a request; one quick retry avoids a user-visible failure.
                    try check(token)
                    try await Task.sleep(nanoseconds: 250_000_000)
                    try check(token)
                    result = try await liveResolver.resolve(url: source.url, policy: request.livePolicy, options: options, nonLivePolicy: .best)
                }
            }
            try check(token)
            useWebResolution(result)
            startLiveRoomStreamer(result.room, token: token)
            model.phase = .opening(.selectingVariant)
        }
        try check(token)
        publishKnownItem(source)
        mark("resolve")
        var attached = attachedSubtitles(for: source, token: token)
        if let caption = offlineBacking?.lease.subtitleURL, !attached.contains(caption) { attached.append(caption) }
        // Only libass renders styled subtitles, so subtitles that come with the open choose mpv
        // (Dolby Vision the system engine plays keeps it; selectEngine holds the subtitles then).
        var engine = try await selectEngine(for: playable, preference: request.enginePreference, attachedSubtitles: attached, token: token)
        try check(token)
        if airPlayHandoff { engine = .avfoundation }
        if engine == .avfoundation { adoptSystemWebRendition(token: token, playable: &playable) }
        // The system engine was asked for (an advance keeps an explicit choice): a switch to mpv brings them.
        if engine == .avfoundation, !attached.isEmpty, subtitlesAwaitingMPV?.generation != token {
            subtitlesAwaitingMPV = (token, attached)
            emit(.message(FL("系统内核不显示外挂字幕；改用 mpv 内核即可加载"), symbol: "captions.bubble"))
        }
        let routeFacts = airPlayFacts(for: playable, isLiveRoom: liveResolution != nil)
        // AirPlay video continues on the system engine where automatic routing would end it. The
        // choice stays automatic, so media the system engine cannot show still falls back to mpv.
        if engine == .mpv, attached.isEmpty, let input = automaticRouting,
           route.keepsAirPlay(request.source, facts: routeFacts, videoCodec: input.videoCodec, avPlayable: input.avPlayable) {
            engine = .avfoundation
        }
        if forceAutomaticAVFoundationForTesting, automaticRouting != nil {
            engine = .avfoundation
        }
        mark("selectEngine")
        model.phase = .opening(.startingPlayback)
        model.engine = engine
        if let notice = route.didSelect(engine: engine, facts: routeFacts) {
            emit(.message(notice, symbol: "airplayvideo"))
        }
        func startEngine(_ playable: MediaSource, resolved: MediaSource, driveID: String?, requiresRequestAuth: Bool,
                         prefetchedVersion: RemoteDriveVersion? = nil,
                         versionTask: Task<RemoteDriveVersion?, Never>? = nil,
                         skippedProbeBodyWait: Bool = false) async throws {
            let web = liveResolution?.room.isLive == false ? remoteCacheWebRendition(for: activeLiveCandidate, page: liveResolution?.room.pageURL ?? source.url) : nil
            // Defence in depth: makeRemoteCacheRoute also rejects AVFoundation when route.airPlayIntended is set.
            guard !airPlayHandoff,
                  let cacheRoute = await makeRemoteCacheRoute(stable: source, resolved: resolved,
                                                             driveID: driveID, requiresRequestAuth: requiresRequestAuth,
                                                             engine: engine, web: web,
                                                             token: token, mayFallbackToMPV: automaticRouting != nil,
                                                             prefetchedVersion: prefetchedVersion,
                                                             versionTask: versionTask) else {
                versionTask?.cancel()
                try check(token)
                if skippedProbeBodyWait {
                    try await confirmDriveBodyBeforeDirectOpen(playable: playable, resolved: resolved,
                                                               driveID: driveID, requiresRequestAuth: requiresRequestAuth, token: token)
                }
                try await startEngineDirectly(playable, resolved: resolved, driveID: driveID, requiresRequestAuth: requiresRequestAuth, cacheRoute: nil)
                return
            }
            do {
                try await startEngineDirectly(playable, resolved: cacheRoute.source, driveID: driveID, requiresRequestAuth: requiresRequestAuth, cacheRoute: cacheRoute)
                try check(token)
                adoptRemoteCacheRoute(cacheRoute)
            } catch {
                let bodyEndedEarly = await cacheRoute.bodyEndedEarly()
                let upstreamFailure = await cacheRoute.upstreamNetworkFailure()
                // The stall age depends on the engine that failed: an AVFoundation timeout is its own ~20 s
                // wait for the open, so it asks sooner than libmpv (whose 60 s network-timeout is past 30 s).
                let failedEngine = model.engine
                let avTimeout = failedEngine == .avfoundation && mapError(error).category == .timeout
                let stalledFirstByte = await cacheRoute.stalledAwaitingFirstByte(age: avTimeout ? avFoundationStallAgeForOpen : nil)
                releaseRemoteCacheRoute(cacheRoute)
                guard generation == token, !Task.isCancelled, !(error is CancellationError), mapError(error).category != .cancelled else { throw error }
                if upstreamFailure == .quarkFSReadRefused { throw QuarkFSBridge.deniedReadError }
                // An automatic AVFoundation fallback may already have confirmed a local refusal.
                if DriveFileBodyFailure.isBodyFailure(error) || QuarkFSBridge.isReadRefusal(error) { throw error }
                if bodyEndedEarly {
                    // Confirm once against the drive/delivery address so a single transient reset
                    // on the cache route recovers via the direct fallback instead of failing outright.
                    try await confirmDriveBodyIfEmpty(after: error, playable: playable, resolved: resolved,
                                                      driveID: driveID, requiresRequestAuth: requiresRequestAuth, token: token)
                }
                if upstreamFailure != nil || stalledFirstByte {
                    // M7 + combined item A: an upstream timeout, connection failure or silent first-byte stall
                    // on the cache route (mpv's 60 s network-timeout fires before the cache's 65 s idle
                    // timeout, so the cache has not recorded a failure yet) must not fall back to the direct
                    // route, which would wait on the same server a second time. The open ends after ONE wait.
                    let mapped = mapError(error)
                    // AVFoundation's own "waiting for the open timed out" says nothing about the server: when the
                    // cache saw only a silent body, the open ends with the server timeout text instead.
                    let silentBodyUnderAVTimeout = avTimeout && upstreamFailure == nil && stalledFirstByte
                    if !silentBodyUnderAVTimeout, mapped.category == .network || mapped.category == .timeout { throw mapped }
                    let timedOut = upstreamFailure == .timedOut || (upstreamFailure == nil && stalledFirstByte)
                    // The engine error's own detail (its redacted reason, shown under 复制详情) stays with the rebuilt error.
                    throw FlayerError(
                        category: timedOut ? .timeout : .network,
                        message: timedOut ? FL("连接服务器超时") : FL("无法连接到服务器"),
                        detail: mapped.detail,
                        recoveries: [.retry]
                    )
                }
                // A file that plays directly must never become unplayable because of the cache.
                try await resetFailedStart()
                try await startEngineDirectly(playable, resolved: resolved, driveID: driveID, requiresRequestAuth: requiresRequestAuth, cacheRoute: nil)
            }
        }
        func startEngineDirectly(_ playable: MediaSource, resolved: MediaSource, driveID: String?, requiresRequestAuth: Bool, cacheRoute: RemoteCacheRoute?) async throws {
            func startSelected(_ targetEngine: FlayerEngineKind) async throws {
                if let scriptedEngineOpen {
                    var input = resolved
                    if targetEngine == .avfoundation { input.startPosition = openingPosition(for: request, source: source) }
                    let authorized = try await reauthorizeForEngine(input, stable: playable, driveID: driveID, required: requiresRequestAuth, token: token)
                    try await scriptedEngineOpen(targetEngine, authorized)
                    return
                }
                if targetEngine == .mpv {
                    do {
                        try await startMPV(request, source: source, playable: playable, resolved: resolved,
                                           driveID: driveID, requiresRequestAuth: requiresRequestAuth,
                                           cacheRoute: cacheRoute, token: token, attached: attached, mark: mark)
                    } catch {
                        try check(token)
                        guard vodHLSLease != nil, !(error is CancellationError), mapError(error).category != .cancelled,
                              mapError(error).category != .permissionDenied else { throw error }
                        vodHLSLease = nil; try await resetFailedStart()
                        // If this safe derivative cannot decode (e.g. retained segments require the native origin Referer),
                        // fall back once to the same authorized original through the normal engine path.
                        try await startMPV(request, source: source, playable: playable, resolved: resolved,
                                           driveID: driveID, requiresRequestAuth: requiresRequestAuth,
                                           cacheRoute: cacheRoute, token: token, attached: attached, allowVodEdit: false, mark: mark)
                    }
                } else {
                    try await startAVFoundation(request, source: source, playable: playable, resolved: resolved,
                                                driveID: driveID, requiresRequestAuth: requiresRequestAuth, token: token, automatic: automaticRouting != nil)
                }
            }
            do {
                if engine == .mpv {
                    try await startSelected(.mpv)
                } else {
                    do {
                        try await startSelected(.avfoundation)
                    }
                    catch where automaticRouting != nil && generation == token && !(error is CancellationError)
                        && (error as? FlayerError)?.category != .cancelled
                        && !DriveFileBodyFailure.isBodyFailure(error) {
                        resetFirstFrame()
                        let upstreamFailure = await cacheRoute?.upstreamNetworkFailure()
                        if upstreamFailure == .quarkFSReadRefused { throw QuarkFSBridge.deniedReadError }
                        if let cacheRoute, await cacheRoute.bodyEndedEarly() {
                            try await confirmDriveBodyIfEmpty(after: error, playable: playable, resolved: cacheRoute.direct,
                                                              driveID: driveID, requiresRequestAuth: requiresRequestAuth, token: token)
                            // Transient reset on the cache route: let startEngine release the cache and retry direct.
                            throw error
                        }
                        if let cacheRoute {
                            let failed = upstreamFailure != nil
                            let stalled = await cacheRoute.stalledAwaitingFirstByte()
                            if failed || stalled {
                                // M7 + combined item A: do not retry mpv on the same dead cache route; let startEngine report the network error.
                                throw error
                            }
                        }
                        if cacheRoute == nil {
                            try await confirmDriveBodyIfEmpty(after: error, playable: playable, resolved: resolved,
                                                              driveID: driveID, requiresRequestAuth: requiresRequestAuth, token: token)
                        }
                        // Only an automatic choice falls back; an explicit system-engine request reports the failure.
                        avEngine.unload()
                        automaticRouting = nil; model.engine = .mpv
                        let airPlayNotice = route.systemEngineDidFail()
                        try await startSelected(.mpv)
                        // Without AirPlay only HDR is routed to the system engine automatically.
                        emit(.message(airPlayNotice ?? FL("系统内核无法解码此 HDR 视频，已改用 mpv"), symbol: airPlayNotice == nil ? nil : "airplayvideo"))
                    }
                }
            } catch {
                if cacheRoute == nil {
                    try await confirmDriveBodyIfEmpty(after: error, playable: playable, resolved: resolved,
                                                      driveID: driveID, requiresRequestAuth: requiresRequestAuth, token: token)
                }
                throw error
            }
        }
        func resetFailedStart() async throws {
            bufferStatus.reset()
            resetFirstFrame()
            openingHasCurrentEngine = false
            avEngine.unload()
            let failedLoad = nativeGeneration
            nativeGeneration = nil
            firstFrame.setDisplaySize(nil)
            if let core = mpv, let failedLoad { _ = await core.stopIfGeneration(failedLoad) }
            try check(token)
            model.phase = .opening(.startingPlayback)
            engine = model.engine
        }
        func start(_ playable: MediaSource) async throws {
            if offline != nil {
                // Never resolve, revalidate a remote version, probe sidecars or fall back to the network.
                try await startEngineDirectly(playable, resolved: playable, driveID: nil, requiresRequestAuth: false, cacheRoute: nil)
                return
            }
            let resolver = drives
            let driveRevision = resolver.resolutionCacheRevision
            let driveID = resolver.driveID(of: playable.url)
            let requiresRequestAuth = resolver.requiresRequestAuthorization(for: playable.url)
            let isAdaptiveManifest = activeLiveCandidate.map { $0.transport == .hls || $0.transport == .dash } ?? false
            let expectsCache = await expectsRemoteCacheRoute(stable: source, playable: playable, engine: engine,
                                                             mayFallbackToMPV: automaticRouting != nil,
                                                             airPlayHandoff: airPlayHandoff,
                                                             isManifest: isAdaptiveManifest, token: token)
            try check(token)
            let isDriveOpen = liveResolution == nil && isDriveOpenSource(playable, resolver: resolver)
            let resolvedDriveID = driveID ?? source.driveID
            // Capture before resolving, never after an await that may let a newer listing arrive.
            // This also protects the memory-only resolution lease when the byte cache is disabled.
            let cachedVersion: RemoteDriveVersion? = (isDriveOpen && resolvedDriveID != nil && (expectsCache || !requiresRequestAuth))
                ? resolver.cachedVersion(of: source) : nil
            let versionDeadline = driveVersionDeadline
            let versionProbe: Task<RemoteDriveOpenVersion?, Never>? = if expectsCache, isDriveOpen, resolvedDriveID != nil, cachedVersion == nil {
                Task { [source] in
                    guard token == generation, !Task.isCancelled else { return nil }
                    return await RemoteCacheRouting.withDeadline(versionDeadline) {
                        guard !Task.isCancelled else { return nil }
                        if let passive = resolver as? any RemoteDriveOpenVersionResolving {
                            return try? await passive.versionForOpen(of: source)
                        }
                        return .value(try? await resolver.version(of: source))
                    }
                }
            } else {
                nil
            }
            let readVersion: @Sendable () async -> RemoteDriveVersion? = { [source] in
                await RemoteCacheRouting.withDeadline(versionDeadline) {
                    guard !Task.isCancelled else { return nil }
                    return try? await resolver.version(of: source)
                }
            }
            // Only called after the open has its resolved address (or a valid cached one).
            // A helper that was not ready takes its own fresh metadata deadline now.
            func finishVersionProbe() -> Task<RemoteDriveVersion?, Never>? {
                guard let versionProbe else { return nil }
                return Task {
                    let result = await withTaskCancellationHandler { await versionProbe.value } onCancel: { versionProbe.cancel() }
                    guard token == generation, !Task.isCancelled else { return nil }
                    switch result {
                    case .some(.value(let version)):
                        guard version?.helperGeneration?.isCurrent == false else { return version }
                        return await readVersion()
                    case .some(.afterResolution): return await readVersion()
                    case nil: return nil
                    }
                }
            }
            var versionTask: Task<RemoteDriveVersion?, Never>?
            defer { versionProbe?.cancel(); versionTask?.cancel() }
            // A running drive still does Depth-0 and first-byte resolution in parallel.
            var addressVersion = cachedVersion
            var mustResolve = false
            if let versionProbe, driveResolutionCache.hasCandidate(source: playable, resolver: resolver) {
                let result = await withTaskCancellationHandler { await versionProbe.value } onCancel: { versionProbe.cancel() }
                switch result {
                case .some(.value(let version)): addressVersion = version
                case .some(.afterResolution): mustResolve = true
                case nil: addressVersion = nil
                }
                try check(token)
            }
            if !mustResolve, driveRevision == resolver.resolutionCacheRevision,
               let cached = driveResolutionCache.lookup(source: playable, resolver: resolver, matching: addressVersion) {
                do {
                    versionTask = finishVersionProbe()
                    try await startEngine(playable, resolved: cached, driveID: driveID, requiresRequestAuth: requiresRequestAuth,
                                          prefetchedVersion: addressVersion, versionTask: versionTask)
                    return
                }
                catch {
                    // A cached address that failed for any reason is not replayed by a retry.
                    if token == generation, !Task.isCancelled { driveResolutionCache.remove(source: playable, resolver: resolver) }
                    guard canRefreshResolution(after: error, token: token) else { throw error }
                    try await resetFailedStart()
                }
            }
            let resolved = try await VodDriveProvider.$promotionAttempt.withValue(linePromotion) {
                try await engineSource(for: playable, token: token, interactive: true, waitForBody: !expectsCache)
            }
            try check(token)
            versionTask?.cancel()
            // If the pinned listing was from a helper that restarted during resolution,
            // do not use its old version for the new helper.
            let versionForRoute: RemoteDriveVersion?
            if expectsCache, cachedVersion?.helperGeneration?.isCurrent == false {
                addressVersion = nil; versionForRoute = nil
                versionTask = Task {
                    guard token == generation, !Task.isCancelled else { return nil }
                    return await readVersion()
                }
            } else {
                versionForRoute = cachedVersion
                versionTask = finishVersionProbe()
            }
            try await startEngine(playable, resolved: resolved, driveID: driveID, requiresRequestAuth: requiresRequestAuth,
                                  prefetchedVersion: versionForRoute, versionTask: versionTask,
                                  skippedProbeBodyWait: expectsCache && isDriveOpen)
            try check(token)
            // A successful drive cache route has already awaited its metadata task. Remember the
            // exact version it used, never a newer listing or another open's metadata.
            if let versionTask, remoteCacheRoute?.generation == token {
                addressVersion = await versionTask.value
                try check(token)
            }
            driveResolutionCache.store(resolved, source: playable, resolver: resolver, expectedRevision: driveRevision,
                                       version: addressVersion)
        }
        func startWithWebQualityFallback() async throws {
            do { try await start(playable); return }
            catch {
                // A fresh web video whose chosen rendition fails can still play at automatic quality.
                guard let failed = activeLiveCandidate, let fallback = webOpenFallback(token: token, after: error),
                      let resolution = liveResolution else { throw error }
                try await resetFailedStart()
                activeLiveCandidate = fallback
                playable = Self.webPlayable(fallback, of: resolution)
                try await start(playable)
                try check(token)
                didSwitchWebStream(to: fallback)
                let failedLabel = WebVideoQualityCatalog.entryID(of: failed) ?? failed.label
                emit(.message(FL("无法以 \(failedLabel) 起播，已改用 \(WebVideoQualityCatalog.entryID(of: fallback) ?? FL("自动画质"))"),
                              symbol: "exclamationmark.triangle"))
            }
        }
        if webCacheHit, let options = webOptions {
            do { try await start(playable) }
            catch {
                if token == generation, !Task.isCancelled {
                    library.webResolutionCache.remove(page: source.url, options: options, allowDisk: configuration.persistHistory)
                }
                guard canRefreshResolution(after: error, token: token) else { throw error }
                try await resetFailedStart()
                item.begin(generation: token)
                liveResolution = nil; activeLiveCandidate = nil
                model.phase = .opening(.resolvingRoom)
                let fresh = try await liveResolver.resolve(url: source.url, policy: request.livePolicy, options: options, nonLivePolicy: .best)
                try check(token)
                useWebResolution(fresh)
                publishKnownItem(source)
                if engine == .avfoundation { adoptSystemWebRendition(token: token, playable: &playable) }
                model.phase = .opening(.startingPlayback)
                webCacheHit = false
                try await startWithWebQualityFallback()
            }
        } else {
            try await startWithWebQualityFallback()
        }
        try check(token)
        if !webCacheHit, let options = webOptions, let resolution = liveResolution, historyRevision == library.historyRevision,
           webCacheRevision == library.webResolutionCache.revision, resolution.room.isLive == false {
            library.webResolutionCache.store(resolution, page: source.url, options: options, allowDisk: configuration.persistHistory)
        }
        refreshHDRPresentation()
        if model.engine == .mpv { await syncMPVHDROutput() }
        try check(token)
        let notices = try await advancedMedia.reapplyAfterOpen()
        try check(token)
        for notice in notices { emit(.message(notice, symbol: nil)) }
        mark("restoreSettings")
        if case .failed(let failure) = model.phase { throw failure }
        item.setStage(.ready)
        if configuration.rememberSeriesTracks && configuration.persistHistory {
            if model.engine == .mpv, let core=mpv, let native=nativeGeneration {
                let tracks = (try? await core.currentTrackList()) ?? []
                try check(token)
                if nativeGeneration == native { maybeRestoreMPVSeriesTracks(core,native:native,tracks:tracks) }
            } else if model.engine == .avfoundation { maybeRestoreAVSeriesTracks() }
        }
        if case .failed(let failure) = model.phase { throw failure }
        if let offline { _ = try offline.logicalSource(in: library, drives: drives) }
        return (source, historyRevision, linePromotion)
    }

    /// No suspension between final acceptance, the history write and publication.
    private func commitOpen(_ prepared: PreparedOpen, request: FlayerOpenRequest, token: UInt64) {
        let (source, historyRevision, linePromotion) = prepared
        if historyRevision == library.historyRevision {
            if let linePromotion { vodPlayer?.confirmLinePromotion(linePromotion, observedHeight: model.media?.height) }
            noteSuccessfulOpen(source)
        }
        guard !source.isImage else { return }
        timeline.didSwitchToSource(source.url)
        resumedGeneration = token
        resumeHistoryRevision = historyRevision
        restoreBookmarks()
        beginArtworkPlaybackCapture(source, request: request)
        if model.live != nil, model.engine == .mpv, mpv != nil { startLiveWatchdog(token: token) }
        if model.engine == .mpv, let runtime = commandRuntime {
            // Arm before the first suspension: a hand turn after this open wins over a late decoder notification.
            try? runtime.videoService?.applyAutoRotate()
            // Per-file command state (3D from name, resize/filter conditions, audio/subtitle modes).
            Task { [weak self, weak runtime] in
                guard let runtime, self?.generation == token else { return }
                await runtime.videoService?.mediaDidOpen()
                // A newer open came while the video service was busy: the sound modes belong to that file, not to this one.
                guard self?.generation == token else { return }
                await runtime.mediaService?.mediaDidOpen()
                await runtime.systemService?.mediaDidOpen()
            }
        }
    }

    /// What the engine loads for `candidate`, a rendition of the page `resolution` resolved.
    private static func webPlayable(_ candidate: LiveStreamCandidate, of resolution: LiveRoomResolution) -> MediaSource {
        var playable = MediaSource(url: candidate.url, kind: .url, title: resolution.room.title)
        playable.headers = candidate.headers; playable.audioURL = candidate.audioURL; playable.isLiveStream = resolution.room.isLive == true
        return playable
    }
    /// The system engine plays one URL: a web video opened on it starts at a rendition that carries
    /// its own audio, of the remembered or default quality when it has one, else of the nearest lower
    /// quality that has one (`systemOpenCandidate`), and the message says when the quality differs.
    private func adoptSystemWebRendition(token: UInt64, playable: inout MediaSource) {
        guard let opened = webQualityAtOpen, opened.generation == token, let resolution = liveResolution, let chosen = activeLiveCandidate,
              let system = WebVideoQualityCatalog.systemOpenCandidate(for: opened.choice, in: resolution, options: liveRankingOptions),
              system.id != chosen.id else { return }
        activeLiveCandidate = system
        playable = Self.webPlayable(system, of: resolution)
        if let wanted = WebVideoQualityCatalog.entryID(of: chosen), let used = WebVideoQualityCatalog.entryID(of: system), wanted != used {
            emit(.message(FL("系统内核无法播放 \(wanted)，已改用 \(used)"), symbol: "exclamationmark.triangle"))
        }
    }
    /// What an open of a web video starts after the rendition of its remembered or default quality
    /// failed: the automatic choice (on the system engine one that carries its own audio). nil when
    /// that is what failed, when the open was superseded, or when it is not a web video's open.
    private func webOpenFallback(token: UInt64, after error: Error) -> LiveStreamCandidate? {
        guard generation == token, !(error is CancellationError), mapError(error).category != .cancelled,
              let opened = webQualityAtOpen, opened.generation == token, let resolution = liveResolution,
              let failed = activeLiveCandidate else { return nil }
        let automatic = model.engine == .avfoundation
            ? WebVideoQualityCatalog.systemOpenCandidate(for: .automatic, in: resolution, options: liveRankingOptions) ?? resolution.selected
            : resolution.selected
        return automatic.id == failed.id ? nil : automatic
    }

    private func startMPV(_ request: FlayerOpenRequest, source: MediaSource, playable: MediaSource, resolved engineSource: MediaSource,
                          driveID: String?, requiresRequestAuth: Bool, cacheRoute: RemoteCacheRoute?, token: UInt64,
                          attached: [URL], allowVodEdit: Bool = true, mark: (String) -> Void) async throws {
        var adjusted = engineSource
        // Preserve Flayer's stable original identity and all existing authorization/logging checks. Optional editing only
        // applies to user-authorized, clear VOD; never apply it to drives, live streams, AVFoundation, cached or auth transports.
        let seeksAfterLoad = engineSource.url.isFileURL || playable.isLiveStream
        adjusted.startPosition = seeksAfterLoad ? nil : openingPosition(for: request, source: source)
        if !engineSource.url.isFileURL { try willLoadNetworkMedia?(.mpv, adjusted) }
        // mpv's verbose log includes request headers and stream addresses verbatim.
        if mpvDiagnosticLogIsOn(), engineSource.url != playable.url || engineSource.headers != playable.headers {
            throw FlayerError(category: .permissionDenied, message: FL("已开启 mpv 诊断日志，为避免网盘凭据写入日志，不播放需要登录的网盘文件"), detail: "FLAYER_MPV_LOG_FILE")
        }
        try protectNetworkCredentialsInMPVLog(adjusted)
        if allowVodEdit, source.url.scheme == VodURLCodec.scheme, VodURLCodec.isVodURL(source.url), !requiresRequestAuth, cacheRoute == nil,
           !mpvDiagnosticLogIsOn(), let backend = vodPlayer, backend.enabled(.hlsEdits),
           mpvProxy(for: adjusted, stable: playable).isEmpty, !systemProxyApplies(adjusted.url) {
            let lease = try await backend.prepareHLS(adjusted)
            try check(token)
            if let lease, backend.enabled(.hlsEdits) {
                vodHLSLease = lease
                adjusted.url = lease.url
                adjusted.startPosition = adjusted.startPosition.map(playbackTimes.playerTime(forSource:))
                // Do not forward origin credentials to the private playlist route.
                adjusted.headers = [:]; adjusted.referer = nil
            }
        }
        let core = try await ensureMPV(for: token)
        try check(token)
        // The layer still holds the last picture of the film before. A preloaded file follows it without a gap and needs no cover.
        container.showMPV(covered: preloadHandoff == nil)
        await syncAudioSettings(to: core, token: token)
        if subtitleStyleStale { try? await applySubtitleStyle(to: core) }
        try await liveStartupPolicy.configure(live: playable.isLiveStream == true, core: core)
        try check(token)
        mark("initializeEngine")
        // Decoding follows the current preference on every open, so the Settings toggle needs no relaunch.
        let hwdec = mpvHWDec()
        if (try? await core.propertyString("hwdec")) != hwdec { try? await core.setProperty("hwdec", string: hwdec) }
        // The per-file sync policy goes in before the file loads: the model reports "playing"
        // from engine events while open() is still finishing, and a delay the user sets in
        // that moment must not be reset afterwards. These are global mpv options.
        if model.live == nil, let plan = commandRuntime?.mediaService?.delaysForNewFile() {
            if let subtitle = plan.subtitle { try? await core.setSubtitleDelay(subtitle) }
            if let audio = plan.audio { userAudioDelay = audio; try? await core.setProperty("audio-delay", double: audioDelayWritten(user: audio)) }
            if plan.resetSpeed { try? await core.setProperty("sub-speed", double: 1) }
        } else if model.live != nil {
            // A live stream keeps its subtitle timing, but the sound's total delay (the user's part by the per-file policy plus the
            // device's remembered delay) is written for it as well: it must not inherit the previous file's value.
            let audio = commandRuntime?.mediaService?.audioDelayForNewFile() ?? 0
            userAudioDelay = audio; try? await core.setProperty("audio-delay", double: audioDelayWritten(user: audio))
        }
        if engineSource.url != playable.url, titleOverride == nil, liveResolution == nil { titleOverride = source.displayTitle }
        // Set for every load, so a drive file's "no proxy" never carries over to the next open.
        let initialProxy = mpvProxy(for: adjusted, stable: playable)
        try await core.configureAppMediaProxy(initialProxy, for: adjusted.url)
        try check(token)
        willHandOffToEngine?(.mpv)
        // Re-verify drive listener ownership immediately before handing a direct URL and header to mpv.
        // Through the byte-cache route without an uncached separate audio stream, `makeRemoteCacheRoute`
        // strips headers, mpv receives only a header-less loopback URL, and `RemoteCacheHTTPTransport.open`
        // re-authorises every upstream request (with an uncached separate audio URL, `makeRemoteCacheRoute`
        // keeps headers on the routed source: for a drive that requires per-request authorisation, this check
        // fails closed because the loopback cache port is outside the drive base, releases the cache route,
        // and falls back to direct; plain drives return early here and pass those headers for the separate
        // audio stream). When an item plays directly (cache disabled, cache fallback, manifests, missing
        // length/validator, or diagnostic log bypass), the engine holds the header for the duration of this
        // open: the hop into `core.load` and mpv's own later connections (transparent reconnects, seeks,
        // resume after pause, rewind, frame steps, A-B loops) are not re-checked until the next open.
        adjusted = try await reauthorizeForEngine(adjusted, stable: playable, driveID: driveID, required: requiresRequestAuth, token: token)
        if mpvDiagnosticLogIsOn(), adjusted.url != playable.url || adjusted.headers != playable.headers {
            throw FlayerError(category: .permissionDenied, message: FL("已开启 mpv 诊断日志，为避免网盘凭据写入日志，不播放需要登录的网盘文件"), detail: "FLAYER_MPV_LOG_FILE")
        }
        try protectNetworkCredentialsInMPVLog(adjusted)
        let finalProxy = mpvProxy(for: adjusted, stable: playable)
        if finalProxy != initialProxy {
            try await core.configureAppMediaProxy(finalProxy, for: adjusted.url)
            try check(token)
            willHandOffToEngine?(.mpv)
            adjusted = try await reauthorizeForEngine(adjusted, stable: playable, driveID: driveID, required: requiresRequestAuth, token: token)
        }
        // A directory behind a privacy prompt can block even a local-file mount lookup.
        let readsOverNetwork: Bool
        if adjusted.url.isFileURL {
            let file = adjusted.url, mounts = readMeterMounts
            readsOverNetwork = try await PlaybackDirectoryProbe.run { MountedShareReadMeter.contains(file, mounts: mounts()) }
            try check(token)
        } else { readsOverNetwork = true }
        let cacheRouting: MPVNetworkCachePolicy.Source.Routing
        if let cacheRoute {
            let storeWritable = await cacheRoute.cache.isWritable
            try check(token)
            cacheRouting = .cached(persistentWritable: cacheRoute.persistent && storeWritable)
        } else {
            cacheRouting = .direct
        }
        let knownFileBytes = knownFileSizeBytes(for: source, cacheRoute: cacheRoute)
        let knownDuration = knownDurationSeconds(for: source)
        let initialBitrate = MPVNetworkCachePolicy.estimatedBitrateBitsPerSecond(fileBytes: knownFileBytes,
                                                                               durationSeconds: knownDuration)
        let isAdaptiveManifest = activeLiveCandidate.map { $0.transport == .hls || $0.transport == .dash } ?? false
        // For a manifest mpv's `file-size` is the size of the playlist, so it must not stand for the size of the media.
        let isManifestAddress = isAdaptiveManifest || ["m3u", "m3u8", "mpd"].contains(adjusted.url.pathExtension.lowercased())
        let canExtendOnDisk = cacheRoute?.persistent == true
            && remoteCacheHistoryRecording && configuration.persistHistory
            && remoteCacheFetcherGeneration == token && remoteCacheFetcher != nil
        bufferStatus.begin(generation: token, fileSizeBytes: knownFileBytes, durationSeconds: knownDuration,
                           usesRemoteCache: cacheRoute != nil, isPersistentCache: canExtendOnDisk,
                           isManifest: isManifestAddress,
                           openingPaused: readsOverNetwork && !userWantsPlayback && !isLiveTransport)
        bufferStatus.configureReadMeter(enabled: readsOverNetwork,
                                        fetcher: cacheRoute != nil && remoteCacheFetcherGeneration == token ? remoteCacheFetcher : nil,
                                        localURL: cacheRoute?.source.url)
        let networkCache = MPVNetworkCachePolicy.Source.classify(
            adjusted.url, isLive: playable.isLiveStream,
            isKnownFile: source.driveID != nil || drives.owns(source.url),
            isOnDemand: liveResolution?.room.isLive == false,
            isManifest: isAdaptiveManifest,
            routing: cacheRouting)
        let extendedNetworkTimeout = MPVNetworkCachePolicy.usesExtendedNetworkTimeout(url: adjusted.url, source: networkCache)
        let loaded = try await core.load(url: adjusted.url, headers: mergedHeaders(adjusted),
                                         autoplay: userWantsPlayback, startPosition: adjusted.startPosition,
                                         networkCache: networkCache, confirmedDirectLive: playable.isLiveStream && !isManifestAddress && cacheRoute == nil,
                                         estimatedBitrateBitsPerSecond: initialBitrate,
                                         openingPlaybackIntent: openingPlaybackIntent)
        preloadHandoff = nil
        try check(token); nativeGeneration = loaded
        openingHasCurrentEngine = true
        mark("load")
        try await core.waitUntilReady(timeout: MPVNetworkCachePolicy.readyTimeout(isLocalFile: playable.url.isFileURL,
                                                                                 usesExtendedNetworkTimeout: extendedNetworkTimeout))
        try check(token)
        if let openingPlaybackIntent { try await core.applyOpeningPlaybackIntent(openingPlaybackIntent) }
        try check(token)
        if let lease = vodHLSLease { vodPlayer?.onEvent(.editedPlaylist(skippedSegments: lease.rendition.skippedSegments)) }
        mark("ready")
        // The engine source's audio: the byte cache's loopback address when the separate audio file goes through it.
        if let externalAudio = engineSource.audioURL ?? playable.audioURL { try await core.performCommand(["audio-add", externalAudio.absoluteString, "select"]) }
        if seeksAfterLoad, let start = request.startTime { try await core.seek(to: start) }
        else if (source.isLocalFile || offlineSelection?.original == source.url), let position = openingPosition(for: request, source: source), position > 5 {
            let info = await core.playbackSnapshot()
            if position < info.duration - 5 { try await core.seek(to: position) }
        }
        try check(token)
        firstFrameOpen = token
        ensureFirstFrameWatch()
        let pending = externalSubtitles(token: token, source: source)
        let explicitSubtitles = attached + [source.subtitleURL].compactMap { $0 }
        let requestedSubtitleKey = source.subtitleURL.map(Self.subtitleFileKey)
        var loadedSourceSubtitle: URL?
        var loadedAttachments: [SubtitleOpenAttachment] = []
        if let subtitle = source.subtitleURL,
           !attached.contains(where: { Self.subtitleFileKey($0) == requestedSubtitleKey }) {
            do { loadedSourceSubtitle = try await core.loadSubtitle(url: subtitle, select: false, expectedGeneration: loaded) }
            catch {
                try check(token)
                emit(.message(FL("字幕加载失败：\(subtitle.lastPathComponent)"), symbol: "exclamationmark.triangle"))
            }
            try check(token)
        }
        for url in attached {
            let select = pending.map { !$0.urls.contains(url) || $0.select } ?? true
            do {
                let loadedURL = try await core.loadSubtitle(url: url, select: false, language: pending?.languages[url],
                                                            expectedGeneration: loaded)
                loadedAttachments.append(.init(url: loadedURL, requestedSelection: select || Self.subtitleFileKey(url) == requestedSubtitleKey))
            }
            catch { try check(token); emit(.message(FL("字幕加载失败：\(url.lastPathComponent)"), symbol: "exclamationmark.triangle")) }
            try check(token)
        }
        let decision = Self.subtitleOpenDecision(isCurrentOpen: generation == token && nativeGeneration == loaded && !Task.isCancelled,
            userChoseSubtitle: openingSubtitleSelection?.revision != subtitleSelectionRevision,
            explicitSubtitles: explicitSubtitles, loadedSourceSubtitle: loadedSourceSubtitle, loadedAttachments: loadedAttachments,
            languages: configuration.preferredSubtitleLanguages, interfaceLanguage: FlayerL10n.current.rawValue)
        if case .explicit(let url) = decision.selection {
            holdSeriesTrack(.subtitle)
            await selectLoadedSubtitle(url, on: core, token: token, native: loaded, domain: "attachment")
        }
        try check(token)
        if model.live == nil {
            await applyTrackPreferences(core, token: token, native: loaded, selectSubtitle: decision.selection == nil,
                                        outrankingSubtitleSelection: pending?.select == false && !attached.isEmpty)
        }
        try check(token)
        if source.isLocalFile {
            let media = source.url
            let languages = configuration.preferredSubtitleLanguages
            let interfaceLanguage = FlayerL10n.current.rawValue
            let candidates = await Task.detached(priority: .userInitiated) {
                SubtitleLocator.candidatesWithInfo(for: media, preferredLanguages: languages, interfaceLanguage: interfaceLanguage)
            }.value
            try check(token)
            let explicitKeys = Set(explicitSubtitles.map(Self.subtitleFileKey))
            let sidecars = Self.localSidecars(candidates.filter {
                let key = Self.subtitleFileKey($0.url)
                return !explicitKeys.contains(key) && manuallyAttachedSubtitleFiles[key, default: 0] == 0
            })
            await attachMatchingSubtitles(sidecars, to: core, token: token, native: loaded,
                                          explicitSubtitles: explicitSubtitles, languages: languages, interfaceLanguage: interfaceLanguage)
            try check(token)
        }
        await reportSkippedFonts(core)
        // A preset chosen after the backend started is written once per backend, then kept across files.
        if !configuration.softwareRendering, (advancedMedia.qualityPreset ?? core.configuration.videoQuality) != configuration.videoQuality {
            try? await advancedMedia.applyQualityPreset(configuration.videoQuality)
        }
        applyMPV(await core.playbackSnapshot())
    }

    func knownFileSizeBytes(for source: MediaSource, cacheRoute: RemoteCacheRoute? = nil) -> Int64? {
        if let length = cacheRoute?.identity.totalLength, length > 0 { return length }
        if !source.url.isFileURL, let version = drives.cachedVersion(of: source), let size = version.size, size > 0 {
            return size
        }
        return nil
    }

    func knownDurationSeconds(for source: MediaSource) -> Double? {
        let recorded = library.duration(for: source.url)
        if recorded.isFinite && recorded > 0 { return recorded }
        if let queued = playlist.duration(for: source), queued.isFinite, queued > 0 { return queued }
        return nil
    }

    func knownBitrateEstimate(for source: MediaSource, fileBytes: Int64?) -> Double? {
        MPVNetworkCachePolicy.estimatedBitrateBitsPerSecond(fileBytes: fileBytes,
                                                            durationSeconds: knownDurationSeconds(for: source))
    }

    private func startAVFoundation(_ request: FlayerOpenRequest, source: MediaSource, playable: MediaSource, resolved: MediaSource,
                                   driveID: String?, requiresRequestAuth: Bool, token: UInt64,
                                   automatic: Bool) async throws {
        if let core = mpv, let preloadHandoff { _ = await core.stopIfGeneration(preloadHandoff); self.preloadHandoff = nil }
        try check(token)
        try willStartAVFoundation?()
        container.showAVFoundation()
        var adjusted = resolved
        // AVFoundation follows the system proxy settings and cannot be told otherwise per asset: a drive's
        // credential over plain http must not reach a proxy, so mpv (which can bypass it) is asked for instead.
        if drives.owns(playable.url), adjusted.headers.keys.contains(where: { $0.lowercased() == "authorization" }),
           !RemoteDriveProxyPolicy.mayUseProxy(to: adjusted.url, carriesAuthorization: true), systemProxyApplies(adjusted.url) {
            throw FlayerError(category: .permissionDenied, message: FL("系统代理会收到网盘凭据，请改用 mpv 内核播放"), recoveries: [.switchEngine(.mpv)])
        }
        adjusted.startPosition = openingPosition(for: request, source: source)
        try check(token)
        avEngine.volume = Float(min(1, model.volume))
        avEngine.muted = model.isMuted
        if !adjusted.url.isFileURL { try willLoadNetworkMedia?(.avfoundation, adjusted) }
        willHandOffToEngine?(.avfoundation)
        // Re-verify drive listener ownership immediately before handing a direct URL and header to AVFoundation.
        // Through the byte-cache route without an uncached separate audio stream, `makeRemoteCacheRoute`
        // strips headers, AVFoundation receives only a header-less loopback URL, and
        // `RemoteCacheHTTPTransport.open` re-authorises every upstream request (with an uncached separate
        // audio URL, `makeRemoteCacheRoute` keeps headers on the routed source: for a drive that requires
        // per-request authorisation, this check fails closed because the loopback cache port is outside the
        // drive base, releases the cache route, and falls back to direct; plain drives return early here and
        // pass those headers for the separate audio stream). When an item plays directly (cache disabled,
        // cache fallback, manifests, missing length/validator, or AirPlay), the engine holds the header for
        // the duration of this open: `performLoad`'s probe/asset setup and AVFoundation's own later range
        // requests (seeks, resume after pause, rewind, frame steps, A-B loops) are not re-checked until the
        // next open.
        adjusted = try await reauthorizeForEngine(adjusted, stable: playable, driveID: driveID, required: requiresRequestAuth, token: token)
        if drives.owns(playable.url), adjusted.headers.keys.contains(where: { $0.lowercased() == "authorization" }),
           !RemoteDriveProxyPolicy.mayUseProxy(to: adjusted.url, carriesAuthorization: true), systemProxyApplies(adjusted.url) {
            throw FlayerError(category: .permissionDenied, message: FL("系统代理会收到网盘凭据，请改用 mpv 内核播放"), recoveries: [.switchEngine(.mpv)])
        }
        openingHasCurrentEngine = true
        await avEngine.load(adjusted, autoplay: userWantsPlayback, openingPlaybackIntent: openingPlaybackIntent)
        try check(token)
        for _ in 0..<1000 {
            try check(token)
            if avEngine.isReadyForPlayback { break }
            if case .failed = avEngine.state { throw FlayerError(category: .decoderFailure, message: FL("AVFoundation 无法打开此媒体"), recoveries: [.switchEngine(.mpv)]) }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        guard avEngine.isReadyForPlayback else { throw FlayerError(category: .timeout, message: FL("等待媒体打开超时"), recoveries: [.retry, .switchEngine(.mpv)]) }
        if automatic, avEngine.metadata.videoTracks.isEmpty == false {
            // Ready but no picture: the system engine accepted a stream it cannot decode. On an
            // AirPlay receiver the picture is not drawn here, so the check does not apply.
            var waited = 0
            while avEngine.player.currentItem?.presentationSize == .zero, !avEngine.player.isExternalPlaybackActive, waited < 50 {
                try check(token); try await Task.sleep(nanoseconds: 20_000_000); waited += 1
            }
            if avEngine.player.currentItem?.presentationSize == .zero, !avEngine.player.isExternalPlaybackActive {
                throw FlayerError(category: .decoderFailure, message: FL("AVFoundation 无法解码此视频"), recoveries: [.switchEngine(.mpv)])
            }
        }
        if let openingPlaybackIntent { avEngine.applyOpeningPlaybackIntent(openingPlaybackIntent) }
        firstFrameOpen = token
        applyAVFoundation()
        refreshSystemFirstFrame()
    }

    /// The current open has a picture of its own on the screen: at its resume position, not the beginning mpv shows before it has sought
    /// there, and not the last picture of the film before. True as well once it is certain that there will be none (music).
    var firstFramePresented: Bool { firstFrame.generation == generation }

    /// The size the current picture is shown at: rotation, pixel aspect, aspect override and crop applied. Nil without a picture.
    /// Observable; `model.media` keeps the decoded size.
    public var displaySize: CGSize? { firstFrame.displaySize }

    /// Ends the wait that runs. The mark stays: it belongs to the open, not to one of its streams.
    private func retireFirstFrameWatch() {
        firstFrameRevision &+= 1
        firstFrameWork.retire()
        firstFrameNative = nil; firstFrameAVItem = nil
        firstFrameClockSample = nil
    }

    /// Another open, another engine for this one, or none any more: there is no picture until a new wait has seen one.
    private func resetFirstFrame() {
        retireFirstFrameWatch()
        firstFrameOpen = nil
        firstFrame.reset()
    }

    private func finishFirstFrame(token: UInt64, revision: UInt64) {
        guard !hasShutDown, generation == token, firstFrameRevision == revision, !firstFramePresented else { return }
        firstFrameWork.retire()
        firstFrameClockSample = nil
        container.uncover()
        if model.engine == .mpv, !isLiveTransport { bufferStatus.finishOpeningReadMeter(generation: token) }
        firstFrame.mark(token)
        if liveHistoryPicture != nil, model.engine == .mpv { captureArtworkPlaybackFrame() }
    }

    /// The media clock is also affirmative evidence, independent of the native
    /// restart or local drawable. Only real, continuously advancing engine
    /// samples count, not wall time or a position jump from a seek.
    private func observeFirstFrameClock(position: Double, discontinuity: UInt64, canMeasure: Bool) {
        guard !hasShutDown, !firstFramePresented, model.phase == .playing, canMeasure, position.isFinite else {
            firstFrameClockSample = nil
            return
        }
        let origin: Double
        if let sample = firstFrameClockSample, sample.revision == discontinuity, position >= sample.last {
            origin = sample.origin
        } else {
            origin = position
        }
        firstFrameClockSample = (discontinuity, origin, position)
        if position - origin >= 1 {
            finishFirstFrame(token: generation, revision: firstFrameRevision)
        }
        firstFrameClockObserver?(origin, position)
    }

    private func nativeFirstFrameIsCurrent(token: UInt64, revision: UInt64, core: MPVBackend, native: UInt64) -> Bool {
        !Task.isCancelled && !hasShutDown && generation == token && firstFrameRevision == revision
            && model.engine == .mpv && mpv === core && nativeGeneration == native && !firstFramePresented
    }

    /// Starts the wait of mpv's current load unless it runs or the picture was reported. Not for a stream that another one is about to
    /// replace: its picture would stand for the new one.
    private func ensureFirstFrameWatch() {
        guard !hasShutDown, firstFrameOpen == generation, !firstFramePresented, model.engine == .mpv, let core = mpv,
              let native = nativeGeneration, native != replacedNativeGeneration,
              native != firstFrameNative || firstFrameWork.task == nil else { return }
        // The same load again after a wait that ended early: what its clock has shown so far still counts.
        if native != firstFrameNative { retireFirstFrameWatch(); firstFrameNative = native }
        waitForNativePicture(token: generation, revision: firstFrameRevision, core: core, native: native, before: beforeFirstFrameWait)
    }

    /// An invalidated receipt starts a new wait. Never retain self across a native wait.
    private func waitForNativePicture(token: UInt64, revision: UInt64, core: MPVBackend, native: UInt64,
                                      before: (@MainActor (MPVBackend, UInt64) async -> Void)? = nil) {
        let renderer = core.renderer
        firstFrameWork.task = Task { [weak self] in
            await before?(core, native)
            while self?.nativeFirstFrameIsCurrent(token: token, revision: revision, core: core, native: native) == true {
                let id = UUID()
                let result = await core.waitForPicture(generation: native, observationID: id)
                guard self?.nativeFirstFrameIsCurrent(token: token, revision: revision, core: core, native: native) == true else { return }
                if result == .terminated {
                    self?.firstFrameWork.task = nil // mpv's next state starts another wait, should this load go on after all
                    return
                }
                let valid = await core.isCurrentPicture(generation: native, observationID: id)
                guard self?.nativeFirstFrameIsCurrent(token: token, revision: revision, core: core, native: native) == true else { return }
                guard valid else { continue }
                if result == .noVideo || renderer.mode == .software {
                    // Software has no layer; the mark means mpv holds this
                    // picture, not that its separately copied front buffer is ready.
                    self?.finishFirstFrame(token: token, revision: revision)
                    return
                }

                // Register on D's display queue, after any draw already in progress. Awaiting the
                // registration suspends main, never blocks it. Then ask for one forced display.
                guard let deliver = self?.deliverFirstFrameSwap else { return }
                self?.firstFrameWork.swap = (renderer, id)
                await renderer.observeNextAttributedSwap(id: id) { [weak self] in
                    deliver { [weak self] in
                        await self?.completeNativeDraw(token: token, revision: revision, core: core, native: native, id: id)
                    }
                }
                guard self?.nativeFirstFrameIsCurrent(token: token, revision: revision, core: core, native: native) == true else {
                    renderer.cancelSwapObservation(id: id)
                    return
                }
                let stillHeld = await core.isCurrentPicture(generation: native, observationID: id)
                guard self?.nativeFirstFrameIsCurrent(token: token, revision: revision, core: core, native: native) == true else {
                    renderer.cancelSwapObservation(id: id)
                    return
                }
                guard stillHeld else { self?.firstFrameWork.cancelDraw(); continue }
                if self?.armFirstFrameDrawDeadline(token: token, revision: revision, core: core, native: native, id: id) == true {
                    // Registration may already have observed a swap; don't complete before the
                    // forced display was requested and its deadline installed.
                    await self?.completeNativeDraw(token: token, revision: revision, core: core, native: native, id: id)
                }
                return
            }
        }
    }

    /// The only three-second deadline is for presenting a picture mpv already holds, including
    /// a hidden/minimised layer. It is independent of D's frame scheduling alarms.
    private func armFirstFrameDrawDeadline(token: UInt64, revision: UInt64, core: MPVBackend, native: UInt64, id: UUID) -> Bool {
        guard let layer = container.mpvLayer else {
            firstFrameWork.cancelDraw()
            return false
        }
        layer.requestDisplay(force: true)
        firstFrameWork.deadline = firstFrameDisplayEnvironment.alarm(.main, 3_000_000_000) { [weak self] in
            Task { @MainActor in
                await self?.completeNativeDraw(token: token, revision: revision, core: core, native: native, id: id)
            }
        }
        return firstFrameWork.swapBeforeDeadline
    }

    private func completeNativeDraw(token: UInt64, revision: UInt64, core: MPVBackend, native: UInt64, id: UUID) async {
        guard nativeFirstFrameIsCurrent(token: token, revision: revision, core: core, native: native),
              firstFrameWork.swap?.id == id else { return }
        guard firstFrameWork.deadline != nil else {
            firstFrameWork.swapBeforeDeadline = true
            return
        }
        // Claim the winning route before the actor hop. Even a timer handler already enqueued
        // cannot win a second time. Validate the native receipt again, including a newer seek.
        firstFrameWork.cancelDraw()
        let valid = await core.isCurrentPicture(generation: native, observationID: id)
        guard nativeFirstFrameIsCurrent(token: token, revision: revision, core: core, native: native) else { return }
        if valid { finishFirstFrame(token: token, revision: revision) }
        else { waitForNativePicture(token: token, revision: revision, core: core, native: native) }
    }

    /// The system engine's layer lost its player when the open began (`showAVFoundation`), so that it cannot report the picture of the item
    /// before. It gets the player back once the new item is ready, its initial seek included. An item that takes the place of another
    /// within the same open keeps the layer: taking the player away would end picture in picture and could leave a paused film black.
    private func refreshSystemFirstFrame(layerChanged: Bool = false) {
        guard !hasShutDown, firstFrameOpen == generation, model.engine == .avfoundation, avEngine.isReadyForPlayback,
              let current = avEngine.player.currentItem else { return }
        let player = avEngine.player, layer = container.playerLayer
        if layer.player !== player { layer.player = player }
        guard !firstFramePresented else { return }
        switch avEngine.state {
        case .idle, .failed: return
        default: break
        }
        let identity = ObjectIdentifier(current)
        if firstFrameAVItem != identity { retireFirstFrameWatch(); firstFrameAVItem = identity }
        let token = generation, revision = firstFrameRevision
        let metadata = avEngine.metadata
        if route.externalPlaybackActive || (metadata.videoTracks.isEmpty && !metadata.audioTracks.isEmpty) {
            finishFirstFrame(token: token, revision: revision)
            return
        }
        // Unrelated model updates must not act as new readiness notifications.
        let installing = firstFrameWork.layerObservation == nil
        if installing {
            firstFrameWork.layerObservation = observeFirstFrameLayer(layer) { [weak self] in
                Task { @MainActor in
                    guard let self, self.generation == token, self.firstFrameRevision == revision,
                          self.firstFrameAVItem == identity,
                          self.avEngine.player.currentItem.map(ObjectIdentifier.init) == identity else { return }
                    self.refreshSystemFirstFrame(layerChanged: true)
                }
            }
        }
        if (installing || layerChanged), layer.player === player, player.currentItem === current, firstFrameLayerReady(layer) {
            finishFirstFrame(token: token, revision: revision)
        }
    }

    private func screenPictureTarget(longestSide: Int) -> (core: MPVBackend, width: Int, height: Int)? {
        guard longestSide > 0, model.engine == .mpv, !configuration.softwareRendering, firstFramePresented, let core = mpv,
              let size = displaySize else { return nil }
        let scale = min(1, Double(min(8192, longestSide)) / max(size.width, size.height))
        return (core, max(2, Int((size.width * scale).rounded())), max(2, Int((size.height * scale).rounded())))
    }

    /// Read the current picture off the main actor; a close, new open, switch or another shape of the picture invalidates it.
    func pictureOnScreenAsync(longestSide: Int = 1600,
                              readFrame: @escaping @Sendable (MPVRenderer, Int, Int) throws -> MPVSoftwareFrame = {
                                  try $0.readFrame(width: $1, height: $2)
                              }) async -> CGImage? {
        guard !Task.isCancelled, let target = screenPictureTarget(longestSide: longestSide) else { return nil }
        let token = generation, native = nativeGeneration, geometry = firstFrame.geometryRevision, renderer = target.core.renderer
        // The renderer retains its native storage throughout the read, including a concurrent close.
        let frame: MPVSoftwareFrame? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: try? readFrame(renderer, target.width, target.height))
            }
        }
        guard !Task.isCancelled, generation == token, nativeGeneration == native, mpv === target.core,
              model.engine == .mpv, firstFramePresented, firstFrame.geometryRevision == geometry else { return nil }
        return frame?.image
    }

    private func releaseOfflineOnUnload() {
        let retiring = takeOfflineOwner()
        offlineSelection = nil
        let core = mpv, native = nativeGeneration ?? preloadHandoff
        if let retiring {
            let previous = offlineRetirement
            offlineRetirement = Task {
                if let core, let native { _ = await core.stopIfGeneration(native) }
                await retiring.invalidate()
                await previous?.value
            }
        }
        else if let core, let native { Task { _ = await core.stopIfGeneration(native) } }
    }
    public func cancelOpen() {
        guard openTask != nil else { return }
        liveRoomStreamer.cancel()
        resetFirstFrame()
        subtitleEditing.cancel()
        generation &+= 1; openTask?.cancel(); openTask = nil
        pictureInPicture.stop()
        clearCurrentItem()
        openingPlaybackIntent = nil
        artworkCapture.reset(); setArtworkPlaybackSource(nil)
        avEngine.unload()
        releaseOfflineOnUnload()
        preloadHandoff = nil
        originalSource = nil; liveResolution = nil; nativeGeneration = nil
        resetWebQuality()
        dropRemoteCacheRoute()
        model.phase = .idle; model.media = nil; model.live = nil; model.capabilities = .init()
    }
    public func close() {
        liveRoomStreamer.cancel()
        finishLiveHistoryPicture()
        liveHistoryPrivacyVisit = nil
        if let handle = creatorMediaHandle { virtualSources.removeValue(forKey: handle); creatorMediaHandle = nil }
        _ = finishHoldPlayback(resume: false, commitRewind: false)
        discoveredSubtitlesTask?.cancel(); discoveredSubtitlesTask = nil
        autoAdvance.cancel()
        saveResume(force: true); generation &+= 1
        resetFirstFrame()
        pictureInPicture.stop()
        clearCurrentItem()
        artworkCapture.reset(); setArtworkPlaybackSource(nil)
        timeline.close()
        subtitleEditing.cancel()
        captureService.invalidate(); advancedMedia.cancel(); liveStartupPolicy.cancel()
        liveWatchdog?.cancel(); liveWatchdog = nil
        if let connection = danmakuConnector { danmakuConnector = nil; Task { await connection.close() } }
        openTask?.cancel(); openTask = nil; cancelPendingCommands()
        enginePreparation.discard()
        openingPlaybackIntent = nil
        avEngine.unload()
        releaseOfflineOnUnload()
        preloadHandoff = nil
        originalSource = nil; liveResolution = nil; nativeGeneration = nil; resetWebQuality()
        dropRemoteCacheRoute()
        model.phase = .idle; model.media = nil; model.live = nil; model.position = 0; model.duration = nil
        model.seekableRange = nil; model.bufferedRanges = []
        model.tracks = []; model.selectedTracks = [:]; model.chapters = []; didReadChapters = false; model.capabilities = .init()
        route.reset()
        container.clear()
        batchSubtitles = [:]
    }

    private func clearCurrentItem() {
        lastPublishedItemURL = nil
        let token = generation
        item.clear(generation: token)
        _ = resetItemState(carrying: [])
        Task { [thumbnails] in await thumbnails.cancelRequests(olderThan: token) }
    }

    /// True when `source` names the file that is already the current item (an engine switch, repeat-one, a retry).
    private static func reopens(_ source: FlayerOpenRequest.Source, current: URL?) -> Bool {
        guard let current else { return false }
        switch source {
        case .url(let url): return url == current
        case .files(let urls): return urls.first == current
        case .folder, .playlist, .text: return false
        }
    }

    /// `reopeningSameFile` keeps what belongs to the file rather than to one open of it: the AI transcript scratch
    /// files (with history off they are the only copy) and the record of generated translation tracks.
    private func resetItemState(carrying subtitles: [URL], reopeningSameFile: Bool = false) -> [TranscriptionScratchFiles] {
        vodHLSLease = nil
        firstFrame.setDisplaySize(nil); replacedNativeGeneration = nil
        followLiveAfterPause = nil; manualLiveTimeshift = nil; returningToLive = nil
        resetSeriesTracks()
        clearVodUndoRestore()
        vodPlayer?.reset()
        openingSubtitleSelection?.fence.cancel()
        openingSubtitleSelection = nil
        cancelBufferAhead(resetToIdle: true)
        bufferStatus.reset()
        manuallyAttachedSubtitleFiles.removeAll()
        openingAddressKind = nil
        openingNote = nil
        model.subtitleDelay = 0; model.audioDelay = 0; model.currentChapterIndex = nil
        sourceHDR = .init()
        hdrPresentation.output = .sdr; hdrPresentation.reason = nil
        bookIDs.removeAll()
        externalSubtitlePaths.removeAll()
        if !reopeningSameFile { generatedTranslations.removeAll() }
        previousAIPrimary = nil
        heldTranscriptNoticeGeneration = nil
        subtitlesAwaitingMPV = nil
        var retiringFiles: [TranscriptionScratchFiles] = []
        if !reopeningSameFile {
            retiringFiles = transcriptionFiles
            let folders = Set(subtitles.map { $0.deletingLastPathComponent() })
            transcriptionFiles = retiringFiles.filter { folders.contains($0.folder) }
        }
        activeTranslationService?.discardObsoleteTerminalJobs()
        onItemGenerationChanged?(reopeningSameFile)
        return retiringFiles
    }
    public func shutdown() async {
        shutdownsInFlight += 1
        defer { shutdownsInFlight -= 1 }
        hasShutDown = true
        reconcileNowPlaying()
        close(); activeTranslationService?.cancelAll(); commandRuntime?.shutdown(); eventTask?.cancel(); eventTask = nil
        await waitForHoldPlaybackToFinish()
        await waitForRemoteCacheReleases()
        await offlineRetirement?.value; offlineRetirement = nil
        await remoteCacheControlTask?.value
        await captureService.playbackWillChange(waitForSave: true)
        await thumbnails.clear(); await enginePreparation.waitUntilRetired(); await mpv?.close(); mpv = nil; liveStartupPolicy.clear()
        try? await subtitleExporter?.clearTemporaryExports()
    }

    public func play() {
        clearVodUndoRestore()
        vodPlayer?.cancelSkipUndo()
        if isLiveTransport, !hasOpenInFlight, followLiveAfterPause == generation {
            returnToLive(); return
        }
        if bufferStatus.isBufferingAhead { cancelBufferAhead(resetToIdle: true) }
        let hold = finishHoldPlayback(resume: false)
        autoAdvance.cancel()
        userWantsPlayback = true
        if let source = originalSource, !source.isImage { setArtworkPlaybackSource(persistableSource(source)?.url) }
        let restart = transportHasEnded
        // A switch replacing the stream of an ended video starts the new one from the beginning; noted at
        // once, so a press that follows (the toggle pressed twice) finds the video restarted.
        if restart { endedGeneration = nil; webQualityEndedAfterSwitch = nil; noteWebQualitySeek(0) }
        if !restart, let openingPlaybackIntent { applyOpeningPlaybackIntent(openingPlaybackIntent); return }
        let token = generation
        launch { c in
            await hold?.value
            guard token == c.generation, !Task.isCancelled else { return }
            if c.model.engine == .mpv { try await c.mpvTransport { core in if restart { try await core.seek(to: 0) }; try await core.play() } }
            else { if restart { c.avEngine.seek(to: 0) }; c.avEngine.play() }
        }
    }
    public func pause() {
        if isLiveTransport, !hasOpenInFlight, manualLiveTimeshift != generation {
            followLiveAfterPause = generation
        }
        // An explicit pause during "buffer ahead, then play" ends the wait; it must not start playing when the target is reached.
        if bufferStatus.isBufferingAhead { cancelBufferAhead(resetToIdle: false) }
        pauseTransport()
    }
    /// The pause itself (also the one the wait makes when it starts, which must not end the wait).
    func pauseTransport() {
        clearVodUndoRestore()
        vodPlayer?.cancelSkipUndo()
        let hold = finishHoldPlayback(resume: false)
        autoAdvance.cancel(); userWantsPlayback = false; saveResume(force: true)
        if let openingPlaybackIntent { applyOpeningPlaybackIntent(openingPlaybackIntent); return }
        let token = generation
        launch { c in
            await hold?.value
            guard token == c.generation, !Task.isCancelled else { return }
            if c.model.engine == .mpv { try await c.mpvTransport { try await $0.pause() } } else { c.avEngine.pause() }
        }
    }
    /// The open is over: the engines forget its intent, so a later reload of the same file (an edition change, a
    /// reconnect) cannot resume a player the user has paused since.
    private func finishOpeningPlaybackIntent() async {
        guard let intent = openingPlaybackIntent else { return }
        openingPlaybackIntent = nil
        await mpv?.finishOpeningPlaybackIntent(intent)
    }
    private func applyOpeningPlaybackIntent(_ intent: PlaybackOpenIntent) {
        avEngine.applyOpeningPlaybackIntent(intent)
        if let core = mpv {
            launch { _ in try await core.applyOpeningPlaybackIntent(intent) }
        }
    }
    /// During an open or a quality switch the engine can still report its earlier phase.
    /// The control follows what the user wants the new item to do once it is ready.
    var wantsPauseControl: Bool {
        let phase = model.phase
        let wanted = webQuality.playsAfterSwitch
        guard !transportHasEnded else { return false }
        let controlPhase = hasOpenInFlight || webQuality.isSwitching ? FlayerPhase.opening(.startingPlayback) : phase
        return controlPhase.wantsPauseControl(userWantsPlayback: wanted)
    }
    /// Playback really running (playing or a short buffering stall), not an open or a load that has not started.
    /// The engine can still report its earlier phase during an open, so an open in flight is never running.
    var isPlaybackRunning: Bool { !hasOpenInFlight && model.phase.isRunning }
    public func togglePlayPause() {
        if wantsPauseControl { pause() } else { play() }
    }
    /// Whether the video has ended, so Play restarts it. During a quality switch the model can describe
    /// the stream being replaced or the new item loading; once the switch has taken over the stream, its
    /// own record counts (`PlaybackWebQuality.endedWhileSwitching`). A video that ended stays ended
    /// after the switch until Play or a seek moves it (`webQualityEndedAfterSwitch`).
    var transportHasEnded: Bool {
        if hasOpenInFlight, !openingHasCurrentEngine { return false }
        if webQuality.isSwitching, let ended = webQuality.endedWhileSwitching { return ended }
        return webQualityEndedAfterSwitch == generation || model.phase == .ended
    }
    public func stop() {
        if offlineSelection != nil || offlineOwner != nil { close() }
        else if openTask != nil { cancelOpen() } else { pause(); seek(.absolute(0)) }
    }
    public func seek(_ target: FlayerSeekTarget) {
        seek(target, precision: .exact)
    }

    public func seek(_ target: FlayerSeekTarget, precision: PlaybackSeekPrecision) {
        if case .liveEdge = target { returnToLive(); return }
        if case .relative(let delta) = target {
            if let reason = seekRelative(delta) { reportSeekRefusal(reason) }
            return
        }
        performSeek(target, precision: precision)
    }

    /// The current refusal, suitable for showing before dispatch (for example from a menu).
    public var seekRefusalReason: FlayerSeekRefusal? {
        if webQuality.isSwitching { return nil } // The replacement stream will apply its pending seek.
        if model.media == nil {
            if openTask != nil { return .loading }
            switch model.phase {
            case .opening, .loading: break   // the engine says it is on its way: .reason names it
            default: return .noMedia
            }
        }
        return .reason(phase: model.phase, canSeek: model.capabilities.canSeek,
                       isLive: isLiveTransport, hasSeekableWindow: model.seekableRange != nil)
    }

    /// A refusal from the current state is returned to the caller for single-shot feedback.
    @discardableResult
    public func seekRelative(_ seconds: Double) -> FlayerSeekRefusal? {
        if let reason = seekRefusalReason { return reason }
        performSeek(.relative(seconds))
        return nil
    }

    private func reportSeekRefusal(_ reason: FlayerSeekRefusal) {
        let now = playbackClock()
        if let last = lastSeekRefusal, last.reason == reason, last.generation == generation, now - last.time < 1 { return }
        lastSeekRefusal = (reason, generation, now)
        emit(.message(reason.message, symbol: nil))
    }

    private func performSeek(_ target: FlayerSeekTarget, precision: PlaybackSeekPrecision = .exact) {
        // A manual scrub wins over any pending automatic jump.
        clearVodUndoRestore()
        vodPlayer?.cancelSkipUndo()
        performSeek(target, precision: precision, restoringVodUndo: nil)
    }

    private func clearVodUndoRestore() {
        vodUndoRestore?.timeout?.cancel()
        vodUndoRestore = nil
    }

    /// A command being accepted is not a decoder sample. Keep EOF fenced until
    /// playback returns to the requested point, but don't lose a genuine end if
    /// the remaining frames are shorter than the engine's update interval.
    private func awaitVodUndoSample(_ id: UUID) {
        guard vodUndoRestore?.id == id else { return }
        guard let clock = vodPlayer?.skipClock else {
            clearVodUndoRestore()
            handlePlaybackEnded()
            return
        }
        let timer = clock.schedule(after: 5) { [weak self] in
            guard let self, self.vodUndoRestore?.id == id else { return }
            self.clearVodUndoRestore()
            self.handlePlaybackEnded()
        }
        vodUndoRestore?.timeout = timer
    }

    /// Called on playing samples only. Ignore stale positions before dispatch,
    /// at EOF, or on the far side of an earlier automatic jump.
    func acceptVodPlaybackSample(position: Double, duration: Double) -> Bool {
        guard let restore = vodUndoRestore else { return true }
        guard restore.timeout != nil, position >= 0, position < duration,
              abs(position - restore.target) <= max(1, model.rate) else { return false }
        clearVodUndoRestore()
        return true
    }

    func applyVodSkip(_ action: VodPlaybackBackend.SkipAction) -> Bool {
        let seconds: Double
        let restoreID: UUID?
        switch action {
        case .seek(let to):
            guard model.phase == .playing, userWantsPlayback else { return false }
            seconds = to
            restoreID = nil
        case .undo(let from):
            seconds = from
            restoreID = UUID()
        case .releaseEnd:
            handlePlaybackEnded()
            return true
        }
        guard !isLiveTransport, !captureService.hasActiveJobs, !hasPlaybackHold, !bufferStatus.isBufferingAhead,
              model.abLoop.start == nil, model.abLoop.end == nil, model.capabilities.canSeek else { return false }
        // Programme marks already use the edited player clock; do not trim them twice.
        if let restoreID {
            clearVodUndoRestore()
            vodUndoRestore = .init(id: restoreID, target: seconds)
        }
        performSeek(.absolute(seconds), precision: .exact, restoringVodUndo: restoreID)
        return true
    }

    private func performSeek(_ target: FlayerSeekTarget, precision: PlaybackSeekPrecision, restoringVodUndo restoreID: UUID?) {
        playingSample = nil
        firstFrameClockSample = nil
        let wasEnded = restoreID != nil && transportHasEnded
        endBufferAheadRestoringPlayback()
        let previousHold = finishHoldPlayback(resume: true, commitRewind: false)
        autoAdvance.cancel()   // seeking back from the end means staying on this item
        captureService.invalidate()
        endedGeneration = nil; webQualityEndedAfterSwitch = nil
        let token = generation
        let effectivePrecision: PlaybackSeekPrecision = {
            if case .absolute = target { return precision }
            return .exact
        }()
        launch { c in
            if let previousHold {
                try await c.afterHoldPlayback(previousHold)
            }
            if let restoreID, c.vodUndoRestore?.id != restoreID { return }
            defer { if let restoreID { c.awaitVodUndoSample(restoreID) } }
            let seconds: Double
            switch target {
            case .absolute(let value): seconds = value
            case .relative(let value): seconds = c.transportPosition + value
            case .percent(let value):
                guard value.isFinite, (0...1).contains(value), let duration = c.model.duration else { throw FlayerError(category: .unsupportedFormat, message: FL("当前媒体不能按百分比定位")) }
                seconds = duration * value
            case .chapter(let index):
                guard c.model.chapters.indices.contains(index) else { throw FlayerError(category: .unsupportedFormat, message: FL("章节不存在")) }
                seconds = c.model.chapters[index].start
            case .frames(let frames):
                guard abs(frames) <= 120 else { throw FlayerError(category: .unsupportedFormat, message: FL("逐帧步数超出范围")) }
                // Stepping needs a ready stream; a quality switch is replacing it.
                if c.webQuality.isSwitching { return }
                if c.model.engine == .mpv {
                    for _ in 0..<abs(frames) { try await c.mpv?.stepFrame(backward: frames < 0) }
                } else { c.avEngine.stepFrame(frames) }
                if frames != 0 { c.recordManualLiveSeek(generation: token) }
                return
            case .liveEdge: return // Intercepted before the ordinary seek path.
            }
            guard seconds.isFinite else { throw FlayerError(category: .unsupportedFormat, message: FL("跳转时间无效")) }
            // During a quality switch the new stream starts at (or is moved to) the target once it is ready.
            c.noteWebQualitySeek(seconds)
            if case .relative(let delta) = target, !c.webQuality.isSwitching {
                if let reason = c.seekRefusalReason { c.reportSeekRefusal(reason); return }
                if c.model.engine == .mpv {
                    let didSeek = try await c.mpv?.seekIfSeekable(by: delta, fallbackAbsolute: seconds)
                    try c.check(token)
                    guard didSeek == true else {
                        c.reportSeekRefusal(c.seekRefusalReason ?? (c.isLiveTransport ? .liveWithoutSeekableWindow : .notSeekable))
                        return
                    }
                } else { c.avEngine.seek(to: seconds) }
            } else if c.model.engine == .mpv {
                try await c.mpvTransport { try await $0.seek(to: seconds, precision: effectivePrecision) }
            } else { c.avEngine.seek(to: seconds) }
            if let restoreID, c.vodUndoRestore?.id == restoreID, token == c.generation,
               c.userWantsPlayback, wasEnded || c.transportHasEnded {
                // play() would restart an ended file at zero. Resume the requested
                // pre-skip point instead, after the seek has reached the engine.
                if c.model.engine == .mpv { try await c.mpvTransport { try await $0.play() } }
                else { c.avEngine.play() }
            }
            c.recordManualLiveSeek(generation: token)
            c.emit(.seeked(to: max(0, seconds)))
        }
    }
    public func setRate(_ value: Double) { setPlaybackRate(value, rememberForVod: true) }
    func setPlaybackRate(_ value: Double, rememberForVod: Bool) {
        guard value.isFinite, (0.0625...16).contains(value) else { return }
        let token = generation, url = originalSource?.url
        let previousHold = finishHoldPlayback()
        launch { c in
            if let previousHold { try await c.afterHoldPlayback(previousHold) }
            try c.check(token)
            if c.model.engine == .mpv { try await c.mpv?.setRate(value) } else { c.avEngine.setRate(Float(value)) }
            try c.check(token)
            if rememberForVod, c.item.stage == .ready, let url, url.scheme == VodURLCodec.scheme { c.vodPlayer?.rememberUserRate(value, url: url) }
            if rememberForVod { c.emit(.rateChanged(value)) }
        }
    }

    // MARK: Temporary playback controls

    private struct PlaybackHold {
        let direction: FlayerHoldDirection
        let generation: UInt64
        let mpv: MPVBackend?
        let nativeGeneration: UInt64?
        let avItem: AVPlayerItem?
        let nativeReverse: Bool
        let planner: FlayerScrubPlanner
    }

    var isLiveTransport: Bool {
        model.live != nil || model.media?.isLive == true || originalSource?.isLiveStream == true
            || (model.engine == .avfoundation && avEngine.currentSource?.isLiveStream == true)
    }

    private func recordManualLiveSeek(generation expected: UInt64) {
        // Invalid/refused seek commands never disarm the next pause → live resume.
        guard expected == generation, isLiveTransport else { return }
        manualLiveTimeshift = generation; followLiveAfterPause = nil
    }

    /// A finite mpv duration on a broadcast can describe only the cached tail.
    /// Rejoin a resolved live room on its selected line, retaining logical identity and the
    /// room's auth/proxy policy. Never seek to "100%" (EOF for some streams) to catch up.
    func returnToLive() {
        guard isLiveTransport, !hasOpenInFlight else { return }
        firstFrameClockSample = nil
        followLiveAfterPause = nil; manualLiveTimeshift = nil
        let token = generation
        userWantsPlayback = true
        guard returningToLive != token else { return }
        let previous = finishHoldPlayback(resume: false, commitRewind: false)
        returningToLive = token
        launch { c in
            defer { if c.returningToLive == token { c.returningToLive = nil } }
            await previous?.value
            try c.check(token)
            guard c.userWantsPlayback else { return }
            if c.model.engine == .mpv, c.liveResolution?.room.isLive == true,
               let current = c.activeLiveCandidate, !c.captureService.hasActiveJobs {
                guard c.liveLoadInProgress == 0, c.model.live?.isReconnecting != true else {
                    // An existing live reload will apply the latest user's transport intent.
                    return
                }
                try await c.switchLegacyLive(variant: current.variantID, line: current.lineID, protectCapture: true)
                return
            }
            // No publisher session to reload, or an active capture that must not be cut.
            // Use a real native seekable interval when one exists, never file length.
            let reached: Bool
            if c.model.engine == .avfoundation {
                reached = c.avEngine.seekToLatestLiveWindow()
                if c.userWantsPlayback { c.avEngine.play() }
            } else if let core = c.mpv, let native = c.nativeGeneration {
                reached = try await core.seekToLatestLiveWindow(generation: native)
                try c.check(token)
                if c.userWantsPlayback { try await core.play() }
            } else { reached = false }
            if !reached { c.reportSeekRefusal(.liveWithoutSeekableWindow) }
        }
    }

    private var liveHoldWindow: ClosedRange<Double>? {
        guard let seekable = model.seekableRange else { return nil }
        if model.engine == .mpv { return seekable }
        guard let buffered = avEngine.liveBufferedWindow else { return nil }
        let lower = max(seekable.lowerBound, buffered.lowerBound)
        let upper = min(seekable.upperBound, buffered.upperBound)
        return lower < upper ? lower...upper : nil
    }

    public func beginHoldPlayback(_ direction: FlayerHoldDirection) -> FlayerHoldOutcome {
        let live = isLiveTransport
        if let reason = FlayerScrubPlanner.refusal(for: direction, phase: model.phase,
            isSwitching: webQuality.isSwitching || liveLoadInProgress > 0, canSeek: model.capabilities.canSeek,
            canChangeRate: model.capabilities.canChangeRate, isLive: live,
            seekableRange: live ? liveHoldWindow : model.seekableRange, cacheSeconds: model.stats?.cacheSeconds, position: model.position) {
            return .refused(reason)
        }
        guard openTask == nil, userWantsPlayback, !transportHasEnded else { return .refused(.notPlaying) }
        guard activeHold == nil, holdCleanup == nil else { return .refused(.alreadyHolding) }
        let engine = model.engine
        let core = engine == .mpv ? mpv : nil
        let item = engine == .avfoundation ? avEngine.player.currentItem : nil
        guard (core != nil && nativeGeneration != nil) || item != nil else { return .refused(.unavailable) }
        let nativeReverse = direction == .backward && item.map { nativeReverseAvailable($0) } == true
        if item != nil, !avEngine.beginPlaybackHold(direction, nativeReverse: nativeReverse) {
            return .refused(.unavailable)
        }
        let hold = PlaybackHold(direction: direction, generation: generation,
                                mpv: core, nativeGeneration: nativeGeneration, avItem: item, nativeReverse: nativeReverse,
                                planner: .init(startPosition: model.position, now: playbackClock))
        if live && direction == .backward { manualLiveTimeshift = generation; followLiveAfterPause = nil }
        activeHold = hold
        holdPlayback.direction = direction
        autoAdvance.cancel()
        if direction == .backward { captureService.invalidate(); endedGeneration = nil }
        holdOperation = Task { [weak self] in
            do {
                if let core, let native = hold.nativeGeneration {
                    try await core.beginPlaybackHold(direction, generation: native)
                }
                try Task.checkCancellation()
                var planner = hold.planner
                if direction == .forward, self?.isLiveTransport == false {
                    return // The engine runs at 2x until the coordinator ends the hold.
                }
                while !Task.isCancelled {
                    try await Task.sleep(for: FlayerScrubPlanner.tickInterval)
                    guard let coordinator = self else { return }
                    if direction == .forward {
                        if coordinator.checkHoldLiveEdge() { return }
                    } else if hold.nativeReverse {
                        if coordinator.avEngine.player.currentTime().seconds <= 0 {
                            _ = coordinator.finishHoldPlayback()
                            return
                        }
                    } else if let target = planner.beginTick() {
                        try await coordinator.applyRewindSeek(hold, to: target)
                        planner.endTick()
                        if target == 0 {
                            _ = coordinator.finishHoldPlayback(commitRewind: false, reachedBeginning: true)
                            return
                        }
                    }
                }
            } catch {
                if !Task.isCancelled {
                    _ = self?.finishHoldPlayback(commitRewind: false, reason: .engineError)
                }
            }
        }
        return .started(rate: FlayerScrubPlanner.rate)
    }

    public func endHoldPlayback() { _ = finishHoldPlayback() }

    /// Finish once, then let the next transport operation act on the restored engine.
    @discardableResult
    private func finishHoldPlayback(resume: Bool = true, commitRewind: Bool = true,
                                    reason: FlayerHoldEndReason? = nil, reachedBeginning: Bool = false) -> Task<Void, Never>? {
        guard let hold = activeHold else {
            // A release may already be awaiting its final AV rewind. Pause, seek
            // or replacement supersedes it even before the player's callback.
            if (!resume || !commitRewind), avEngine.isHoldingPlayback {
                holdCleanup?.cancel()
                avEngine.cancelPendingHoldSeek()
            }
            return holdCleanup
        }
        activeHold = nil
        holdPlayback.direction = nil
        let operation = holdOperation
        operation?.cancel()
        holdOperation = nil
        let shouldSeek = hold.direction == .backward && commitRewind && !hold.nativeReverse && (hold.avItem == nil || resume)
        let finalPosition = shouldSeek ? hold.planner.rewindTarget() : nil
        let cleanup = Task { [weak self] in
            await operation?.value
            guard let self else { return }
            defer { self.holdCleanup = nil }
            var seekedPosition: Double?
            if let finalPosition, (try? await self.applyRewindSeek(hold, to: finalPosition)) != nil {
                seekedPosition = finalPosition
            } else if hold.nativeReverse, commitRewind {
                seekedPosition = self.avEngine.player.currentTime().seconds
            } else if reachedBeginning {
                seekedPosition = 0
            }
            let shouldResume = resume && hold.generation == self.generation && self.userWantsPlayback
            var completionReason = reason
            if let core = hold.mpv, let native = hold.nativeGeneration {
                do { try await core.endPlaybackHold(generation: native, resume: shouldResume) }
                catch { completionReason = .engineError }
            } else if self.avEngine.player.currentItem === hold.avItem {
                self.avEngine.endPlaybackHold(resume: shouldResume)
            }
            guard hold.generation == self.generation else { return }
            if let seekedPosition, seekedPosition.isFinite { self.emit(.seeked(to: seekedPosition)) }
            if let completionReason { self.emit(.message(completionReason.message, symbol: nil)) }
        }
        holdCleanup = cleanup
        return cleanup
    }

    private func afterHoldPlayback(_ cleanup: Task<Void, Never>) async throws {
        let token = generation
        await cleanup.value
        try check(token)
    }

    func waitForHoldPlaybackToFinish() async { await holdCleanup?.value }

    func waitForForwardHoldActivation() async {
        if activeHold?.direction == .forward, !isLiveTransport { await holdOperation?.value }
    }

    private func applyRewindSeek(_ hold: PlaybackHold, to target: Double) async throws {
        guard hold.generation == generation else { throw CancellationError() }
        if let core = hold.mpv, let native = hold.nativeGeneration {
            try await core.seekDuringPlaybackHold(to: target, generation: native)
        } else {
            guard avEngine.player.currentItem === hold.avItem, await avEngine.seekDuringPlaybackHold(to: target) else {
                throw CancellationError()
            }
        }
    }

    private func checkHoldLiveEdge() -> Bool {
        guard activeHold?.direction == .forward, isLiveTransport else { return false }
        let window = liveHoldWindow
        let lead = FlayerScrubPlanner.liveBufferLead(seekableRange: window,
                                                     cacheSeconds: model.stats?.cacheSeconds, position: model.position)
        if lead != nil && !FlayerScrubPlanner.reachedLiveEdge(seekableRange: window,
            cacheSeconds: model.stats?.cacheSeconds, position: model.position) { return false }
        finishHoldPlayback(reason: lead == nil ? nil : .liveEdge)
        return true
    }

    func updateHoldPlayback(for phase: FlayerPhase) {
        switch phase {
        case .idle, .ended, .failed:
            finishHoldPlayback(resume: false, commitRewind: false)
        default:
            _ = checkHoldLiveEdge()
        }
    }

    public func setVolume(_ value: Double) { setVolume(value, announce: true) }
    /// `announce: false` applies a value nobody just asked for (the stored volume at launch, a launch switch): the
    /// same change without the `.volumeChanged` event that raises the volume toast.
    func setVolume(_ value: Double, announce: Bool) {
        guard value.isFinite else { return }
        let clamped = min(model.engine == .mpv ? 2 : 1, max(0, value))
        if model.engine == .mpv, let core = mpv {
            launch { c in
                try await core.setVolume(clamped * 100)
                if announce { c.emit(.volumeChanged(clamped, muted: c.model.isMuted)) }
            }
            return
        }
        if model.engine == .avfoundation { avEngine.volume = Float(clamped) }
        // Before the first open there is no native snapshot to report the volume.
        model.volume = clamped
        if announce { emit(.volumeChanged(clamped, muted: model.isMuted)) }
    }
    public func setMuted(_ value: Bool) {
        if model.engine == .mpv, let core = mpv {
            launch { _ in try await core.setMuted(value) }
            return
        }
        if model.engine == .avfoundation { avEngine.muted = value }
        model.isMuted = value
    }
    public func setABLoop(_ loop: FlayerABLoop) {
        launch { c in
            if c.model.engine == .mpv { try await c.mpv?.setABLoop(start: loop.start, end: loop.end) }
            else if let start = loop.start, let end = loop.end { c.avEngine.setABRepeat(start: start, end: end) }
            else { c.avEngine.clearABRepeat() }
            c.model.abLoop = loop
        }
    }
    /// For a menu/automation retaining a published track list. True means dispatched, not decoder-confirmed.
    @discardableResult public func select(track: FlayerTrackID?, kind: FlayerTrackKind, forGeneration expected: UInt64) -> Bool {
        guard generation == expected, item.stage == .ready,
              track.map({ id in id.kind == kind && model.tracks.contains(where: { $0.id == id }) }) ?? true else { return false }
        select(track: track, kind: kind)
        return true
    }
    public func select(track: FlayerTrackID?, kind: FlayerTrackKind) {
        let usable = (kind == .audio || kind == .subtitle) && (track == nil || (track?.kind == kind && track.flatMap { Int($0.raw) } != nil))
        let context = usable ? liveSeriesContext() : nil
        if usable { holdSeriesTrack(kind) }
        let fence = MPVPropertyTransactionFence()
        if let context { context.pending[kind]=fence }
        let native = nativeGeneration
        if kind == .subtitle { noteSubtitleSelection() }
        if kind != .subtitle { captureService.invalidate() }
        // A quality switch replacing the stream selects the choice in the stream it leaves playing.
        if track == nil || track?.kind == kind, noteWebQualityTrackChoice(track, kind: kind == .subtitle ? "sub" : kind.rawValue) { return }
        launch { c in
            guard track == nil || track?.kind == kind else { throw FlayerError(category: .unsupportedFormat, message: FL("轨道类型不匹配")) }
            defer { if let context, context.pending[kind] === fence { context.pending[kind]=nil } }
            if let context, c.currentSeriesScope(context), !fence.isCancelled {
                let chosen: SeriesTrackChoice?
                if c.model.engine == .mpv, let core=c.mpv, let native {
                    chosen=try await core.selectSeriesFileTrack(kind,id:track,expected:native,fence:fence)
                } else if c.model.engine == .avfoundation, let item=c.avEngine.player.currentItem {
                    let ch: AVMediaCharacteristic = kind == .audio ? .audible : .legible
                    guard track != nil || item.asset.mediaSelectionGroup(forMediaCharacteristic:ch)?.allowsEmptySelection == true else { return }
                    let candidates = c.avSeriesTracks(item)
                    try c.selectAVTrack(track, kind:kind)
                    chosen = track == nil ? .off : candidates.first(where: { $0.id == track })?.signature.map(SeriesTrackChoice.match)
                } else { return }
                if !fence.isCancelled { c.persistSeriesPick(chosen,kind:kind,context:context) }
            } else if context != nil { return } // stale generation, privacy change, or superseded deliberate choice
            else if usable, c.configuration.rememberSeriesTracks, c.model.engine == .mpv, let core=c.mpv, let native {
                // The private/unknown-show path is still file-local, but does not read or write a preference.
                _ = try await core.selectSeriesFileTrack(kind,id:track,expected:native,fence:fence)
            } else if c.model.engine == .mpv { try await c.mpv?.selectTrack(kind: kind == .subtitle ? "sub" : kind.rawValue, id: track.flatMap { Int($0.raw) }) }
            else { try c.selectAVTrack(track, kind: kind) }
            if kind == .subtitle, c.model.engine == .mpv {
                try? await Task.sleep(nanoseconds: 150_000_000)
                await c.commandRuntime?.videoService?.subtitleSelectionChanged()
            }
        }
    }
    public func selectSecondarySubtitle(_ track: FlayerTrackID?) {
        noteSubtitleSelection()
        if noteWebQualityTrackChoice(track, kind: "secondary-sub") { return }
        launch { c in
            guard c.model.engine == .mpv else { throw FlayerError(category: .unsupportedFormat, message: FL("当前内核不支持次字幕"), recoveries: [.switchEngine(.mpv)]) }
            try await c.mpv?.selectTrack(kind: "secondary-sub", id: track.flatMap { Int($0.raw) })
        }
    }
    public func addExternalTrack(_ url: URL, kind: FlayerTrackKind) async throws {
        _ = try await addExternalTrack(url, kind: kind, expectedGeneration: generation)
    }

    /// Bind a delayed external-track request to the media it was selected for. An
    /// intentional system-engine reopen is the only allowed generation transition.
    @discardableResult
    func addExternalTrack(_ url: URL, kind: FlayerTrackKind, expectedGeneration token: UInt64) async throws -> UInt64 {
        try check(token)
        var committed = token
        if kind == .subtitle { noteSubtitleSelection() }
        guard url.isFileURL, FileManager.default.fileExists(atPath: url.path) else { throw FlayerError(category: .fileNotFound, message: FL("外部轨道文件不存在")) }
        if kind == .audio || kind == .subtitle { holdSeriesTrack(kind) }
        // A quality switch is replacing the stream: mpv rejects tracks while it loads the new one, and the
        // switch restores only what it carried. The track goes to the stream the switch leaves playing.
        try await waitForWebQualitySwitch()
        try check(token)
        if model.engine == .mpv {
            if kind == .subtitle {
                if let core = mpv {
                    try await loadManualSubtitle(url, on: core, expectedGeneration: token)
                    try check(token)
                    await reportSkippedFonts(core)
                }
            }
            else if kind == .audio { try await mpv?.performCommand(["audio-add", url.path, "select"]) }
            else { throw FlayerError(category: .unsupportedFormat, message: FL("不支持添加外部视频轨")) }
        } else if kind == .subtitle, let source = originalSource, !source.isImage {
            if sourceHDR.dolbyVisionNeedsReshaping {
                // mpv cannot reshape Dolby Vision, so the switch is the user's choice; it brings this subtitle along.
                let held = subtitlesAwaitingMPV?.generation == generation ? subtitlesAwaitingMPV?.urls ?? [] : []
                subtitlesAwaitingMPV = (generation, held + [url])
                throw FlayerError(category: .unsupportedFormat, message: FL("杜比视界视频由系统内核播放；外挂字幕需要 mpv 内核，但 mpv 无法还原杜比视界的颜色"),
                                  recoveries: [.switchEngine(.mpv)])
            }
            // AVPlayerLayer cannot draw external styled subtitles: reopen in mpv at the same position with this subtitle.
            let hdr = model.media.map { $0.hdr != .sdr } ?? false
            emit(.message(hdr ? FL("已切换到 mpv 内核以渲染特效字幕（HDR 将以色调映射方式显示）") : FL("已切换到 mpv 内核以渲染特效字幕"), symbol: "captions.bubble"))
            committed = token &+ 1
            try await switchEngine(.mpv, carrying: [url], expectedGeneration: token)
        } else if kind == .subtitle {
            throw FlayerError(category: .unsupportedFormat, message: FL("当前显示面未接入复杂外挂字幕，请切换至 mpv"), recoveries: [.switchEngine(.mpv)])
        } else { throw FlayerError(category: .unsupportedFormat, message: FL("当前内核不支持此类外挂轨道"), recoveries: [.switchEngine(.mpv)]) }
        try check(committed)
        return committed
    }
    public func setSubtitleDelay(_ seconds: Double) {
        guard seconds.isFinite else { return }
        launch { c in
            guard c.model.engine == .mpv else { throw FlayerError(category: .unsupportedFormat, message: FL("当前内核不支持字幕延迟调整"), recoveries: [.switchEngine(.mpv)]) }
            try await c.mpv?.setSubtitleDelay(seconds); c.emit(.delayChanged(.subtitle, seconds: seconds))
        }
    }
    public func setAudioDelay(_ seconds: Double) {
        guard seconds.isFinite else { return }
        launch { c in
            if c.model.engine == .mpv { c.userAudioDelay = seconds; try await c.mpv?.setProperty("audio-delay", double: c.audioDelayWritten(user: seconds)) }
            else { throw FlayerError(category: .unsupportedFormat, message: FL("当前内核不支持音频延迟调整"), recoveries: [.switchEngine(.mpv)]) }
            c.emit(.delayChanged(.audio, seconds: seconds))
            c.commandRuntime?.mediaService?.audioDelayChanged(seconds)
        }
    }
    public func switchEngine(_ engine: FlayerEngineKind) async throws { try await switchEngine(engine, carrying: []) }
    /// `subtitles` are loaded into the reopened file (mpv only).
    func switchEngine(_ engine: FlayerEngineKind, carrying subtitles: [URL], expectedGeneration: UInt64? = nil) async throws {
        if let expectedGeneration { try check(expectedGeneration) }
        guard originalSource?.kind != .virtual || engine == .mpv else {
            throw FlayerError(category: .unsupportedFormat, message: originalSource?.isMergedTimeline == true ? FL("合并时间线使用 mpv 内核") : FL("媒体服务器的流使用 mpv 内核"))
        }
        guard let source = originalSource else { configuration.defaultEngine = engine; return }
        var subtitles = subtitles
        if engine == .mpv, model.engine != .mpv, let held = subtitlesAwaitingMPV, held.generation == generation { subtitles = held.urls + subtitles }
        subtitlesAwaitingMPV = nil
        // During a quality switch the model can describe the stream being replaced or the new item's start.
        let position = vodSourceSeconds(atPlayerTime: transportPosition), autoplay = userWantsPlayback
        let rate = model.rate, volume = model.volume, muted = model.isMuted
        try await open(.init(source: .url(source.url), autoplay: autoplay, startTime: position, enginePreference: engine),
                       attachingSubtitles: subtitles, expectedGeneration: expectedGeneration)
        if let expectedGeneration { try check(expectedGeneration &+ 1) }
        if engine == .mpv {
            try await mpv?.setRate(rate); try await mpv?.setVolume(volume * 100); try await mpv?.setMuted(muted)
        } else { avEngine.setRate(Float(rate)); avEngine.volume = Float(min(1, volume)); avEngine.muted = muted }
    }

    public func snapshot(_ options: FlayerSnapshotOptions) async throws -> URL {
        let system = commandRuntime?.systemService
        let folder = options.destinationFolder ?? system?.captureFolder(.image)
            ?? FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first!.appendingPathComponent("Flayer", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = system?.reserveCaptureFileName(extension: "png") ?? "Flayer-" + UUID().uuidString + ".png"
        defer { system?.releaseCaptureFileName(name) }
        let destination = folder.appendingPathComponent(name)
        let url = try await captureService.snapshot(.init(destination: destination, includeSubtitles: options.includeSubtitles,
                                                          correctAspect: system?.preferences.imageCorrectAspect ?? true))
        if options.copyToPasteboard, let image = NSImage(contentsOf: url) { NSPasteboard.general.clearContents(); NSPasteboard.general.writeObjects([image]) }
        return url
    }
    func snapshotDidSave(_ url: URL) { emit(.snapshotSaved(url)); commandRuntime?.systemService?.noteCapture(url) }
    public func thumbnail(at seconds: Double, maxPixelWidth: Int) async -> CGImage? {
        guard item.stage == .loading || item.stage == .ready,
              let source = originalSource, !item.isLive, model.media?.isLive != true else { return nil }
        // A network item: only from bytes the cache already holds, never over the network.
        guard source.isLocalFile else { return await remoteCacheThumbnail(at: seconds, maxPixelWidth: maxPixelWidth) }
        let token = generation
        let image = await thumbnails.thumbnail(url: source.url, seconds: seconds, maxPixelWidth: maxPixelWidth, generation: token)
        guard token == generation, item.stage == .loading || item.stage == .ready else { return nil }
        return image
    }
    public func startPictureInPicture() async throws {
        if model.engine == .avfoundation { try await pictureInPicture.start(avLayer: container.playerLayer, renderer: nil) }
        else {
            guard let core = mpv, !configuration.softwareRendering else { throw FlayerError(category: .unsupportedFormat, message: FL("当前显示面不支持画中画")) }
            container.installPiPSource(pictureInPicture.sampleLayer)
            try await pictureInPicture.start(avLayer: nil, renderer: core.renderer)
        }
    }
    public var isPictureInPictureActive: Bool { pictureInPicture.isActive }
    public func stopPictureInPicture() { pictureInPicture.stop() }
    public func exportSubtitleTrack(_ track: FlayerTrackID) async throws -> URL {
        guard track.kind == .subtitle else {
            throw FlayerError(category: .unsupportedFormat, message: FL("请先打开包含文本字幕的本地媒体"))
        }
        switch item.stage {
        case .resolving, .loading: throw TranscriptionInputError.loading
        case .failed: throw TranscriptionInputError.failed
        case .none, .ready: break
        }
        guard let source = originalSource else {
            throw FlayerError(category: .unsupportedFormat, message: FL("请先打开包含文本字幕的本地媒体"))
        }
        func existingExternalFile(_ url: URL) throws -> URL {
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw FlayerError(category: .fileNotFound, message: FL("外挂字幕文件不存在"))
            }
            return url
        }
        let token = generation
        let index: Int, codec: String
        if model.engine == .mpv, let core = mpv {
            let snapshot = await core.playbackSnapshot()
            try check(token)
            guard let raw = Int(track.raw), let selected = snapshot.tracks.first(where: { $0.kind == "sub" && $0.id == raw }) else {
                throw FlayerError(category: .unsupportedFormat, message: FL("字幕轨道已变化，请重新选择"))
            }
            if selected.external, let name = selected.externalFilename, name.hasPrefix("/") {
                return try existingExternalFile(URL(fileURLWithPath: name))
            }
            guard source.isLocalFile else { throw Self.remoteEmbeddedSubtitleExportError() }
            guard let ffIndex = selected.ffIndex else { throw FlayerError(category: .unsupportedFormat, message: FL("该字幕轨没有可导出的流编号")) }
            index = ffIndex; codec = selected.codec
        } else {
            if let url = externalSubtitlePaths[track] { return try existingExternalFile(url) }
            guard source.isLocalFile else { throw Self.remoteEmbeddedSubtitleExportError() }
            guard let ordinal = Int(track.raw), ordinal >= 0 else { throw FlayerError(category: .unsupportedFormat, message: FL("字幕轨编号无效")) }
            let ffprobe = BackendToolLocator.executable("ffprobe")
            guard let ffprobe else { throw FlayerError(category: .engineUnavailable, message: FL("未找到字幕流探测组件"), recoveries: [.installDependency("ffprobe")]) }
            let result = try await BackendProcess.run(executable: ffprobe, arguments: ["-v","error","-select_streams","s","-show_entries","stream=index,codec_name","-of","json",source.url.path], timeout: 15)
            guard result.status == 0, let object = try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any],
                  let streams = object["streams"] as? [[String: Any]], streams.indices.contains(ordinal),
                  let raw = streams[ordinal]["index"] as? Int, let name = streams[ordinal]["codec_name"] as? String else {
                throw FlayerError(category: .unsupportedFormat, message: FL("无法确定该字幕轨的流编号"))
            }
            index = raw; codec = name
        }
        try check(token)
        let exporter = try subtitleExporter ?? EmbeddedSubtitleExporter()
        subtitleExporter = exporter
        let output = try await exporter.export(mediaURL: source.url, streamIndex: index, codec: codec)
        try check(token)
        return output
    }

    private static func remoteEmbeddedSubtitleExportError() -> FlayerError {
        FlayerError(category: .unsupportedFormat, message: SubtitleActionAvailability.remoteEmbeddedTrackReason)
    }
    /// Only the exact existing row of a ready, lease-backed item can take this narrow shortcut.
    var currentOfflineFavoriteState: Bool? {
        guard let selection = offlineSelection, offlineBacking?.lease.identity == selection.identity, item.stage == .ready,
              (try? selection.logicalSource(in: library, drives: drives)) != nil else { return nil }
        return library.isFavorite(url: selection.original)
    }
    func toggleCurrentOfflineFavoriteIfNeeded() throws -> Bool? {
        guard let selection = offlineSelection, offlineBacking != nil, item.stage == .ready else { return nil }
        return try selection.toggleFavorite(in: library)
    }
    public func addBookmark(title: String?) {
        guard let source = originalSource else { return }
        let label = title ?? PlayerTime.string(from: model.position)
        let saved: LibraryBookmark?
        if let offline = offlineSelection, offlineBacking != nil, item.stage == .ready {
            saved = try? offline.addBookmark(in: library, time: model.position, title: label)
        } else if source.isLocalFile { saved = library.addBookmark(url: source.url, time: model.position, title: label) }
        else { return }
        if let saved {
            let id = UUID(); bookIDs[id] = saved.id
            model.bookmarks.append(.init(id: id, title: label, time: model.position))
        }
    }
    public func removeBookmark(_ id: UUID) { if let raw = bookIDs.removeValue(forKey: id) { library.removeBookmark(id: raw) }; model.bookmarks.removeAll { $0.id == id } }

    public func selectLiveVariant(_ id: String) async throws { try await switchLegacyLive(variant: id, line: nil) }
    public func selectLiveLine(_ id: String) async throws { try await switchLegacyLive(variant: nil, line: id) }

    // MARK: Web video quality

    /// Plays the open web video at the quality of `entryID` from `webQuality.entries` (nil: automatic,
    /// the resolver's choice) on the current engine, at the current position, keeping the pause state,
    /// speed, volume and the subtitle and audio choices. A signed address about to expire is resolved
    /// again first. A stream that does not start is replaced by the one that played before, and the
    /// error says so. A newer switch or open supersedes this one (CancellationError). The choice is
    /// remembered for later web videos in this run.
    public func selectWebQuality(_ entryID: String?) async throws {
        let (resolution, page) = try webQualityContext()
        let choice: WebVideoQualityChoice
        if let entryID {
            guard let entry = webQuality.entries.first(where: { $0.id == entryID }) else {
                throw FlayerError(category: .liveNoPlayableStream, message: FL("所选清晰度已不可用"))
            }
            choice = .resolution(height: entry.height, framesPerSecond: entry.framesPerSecond)
        } else { choice = .automatic }
        try await switchWebQuality(to: choice, in: resolution, page: page)
    }
    /// Whether the failure shown is a quality switch that failed together with the way back, with nothing
    /// playing (`webQualityLostCarry`): 重试 then runs the switch again (`retryLostWebQualitySwitch`)
    /// instead of opening the page again from the start.
    var hasLostWebQualitySwitch: Bool {
        guard case .failed = model.phase, openTask == nil, let lost = webQualityLostCarry else { return false }
        return lost.generation == generation
    }
    /// 重试 after a lost quality switch: plays the choice in effect (the checked entry) again where the video
    /// was, with the pause state, the subtitle and audio files and the track choices the switch carried.
    func retryLostWebQualitySwitch() async throws {
        let (resolution, page) = try webQualityContext()
        try await switchWebQuality(to: webQuality.choice, in: resolution, page: page)
    }
    /// What a quality switch plays from: the resolution of the open web video and its page.
    private func webQualityContext() throws -> (LiveRoomResolution, URL) {
        guard openTask == nil else {
            throw FlayerError(category: .unsupportedFormat, message: FL("视频正在打开，请稍后再切换清晰度"))
        }
        guard model.live == nil, let resolution = liveResolution, let page = originalSource?.url, webQuality.isAvailable else {
            throw FlayerError(category: .unsupportedFormat, message: FL("当前视频没有可选的清晰度"))
        }
        return (resolution, page)
    }
    private func switchWebQuality(to choice: WebVideoQualityChoice, in resolution: LiveRoomResolution, page: URL) async throws {
        // Checked before this switch supersedes one in progress, which then finishes undisturbed.
        var target = try webQualityTarget(for: choice, in: resolution)
        // A pick is made on this video, as a seek is: the end-of-item countdown does not open the next one.
        autoAdvance.cancel()
        let inFlight = webQuality.isSwitching
        webQualityRevision &+= 1
        let token = generation, revision = webQualityRevision
        func current() throws { try check(token); guard revision == webQualityRevision else { throw CancellationError() } }
        // The switch in progress has started replacing the stream when it recorded what it carries over.
        let replacing = inFlight ? webQualityCarry.flatMap { $0.generation == token ? $0.state : nil } : nil
        // A seek is recorded for the switch in progress only; none can be left from another.
        if !inFlight { webQualityPendingSeek = nil }
        webQuality.isSwitching = true
        defer {
            if generation == token, revision == webQualityRevision {
                webQuality.isSwitching = false; webQuality.endedWhileSwitching = nil; webQualityCarry = nil; webQualityPendingSeek = nil
                reopenCachedAVFoundationForAirPlay()
            }
        }
        if let cleanup = finishHoldPlayback() {
            await cleanup.value
            try current()
        }
        var source = resolution
        var browserCookieReadFailure = source.browserCookieReadFailure
        defer {
            if revision == webQualityRevision { announceBrowserCookieReadFailure(browserCookieReadFailure, token: token) }
        }
        let previous = activeLiveCandidate
        // What the switch falls back to: the stream before it, at its address in the resolution this
        // switch plays from (a superseded switch may have resolved the page again since it started).
        var fallback = previous.map { WebVideoQualityCatalog.counterpart(of: $0, in: resolution, options: liveRankingOptions) }
        var label = WebVideoQualityCatalog.entryID(of: target) ?? FL("自动画质")
        // What plays already needs no reload, unless a switch in progress has started replacing it
        // or nothing plays any more (a failed stream or switch).
        let stalled: Bool = { if case .failed = model.phase { return true }; return model.phase == .idle }()
        guard replacing != nil || stalled || target.id != previous?.id else {
            webQualityChoice = choice; webQuality.choice = choice
            return
        }
        if Self.needsFreshAddress(target, resolvedAt: resolution.resolvedAt) {
            do {
                let fresh = try await liveResolver.resolve(url: page, policy: livePolicy, options: liveRankingOptions, nonLivePolicy: .best)
                try current()
                browserCookieReadFailure = fresh.browserCookieReadFailure
                guard fresh.room.isLive != true else { throw FlayerError(category: .liveNoPlayableStream, message: FL("所选清晰度已不可用")) }
                let freshTarget = try webQualityTarget(for: choice, in: fresh)
                source = fresh; liveResolution = fresh; target = freshTarget
                label = WebVideoQualityCatalog.entryID(of: target) ?? FL("自动画质")
                // The stream before shares the expiring lease; its fresh address is the one to come back to.
                fallback = previous.map { WebVideoQualityCatalog.counterpart(of: $0, in: fresh, options: liveRankingOptions) }
                webQuality.publish(fresh, choice: webQuality.choice, playing: fallback, options: liveRankingOptions)
            } catch {
                try current()
                let failure = mapError(error)
                // Nothing has been replaced: the stream playing now stays.
                guard let replacing, let fallback else { throw failure }
                // The superseded switch left its half-loaded stream in the player.
                try await fallBackFromWebQuality(to: fallback, from: source, carrying: replacing, label: label, failure: failure, check: current)
            }
        }
        let carried: WebQualityCarryOver
        // With the track choices made since the switch in progress took it.
        if let replacing { carried = currentWebQualityCarry(replacing) }
        else if stalled, let lost = webQualityLostCarry, lost.generation == token { carried = lost.state }
        else {
            // A recording ends first, so the carried position is where the stream got to meanwhile.
            await stopRecordingBeforeWebQualitySwitch(); try current()
            carried = await webQualityCarryOver(); try current()
        }
        webQualityCarry = (token, carried)
        webQuality.endedWhileSwitching = carried.ended && webQualitySeekTarget == nil
        do {
            try await loadWebCandidate(target, carrying: carried, check: current)
        } catch {
            // Superseded: the newer switch or open owns the player now.
            try current()
            let failure = mapError(error)
            if failure.category == .cancelled { throw failure }
            guard let fallback else { loseWebQualitySwitch(carried, failure: failure); throw failure }
            try await fallBackFromWebQuality(to: fallback, from: source, carrying: carried, label: label, failure: failure, check: current)
        }
        if let hook = webQualityWillCommit { await hook() }
        // Superseded during the last steps of the load: the newer switch or open owns the state.
        try current()
        webQualityLostCarry = nil
        keepEndedAfterWebQualitySwitch(at: carried.position)
        activeLiveCandidate = target
        webQualityChoice = choice
        webQuality.publish(source, choice: choice, playing: target, options: liveRankingOptions)
        didSwitchWebStream(to: target)
        // The switch replaced mpv's queue: the next local item is preloaded again, as after an open.
        refreshNativePreload()
        // On the system engine the choice can play another quality (one that carries its own audio).
        if model.engine == .avfoundation, let used = WebVideoQualityCatalog.entryID(of: target),
           let wanted = WebVideoQualityCatalog.entryID(of: WebVideoQualityCatalog.candidate(for: choice, in: source, options: liveRankingOptions)),
           wanted != used {
            emit(.message(FL("系统内核无法播放 \(wanted)，已改用 \(used)"), symbol: "exclamationmark.triangle"))
        } else {
            emit(.message(FL("清晰度：\(label)"), symbol: "sparkles.tv"))
        }
    }
    /// 网页视频默认清晰度 changed in Settings: later web videos start at it, also when a quality
    /// was picked earlier in this run. The video playing now keeps its quality.
    public func setWebVideoQualityDefault(_ choice: WebVideoQualityChoice) {
        configuration.webVideoQuality = choice
        webQualityChoice = nil
    }
    /// A signed address that expires sooner than this is resolved again before a switch uses it.
    nonisolated static let webQualityExpiryMargin: TimeInterval = 60
    /// How long an address that reports no expiry is trusted: YouTube's leases last about six hours.
    nonisolated static let webQualityUnleasedLifetime: TimeInterval = 2 * 3600
    /// Whether a switch resolves the page again before it uses `candidate`: its address expires within
    /// `webQualityExpiryMargin`, or it reports no expiry and the page was resolved long ago.
    nonisolated static func needsFreshAddress(_ candidate: LiveStreamCandidate, resolvedAt: Date, now: Date = Date()) -> Bool {
        if let expiry = candidate.expiresAt { return expiry.timeIntervalSince(now) < webQualityExpiryMargin }
        return now.timeIntervalSince(resolvedAt) > webQualityUnleasedLifetime
    }
    /// The rendition `choice` plays on the current engine. The system engine plays one URL, so it
    /// needs a rendition that carries its own audio. The automatic choice, and the choice in effect,
    /// resolve as an open on that engine resolves them (`systemOpenCandidate`: the nearest quality
    /// that has one); another quality without one is refused before anything changes.
    private func webQualityTarget(for choice: WebVideoQualityChoice, in resolution: LiveRoomResolution) throws -> LiveStreamCandidate {
        let preferred = WebVideoQualityCatalog.candidate(for: choice, in: resolution, options: liveRankingOptions)
        // What plays now stays acceptable however it was opened.
        guard model.engine == .avfoundation, preferred.id != activeLiveCandidate?.id else { return preferred }
        // The choice in effect is the checked entry, also when it names no frame rate (网页视频默认清晰度)
        // or another frame-rate class than the entries offer.
        let entries = WebVideoQualityCatalog.entries(resolution.candidates, options: liveRankingOptions)
        let picked = WebVideoQualityCatalog.entry(for: choice, in: entries)?.id
        let inEffect = picked != nil && picked == WebVideoQualityCatalog.entry(for: webQuality.choice, in: entries)?.id
        if choice == .automatic || inEffect,
           let opened = WebVideoQualityCatalog.systemOpenCandidate(for: choice, in: resolution, options: liveRankingOptions) { return opened }
        guard let candidate = WebVideoQualityCatalog.systemCandidate(for: choice, in: resolution, options: liveRankingOptions) else {
            throw FlayerError(category: .unsupportedFormat, message: FL("系统内核无法播放这一清晰度（音视频分开传输），请改用 mpv 内核"),
                              recoveries: [.switchEngine(.mpv)])
        }
        return candidate
    }
    /// After `label` did not start: loads `fallback` (what played before) and throws the error that
    /// says so. When that does not start either, the player is left failed with a retry.
    private func fallBackFromWebQuality(to fallback: LiveStreamCandidate, from source: LiveRoomResolution, carrying carried: WebQualityCarryOver,
                                        label: String, failure: FlayerError, check current: () throws -> Void) async throws -> Never {
        let previousLabel = WebVideoQualityCatalog.entryID(of: fallback) ?? FL("原清晰度")
        do { try await loadWebCandidate(fallback, carrying: carried, check: current) }
        catch {
            try current()
            let lost = FlayerError(category: failure.category, message: FL("无法切换到 \(label)，也无法恢复原清晰度"),
                                   detail: failure.detail ?? failure.message, recoveries: [.retry])
            loseWebQualitySwitch(carried, failure: lost)
            throw lost
        }
        try current()
        webQualityLostCarry = nil
        keepEndedAfterWebQualitySwitch(at: carried.position)
        activeLiveCandidate = fallback
        webQuality.publish(source, choice: webQuality.choice, playing: fallback, options: liveRankingOptions)
        didSwitchWebStream(to: fallback)
        refreshNativePreload()
        throw FlayerError(category: failure.category, message: FL("无法切换到 \(label)，已恢复 \(previousLabel)"),
                          detail: failure.detail ?? failure.message)
    }
    /// The AirPlay offer follows the stream that plays now (its container and separate audio).
    private func didSwitchWebStream(to candidate: LiveStreamCandidate) {
        var playable = MediaSource(url: candidate.url, kind: .url, title: liveResolution?.room.title ?? "")
        playable.headers = candidate.headers; playable.audioURL = candidate.audioURL
        if let notice = route.didSelect(engine: model.engine, facts: AirPlaySourceFacts(source: playable, isLiveRoom: true)) {
            emit(.message(notice, symbol: "airplayvideo"))
        }
    }
    /// Where a seek made during a quality switch lands; the new stream starts there.
    private var webQualitySeekTarget: Double? { webQualityPendingSeek.flatMap { $0.generation == generation ? $0.seconds : nil } }
    /// Records a seek for the quality switch in progress once it has taken what it carries over. Before
    /// that (while it resolves the page again) the playing stream takes the seek and keeps playing, and
    /// the carry reads where it got to.
    private func noteWebQualitySeek(_ seconds: Double) {
        guard webQuality.isSwitching, let carry = webQualityCarry, carry.generation == generation else { return }
        webQualityPendingSeek = (generation, max(0, seconds))
        // Moved from the end: the video no longer counts as ended.
        if webQuality.endedWhileSwitching == true { webQuality.endedWhileSwitching = false }
    }
    /// Records a track choice for the quality switch in progress once it has taken what it carries over:
    /// the menus still list the stream being replaced while mpv loads the next one, and the switch selects
    /// what it carries there. The choice is carried by file, or by language and title, as the selection
    /// from before the switch is, and the model shows it at once (the check marks, and the toggle and cycle
    /// commands that read the selection). True when recorded for the switch to select; false once the
    /// switch has adopted the new stream the menus list, so the choice goes to mpv too (a switch that
    /// supersedes this one still carries it).
    private func noteWebQualityTrackChoice(_ track: FlayerTrackID?, kind: String) -> Bool {
        guard webQuality.isSwitching, model.engine == .mpv, var carry = webQualityCarry, carry.generation == generation else { return false }
        var chosen: MPVTrack?
        if let track {
            let listed = kind == "secondary-sub" ? "sub" : kind
            guard let id = Int(track.raw), let found = carry.state.tracks.first(where: { $0.kind == listed && $0.id == id }) else { return false }
            chosen = found
        }
        let reference = chosen.map(WebQualityCarryOver.reference)
        switch kind {
        case "sub": carry.state.primarySubtitle = reference
        case "secondary-sub": carry.state.secondarySubtitle = reference
        case "audio":
            // The stream's own separate audio is no file to carry: the next rendition brings its own.
            if case .file(let path) = reference, !carry.state.audioFiles.contains(path) { carry.state.audio = nil }
            else { carry.state.audio = reference }
            carry.state.audioOff = track == nil
        default: return false
        }
        webQualityCarry = carry
        guard !webQualityTracksAdopted else { return false }
        switch kind {
        case "sub": model.selectedTracks[.subtitle] = track
        case "secondary-sub": model.secondarySubtitle = track
        default: model.selectedTracks[.audio] = track
        }
        return true
    }
    /// What the switch in progress carries: `carried`, with the track choices made since it was taken.
    private func currentWebQualityCarry(_ carried: WebQualityCarryOver) -> WebQualityCarryOver {
        webQualityCarry.flatMap { $0.generation == generation ? $0.state : nil } ?? carried
    }
    /// A switch failed with nothing playing: what it carried, with the track choices and the seek made
    /// during it, is kept for the next pick and for an engine switch (`transportPosition`).
    private func keepLostWebQualityCarry(_ carried: WebQualityCarryOver) {
        var lost = currentWebQualityCarry(carried)
        if let seek = webQualitySeekTarget { lost.position = seek; lost.ended = false }
        webQualityLostCarry = (generation, lost)
    }
    /// The switch has its stream playing: a video that counted as ended through it stays ended when the
    /// new stream starts at its end (`position`, the carried one). A video that ended before its end (the
    /// stream broke off) plays on from there in the new stream and is not ended any more.
    private func keepEndedAfterWebQualitySwitch(at position: Double) {
        guard webQuality.endedWhileSwitching == true else { return }
        let duration = model.engine == .mpv ? model.duration ?? 0 : avEngine.duration
        if duration > 0, position >= duration - Self.webQualityEndMargin { webQualityEndedAfterSwitch = generation }
    }
    /// How close to its end the new stream of a switch starts for a video that had ended to stay ended.
    nonisolated static let webQualityEndMargin: TimeInterval = 1.5
    /// A switch failed with nothing playing: the error stays on screen with what the switch carried kept
    /// (`keepLostWebQualityCarry`). The system engine's failed item is unloaded, as after a failed open:
    /// left loaded, Play would start waiting for it under a 正在载入… that nothing ends.
    private func loseWebQualitySwitch(_ carried: WebQualityCarryOver, failure: FlayerError) {
        keepLostWebQualityCarry(carried)
        if model.engine == .avfoundation { avEngine.unload() }
        model.phase = .failed(failure)
    }
    /// Returns once no quality switch is replacing the stream (it has committed, fallen back or failed);
    /// CancellationError when an open or a close comes first.
    private func waitForWebQualitySwitch() async throws {
        let token = generation
        while webQuality.isSwitching {
            try await Task.sleep(nanoseconds: 50_000_000)
            try check(token)
        }
    }
    /// Forgets the quality menu and what any switch carried or was asked: an open, a failed open, a close.
    private func resetWebQuality() {
        webQuality.reset()
        webQualityCarry = nil; webQualityPendingSeek = nil; webQualityLostCarry = nil; webQualityEndedAfterSwitch = nil
    }
    /// A recording of the stream a quality switch replaces is saved before the switch reads its position.
    private func stopRecordingBeforeWebQualitySwitch() async {
        if captureService.isRecording {
            do { if try await captureService.stopRecording() != nil { emit(.message(FL("切换清晰度前的录制片段已保存"), symbol: nil)) } }
            catch { emit(.error(mapError(error))) }
        }
    }
    /// The position relative seeks start from. During a quality switch the model can still describe
    /// the stream being replaced (mpv), or the new one before it reached the carried position (system engine).
    /// After a switch that failed with nothing playing, the failed engine reads its own start: the video
    /// is where the switch carried it.
    private var transportPosition: Double {
        guard webQuality.isSwitching else {
            if case .failed = model.phase, let lost = webQualityLostCarry, lost.generation == generation { return lost.state.position }
            return model.position
        }
        if let seek = webQualitySeekTarget { return seek }
        if let carry = webQualityCarry, carry.generation == generation { return max(model.position, carry.state.position) }
        return model.position
    }
    /// Runs a play, pause or seek command on mpv. While a quality switch replaces the stream mpv can
    /// still be loading the new one and reject it; the switch applies the play/pause intent and the
    /// seek target once that stream is ready, so a rejection then is not an error.
    private func mpvTransport(_ body: (MPVBackend) async throws -> Void) async throws {
        guard let core = mpv else { return }
        if webQuality.isSwitching { try? await body(core) } else { try await body(core) }
    }

    /// What a quality switch carries from the stream playing now to the next one. Speed, volume,
    /// mute and the delays are mpv options and stay as they are; the A-B loop is restored from the
    /// model, which holds the one set last (also during the switch).
    private struct WebQualityCarryOver {
        enum Track: Equatable { case file(String), embedded(language: String, title: String) }
        var position: Double
        var playing: Bool
        /// The video had ended: until Play or a seek moves it, it stays ended during the switch.
        var ended: Bool
        /// External subtitle files in load order, with the language they were tagged with.
        var subtitles: [(path: String, language: String)] = []
        /// Keeps staged files available while mpv replaces the tracks that owned them.
        var stagedSubtitles: [String: StagedSubtitleFile] = [:]
        var primarySubtitle: Track?
        var secondarySubtitle: Track?
        /// Audio files the user added, and the chosen audio track unless it is the stream's own.
        var audioFiles: [String] = []
        var audio: Track?
        /// Audio turned off in the menus during the switch.
        var audioOff = false
        /// The tracks of the stream the menus list during the switch: the one the carry was taken from, then
        /// the new stream once the switch has adopted it.
        var tracks: [MPVTrack] = []
        /// The track choices a switch selects in the new stream.
        struct Choices: Equatable {
            var primarySubtitle: Track?, secondarySubtitle: Track?, audio: Track?, audioOff: Bool
        }
        var choices: Choices { .init(primarySubtitle: primarySubtitle, secondarySubtitle: secondarySubtitle, audio: audio, audioOff: audioOff) }
        static func reference(_ track: MPVTrack) -> Track {
            if track.external, let file = track.externalFilename { return .file(file) }
            return .embedded(language: track.language, title: track.title)
        }
    }
    private func webQualityCarryOver() async -> WebQualityCarryOver {
        var carried = WebQualityCarryOver(position: model.position, playing: userWantsPlayback, ended: transportHasEnded)
        guard model.engine == .mpv, let core = mpv else { return carried }
        let snapshot = await core.playbackSnapshot()
        let tracks = (try? await core.currentTrackList()) ?? snapshot.tracks
        if snapshot.position > 0 { carried.position = snapshot.position }
        carried.tracks = tracks
        let reference = WebQualityCarryOver.reference
        for track in tracks where track.kind == "sub" && track.external {
            if let file = track.externalFilename, file.hasPrefix("/") { carried.subtitles.append((file, track.language)) }
        }
        carried.stagedSubtitles = await core.retainStagedSubtitles(for: Set(carried.subtitles.map(\.path)))
        carried.primarySubtitle = tracks.first { $0.kind == "sub" && $0.selected && $0.id != snapshot.secondarySubtitleID }.map(reference)
        carried.secondarySubtitle = snapshot.secondarySubtitleID.flatMap { id in tracks.first { $0.kind == "sub" && $0.id == id } }.map(reference)
        // The stream's own separate audio is added from the next rendition; files the user added come along.
        let streamAudio = Set([activeLiveCandidate?.audioURL?.absoluteString, activeLiveCandidate?.audioURL?.path].compactMap { $0 })
        carried.audioFiles = tracks.compactMap { $0.kind == "audio" && $0.external ? $0.externalFilename : nil }
            .filter { $0.hasPrefix("/") && !streamAudio.contains($0) }
        if let audio = tracks.first(where: { $0.kind == "audio" && $0.selected }) {
            let embedded = tracks.filter { $0.kind == "audio" && !$0.external }
            if audio.external ? carried.audioFiles.contains(audio.externalFilename ?? "") : embedded.count > 1 { carried.audio = reference(audio) }
        }
        return carried
    }
    /// Starts `candidate` in place of what plays now and restores `carried`. mpv loads it paused, so
    /// nothing plays from the start; the model keeps describing the old stream until it is ready.
    private func loadWebCandidate(_ candidate: LiveStreamCandidate, carrying carried: WebQualityCarryOver,
                                  check current: () throws -> Void) async throws {
        advancedMedia.cancel()
        await captureService.playbackWillChange()
        try current()
        // The new rendition goes through the byte cache like an open; failing that, it loads directly.
        var cacheRoute: RemoteCacheRoute?
        if let resolution = liveResolution, resolution.room.isLive == false, let stable = originalSource {
            cacheRoute = await makeRemoteCacheRoute(stable: stable, resolved: Self.webPlayable(candidate, of: resolution), engine: model.engine,
                                                    web: remoteCacheWebRendition(for: candidate, page: resolution.room.pageURL),
                                                    token: generation)
            if (try? current()) == nil { releaseRemoteCacheRoute(cacheRoute); try current() }
        }
        if let cacheRoute {
            do {
                try await loadWebCandidateDirectly(Self.routedCandidate(candidate, through: cacheRoute),
                                                   cacheRoute: cacheRoute, carrying: carried, check: current)
                try current()
                adoptRemoteCacheRoute(cacheRoute)
                return
            } catch {
                releaseRemoteCacheRoute(cacheRoute)
                guard (try? current()) != nil, !Task.isCancelled, !(error is CancellationError),
                      mapError(error).category != .cancelled else { throw error }
                // A rendition that plays directly must never become unplayable because of the cache.
            }
        }
        try await loadWebCandidateDirectly(candidate, cacheRoute: nil, carrying: carried, check: current)
        try current()
        dropRemoteCacheRoute()
    }
    /// The candidate with its addresses replaced by the route's loopback addresses (no request headers
    /// when every address is local).
    private static func routedCandidate(_ candidate: LiveStreamCandidate, through route: RemoteCacheRoute) -> LiveStreamCandidate {
        var routed = candidate
        routed.url = route.source.url
        routed.audioURL = route.source.audioURL
        if candidate.audioURL == nil || route.audio != nil { routed.headers = [:] }
        return routed
    }
    /// What the cache needs to identify the web rendition candidate of the page, and to refresh its expiring address.
    func remoteCacheWebRendition(for candidate: LiveStreamCandidate?, page: URL) -> RemoteCacheWebRendition? {
        guard let candidate else { return nil }
        let owner = RemoteCacheCoordinatorReference(self), variant = candidate.variantID
        return RemoteCacheWebRendition(page: page, formatID: variant, transport: candidate.transport,
            refreshVideo: { try await owner.refreshedWebUpstream(page: page, variantID: variant, audio: false) },
            refreshAudio: { try await owner.refreshedWebUpstream(page: page, variantID: variant, audio: true) })
    }
    /// Resolves the page again and returns the new address of the same format (the cache checks its length).
    func refreshedWebUpstream(page: URL, variantID: String, audio: Bool) async throws -> RemoteCacheUpstream {
        let fresh = try await liveResolver.resolve(url: page, policy: livePolicy, options: liveRankingOptions, nonLivePolicy: .best)
        guard fresh.room.isLive != true, let candidate = fresh.candidates.first(where: { $0.variantID == variantID }),
              let url = audio ? candidate.audioURL : candidate.url else { throw RemoteCacheFetchError.upstream }
        return RemoteCacheUpstream(url: url, headers: candidate.headers, proxy: configuredRemoteCacheProxy)
    }
    private func loadWebCandidateDirectly(_ candidate: LiveStreamCandidate, cacheRoute: RemoteCacheRoute?,
                                          carrying carried: WebQualityCarryOver,
                                          check current: () throws -> Void) async throws {
        if let scriptedWebCandidateLoad {
            try await scriptedWebCandidateLoad(candidate)
            return
        }
        // A seek made during the switch moves the start.
        let start = webQualitySeekTarget ?? carried.position
        if model.engine == .avfoundation {
            var source = MediaSource(url: candidate.url, kind: .url, title: liveResolution?.room.title ?? "")
            source.headers = candidate.headers
            source.userAgent = candidate.headers.first { $0.key.lowercased() == "user-agent" }?.value
            source.referer = candidate.headers.first { $0.key.lowercased() == "referer" }?.value
            source.startPosition = start
            // Loaded paused: play/pause pressed while it loads must not be overridden by the state at the start.
            streamWillBeReplaced()
            await avEngine.load(source, autoplay: false)
            if let hook = webQualityWillRestore { await hook() }
            for _ in 0..<1000 {
                try current()
                if avEngine.player.currentItem?.status == .readyToPlay {
                    if let seek = webQualitySeekTarget, seek != start { avEngine.seek(to: seek) }
                    try await waitForSystemWebQualitySeek(from: start, check: current)
                    // Loading dropped the A-B loop; the model holds the one set last (also during the switch).
                    if let a = model.abLoop.start, let b = model.abLoop.end { avEngine.setABRepeat(start: a, end: b) }
                    if userWantsPlayback { avEngine.play() } else { avEngine.pause() }
                    // The model reads the new item now, not when its change notifications arrive.
                    applyAVFoundation()
                    return
                }
                if case .failed = avEngine.state { throw FlayerError(category: .decoderFailure, message: FL("AVFoundation 无法打开此媒体")) }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            throw FlayerError(category: .timeout, message: FL("等待媒体打开超时"))
        }
        guard let core = mpv else { throw CancellationError() }
        if let resolution = liveResolution {
            let candidateSource = Self.webPlayable(candidate, of: resolution)
            try protectNetworkCredentialsInMPVLog(candidateSource)
            if let stable = originalSource {
                // Keep loopback cache URLs off any configured HTTP proxy and restore the proxy for direct renditions.
                try await core.configureAppMediaProxy(mpvProxy(for: candidateSource, stable: stable), for: candidateSource.url)
                try current()
            }
        }
        let token = generation
        // From here mpv no longer plays the stream the menus list: track choices are recorded for the switch.
        webQualityTracksAdopted = false
        // Opened at the current time: a stream is fetched from there, and a stream that cannot seek plays from its start.
        let cacheRouting: MPVNetworkCachePolicy.Source.Routing
        if let cacheRoute {
            let storeWritable = await cacheRoute.cache.isWritable
            try current()
            cacheRouting = .cached(persistentWritable: cacheRoute.persistent && storeWritable)
        } else {
            cacheRouting = .direct
        }
        let networkCache = MPVNetworkCachePolicy.Source.classify(
            candidate.url, isLive: false,
            isOnDemand: true,
            isManifest: candidate.transport == .hls || candidate.transport == .dash,
            routing: cacheRouting)
        let extendedNetworkTimeout = MPVNetworkCachePolicy.usesExtendedNetworkTimeout(url: candidate.url, source: networkCache)
        streamWillBeReplaced()
        let loaded: UInt64
        do {
            loaded = try await core.load(url: candidate.url, headers: candidate.headers, autoplay: false,
                                         startPosition: start > 0.5 ? start : nil,
                                         networkCache: networkCache,
                                         openingPlaybackIntent: nil)
        } catch { await streamWasNotReplaced(core: core, token: token); throw error }
        do {
            if let hook = webQualityWillRestore { await hook() }
            try await restoreWebCandidate(candidate, loaded: loaded, start: start, core: core,
                                          readyTimeout: MPVNetworkCachePolicy.readyTimeout(isLocalFile: false,
                                                                                           usesExtendedNetworkTimeout: extendedNetworkTimeout),
                                          carrying: carried, check: current)
        } catch {
            // Not adopted (it did not start, or a newer switch, open or close came first): nothing names
            // this stream, so it is stopped unless mpv has moved on to a newer load already. Left loaded,
            // it would buffer on, and Play could start it under a failed interface.
            if generation != token || nativeGeneration != loaded { _ = await core.stopIfGeneration(loaded) }
            throw error
        }
    }
    /// Waits (up to two seconds) until the system engine's new item is at the start of the switch, or at a
    /// seek made during it, so the position reads that once the switch is over.
    private func waitForSystemWebQualitySeek(from start: Double, check current: () throws -> Void) async throws {
        for _ in 0..<100 {
            guard let target = PlaybackEngine.clampedSeekTarget(webQualitySeekTarget ?? start, duration: avEngine.duration, isSeekable: avEngine.isSeekable),
                  abs(avEngine.currentTime - target) > 0.25 else { return }
            try await Task.sleep(nanoseconds: 20_000_000)
            try current()
        }
    }
    private func restoreWebCandidate(_ candidate: LiveStreamCandidate, loaded: UInt64, start: Double, core: MPVBackend,
                                     readyTimeout: TimeInterval,
                                     carrying carried: WebQualityCarryOver, check current: () throws -> Void) async throws {
        try current()
        try await core.waitUntilReady(timeout: readyTimeout); try current()
        // A seek made after the load started.
        if let seek = webQualitySeekTarget, seek != start { try? await core.seek(to: seek); try current() }
        if let audio = candidate.audioURL { try await core.performCommand(["audio-add", audio.absoluteString, "select"]); try current() }
        for subtitle in carried.subtitles {
            try? await core.loadSubtitle(url: URL(fileURLWithPath: subtitle.path), select: false,
                                         language: subtitle.language.isEmpty ? nil : subtitle.language,
                                         expectedGeneration: loaded, retaining: carried.stagedSubtitles[subtitle.path])
            try current()
        }
        for file in carried.audioFiles { try? await core.performCommand(["audio-add", file, "auto"]); try current() }
        let tracks = try await core.currentTrackList(); try current()
        func find(_ track: WebQualityCarryOver.Track?, kind: String) -> Int? {
            switch track {
            case .file(let path): return tracks.last { $0.kind == kind && $0.external && $0.externalFilename == path }?.id
            case .embedded(let language, let title): return tracks.first { $0.kind == kind && !$0.external && $0.language == language && $0.title == title }?.id
            case nil: return nil
            }
        }
        // The A-B loop the model holds is the one set last, also during the switch (cleared included).
        try? await core.setABLoop(start: model.abLoop.start, end: model.abLoop.end)
        // Track choices made in the menus during the switch replace the selection it started with, also those
        // made while these are selected. The new stream is adopted once nothing is left to select: the model
        // then lists it, and later choices go to it directly.
        var applied: WebQualityCarryOver.Choices?
        while true {
            let chosen = currentWebQualityCarry(carried).choices
            if chosen == applied {
                let snapshot = await core.playbackSnapshot()
                let listed = (try? await core.currentTrackList()) ?? snapshot.tracks
                try current()
                guard chosen == currentWebQualityCarry(carried).choices else { continue }
                nativeGeneration = loaded
                webQualityTracksAdopted = true
                if var carry = webQualityCarry, carry.generation == generation { carry.state.tracks = listed; webQualityCarry = carry }
                applyMPV(snapshot)
                break
            }
            let all = applied == nil
            if tracks.contains(where: { $0.kind == "sub" }) {
                if all || chosen.primarySubtitle != applied?.primarySubtitle {
                    try? await core.selectTrack(kind: "sub", id: find(chosen.primarySubtitle, kind: "sub"))
                }
                if all || chosen.secondarySubtitle != applied?.secondarySubtitle {
                    try? await core.selectTrack(kind: "secondary-sub", id: find(chosen.secondarySubtitle, kind: "sub"))
                }
            }
            if all || chosen.audio != applied?.audio || chosen.audioOff != applied?.audioOff {
                // Audio turned on again during the switch without a track of its own: the one mpv chose at the load.
                let automatic = all ? nil : tracks.first { $0.kind == "audio" && $0.selected }?.id
                if chosen.audioOff { try? await core.selectTrack(kind: "audio", id: nil) }
                else if let audio = find(chosen.audio, kind: "audio") ?? automatic { try? await core.selectTrack(kind: "audio", id: audio) }
            }
            try current()
            applied = chosen
            if let hook = webQualityWillAdopt { await hook() }
        }
        // Filters, colour and audio processing set for this video apply to the new stream too.
        if let notices = try? await advancedMedia.reapplyAfterOpen() { for notice in notices { emit(.message(notice, symbol: nil)) } }
        commandRuntime?.mediaService?.audioEffects.streamDidReload()
        try current()
        // Play/pause pressed during the switch counts.
        if userWantsPlayback { try await core.play() } else { try? await core.pause() }
        applyMPV(await core.playbackSnapshot())
    }
    private func makeLiveDanmakuConnector(for room: LiveRoomInfo) -> (any LiveDanmakuConnector)? {
        let token = generation
        let roomID = room.roomID
        return LiveDanmakuSources.connector(for: room, session: liveHTTPSession, douyinPresentationHost: douyinDanmakuPresentationHost,
            onHuyaProxyRequired: { [weak self] in
                await self?.reportHuyaProxyRestriction(generation: token, roomID: roomID)
            })
    }
    private func reportHuyaProxyRestriction(generation token: UInt64, roomID: String) {
        guard generation == token, liveResolution?.room.platform.id == "huya", liveResolution?.room.roomID == roomID else { return }
        emit(.message(FL("此连接需要系统代理，虎牙弹幕已暂停。可继续观看视频，或使用支持代理的弹幕客户端。"), symbol: nil))
    }
    public func danmakuStream() -> AsyncStream<FlayerDanmakuItem>? {
        guard let room = liveResolution?.room, room.isLive == true, model.live?.danmakuAvailable == true else { return nil }
        // A terminated connector is single-use. Reopening the overlay must not reuse its closed state.
        if danmakuStreamClaimed {
            let old = danmakuConnector
            danmakuConnector = makeLiveDanmakuConnector(for: room)
            if let old { Task { await old.close() } }
        }
        danmakuStreamClaimed = true
        return danmakuConnector?.stream()
    }
    public func liveDanmakuStatus() async -> LiveDanmakuStatus? { await danmakuConnector?.status() }

    public func perform(_ command: FlayerCommandID) {
        if commandHandler?(command) == true { return }
        switch command.rawValue {
        case "flayer.play.toggle", "ID_PLAY_PAUSE": togglePlayPause()
        case "flayer.play.stop", "ID_STOP": stop()
        case "flayer.seek.forward", "ID_SEEK_FORWARD": seek(.relative(5))
        case "flayer.seek.backward", "ID_SEEK_BACKWARD": seek(.relative(-5))
        case "flayer.volume.up", "ID_VOLUME_UP": setVolume(model.volume + 0.05)
        case "flayer.volume.down", "ID_VOLUME_DOWN": setVolume(model.volume - 0.05)
        case "flayer.volume.mute", "ID_MUTE": setMuted(!model.isMuted)
        case "flayer.speed.reset", "ID_PLAY_RESET_SPEED": setRate(1)
        case "flayer.speed.up", "ID_PLAY_SPEED_UP": setRate(model.rate + 0.1)
        case "flayer.speed.down", "ID_PLAY_SPEED_DOWN": setRate(max(0.0625, model.rate - 0.1))
        case "flayer.play.next", "ID_PLAY_NEXT": if let next = playlist.next() { requestOpen(.init(source: .url(next.url))) }
        case "flayer.play.previous", "ID_PLAY_PREV": if let previous = playlist.previous() { requestOpen(.init(source: .url(previous.url))) }
        case "flayer.bookmark.add": addBookmark(title: nil)
        case "flayer.subtitle.delayPlus", "ID_SUBITITLE_DELAY_PLUS": setSubtitleDelay(model.subtitleDelay + 0.5)
        case "flayer.subtitle.delayMinus", "ID_SUBITITLE_DELAY_MINUS": setSubtitleDelay(model.subtitleDelay - 0.5)
        case "flayer.snapshot", "ID_CAPTURE": launch { _ = try await $0.snapshot(.init()) }
        default: emit(.error(.init(category: .unsupportedFormat, message: FL("此命令尚未实现或需要前端交互"))))
        }
    }
    public func state(of command: FlayerCommandID) -> FlayerCommandState {
        commandState?(command) ?? .init(isEnabled: originalSource != nil, disabledReason: originalSource == nil ? FL("请先打开媒体") : nil)
    }

    // MARK: Backend integration
    /// Makes the mpv engine ahead of the first film, off the main thread. Returns at once; without this
    /// call the first film makes the engine. Nothing is published and the current item is not touched.
    public func prepareEngine() {
        guard !hasShutDown, mpv == nil, !configuration.softwareRendering else { return }
        enginePreparation.prepare(makeMPVConfiguration())
    }

    private func ensureMPV(for token: UInt64) async throws -> MPVBackend {
        if let mpv { return mpv }
        var adopted: MPVBackend?
        try await enginePreparation.claim(wanted: {
            let configuration = makeMPVConfiguration()
            var live = MPVEnginePreparation.LiveSettings(configuration)
            live.hwdec = mpvHWDec()
            return (configuration, live)
        }, adopt: { core in
            try check(token)
            adoptMPV(core); adopted = core
        })
        guard let adopted else { throw CancellationError() }
        return adopted
    }

    private func makeMPVConfiguration() -> MPVBackendConfiguration {
        let interval = MPVEnginePreparation.signposter.beginInterval("EngineConfiguration")
        defer { MPVEnginePreparation.signposter.endInterval("EngineConfiguration", interval) }
        var backendConfiguration = MPVBackendConfiguration(audioEnabled: configuration.audioEnabled,
            renderMode: configuration.softwareRendering ? .software : .openGL, hardwareDecoding: configuration.hardwareDecoding,
            videoQuality: configuration.videoQuality, floatFramebuffer: configuration.mpvEDROutput && !configuration.softwareRendering)
        backendConfiguration.logFile = configuration.mpvLogFile
        // Set these before initialization so the first snapshot and file both see the chosen values.
        backendConfiguration.initialVolume = model.volume * 100
        backendConfiguration.initiallyMuted = model.isMuted
        return backendConfiguration
    }

    private func adoptMPV(_ core: MPVBackend) {
        let signposter = MPVEnginePreparation.signposter
        let interval = signposter.beginInterval("EngineAdopt")
        defer { signposter.endInterval("EngineAdopt", interval) }
        mpv = core; appliedEDRLayer = nil; coreAudioSettings = FlayerAudioSettings()
        if !configuration.softwareRendering {
            let layer = signposter.withIntervalSignpost("EngineLayerCreate") { MPVVideoLayer(renderer: core.renderer, environment: firstFrameDisplayEnvironment) }
            let view = signposter.withIntervalSignpost("EngineViewCreate") { MPVVideoView(videoLayer: layer) }
            signposter.withIntervalSignpost("EngineViewInstall") { container.installMPV(view) }
        }
        eventTask = Task { [weak self] in
            for await snapshot in await core.snapshots() {
                guard let self, self.mpv === core else { return }
                if self.model.engine == .mpv, self.originalSource != nil { self.applyMPV(snapshot) }
            }
        }
    }
    private func bindAVFoundation() {
        avEngine.objectWillChange.receive(on: RunLoop.main).sink { [weak self] in
            guard let self, self.model.engine == .avfoundation, self.originalSource != nil else { return }
            self.applyAVFoundation()
        }.store(in: &cancellables)
        systemItemObservation = avEngine.player.observe(\.currentItem, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in self?.observePresentationSize() }
        }
    }
    private func observePresentationSize() {
        presentationSizeObservation = avEngine.player.currentItem?.observe(\.presentationSize, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.applyPresentationSize() }
        }
        applyPresentationSize()
        refreshSystemFirstFrame()
    }
    /// Reads the item that plays now, whichever item's notification led here, so a late one cannot bring an old size back.
    /// On an AirPlay receiver the picture is not shown here.
    private func applyPresentationSize() {
        guard item.stage != .resolving, model.engine == .avfoundation, let source = originalSource, !source.isImage else { return }
        let size = avEngine.player.currentItem?.presentationSize
        firstFrame.setDisplaySize(avEngine.isExternalPlaybackActive ? nil : size)
        if let size, size.width > 0, size.height > 0 { commandRuntime?.videoService?.sourceOrientationArrived() }
    }
    /// Another stream takes the place of this one within the same open: there is no picture until it brings its own.
    private func streamWillBeReplaced() {
        if !firstFramePresented { retireFirstFrameWatch() }
        replacedNativeGeneration = nativeGeneration
        firstFrame.setDisplaySize(nil)
    }
    /// mpv refuses some addresses and headers before it leaves the stream it plays: that one goes on, and so does its picture.
    /// The system engine has no such case, it lets go of its item first.
    private func streamWasNotReplaced(core: MPVBackend, token: UInt64) async {
        guard generation == token, let replaced = replacedNativeGeneration else { return }
        let state = await core.playbackSnapshot()
        guard generation == token, replacedNativeGeneration == replaced, state.generation == replaced else { return }
        replacedNativeGeneration = nil
        applyMPV(state)
    }
    func applyMPV(_ state: MPVPlaybackSnapshot) {
        guard item.stage != .resolving, model.engine == .mpv, nativeGeneration == state.generation, let source = originalSource else { return }
        let phase: FlayerPhase
        switch state.state {
        case .idle, .closed: phase = .idle
        case .loading: phase = .loading
        case .playing: phase = state.buffering ? .buffering(progress: state.cacheBufferingPercent.map { $0 / 100 }) : .playing
        case .paused: phase = .paused
        case .ended: phase = .ended
        case .failed: phase = .failed(.init(category: .decoderFailure, message: FL("媒体播放失败"), recoveries: [.retry, .switchEngine(.avfoundation)]))
        }
        if state.state == .ended || state.state == .failed { finishLiveHistoryPicture() }
        if state.state == .failed { artworkCapture.reset(); setArtworkPlaybackSource(nil) }
        if state.state == .ended { setArtworkPlaybackSource(nil) }
        if model.phase != phase { model.phase = phase }
        projectPosition(state.position, advancing: phase == .playing)
        switch phase {
        case .playing, .paused, .buffering, .ended: ensureFirstFrameWatch()
        default: break
        }
        if firstFrameNative == state.generation {
            observeFirstFrameClock(position: state.position, discontinuity: state.pictureClockRevision,
                                   canMeasure: state.pictureClockCanMeasure)
        }
        model.duration = state.duration > 0 ? state.duration : nil
        if isLiveTransport {
            model.seekableRange = state.seekable ? state.bufferedRanges.first { $0.contains(state.position) } : nil
        } else {
            model.seekableRange = state.seekable && state.duration > 0 ? 0...state.duration : nil
        }
        if model.volume != state.volume / 100 { model.volume = state.volume / 100 }
        if model.rate != state.rate { model.rate = state.rate }
        if model.isMuted != state.muted { model.isMuted = state.muted }
        if model.bufferedRanges != state.bufferedRanges { model.bufferedRanges = state.bufferedRanges }
        model.subtitleDelay = state.subtitleDelay; model.audioDelay = userAudioDelay(fromMPV: state.audioDelay)
        model.abLoop = .init(start: state.abLoopStart, end: state.abLoopEnd)
        model.currentChapterIndex = state.chapterIndex
        model.secondarySubtitle = state.secondarySubtitleID.map { .init(kind: .subtitle, raw: String($0)) }
        model.stats = .init(droppedFrames: state.droppedFrames, decoderDroppedFrames: state.decoderDroppedFrames,
            displayFPS: state.displayFPS, avSyncSeconds: state.avSyncSeconds, videoBitrate: state.videoBitrate,
            audioBitrate: state.audioBitrate, cacheSeconds: state.cacheSeconds, downloadBytesPerSecond: state.downloadBytesPerSecond)
        let isBufferingPhase: Bool = if case .buffering = phase { true } else { false }
        // FILE_LOADED can publish playing long before its first picture. Keep
        // the existing opening observation for this item until the receipt,
        // not for an old rendition, a live room, or an already pictured item.
        let beforePicture = !firstFramePresented && !isLiveTransport && state.generation != replacedNativeGeneration
        let awaitingPicture = beforePicture && (state.state == .playing || state.state == .paused)
        bufferStatus.updateMPV(generation: generation,
                               forwardBytes: state.forwardCacheBytes,
                               cacheSeconds: state.cacheSeconds,
                               rawInputBytesPerSecond: state.rawInputBytesPerSecond,
                               cacheSpeedBytesPerSecond: state.downloadBytesPerSecond,
                               fileSizeBytes: state.fileSizeBytes,
                               durationSeconds: state.duration > 0 ? state.duration : nil,
                               videoBitrate: state.videoBitrate,
                               audioBitrate: state.audioBitrate,
                               isBuffering: isBufferingPhase,
                               cacheEOF: state.cacheEOF,
                               playbackPaused: (state.state != .playing && state.state != .loading)
                                   || (beforePicture && !userWantsPlayback),
                               playbackLoading: state.state == .loading || awaitingPicture)
        bufferStatus.setLiveStream(isLiveTransport)
        probeForwardBudget(isBuffering: isBufferingPhase)
        syncRemoteCacheReadAheadForCurrentItem()
        let video = state.tracks.first { $0.kind == "video" }, audio = state.tracks.first { $0.kind == "audio" }
        let transfer = state.transferFunction?.lowercased() ?? ""
        let dolbyVision = video?.dolbyVisionProfile != nil
        let hdr: FlayerHDRKind = dolbyVision ? .dolbyVision : transfer.contains("hlg") || transfer.contains("b67") ? .hlg : (transfer.contains("pq") || transfer.contains("2084") ? .hdr10 : .sdr)
        let media = FlayerMediaInfo(title: source.kind == .virtual ? source.displayTitle : (titleOverride ?? liveResolution?.room.title ?? state.title), subtitle: liveResolution?.room.streamer, sourceURL: source.url,
            isLive: model.live != nil, isAudioOnly: video == nil && audio != nil, container: source.url.pathExtension,
            videoCodec: state.videoCodec ?? video?.codec, videoProfile: state.videoProfile, bitDepth: state.bitDepth,
            width: state.width, height: state.height,
            framesPerSecond: mpvSourceFrameRate.value(container: state.containerFPS, estimate: state.state == .loading ? nil : state.displayFPS), hdr: hdr,
            audioCodec: state.audioCodec ?? audio?.codec, audioChannels: state.audioChannels,
            audioSampleRate: state.audioSampleRate, hardwareDecoding: !state.hardwareDecoder.isEmpty && state.hardwareDecoder != "no",
            engine: .mpv, renderer: state.renderer)
        if model.media != media { model.media = media }
        firstFrame.setDisplaySize(state.generation == replacedNativeGeneration ? nil : state.displaySize)
        if state.generation != replacedNativeGeneration, let portrait = state.sourceIsPortrait {
            if sourceIsPortrait != portrait {
                decodedOrientation = (generation, state.generation, portrait)
                commandRuntime?.videoService?.sourceOrientationArrived()
            }
        } else { decodedOrientation = nil }
        var signalled = HDRMetadata()
        signalled.transferFunction = state.transferFunction ?? ""; signalled.colorPrimaries = state.colorPrimaries ?? ""
        signalled.isDolbyVision = dolbyVision; signalled.dolbyVisionProfile = video?.dolbyVisionProfile
        if signalled != sourceHDR {
            sourceHDR = signalled; refreshHDRPresentation()
            if signalled.dolbyVisionNeedsReshaping, noticedGeneration.dolbyVision != generation,
               PlaybackRoutingPolicy.systemContainers.contains(source.url.pathExtension.lowercased()) {
                noticedGeneration.dolbyVision = generation
                emit(.message(FL("mpv 无法还原杜比视界的颜色，可切换到系统内核播放"), symbol: nil))
            }
        }
        let tracks = state.tracks.compactMap { item -> FlayerTrack? in
            guard let kind = FlayerTrackKind(rawValue: item.kind == "sub" ? "subtitle" : item.kind) else { return nil }
            return FlayerTrack(id: .init(kind: kind, raw: String(item.id)), title: item.title.isEmpty ? "\(kind.rawValue) \(item.id)" : item.title,
                               language: item.language, codec: item.codec, isDefault: item.isDefault, isForced: item.forced,
                               isExternal: item.external, channels: item.channels, width: item.width, height: item.height)
        }
        updateExternalSubtitlePaths(from: state.tracks)
        if model.tracks != tracks { model.tracks = tracks }
        var selection: [FlayerTrackKind: FlayerTrackID] = [:]
        for item in state.tracks where AISubtitleSelection.isPrimary(item, secondary: state.secondarySubtitleID) {
            if let kind = FlayerTrackKind(rawValue: item.kind == "sub" ? "subtitle" : item.kind) { selection[kind] = .init(kind: kind, raw: String(item.id)) }
        }
        if model.selectedTracks != selection { model.selectedTracks = selection }
        if configuration.rememberSeriesTracks, let core=mpv { maybeRestoreMPVSeriesTracks(core,native:state.generation,tracks:state.tracks) }
        let chapters = mpvChapters.chapters(for: state.chapters)
        if model.chapters != chapters { model.chapters = chapters }
        didReadChapters = state.didReadChapters
        var caps = FlayerCapabilities()
        caps.canSeek = state.seekable; caps.canStepFrame = video != nil; caps.canChangeRate = true
        caps.canRecord = source.kind != .virtual && (video != nil || audio != nil)
        caps.canSnapshot = video != nil; caps.supportsSecondarySubtitle = true; caps.supportsSubtitleStyleOverride = true
        caps.canPictureInPicture = video != nil && !configuration.softwareRendering && PlaybackPictureInPictureBridge.supported
        caps.supportsVideoFilters = true; caps.supportsAudioFilters = true; caps.supportsShaders = !configuration.softwareRendering
        caps.supportsThumbnails = source.isLocalFile || remoteCacheThumbnailsAvailable; caps.rendersSubtitlesInEngine = true
        caps.supportsHDROutput = hdrPresentation.output.isEDR
        model.capabilities = caps
        route.update(engine: .mpv, videoCodec: state.videoCodec ?? video?.codec, externalPlaybackActive: false)
        updateHoldPlayback(for: phase)
        if !hasPlaybackHold, playbackRanges.onPlaybackUpdate() == nil { sampleVodPlayback() }
        saveResume()
        captureArtworkPlaybackFrame()
        if state.state == .ended { handlePlaybackEnded() }
    }
    func updateExternalSubtitlePaths(from tracks: [MPVTrack]) {
        externalSubtitlePaths = Dictionary(uniqueKeysWithValues: tracks.compactMap { item -> (FlayerTrackID, URL)? in
            guard item.kind == "sub", item.external, let path = item.externalFilename, path.hasPrefix("/") else { return nil }
            return (FlayerTrackID(kind: .subtitle, raw: String(item.id)), URL(fileURLWithPath: path))
        })
    }

    private static var avPlaybackFailure: FlayerError {
        .init(category: .decoderFailure, message: FL("AVFoundation 播放失败"), recoveries: [.switchEngine(.mpv)])
    }

    /// Describes the file the system engine has loaded; with nothing loaded it describes no file.
    /// An open unloads the system engine before it chooses the next file's engine, and the change
    /// notifications of that unload arrive while `model.engine` still names the previous file's
    /// engine: they must not show the opening file as an idle, audio-only system-engine file.
    func applyAVFoundation() {
        guard item.stage != .resolving, model.engine == .avfoundation, avEngine.currentSource != nil, let source = originalSource else { return }
        switch avEngine.state {
        case .idle: model.phase = .idle
        case .loading: model.phase = .loading
        case .playing:
            model.phase = userWantsPlayback && avEngine.isWaitingForData ? .buffering(progress: nil) : .playing
        case .paused: model.phase = .paused
        case .ended: finishLiveHistoryPicture(); model.phase = .ended; setArtworkPlaybackSource(nil)
        case .failed:
            finishLiveHistoryPicture()
            model.phase = .failed(Self.avPlaybackFailure)
            artworkCapture.reset(); setArtworkPlaybackSource(nil)
        }
        projectPosition(avEngine.currentTime, advancing: model.phase == .playing && avEngine.player.timeControlStatus == .playing)
        model.duration = avEngine.duration > 0 ? avEngine.duration : nil
        model.seekableRange = isLiveTransport ? avEngine.liveSeekableWindow
            : avEngine.isSeekable && avEngine.duration > 0 ? 0...avEngine.duration : nil
        model.volume = Double(avEngine.volume); model.isMuted = avEngine.muted; model.rate = Double(avEngine.rate)
        let metadata = avEngine.metadata
        let video = metadata.videoTracks.first, audio = metadata.audioTracks.first
        let hdr: FlayerHDRKind = metadata.hdr.isDolbyVision ? .dolbyVision : metadata.hdr.isHDR ? (metadata.hdr.isHLG ? .hlg : .hdr10) : .sdr
        model.media = FlayerMediaInfo(title: source.displayTitle, sourceURL: source.url, isAudioOnly: avEngine.isReadyForPlayback && video == nil && audio != nil,
            container: metadata.container, videoCodec: video?.codec, width: video?.width, height: video?.height,
            framesPerSecond: video?.frameRate, hdr: hdr,
            audioCodec: audio?.codec, audioChannels: audio?.channels, engine: .avfoundation, renderer: "AVPlayerLayer")
        applyPresentationSize()
        if metadata.hdr != sourceHDR { sourceHDR = metadata.hdr; refreshHDRPresentation() }
        model.tracks = (metadata.videoTracks + metadata.audioTracks + metadata.subtitleTracks).map { track in
            let kind = FlayerTrackKind(rawValue: track.kind == .subtitle ? "subtitle" : track.kind.rawValue)!
            return .init(id: .init(kind: kind, raw: String(track.id)), title: track.title.isEmpty ? "\(kind.rawValue) \(track.id)" : track.title,
                         language: track.language, codec: track.codec, channels: track.channels, width: track.width, height: track.height)
        }
        model.chapters = metadata.chapters.map { .init(id: $0.id, title: $0.title, start: $0.start) }
        didReadChapters = metadata.didReadChapters
        var selected: [FlayerTrackKind: FlayerTrackID] = [:]
        if let video = metadata.videoTracks.first { selected[.video] = .init(kind: .video, raw: String(video.id)) }
        if let item = avEngine.player.currentItem {
            for (kind, characteristic) in [(FlayerTrackKind.audio, AVMediaCharacteristic.audible), (.subtitle, .legible)] {
                if let group = item.asset.mediaSelectionGroup(forMediaCharacteristic: characteristic),
                   let option = item.currentMediaSelection.selectedMediaOption(in: group),
                   let index = group.options.firstIndex(of: option) { selected[kind] = .init(kind: kind, raw: String(index)) }
            }
        }
        model.selectedTracks = selected
        if configuration.rememberSeriesTracks { maybeRestoreAVSeriesTracks() }
        var caps = FlayerCapabilities(); caps.canSeek = isLiveTransport ? model.seekableRange != nil : avEngine.isSeekable; caps.canChangeRate = true
        caps.canStepFrame = video != nil; caps.canSnapshot = video != nil; caps.canRecord = originalSource?.isLocalFile == true && BackendToolLocator.executable("ffmpeg") != nil
        caps.canPictureInPicture = video != nil && PlaybackPictureInPictureBridge.supported
        caps.supportsHDROutput = hdrPresentation.output.isEDR; caps.supportsThumbnails = source.isLocalFile || remoteCacheThumbnailsAvailable
        model.capabilities = caps
        applyAVFoundationRoute(videoCodec: video?.codec, externalPlaybackActive: avEngine.isExternalPlaybackActive,
                               isPlaying: avEngine.state == .playing)
        if firstFrameAVItem != nil {
            observeFirstFrameClock(position: avEngine.currentTime, discontinuity: avEngine.pictureClockRevision,
                                   canMeasure: avEngine.pictureClockCanMeasure)
        }
        updateHoldPlayback(for: model.phase)
        if !hasPlaybackHold, playbackRanges.onPlaybackUpdate() == nil { sampleVodPlayback() }
        saveResume()
        captureArtworkPlaybackFrame()
    }

    @discardableResult
    func applyAVFoundationRoute(videoCodec: String?, externalPlaybackActive: Bool, isPlaying: Bool) -> Task<Void, Never>? {
        let becameExternal = externalPlaybackActive && !route.externalPlaybackActive
        route.update(engine: .avfoundation, videoCodec: videoCodec, externalPlaybackActive: externalPlaybackActive,
                     isPlaying: isPlaying)
        refreshSystemFirstFrame()
        return becameExternal ? reopenCachedAVFoundationForAirPlay() : nil
    }

    @discardableResult
    private func reopenCachedAVFoundationForAirPlay() -> Task<Void, Never>? {
        guard route.externalPlaybackActive, model.engine == .avfoundation, item.stage == .ready,
              openTask == nil, !webQuality.isSwitching, model.phase != .ended,
              let cached = remoteCacheRoute, cached.generation == generation, let source = originalSource else { return nil }
        let token = generation
        let localURL = cached.source.url
        return Task { [weak self] in
            // Defence in depth: close() and performOpen also clear externalPlaybackActive and remoteCacheRoute.
            guard let self, self.generation == token, self.remoteCacheRoute?.source.url == localURL,
                  self.route.externalPlaybackActive, self.model.engine == .avfoundation, !self.webQuality.isSwitching,
                  self.model.phase != .ended else { return }
            let request = FlayerOpenRequest(source: .url(source.url), autoplay: self.userWantsPlayback,
                                            startTime: self.vodSourceSeconds(atPlayerTime: self.transportPosition), livePolicy: self.livePolicy,
                                            enginePreference: self.lastOpenRequest?.enginePreference)
            // Unloading the loopback item can change the observed route before the new engine starts.
            try? await self.open(request, airPlayHandoff: true)
        }
    }
    private func selectAVTrack(_ track: FlayerTrackID?, kind: FlayerTrackKind) throws {
        guard let item = avEngine.player.currentItem else { throw FlayerError(category: .unsupportedFormat, message: FL("没有已加载的媒体")) }
        let characteristic: AVMediaCharacteristic = kind == .audio ? .audible : .legible
        guard kind != .video, let group = item.asset.mediaSelectionGroup(forMediaCharacteristic: characteristic) else { throw FlayerError(category: .unsupportedFormat, message: FL("当前媒体没有可切换的此类轨道")) }
        if let track, let index = Int(track.raw), group.options.indices.contains(index) { item.select(group.options[index], in: group) }
        else if track == nil { item.select(nil, in: group) }
        else { throw FlayerError(category: .unsupportedFormat, message: FL("轨道编号无效")) }
    }
    /// Only libass renders styled subtitles, so subtitles attached to the open choose mpv, unless
    /// the probe finds Dolby Vision that only the system engine shows in the right colours.
    private func selectEngine(for source: MediaSource, preference: FlayerEngineKind?, attachedSubtitles: [URL], token: UInt64) async throws -> FlayerEngineKind {
        automaticRouting = nil
        let requested = Self.requestedEngine(preference: preference, configured: configuration.defaultEngine, hasSubtitles: !attachedSubtitles.isEmpty)
        var input = routingInput(engine: requested.engine, source: source)
        if input.explicitEngine != nil { return PlaybackRoutingPolicy.decide(input).engine }
        // Only local MP4/MOV can go to the system engine; everything else needs no probe.
        if !input.isVirtual, source.isLocalFile, PlaybackRoutingPolicy.systemContainers.contains(input.containerExtension.lowercased()) {
            let metadata = try? await MediaProbe.metadata(for: source, network: NetworkSettings())
            if let hook = didProbeRouting { await hook() }
            // A newer open may have started meanwhile: nothing below may describe it.
            try check(token)
            if let metadata { input.hdr = metadata.hdr; input.videoCodec = metadata.videoTracks.first?.codec; input.avPlayable = metadata.isPlayable }
        }
        if requested.subtitlesChoose {
            guard PlaybackRoutingPolicy.keepsSystemEngineForSubtitles(input) else { return .mpv }
            subtitlesAwaitingMPV = (token, attachedSubtitles)
            emit(.message(FL("杜比视界视频由系统内核播放以保持颜色正确；外挂字幕需要 mpv 内核，改用 mpv 内核即可加载（颜色将不正确）"), symbol: "captions.bubble"))
        }
        automaticRouting = input
        return PlaybackRoutingPolicy.decide(input).engine
    }
    /// The engine an open asks routing for. mpv, asked for or configured as the default engine,
    /// renders attached subtitles itself. Otherwise attached subtitles leave the choice to routing
    /// (`subtitlesChoose`: mpv unless Dolby Vision keeps the system engine), also over a configured
    /// system engine; an explicit preference always wins.
    nonisolated static func requestedEngine(preference: FlayerEngineKind?, configured: FlayerEngineKind?,
                                            hasSubtitles: Bool) -> (engine: FlayerEngineKind?, subtitlesChoose: Bool) {
        if let preference { return (preference, false) }
        if configured == .mpv || !hasSubtitles { return (configured, false) }
        return (nil, true)
    }
    /// Subtitles that travel with this open (pending for its token) followed by the batch's own
    /// subtitles of the file it plays.
    private func attachedSubtitles(for source: MediaSource, token: UInt64) -> [URL] {
        let pending = externalSubtitles(token: token, source: source)?.urls ?? []
        guard source.isLocalFile else { return pending }
        let known = Set(pending.map(\.standardizedFileURL))
        return pending + batchSubtitles(for: source.url).filter { !known.contains($0.standardizedFileURL) }
    }
    /// The subtitles of a batch of opened files, by media file: whenever one of these files opens
    /// (the first one, a playlist advance, a pick from the list, an engine switch, a retry) its own
    /// attach. Each batch that brings subtitles replaces the previous one; close() forgets them.
    /// Kept in memory only.
    func setBatchSubtitles(_ subtitles: [URL: [URL]]) {
        batchSubtitles = [:]
        for (media, urls) in subtitles where media.isFileURL && !urls.isEmpty { batchSubtitles[Self.batchKey(media), default: []] += urls }
    }
    /// The batch subtitles that attach whenever `media` opens.
    func batchSubtitles(for media: URL) -> [URL] {
        batchSubtitles.isEmpty ? [] : batchSubtitles[Self.batchKey(media)] ?? []
    }
    private nonisolated static func batchKey(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path }
    private func routingInput(engine: FlayerEngineKind?, source: MediaSource) -> PlaybackRoutingInput {
        PlaybackRoutingInput(explicitEngine: engine, isVirtual: source.kind == .virtual, isLocalFile: source.isLocalFile,
            isLive: source.isLiveStream == true, containerExtension: source.url.pathExtension,
            decoders: configuration.decoderCapabilities, display: currentDisplayCapability(),
            nativeHDR: configuration.hdrNativeDisplay, mpvEDRAllowed: mpvEDRAvailable)
    }
    /// The screen the video is on (the main screen while no window hosts it).
    func currentDisplayCapability() -> HDRDisplayCapability {
        if let override = configuration.displayCapabilityOverride { return override }
        return HDRDisplayCapability.current(for: container.window?.screen) {
            if let cachedHDREligibility { return cachedHDREligibility }
            let answer = readHDREligibility()
            cachedHDREligibility = answer
            return answer
        }
    }
    /// mpv runs on the float framebuffer it was asked for; before the backend exists, the setting decides.
    private var mpvEDRAvailable: Bool {
        guard let core = mpv else { return configuration.mpvEDROutput && !configuration.softwareRendering }
        return core.configuration.floatFramebuffer && core.renderer.isFloatFramebuffer
    }
    /// What live/web resolution ranks with now: no hardware decoders while hardware decoding
    /// is off, HDR on equal terms when mpv presents it in EDR on this screen, and the
    /// preferred audio languages for a web video's separate audio track.
    var liveRankingOptions: LiveRankingOptions {
        var options = configuration.liveRanking
        if !configuration.hardwareDecoding {
            options.decoders = FlayerDecoderCapabilities(hardware: [], performanceCores: options.decoders.performanceCores)
        }
        if configuration.hdrNativeDisplay, mpvEDRAvailable, currentDisplayCapability().supportsEDR { options.sdrOutput = false }
        options.preferredAudioLanguages = configuration.preferredAudioLanguages
        // The system's default browser is looked up only when the option is on and confirmed.
        let google = configuration.googleBrowserLogin
        options.googleCookieBrowser = google.enabled && google.isConfirmed
            ? google.browser(defaultBrowser: google.chosen == nil ? DefaultBrowser.currentBrowser() : nil) : nil
        return options
    }

    /// Recomputes how HDR is presented from what plays now and the current screen. On mpv
    /// it also retags the layer and, when EDR output starts or stops, rewrites mpv's colour targets.
    func refreshHDRPresentation() {
        guard item.stage != .resolving, let source = originalSource, model.media != nil else {
            if hdrPresentation.output != .sdr { hdrPresentation.output = .sdr }
            if hdrPresentation.reason != nil { hdrPresentation.reason = nil }
            return
        }
        // An automatic choice is re-evaluated with what the engine reports, so its reason ("cannot
        // decode in hardware", "this format plays on mpv") survives; otherwise the engine is explicit.
        var input = automaticRouting ?? routingInput(engine: model.engine, source: source)
        input.hdr = sourceHDR; input.display = currentDisplayCapability()
        input.nativeHDR = configuration.hdrNativeDisplay; input.mpvEDRAllowed = mpvEDRAvailable
        var decision = PlaybackRoutingPolicy.decide(input)
        if decision.engine != model.engine { input.explicitEngine = model.engine; decision = PlaybackRoutingPolicy.decide(input) }
        if hdrPresentation.output != decision.output { hdrPresentation.output = decision.output }
        if hdrPresentation.reason != decision.reason { hdrPresentation.reason = decision.reason }
        if model.capabilities.supportsHDROutput != decision.output.isEDR { model.capabilities.supportsHDROutput = decision.output.isEDR }
        if hdrPresentation.display != input.display { hdrPresentation.display = input.display }
        guard model.engine == .mpv, !configuration.softwareRendering else { return }
        if mpvEDRTarget != appliedEDRLayer {
            // An open in progress applies it itself before replaying the colour settings.
            if openTask == nil { launch { c in await c.syncMPVHDROutput(fallsBackOnFailure: true) } }
        } else { updateMPVLayerOutput() }
    }
    /// The transfer mpv must write for EDR output; nil when the user's colour settings apply.
    private var mpvEDRTarget: MPVLayerOutput? {
        guard model.engine == .mpv, hdrPresentation.output == .mpvEDR else { return nil }
        return MPVHDROutputPlan.layerOutput(output: .mpvEDR, sourceTransfer: sourceHDR.transferFunction, user: advancedMedia.color)
    }
    /// Output mode and source transfer the colour transaction composes with.
    var mpvHDROutput: HDROutputMode { model.engine == .mpv ? hdrPresentation.output : .sdr }
    var mpvSourceTransfer: String { sourceHDR.transferFunction }
    /// Rewrites mpv's colour targets when EDR output starts or stops, keeping the colour settings
    /// a transaction in flight asked for. When the rewrite fails, mpv keeps what it wrote before;
    /// `fallsBackOnFailure` then shows a refused EDR start as tone mapping (an open replays the
    /// colour settings itself, so its own sync does not).
    func syncMPVHDROutput(fallsBackOnFailure: Bool = false) async {
        let target = mpvEDRTarget
        if target != appliedEDRLayer {
            do { try await advancedMedia.applyColor(advancedMedia.requestedColor) }
            catch where fallsBackOnFailure && mapError(error).category != .cancelled
                && target != nil && mpvEDRTarget == target && appliedEDRLayer != target {
                hdrPresentation.output = .mpvToneMapped
                hdrPresentation.reason = FL("无法切换到 mpv EDR 输出，HDR 映射到 SDR")
                model.capabilities.supportsHDROutput = false
            } catch {}
        }
        updateMPVLayerOutput()
    }
    /// A colour transaction committed: records the EDR transfer it wrote (nil for the user's targets) and retags the layer.
    func didWriteMPVColorTargets(edr layer: MPVLayerOutput?) {
        appliedEDRLayer = layer
        updateMPVLayerOutput()
    }
    /// Tags the mpv layer, and GPU readbacks, for what mpv's colour targets encode now (PQ, HLG or untagged SDR).
    func updateMPVLayerOutput() {
        guard model.engine == .mpv else { return }
        let output = appliedEDRLayer ?? MPVHDROutputPlan.layerOutput(output: .sdr, sourceTransfer: nil, user: advancedMedia.color)
        mpv?.renderer.outputEncoding = output
        container.mpvLayer?.apply(output)
    }
    func composedMPVVideoFilters(_ settings: FlayerVideoAdjustments, auxiliary: [String: String]? = nil) -> String {
        Self.appendMPVFilter(Self.composeFilters(PlaybackFilterBuilder.videoFilters(settings), extra: auxiliary ?? auxiliaryVideoFilters),
                             configuration.extraMPVVideoFilter)
    }
    /// Only a CPU filter needs frames copied back. mpv can deinterlace native hardware frames.
    func mpvHWDec(for filters: String? = nil) -> String {
        MPVDecoderPolicy.hwdec(enabled: configuration.hardwareDecoding,
                               renderMode: mpv?.renderer.mode ?? (configuration.softwareRendering ? .software : .openGL),
                               needsSoftwareFrames: !(filters ?? composedMPVVideoFilters(currentVideoAdjustments)).isEmpty)
    }
    /// Stage, compose and publish under the same FIFO gate as legacy picture edits.
    /// A failed or superseded native write must not publish an uninstalled slot.
    func applyComposedVideoFilters(_ edit: (inout [String: String]) -> Void = { _ in }) async throws {
        guard model.engine == .mpv, let core = mpv else { return }
        let token = generation, fence = auxiliaryOpeningFence
        try await videoFilterGate.run {
            try Task.checkCancellation()
            guard generation == token, mpv === core else { throw CancellationError() }
            var slots = auxiliaryVideoFilters
            edit(&slots)
            let filters = composedMPVVideoFilters(currentVideoAdjustments, auxiliary: slots)
            auxiliaryVideoRevision &+= 1
            _ = try await core.applyVideoFilterTransaction([.string("vf", filters)], filters: filters,
                desiredDecoder: configuration.softwareRendering ? nil : mpvHWDec(for: filters),
                expectedGeneration: nil, namespace: legacyPropertyNamespace, domain: "auxiliary-video",
                revision: auxiliaryVideoRevision, fence: fence)
            guard generation == token, mpv === core else { throw CancellationError() }
            auxiliaryVideoFilters = slots
        }
    }
    /// 画质预设: applied now to a playing mpv source, otherwise at the next open.
    public func setVideoQuality(_ preset: MPVVideoQualityPreset) {
        configuration.videoQuality = preset
        guard model.engine == .mpv, mpv != nil, originalSource != nil, !configuration.softwareRendering else { return }
        launch { c in
            try await c.advancedMedia.applyQualityPreset(preset)
            c.commandRuntime?.videoService?.pictureEffects.qualityTierDidChange()
        }
    }
    private func sources(for source: FlayerOpenRequest.Source, expandSimilar: Bool = true) async throws -> [MediaSource] {
        try await plainSources(for: source, expandSimilar: expandSimilar).map(overridden).map(markingDriveFile)
    }
    /// A network file of a drive carries its `driveID`, taken from the queue item for the same URL (which
    /// may outlive the drive) or else from the registry, so it persists and can report a removed drive.
    private func markingDriveFile(_ source: MediaSource) -> MediaSource {
        guard !source.url.isFileURL, source.kind != .virtual, source.driveID == nil else { return source }
        var marked = source
        marked.driveID = playlist.items.first { $0.url == source.url && $0.driveID != nil }?.driveID ?? drives.driveID(of: source.url)
        return marked
    }
    /// Test synchronization hook invoked off-actor after a directory/playlist probe returns, before `@MainActor` resume.
    var directoryProbeAfterScan: (@Sendable () async -> Void)?
    /// Test synchronization hook invoked on `@MainActor` after a directory/playlist probe returns, before `Task.checkCancellation()`.
    var directoryProbeAfterReturn: (@MainActor () async -> Void)?

    /// Directory listings run off the main actor: a folder behind a system privacy prompt blocks `open()` until the
    /// prompt is answered, and the interface must stay responsive meanwhile.
    private func plainSources(for source: FlayerOpenRequest.Source, expandSimilar: Bool) async throws -> [MediaSource] {
        let afterScan = directoryProbeAfterScan
        switch source {
        case .files(let urls):
            let policy = configuration.similarFiles
            if expandSimilar, urls.count == 1, urls[0].isFileURL, policy != .selected {
                let file = urls[0]
                let siblings = try await PlaybackDirectoryProbe.run({ try Self.scanSiblings(of: file, policy: policy) }, afterScan: afterScan)
                if let afterReturn = directoryProbeAfterReturn { await afterReturn() }
                try Task.checkCancellation()
                if let siblings, siblings.count > 1 { return siblings.map { MediaSource(url: $0) } }
            }
            return urls.map { MediaSource(url: $0, kind: $0.isFileURL ? .file : .url) }
        case .url(let url):
            if let handle = creatorMediaHandle, let current = virtualSources[handle], url == current.url { return [current] }
            return [virtualSources[url] ?? MediaSource(url: url, kind: url.isFileURL ? .file : .url)]
        case .text(let text):
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return [] }
            // Typed, pasted or dropped text: the web address inside a shared sentence, a path or another scheme as before.
            switch LinkExtractor.target(of: value) {
            case .address(let url): return [MediaSource(url: url, kind: .url)]
            case .refused(let error): throw FlayerError(category: .unsupportedFormat, message: error.localizedDescription)
            case .other: break
            }
            if let url = URL(string: value), url.scheme != nil { return [MediaSource(url: url, kind: url.isFileURL ? .file : .url)] }
            guard LinkExtractor.looksLikeLocation(value) else { throw FlayerError(category: .unsupportedFormat, message: LiveResolverError.noAddress.localizedDescription) }
            return [MediaSource(url: URL(fileURLWithPath: (value as NSString).expandingTildeInPath))]
        case .folder(let url):
            guard url.isFileURL else { throw FlayerError(category: .unsupportedFormat, message: FL("文件夹必须是本地路径")) }
            let files = try await PlaybackDirectoryProbe.run({ try Self.scanFolder(in: url) }, afterScan: afterScan)
            if let afterReturn = directoryProbeAfterReturn { await afterReturn() }
            try Task.checkCancellation()
            return files.map { MediaSource(url: $0) }
        case .playlist(let url):
            let entries = try await PlaybackDirectoryProbe.playlist(at: url, afterScan: afterScan)
            if let afterReturn = directoryProbeAfterReturn { await afterReturn() }
            try Task.checkCancellation()
            return entries
        }
    }
    nonisolated static func isTransientLiveFailure(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let native = error as? NativeLiveError { return !native.rateLimited && (native.category == .network || native.category == .timeout) }
        if let flayer = error as? FlayerError { return [.network, .timeout, .liveNoPlayableStream, .internalError].contains(flayer.category) }
        if let url = error as? URLError {
            return [.timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed, .cannotFindHost, .notConnectedToInternet, .badServerResponse].contains(url.code)
        }
        return (error as NSError).domain == NSURLErrorDomain
    }
    /// An opaque request handle keeps the private URL out of commands/retry identity; .virtual keeps the source
    /// out of history/playlist persistence and bypasses site/page resolvers. Only one handle is retained.
    func openCreatorMedia(_ address: URL, title: String) async throws -> Bool {
        try Task.checkCancellation()
        guard !mpvDiagnosticLogIsOn() else { throw CreatorFeedError.privateDiagnostics }
        guard let url = CreatorFeedInput.url(address.absoluteString) else { throw CreatorFeedError.invalidURL }
        if let prior = creatorMediaHandle { virtualSources.removeValue(forKey:prior) }
        guard let handle = URL(string:"flayer-creator-item://item/" + UUID().uuidString) else { throw CreatorFeedError.invalidURL }
        creatorMediaHandle = handle
        virtualSources[handle] = MediaSource(url:url, kind:.virtual, title:title)
        let expected = generation &+ 1
        do { try await open(.init(source:.url(handle),enginePreference:.mpv)) }
        catch {
            guard generation == expected, creatorMediaHandle == handle, !Task.isCancelled else { throw CancellationError() }
            virtualSources.removeValue(forKey:handle); creatorMediaHandle = nil
            if error is CancellationError || (error as? FlayerError)?.category == .cancelled { throw CancellationError() }
            return false
        }
        try Task.checkCancellation()
        guard generation == expected, creatorMediaHandle == handle else { throw CancellationError() }
        return true
    }

    func registerVirtualSource(_ url: URL, title: String) { virtualSources[url] = MediaSource(url: url, kind: .virtual, title: title) }
    /// A prepared source (media server stream) that plays as given: its headers, title and
    /// subtitle are kept, it never goes to the webpage resolver and it is never persisted.
    /// `subtitles` load unselected, tagged with `languages`, on every open of it; the subtitle
    /// language preference then picks one.
    func registerVirtualSource(_ source: MediaSource, subtitles: [URL] = [], languages: [URL: String] = [:], seriesKey: SeriesTrackKey? = nil) {
        var source = source; source.kind = .virtual; virtualSources[source.url] = source
        seriesRegisteredKeys[source.url] = seriesKey
        virtualSubtitles[source.url] = subtitles.isEmpty ? nil : (subtitles, languages)
    }
    func unregisterVirtualSource(_ url: URL) { seriesRegisteredKeys.removeValue(forKey: url); virtualSources.removeValue(forKey: url); virtualSubtitles.removeValue(forKey: url) }
    /// The subtitles the open of `token` loads: those it was given, otherwise those registered with its virtual source.
    private func externalSubtitles(token: UInt64, source: MediaSource) -> (urls: [URL], select: Bool, languages: [URL: String])? {
        if let pending = pendingExternalSubtitles, pending.token == token { return (pending.urls, pending.select, pending.languages) }
        guard source.kind == .virtual, let registered = virtualSubtitles[source.url] else { return nil }
        return (registered.urls, false, registered.languages)
    }
    /// Registers launch details per URL. Every path that turns a URL into a MediaSource applies them,
    /// so retry, auto-advance and engine switches keep them. An empty override removes the URL's
    /// entry, so a later plain launch of the same URL does not reuse old headers. The table stays small:
    /// past 256 entries it starts over.
    func setSourceOverrides(_ overrides: [URL: PlaybackSourceOverride]) {
        if sourceOverrides.count + overrides.values.filter({ !$0.isEmpty }).count > 256 { sourceOverrides.removeAll() }
        for (url, override) in overrides {
            if override.isEmpty { sourceOverrides.removeValue(forKey: Self.overrideKey(url)) }
            else { sourceOverrides[Self.overrideKey(url)] = override }
        }
    }
    private func overridden(_ source: MediaSource) -> MediaSource {
        guard source.kind != .virtual, let override = sourceOverrides[Self.overrideKey(source.url)] else { return source }
        return override.applied(to: source)
    }
    private static func overrideKey(_ url: URL) -> URL { url.isFileURL ? url.standardizedFileURL : url }
    private func persistableSource(_ source: MediaSource) -> MediaSource? { MediaPersistence.source(source) }
    /// Follow a successful organizer receipt without reloading the already open file descriptor.
    func followOrganizer(_ receipt: LocalFileOrganizer.Receipt, root: URL) {
        originalSource = playlist.followOrganizer(receipt, root: root, playing: originalSource)
    }

    /// Playback never awaits the profile. If it wins the race, recordOpened sees the
    /// enriched room; otherwise only the still-current privacy-checked visit is updated.
    private func startLiveRoomStreamer(_ room: LiveRoomInfo, token: UInt64) {
        liveRoomStreamer.start(room) { [weak self] name in
            guard let self, generation == token, !hasShutDown,
                  let current = liveResolution, liveRoomStreamer.matches(current.room) else { return }
            liveResolution = liveRoomStreamer.applying(to: current)
            if model.live?.platform.id == current.room.platform.id && model.live?.roomID == current.room.roomID {
                model.live?.streamer = name
            }
            if let visit = liveHistoryPrivacyVisit, visit.generation == token, livePictureAllowed(visit) {
                library.saveRoomStreamer(name, for: visit.visit)
            }
        }
    }

    func noteSuccessfulOpen(_ source: MediaSource) {
        guard configuration.persistHistory else { return }
        if liveResolution?.room.isLive == true, artworkCaptureDisabledGeneration == generation { return }
        if source.url.scheme == VodURLCodec.scheme { onVodSubscriptionPlayback?(source.url, false, model.media?.height) }
        let room = liveResolution?.room
        if let visit = library.notePlaybackOpened(source: source, resumeSource: resumeSource(for: source, opened: true), liveRoom: room) {
            let picture = LiveHistoryPicture(visit, cover: room?.coverURL, generation: generation, privacyEpoch: liveHistoryPrivacyEpoch)
            liveHistoryPicture = picture
            liveHistoryPrivacyVisit = picture
        }
        library.recordTrackCounts(for: source, tracks: model.tracks, chapterCount: model.chapters.isEmpty && !didReadChapters ? nil : model.chapters.count)
    }

    func invalidateArtworkPlaybackCapture() {
        liveHistoryPrivacyEpoch &+= 1
        let visit = liveHistoryPrivacyVisit
        liveHistoryPrivacyVisit = nil
        liveHistoryPicture?.capture.reset()
        liveHistoryPicture = nil
        visit?.initialTask?.cancel()
        artworkCaptureDisabledGeneration = generation
        artworkCapture.reset()
        if !configuration.persistHistory, let visit, visit.generation == generation, visit.wrotePicture {
            library.discardRoomPicture(for: visit.visit)
        }
    }

    private func setArtworkPlaybackSource(_ url: URL?) {
        guard artworkPlaybackSource != url else { return }
        artworkPlaybackSource = url
        onArtworkPlaybackSourceChanged?(url)
    }

    private func beginArtworkPlaybackCapture(_ source: MediaSource, request: FlayerOpenRequest) {
        guard configuration.persistHistory, artworkCaptureDisabledGeneration != generation,
              let saved = persistableSource(source) else { return }
        if let live = liveHistoryPicture, live.generation == generation {
            live.capture.begin(url: saved.url, storeGeneration: 0, start: model.position, keepWholeFrame: true)
            captureArtworkPlaybackFrame()
            return
        }
        guard model.live == nil else { return }
        onArtworkPlaybackOpened?(saved.url)
        guard onArtworkPlaybackFrame != nil, let store = library.artworkStore else { return }
        let duration = model.duration ?? 0
        var start = openingPosition(for: request, source: source) ?? 0
        // MPV skips a resume point in the first five seconds or within five seconds of the end (see the open path);
        // the near-end rule needs a known duration, otherwise a resume at 1200 s would be reset to 0.
        if model.engine == .mpv, request.startTime == nil, start <= 5 || (duration > 0 && start >= duration - 5) { start = 0 }
        let target = PlaybackEngine.clampedSeekTarget(start, duration: duration, isSeekable: model.capabilities.canSeek) ?? 0
        artworkCapture.begin(url: saved.url, storeGeneration: store.currentGeneration, start: target)
        captureArtworkPlaybackFrame()
    }

    private func captureArtworkPlaybackFrame() {
        guard configuration.persistHistory, resumedGeneration == generation,
              model.phase == .playing || (model.phase == .ended && userWantsPlayback) || (liveHistoryPicture != nil && model.phase == .paused),
              !webQuality.isSwitching, liveHistoryPicture != nil || onArtworkPlaybackFrame != nil else { return }
        let live = liveHistoryPicture, offer = onArtworkPlaybackFrame, accepted = acceptedLiveEarlyFrame
        if live?.initialTask != nil { return }
        let engine = model.engine
        let item = engine == .avfoundation ? avEngine.player.currentItem : nil
        // A paused room has no later clock tick. Do not spend its first opportunity before this load holds a picture.
        // Even with no video, a live visit observes the end of the same capture window and can use its cover.
        let canSample = model.capabilities.canSnapshot && (live == nil || engine != .mpv || firstFramePresented)
            && (engine == .mpv || item != nil)
        guard live != nil || canSample else { return }
        let core = mpv, native = nativeGeneration
        (live?.capture ?? artworkCapture).observe(position: model.position, playerItem: item, samplingEnabled: canSample) { minimumPosition in
            guard let core, let native else { return nil }
            return await core.artworkFrame(expectedGeneration: native, minimumPosition: minimumPosition)
        } offer: { [weak self] url, frame, storeGeneration in
            if let live {
                self?.startInitialRoomPicture(live, frame: frame)
                accepted?(url)
            } else { offer?(url, frame, storeGeneration) }
        } onExhausted: { [weak self] in
            if let live { self?.startInitialRoomPicture(live, frame: nil) }
        }
    }

    private func livePictureAllowed(_ live: LiveHistoryPicture) -> Bool {
        configuration.persistHistory && liveHistoryPrivacyEpoch == live.privacyEpoch && library.roomVisitIsCurrent(live.visit)
    }

    @discardableResult
    private func writeLivePicture(_ jpeg: Data, for live: LiveHistoryPicture, leaving: Bool) -> Bool {
        guard !Task.isCancelled, !live.wroteLeavingPicture, livePictureAllowed(live),
              library.saveRoomPicture(jpeg, for: live.visit) else { return false }
        live.wrotePicture = true
        if leaving { live.wroteLeavingPicture = true }
        // A synchronous library observer could opt out during publication. Retire this visit's receipt too.
        if liveHistoryPrivacyEpoch != live.privacyEpoch {
            library.discardRoomPicture(for: live.visit)
            return false
        }
        return true
    }

    /// The frame is durable before a normal application quit, without a second capture on the quit path.
    /// Once this visit has an initial attempt, even an invalid image or an empty cover is not fetched again.
    @discardableResult
    private func startInitialRoomPicture(_ live: LiveHistoryPicture, frame: RGBFrame?) -> Task<Void, Never>? {
        if let task = live.initialTask { return task }
        guard !live.wroteLeavingPicture, livePictureAllowed(live) else { return nil }
        let encode = livePictureEncode, fetch = liveCoverFetch
        let task = Task { [weak self] in
            guard !Task.isCancelled, !live.wroteLeavingPicture, self?.livePictureAllowed(live) == true else { return }
            var jpeg: Data?
            if let frame { jpeg = await encode(frame) }
            if jpeg == nil, !Task.isCancelled, !live.wroteLeavingPicture, self?.livePictureAllowed(live) == true {
                jpeg = await LiveRoomPicture.coverJPEG(live.cover, fetch: fetch)
            }
            if let jpeg { self?.writeLivePicture(jpeg, for: live, leaving: false) }
        }
        live.initialTask = task
        if liveHistoryPicture === live { lastLivePictureTask = task }
        return task
    }

    /// Never await from close, next open, shutdown or a terminal engine callback. They own playback, not artwork.
    private func finishLiveHistoryPicture() {
        guard let live = liveHistoryPicture else { return }
        liveHistoryPicture = nil
        guard live.generation == generation, configuration.persistHistory,
              liveHistoryPrivacyEpoch == live.privacyEpoch else { live.capture.reset(); return }
        let core = model.engine == .mpv ? mpv : nil, native = nativeGeneration
        let lastAV = model.engine == .avfoundation ? live.capture.bufferedLeavingFrame(for: avEngine.player.currentItem) : nil
        let read = liveLastFrame, encode = livePictureEncode, deadline = liveFrameDeadline
        let pendingEarly = live.capture.task
        let allowed: @MainActor () -> Bool = { [weak self] in self?.livePictureAllowed(live) == true }
        // Queue the generation-bound request before teardown/replacement, not only after another task has suspended.
        let leaving: Task<RGBFrame?, Never>?
        if let core, let native {
            leaving = Task { guard allowed() else { return nil }; return await read(core, native) }
        } else { leaving = nil }
        lastLivePictureTask = Task { [weak self] in
            defer { leaving?.cancel(); live.capture.reset() }
            guard allowed() else { return }
            let late: RGBFrame?
            if let leaving {
                late = await LiveLeavingFrame().read(deadline: deadline) { await leaving.value }
                leaving.cancel()
            } else { late = lastAV?() }
            guard allowed() else { return }
            if let late, let jpeg = await encode(late), allowed(),
               self?.writeLivePicture(jpeg, for: live, leaving: true) == true {
                live.initialTask?.cancel()
                return
            }
            if live.initialTask == nil, let pendingEarly, allowed() {
                _ = await LiveLeavingFrame().read(deadline: deadline) { await pendingEarly.value; return nil }
            }
            live.capture.reset()
            guard allowed() else { return }
            // No usable leaving frame: finish the existing initial attempt, or start its sole cover fallback.
            // In particular, never re-encode a durable early frame or fetch an already attempted cover.
            if let initial = self?.startInitialRoomPicture(live, frame: nil) { await initial.value }
        }
    }

    private func restoreBookmarks() {
        guard let source = originalSource, source.isLocalFile || offlineSelection?.original == source.url else { return }; bookIDs.removeAll()
        model.bookmarks = library.bookmarks(for: source.url).map { saved in
            let id = UUID(); bookIDs[id] = saved.id; return .init(id: id, title: saved.title, time: saved.time)
        }
    }
    /// Audio/subtitle language preferences; only fills in what the file and the user left unselected
    /// (see `preferredSubtitle` for subtitles attached unselected).
    private func applyTrackPreferences(_ core: MPVBackend, token: UInt64, native: UInt64, selectSubtitle: Bool,
                                       outrankingSubtitleSelection: Bool) async {
        guard let tracks = try? await core.currentTrackList(), token == generation, native == nativeGeneration else { return }
        let rank = Self.languageRank
        let audio = tracks.filter { $0.kind == "audio" }
        if !configuration.preferredAudioLanguages.isEmpty, audio.count > 1, !audio.contains(where: { $0.selected && $0.isDefault }),
           let best = audio.min(by: { rank($0, configuration.preferredAudioLanguages) < rank($1, configuration.preferredAudioLanguages) }),
           rank(best, configuration.preferredAudioLanguages) < configuration.preferredAudioLanguages.count, !best.selected {
            if configuration.rememberSeriesTracks && configuration.persistHistory {
                if !seriesManualKinds.contains(.audio) {
                    _ = try? await core.selectSeriesFileTrack(.audio, id: .init(kind: .audio, raw: String(best.id)),
                                                              expected: native, fence: seriesGlobalAudioFence)
                }
            } else { try? await core.selectTrack(kind: "audio", id: best.id) }
        }
        guard selectSubtitle, configuration.autoSelectSubtitles else { return }
        let decision = Self.subtitleOpenDecision(isCurrentOpen: generation == token && nativeGeneration == native && !Task.isCancelled,
            userChoseSubtitle: openingSubtitleSelection?.revision != subtitleSelectionRevision,
            existingTracks: tracks.filter { $0.kind == "sub" }, outrankingSelection: outrankingSubtitleSelection,
            languages: configuration.preferredSubtitleLanguages, interfaceLanguage: FlayerL10n.current.rawValue)
        if case .existingTrack(let id) = decision.selection {
            await selectAutomaticSubtitle(id, on: core, token: token, native: native, domain: "preferences")
        }
    }
    /// Position of the track's language in `languages`; `languages.count` when it is not there.
    nonisolated static func languageRank(_ track: MPVTrack, _ languages: [String]) -> Int {
        let code = track.language.lowercased()
        guard !code.isEmpty, let index = languages.firstIndex(where: { code == $0.lowercased() || code.hasPrefix($0.lowercased() + "-") }) else { return languages.count }
        return index
    }
    /// The subtitle to select by language preference (text before image, external first), or nil to keep
    /// the current one. A selection stays, unless `outrankingSelection` (subtitles were attached unselected)
    /// and another track's language is strictly more preferred than the selected one's.
    nonisolated static func preferredSubtitle(among subtitles: [MPVTrack], languages: [String], outrankingSelection: Bool) -> MPVTrack? {
        let image: Set<String> = ["hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle", "xsub"]
        let best = subtitles.min { a, b in
            let ka = (languageRank(a, languages), image.contains(a.codec.lowercased()) ? 1 : 0, a.external ? 0 : 1, a.id)
            let kb = (languageRank(b, languages), image.contains(b.codec.lowercased()) ? 1 : 0, b.external ? 0 : 1, b.id)
            return ka < kb
        }
        guard let best, let selected = subtitles.first(where: \.selected) else { return best }
        guard outrankingSelection, languageRank(best, languages) < languageRank(selected, languages) else { return nil }
        return best
    }
    private func noteSubtitleSelection() {
        subtitleSelectionRevision &+= 1
        openingSubtitleSelection?.fence.cancel()
        subtitleEditing.cancel()
    }
    private func loadManualSubtitle(_ url: URL, on core: MPVBackend, secondary: Bool = false, expectedGeneration: UInt64? = nil) async throws {
        let token = expectedGeneration ?? generation
        try check(token)
        let key = Self.subtitleFileKey(url)
        manuallyAttachedSubtitleFiles[key, default: 0] += 1
        do { try await core.loadSubtitle(url: url, secondary: secondary, expectedGeneration: nativeGeneration) }
        catch {
            if generation == token { manuallyAttachedSubtitleFiles[key, default: 0] -= 1 }
            throw error
        }
    }
    enum SubtitleOpenSelection: Equatable {
        case explicit(URL), sidecar(URL), existingTrack(Int)
    }

    struct SubtitleOpenAttachment {
        let url: URL
        let requestedSelection: Bool
    }

    struct SubtitleOpenDecision {
        let selection: SubtitleOpenSelection?
        let sidecarsToAddUnselected: [DiscoveredSubtitle]
    }

    nonisolated static func subtitleOpenDecision(isCurrentOpen: Bool, userChoseSubtitle: Bool,
        explicitSubtitles: [URL] = [], loadedSourceSubtitle: URL? = nil, loadedAttachments: [SubtitleOpenAttachment] = [],
        matchingSidecars: [DiscoveredSubtitle] = [], loadedSidecars: [DiscoveredSubtitle] = [],
        existingTracks: [MPVTrack] = [], outrankingSelection: Bool = false, allowsSidecarSelection: Bool = true,
        languages: [String], interfaceLanguage: String) -> SubtitleOpenDecision {
        guard isCurrentOpen else { return .init(selection: nil, sidecarsToAddUnselected: []) }
        let alreadyAttached = Set(explicitSubtitles + loadedSidecars.map { $0.candidate.url })
        let toAdd = matchingSidecars.filter { !alreadyAttached.contains($0.candidate.url) }
        var selection: SubtitleOpenSelection?
        if !userChoseSubtitle {
            if let explicit = loadedAttachments.last(where: \.requestedSelection)?.url ?? loadedSourceSubtitle {
                selection = .explicit(explicit)
            } else if explicitSubtitles.isEmpty, allowsSidecarSelection, !loadedSidecars.isEmpty {
                let candidates = SubtitleLocator.sortCandidates(loadedSidecars.map(\.candidate),
                    languageRanks: SubtitleLocator.preferredLanguageRanks(languages), interfaceLanguage: interfaceLanguage)
                // A full sidecar takes precedence over a forced one and over mpv's embedded default.
                if let preferred = candidates.first(where: { !$0.isForced }) ?? candidates.first,
                   let selected = loadedSidecars.first(where: { $0.candidate == preferred }) {
                    selection = .sidecar(selected.url)
                }
            } else if let best = preferredSubtitle(among: existingTracks, languages: languages,
                                                   outrankingSelection: outrankingSelection), !best.selected {
                selection = .existingTrack(best.id)
            }
        }
        return .init(selection: selection, sidecarsToAddUnselected: toAdd)
    }
    private nonisolated static func subtitleFileKey(_ url: URL) -> URL {
        url.isFileURL ? url.standardizedFileURL.resolvingSymlinksInPath() : url
    }
    private nonisolated static func localSidecars(_ candidates: [SubtitleLocator.Candidate]) -> [DiscoveredSubtitle] {
        let limit = DriveSidecarDiscovery.maximumSubtitles
        var files = Set<URL>()
        let distinct = candidates.filter { files.insert(subtitleFileKey($0.url)).inserted }
        var kept = Array(distinct.prefix(limit))
        if kept.count == limit, kept.allSatisfy(\.isForced),
           let full = distinct.dropFirst(limit).first(where: { !$0.isForced }) {
            kept[limit - 1] = full
        }
        return kept.map { .init(url: $0.url, candidate: $0) }
    }
    @discardableResult
    private func selectLoadedSubtitle(_ url: URL, on core: MPVBackend, token: UInt64, native: UInt64, domain: String) async -> Bool {
        let key = Self.subtitleFileKey(url)
        guard let tracks = try? await core.currentTrackList(),
              let track = tracks.last(where: {
                  guard $0.kind == "sub", $0.external, let path = $0.externalFilename, path.hasPrefix("/") else { return false }
                  return Self.subtitleFileKey(URL(fileURLWithPath: path)) == key
              }) else { return false }
        return await selectAutomaticSubtitle(track.id, on: core, token: token, native: native, domain: domain)
    }
    @discardableResult
    private func selectAutomaticSubtitle(_ id: Int, on core: MPVBackend, token: UInt64, native: UInt64, domain: String) async -> Bool {
        if domain != "attachment", let c=seriesContext, currentSeriesScope(c),
           c.used.contains(.subtitle) || c.pending[.subtitle] != nil { return false }
        guard generation == token, nativeGeneration == native, let selection = openingSubtitleSelection,
              selection.revision == subtitleSelectionRevision else { return false }
        if configuration.rememberSeriesTracks {
            do {
                _ = try await core.selectSeriesFileTrack(.subtitle, id:.init(kind:.subtitle,raw:String(id)),
                                                          expected:native, fence:selection.fence)
                return true
            } catch { return false }
        }
        // The fence also guards the hop to the native actor if the user selects a track or reopens.
        let result = try? await core.applyPropertyTransaction([.string("sid", String(id))], expectedGeneration: native,
            namespace: "subtitle-open", domain: domain, revision: token, fence: selection.fence,
            rollbackFallbacks: ["sid": .string("sid", "no")])
        return result != nil
    }
    private func check(_ token: UInt64) throws { try Task.checkCancellation(); guard token == generation else { throw CancellationError() } }
    private func mergedHeaders(_ source: MediaSource) -> [String: String] {
        var headers = source.headers
        if let ua = source.userAgent, !headers.keys.contains(where: { $0.lowercased() == "user-agent" }) { headers["User-Agent"] = ua }
        if let referer = source.referer, !headers.keys.contains(where: { $0.lowercased() == "referer" }) { headers["Referer"] = referer }
        return headers
    }
    /// Remote drives: a file of one opens through `resolve`, which may swap in a transient URL and
    /// headers. Tests replace it.
    var drives: any RemoteDriveResolving = RemoteDriveRegistry.live
    var driveResolutionCache = DriveResolutionCache()
    /// Tests may shorten the post-failure body probe's timeouts; production uses 5 s / 8 s.
    var driveBodyConfirmRequestTimeout: TimeInterval = DriveFileBodyFailure.confirmRequestTimeout
    var driveBodyFirstByteTimeout: TimeInterval = DriveFileBodyFailure.firstByteTimeout

    private enum DriveBodyConfirmationResult {
        case empty(FlayerError)
        case notProvenEmpty
    }
    private var driveBodyConfirmation: (generation: UInt64, url: URL, result: DriveBodyConfirmationResult)?

    private func driveBodyFailure(for playable: MediaSource, driveID: String?, requiresRequestAuth: Bool) -> DriveFileBodyFailure? {
        let resolvedID = driveID ?? playable.driveID ?? drives.driveID(of: playable.url)
        guard resolvedID != nil || requiresRequestAuth || drives.owns(playable.url) else { return nil }
        let isQuarkFS = resolvedID == "quarkfs"
        let version = isQuarkFS ? drives.providerVersion(for: playable.url, driveID: resolvedID) : nil
        return DriveFileBodyFailure(isQuarkFS: isQuarkFS, quarkFSVersion: version)
    }

    private func confirmDriveBodyBeforeDirectOpen(playable: MediaSource, resolved: MediaSource,
                                                  driveID: String?, requiresRequestAuth: Bool, token: UInt64) async throws {
        guard generation == token, !Task.isCancelled,
              !RemoteCacheRouting.isCacheAddress(resolved.url),
              let bodyFailure = driveBodyFailure(for: playable, driveID: driveID, requiresRequestAuth: requiresRequestAuth) else {
            return
        }
        let retryPolicy = drives.bodyCheckRetryPolicy(for: playable.url)
        try await runDriveBodyConfirmation(bodyFailure: bodyFailure, playable: playable, resolved: resolved,
                                           driveID: driveID, requiresRequestAuth: requiresRequestAuth, token: token,
                                           retryPolicy: retryPolicy, memoizeNotProvenEmpty: false)
    }

    private func confirmDriveBodyIfEmpty(after error: Error, playable: MediaSource, resolved: MediaSource,
                                         driveID: String?, requiresRequestAuth: Bool, token: UInt64) async throws {
        guard generation == token, !Task.isCancelled, !(error is CancellationError),
              !DriveFileBodyFailure.isBodyFailure(error),
              !RemoteCacheRouting.isCacheAddress(resolved.url),
              let bodyFailure = driveBodyFailure(for: playable, driveID: driveID, requiresRequestAuth: requiresRequestAuth) else {
            return
        }
        let mapped = mapError(error)
        guard mapped.category != .cancelled, mapped.category != .permissionDenied, mapped.category != .engineUnavailable else {
            return
        }
        try await runDriveBodyConfirmation(bodyFailure: bodyFailure, playable: playable, resolved: resolved,
                                           driveID: driveID, requiresRequestAuth: requiresRequestAuth, token: token,
                                           retryPolicy: nil, memoizeNotProvenEmpty: true)
    }

    private func runDriveBodyConfirmation(bodyFailure: DriveFileBodyFailure, playable: MediaSource, resolved: MediaSource,
                                          driveID: String?, requiresRequestAuth: Bool, token: UInt64,
                                          retryPolicy: WebDAVRetryPolicy?, memoizeNotProvenEmpty: Bool) async throws {
        // Run at most once per (open generation, resolved address) across fallback and cached-resolution
        // retries; refreshing to a new delivery URL confirms the new address again.
        if let confirmed = driveBodyConfirmation, confirmed.generation == token, confirmed.url == resolved.url {
            switch confirmed.result {
            case .empty(let flayer): throw flayer
            case .notProvenEmpty: return
            }
        }
        let resolver = drives
        let resolvedDriveID = driveID ?? playable.driveID ?? resolver.driveID(of: playable.url)
        let needsAuth = requiresRequestAuth || resolver.requiresRequestAuthorization(for: playable.url)
        let hadInitialAuth = resolved.headers.keys.contains { $0.lowercased() == "authorization" }
        let authorize: (@Sendable (URL) throws -> String?)?
        if needsAuth {
            authorize = { @Sendable hopURL in
                let candidate = MediaSource(url: hopURL, kind: .url)
                let updated = try resolver.reauthorize(candidate, for: playable, driveID: resolvedDriveID,
                                                       required: true, hadAuthorization: hadInitialAuth)
                return updated.headers.first { $0.key.lowercased() == "authorization" }?.value
            }
        } else {
            authorize = nil
        }
        let proxy = configuredRemoteCacheProxy.resolvedURL ?? WebDAVClient.proxyURL
        var budget = retryPolicy.map { WebDAVRetryPolicy.Budget(policy: $0, knownFile: false) }
        // Both samples of the pre-direct body check share ONE first-byte deadline (`driveBodyFirstByteTimeout`,
        // back-off excluded): the second sample only gets what the first left over, and a second sample
        // that then runs out of time reports "no data", because the first sample already proved the body empty.
        // A file that cannot use the cache route and never sends a byte therefore fails within one
        // first-byte timeout plus the back-off, not two.
        var remainingSampleBudget = driveBodyFirstByteTimeout.isFinite
            ? max(0, driveBodyFirstByteTimeout) : DriveFileBodyFailure.firstByteTimeout
        var isRetrySample = false
        let wallClock = ContinuousClock()
        while true {
            let sampleStart = wallClock.now
            do {
                try await DriveFileBodyFailure.confirmBody(
                    for: resolved, isQuarkFS: bodyFailure.isQuarkFS,
                    quarkFSVersion: bodyFailure.quarkFSVersion,
                    proxy: proxy,
                    requestTimeout: isRetrySample ? min(driveBodyConfirmRequestTimeout, remainingSampleBudget)
                                                  : driveBodyConfirmRequestTimeout,
                    firstByteTimeout: isRetrySample ? remainingSampleBudget : driveBodyFirstByteTimeout,
                    failOnTimeout: isRetrySample,
                    quarkFSReadScope: resolver.quarkFSReadScope(for: playable.url, driveID: resolvedDriveID),
                    authorize: authorize
                )
                break
            } catch let flayer as FlayerError where DriveFileBodyFailure.isBodyFailure(flayer) {
                let elapsed = wallClock.now - sampleStart
                let elapsedSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                remainingSampleBudget = max(0, remainingSampleBudget - max(0, elapsedSeconds))
                if let retryPolicy, remainingSampleBudget > 0, let delay = budget?.delay(for: bodyFailure) {
                    isRetrySample = true
                    try await retryPolicy.sleep(delay)
                    try check(token)
                    continue
                }
                if generation == token { driveBodyConfirmation = (token, resolved.url, .empty(flayer)) }
                throw flayer
            }
        }
        try check(token)
        if memoizeNotProvenEmpty {
            driveBodyConfirmation = (token, resolved.url, .notProvenEmpty)
        }
    }

    private func reauthorizeForEngine(_ resolved: MediaSource, stable: MediaSource, driveID: String?, required: Bool, token: UInt64) async throws -> MediaSource {
        let resolver = drives
        guard required || resolver.requiresRequestAuthorization(for: stable.url) else { return resolved }
        let authorized = try await Self.reauthorizeOffMain(resolved, stable: stable, driveID: driveID, required: required, resolver: resolver)
        try check(token)
        return authorized
    }

    private nonisolated static func reauthorizeOffMain(
        _ resolved: MediaSource, stable: MediaSource, driveID: String?, required: Bool, resolver: any RemoteDriveResolving
    ) async throws -> MediaSource {
        try resolver.reauthorize(resolved, for: stable, driveID: driveID, required: required)
    }

    private func canRefreshResolution(after error: Error, token: UInt64) -> Bool {
        guard token == generation, !Task.isCancelled, !DriveFileBodyFailure.isBodyFailure(error) else { return false }
        return [.network, .timeout, .decoderFailure, .liveNoPlayableStream].contains(mapError(error).category)
    }

    private func isDriveOpenSource(_ candidate: MediaSource, resolver: any RemoteDriveResolving) -> Bool {
        !candidate.url.isFileURL && candidate.kind != .virtual && resolver.owns(candidate.url)
    }

    /// What the engine opens for `source`: the source itself, or the drive's transient resolution of it
    /// (in memory only; everything else keeps the stable `source`). Called right before an engine gets the URL.
    func engineSource(for source: MediaSource, token: UInt64, interactive: Bool = false, waitForBody: Bool = true) async throws -> MediaSource {
        guard isDriveOpenSource(source, resolver: drives) else { return source }
        if interactive {
            let resolver = drives
            let note = await Task.detached(priority: .userInitiated) { resolver.preparingNote(for: source.url) }.value
            try check(token)
            openingNote = note
        }
        defer { if interactive, token == generation { openingNote = nil } }
        var resolved = try await interactive
            ? drives.resolveForOpen(source, knownFile: library.item(for: source.url) != nil, waitForBody: waitForBody)
            : drives.resolve(source)
        try check(token)
        // The title is the stable file's name, never the name of a CDN address.
        if resolved.url != source.url, resolved.title.isEmpty { resolved.title = source.displayTitle }
        return resolved
    }

    /// mpv's `http-proxy` for a load: the configured proxy for network URLs, none for files, and none for
    /// a drive file whose Authorization would travel over plain http (`RemoteDriveProxyPolicy`).
    func mpvProxy(for engineSource: MediaSource, stable: MediaSource) -> String {
        // The byte cache's loopback address must reach its local listener.
        guard !engineSource.url.isFileURL, !RemoteCacheRouting.isCacheAddress(engineSource.url) else { return "" }
        let carries = drives.owns(stable.url) && engineSource.headers.keys.contains { $0.lowercased() == "authorization" }
        return RemoteDriveProxyPolicy.mayUseProxy(to: engineSource.url, carriesAuthorization: carries) ? (configuration.httpProxy ?? "") : ""
    }

    /// Tests: whether the system's proxy settings would route a request to this URL through a proxy.
    var systemProxyApplies: (URL) -> Bool = { RemoteDriveProxyPolicy.systemProxyApplies(to: $0) }

    /// Tests: replaces the check of whether the mpv diagnostic log is on.
    var diagnosticLogEnabled: (() -> Bool)?

    /// Whether mpv's diagnostic log is on for this coordinator: its own `mpvLogFile`, or FLAYER_MPV_LOG_FILE.
    func mpvDiagnosticLogIsOn() -> Bool {
        if let diagnosticLogEnabled { return diagnosticLogEnabled() }
        return configuration.mpvLogFile != nil || mpv?.configuration.logFile != nil || FlayerSession.mpvDiagnosticLogEnabled
    }

    /// With mpv's verbose log on, refuses a network load that carries credential evidence: user info,
    /// a known signing or token parameter, a credential path, or an Authorization/Cookie/token header.
    /// Live streams are exempt (their addresses are short-lived and the log exists to debug them), and
    /// an ordinary query string alone is not evidence.
    func protectNetworkCredentialsInMPVLog(_ source: MediaSource) throws {
        guard !source.url.isFileURL, !source.isLiveStream, mpvDiagnosticLogIsOn() else { return }
        let requestHeaders = mergedHeaders(source)
        var addresses = [source.url, source.audioURL].compactMap { $0 }
        if let referer = requestHeaders.first(where: { $0.key.lowercased() == "referer" })?.value,
           let address = URL(string: referer), address.host != nil { addresses.append(address) }
        let credentialHeaders = requestHeaders.keys.contains { MediaPersistence.isCredentialHeader($0) }
        if credentialHeaders || addresses.contains(where: {
            MediaPersistence.hasCredentialEvidence($0) || ResolutionLease.hasCredentialPath($0)
        }) {
            throw FlayerError(category: .permissionDenied, message: FL("已开启 mpv 诊断日志，为避免凭据写入日志，无法播放此网络媒体"), detail: "FLAYER_MPV_LOG_FILE")
        }
    }

    /// What AirPlay routing knows about `playable`; a drive's file needs a credential or a resolved
    /// address that a receiver cannot get by itself.
    func airPlayFacts(for playable: MediaSource, isLiveRoom: Bool) -> AirPlaySourceFacts {
        var facts = AirPlaySourceFacts(source: playable, isLiveRoom: isLiveRoom)
        if !playable.url.isFileURL, drives.owns(playable.url) { facts.requiresHeaders = true }
        return facts
    }
    private func launch(_ body: @escaping @MainActor (PlaybackCoordinator) async throws -> Void) {
        let id = UUID(), token = generation
        commandTasks[id] = Task { [weak self] in
            guard let self, token == self.generation else { return }
            defer { self.commandTasks.removeValue(forKey: id) }
            do { try await body(self) }
            catch { if token == self.generation, !(error is CancellationError) { self.emit(.error(self.mapError(error))) } }
        }
    }
    private func requestOpen(_ request: FlayerOpenRequest) {
        Task { [weak self] in do { try await self?.open(request) } catch { } }
    }
    private func handlePlaybackEnded() {
        // A short remaining runtime must not let auto-next, close or quit beat Undo.
        guard vodUndoRestore == nil, vodPlayer?.defersPlaybackEnd != true else { return }
        guard openTask == nil, model.live == nil, model.phase == .ended, userWantsPlayback, originalSource != nil, endedGeneration != generation else { return }
        let token = generation
        endedGeneration = token
        Task { [weak self] in
            guard let self, token == self.generation, self.endedGeneration == token, self.model.phase == .ended, self.userWantsPlayback else { return }
            guard let current = self.originalSource?.url else { return }
            if self.configuration.persistHistory, self.resumeHistoryRevision == self.library.historyRevision, current.scheme == VodURLCodec.scheme {
                self.onVodSubscriptionPlayback?(current, true, self.model.media?.height)
            }
            @MainActor func queued() -> Bool {
                self.playlist.repeatMode == .one || (self.playlist.currentItem?.url == current &&
                    (self.playlist.repeatMode != .none || (self.playlist.items.count > 1 &&
                      (self.playlist.shuffleEnabled || self.playlist.currentIndex + 1 < self.playlist.items.count))))
            }
            var episode: VodNextEpisode?
            if !queued(), current.scheme == VodURLCodec.scheme { episode = await self.vodPlayer?.next(after: current) }
            guard token == self.generation, self.model.phase == .ended, self.userWantsPlayback else { return }
            let currentIsInQueue = self.playlist.currentItem?.url == current
            if queued() { episode = nil }
            let hasNext = queued() || episode != nil
            // End-of-playback policy (quit/sleep/close/delete) may take over; it
            // receives whether the queue has another item before advancing.
            if self.configuration.persistHistory, self.resumeHistoryRevision == self.library.historyRevision,
               let finishedSource = self.originalSource, let saved = self.resumeSource(for: finishedSource, opened: true) {
                self.library.saveResumePosition(source: saved, seconds: 0, duration: self.playbackTimes.sourceDuration(playerDuration: self.model.duration))
            }
            if let finished = self.onPlaybackFinished, finished(!hasNext) { return }
            guard token == self.generation, self.userWantsPlayback else { return }
            if self.configuration.autoAdvanceDelay > 0, self.playlist.repeatMode != .one, (currentIsInQueue || episode != nil), hasNext {
                // Announce what comes next and give the user time to stay on this item; the queue
                // only moves when the countdown completes or "立即播放" is chosen.
                let upcoming = self.playlist.upcomingItem
                self.autoAdvance.begin(title: episode?.name ?? upcoming?.displayTitle, deadline: Date().addingTimeInterval(self.configuration.autoAdvanceDelay))
                let proceed = await self.autoAdvance.wait()
                guard proceed, token == self.generation, self.model.phase == .ended, self.userWantsPlayback else { return }
            }
            let source: MediaSource?
            if self.playlist.repeatMode == .one { source = self.originalSource }
            else if !queued(), let episode, self.vodPlayer?.enabled(.autoNextEpisode) == true { source = episode.source() }
            else if currentIsInQueue { source = self.playlist.next() }
            else { source = nil }
            guard let source else { return }
            // An automatic system-engine choice is made again for the next item (its subtitles need
            // mpv, its format may not play there); mpv (and its preloaded next item) and explicit choices stay.
            let engine: FlayerEngineKind? = self.model.engine == .avfoundation && self.automaticRouting != nil ? nil : self.model.engine
            do {
                try await self.open(.init(source: .url(source.url), startTime: 0, enginePreference: engine))
                if let episode, let id = VodURLCodec.decode(source.url), id.titleKey == episode.titleKey,
                   id.episodeNumber == episode.position { self.vodPlayer?.onEvent(.advanced(titleKey: id.titleKey, episode: id.episodeNumber)) }
            } catch { }
        }
    }
    func refreshNativePreload() {
        guard preloadsNextItem || nativePreloadMayExist else { return }
        guard model.engine == .mpv, mpv != nil, openTask == nil else { return }
        if preloadsNextItem { nativePreloadMayExist = true }
        let token = generation, previous = preloadTask
        // Chained so two refreshes never interleave their native playlist edits.
        preloadTask = Task { [weak self] in
            await previous?.value
            guard let self, token == self.generation, self.openTask == nil, self.model.engine == .mpv, let core = self.mpv else { return }
            let next = self.preloadsNextItem ? self.nativePreloadCandidate() : nil
            if (try? await core.setPreload(next)) != nil, next == nil, !self.preloadsNextItem { self.nativePreloadMayExist = false }
        }
    }
    private func nativePreloadCandidate() -> URL? {
        guard offlineSelection == nil, model.live == nil, playlist.repeatMode != .one, let current = originalSource,
              playlist.currentItem?.url == current.url, let next = playlist.upcomingItem,
              next.isLocalFile, !next.isImage, next.url != current.url, virtualSources[next.url] == nil else { return nil }
        return next.url
    }
    /// A room that needs login gets "log in, then retry" in the built-in browser
    /// rather than a bare settings link.
    static func openFailure(_ error: FlayerError, request: FlayerOpenRequest) -> FlayerError {
        guard error.category == .liveLoginRequired else { return error }
        var page: URL?
        switch request.source {
        case .url(let url) where !url.isFileURL: page = url
        case .text(let text): page = LinkExtractor.url(in: text)
        default: page = nil
        }
        guard let page else { return error }
        // The one place that decides what a login failure offers; the login window itself is a separate piece.
        return FlayerError(category: error.category, message: error.message, detail: error.detail,
                           recoveries: LinkFailure.loginRecoveries(page: page))
    }
    private func cancelPendingCommands() {
        legacyVideoFence?.cancel(); legacyAudioFence?.cancel()
        if legacyVideoPending { videoAdjustments = appliedVideoAdjustments }
        pendingLegacyDeinterlaceIntent = nil
        legacyVideoPending = false; legacyAudioPending = false
        legacyVideoRevision &+= 1; legacyAudioRevision &+= 1
        let tasks = commandTasks.values; commandTasks.removeAll(); tasks.forEach { $0.cancel() }
    }
    private func emit(_ event: FlayerEvent) {
        if case .error = event { finishHoldPlayback(commitRewind: false) }
        continuation.yield(event)
    }
    /// One on-screen message with an optional SF Symbol (the audio-effect controller's device-switch notice).
    func announceMessage(_ text: String, symbol: String?) { emit(.message(text, symbol: symbol)) }
    /// This warning belongs to the open request, across its stream refreshes and reconnect attempts.
    func announceBrowserCookieReadFailure(_ failure: BrowserCookieReadFailure?, token: UInt64) {
        guard let failure, token == generation, !Task.isCancelled, browserCookieNoticeGeneration != token else { return }
        browserCookieNoticeGeneration = token
        YouTubeBrowserAccountModel.shared.notePlaybackFailure(failure)
        emit(.message(failure.message, symbol: "exclamationmark.triangle"))
    }
    private func mapError(_ error: Error) -> FlayerError {
        if let error = error as? FlayerError { return error }
        if let error = error as? DriveFileBodyFailure { return error.flayerError }
        if let error = error as? NativeLiveError { return error.flayerError }
        if let error = error as? LiveResolverError {
            switch error {
            case .cancelled: return .init(category: .cancelled, message: FL("操作已取消"))
            case .timedOut: return .init(category: .timeout, message: error.localizedDescription, recoveries: [.retry])
            case .shortLinkFailed, .redirectNotAllowed: return .init(category: .network, message: error.localizedDescription, recoveries: [.retry])
            default: return .init(category: .unsupportedFormat, message: error.localizedDescription)
            }
        }
        if let error = error as? PlaylistError {
            if case .unreadable = error {
                return .init(category: .fileNotFound, message: FL("无法读取播放列表"), detail: error.localizedDescription, recoveries: [.retry])
            }
            return .init(category: .unsupportedFormat, message: FL("播放列表格式无法识别"), detail: error.localizedDescription)
        }
        if error is CancellationError { return .init(category: .cancelled, message: FL("操作已取消")) }
        if let error = error as? MPVBackendError {
            switch error {
            case .unavailable, .closed: return .init(category: .engineUnavailable, message: FL("mpv 内核不可用"), recoveries: [.installDependency("libmpv"), .switchEngine(.avfoundation)])
            case .timedOut: return .init(category: .timeout, message: FL("播放操作超时"), recoveries: [.retry])
            case .superseded: return .init(category: .cancelled, message: FL("操作已被新的播放请求替换"))
            // mpv's reason ("loading failed", "unrecognized file format"…) is a fixed error string
            // without addresses; keep it for 复制详情 and diagnostics.
            default: return .init(category: .decoderFailure, message: FL("媒体无法播放或参数不受支持"), detail: error.localizedDescription, recoveries: [.retry])
            }
        }
        return .init(category: .internalError, message: FL("后端操作失败，请重试"), recoveries: [.retry])
    }
    private func switchLegacyLive(variant: String?, line: String?, protectCapture: Bool = false) async throws {
        guard model.engine == .mpv else {
            throw FlayerError(category: .unsupportedFormat, message: FL("直播画质与线路切换需要 mpv 内核"), recoveries: [.switchEngine(.mpv)])
        }
        guard var resolution = liveResolution, let core = mpv else {
            throw FlayerError(category: .liveNoPlayableStream, message: FL("当前没有直播播放任务"))
        }
        let token = generation
        liveSwitchRevision &+= 1; let revision = liveSwitchRevision
        liveWatchdog?.cancel(); liveWatchdog = nil
        defer {
            if token == generation && revision == liveSwitchRevision && model.live != nil { startLiveWatchdog(token: token) }
        }
        let variantID = variant ?? model.live?.selectedVariantID
        // Only refresh once when the requested lines actually exist but their leases expired.
        let requested = resolution.candidates.filter { (variantID == nil || $0.variantID == variantID) && (line == nil || $0.lineID == line) }
        if !requested.isEmpty && requested.allSatisfy({ ($0.expiresAt ?? .distantFuture) <= Date().addingTimeInterval(5) }),
           let original = originalSource?.url {
            resolution = try await liveResolver.resolve(url: original, policy: livePolicy, preferredVariantID: variantID, preferredLineID: line, options: liveRankingOptions)
            try checkLive(token, revision); liveResolution = liveRoomStreamer.applying(to: resolution)
        }
        let ranked = try LiveStreamSelector.rank(resolution.candidates, policy: livePolicy, preferredVariantID: variantID,
                                                  preferredLineID: line, options: liveRankingOptions)
        guard let candidate = ranked.first else { throw FlayerError(category: .liveNoPlayableStream, message: FL("指定画质或线路不可用")) }
        try await loadLiveCandidate(candidate, core: core, token: token, revision: revision, protectCapture: protectCapture)
        try checkLive(token, revision)
        preferredLiveVariant = variant ?? preferredLiveVariant
    }
    private func checkLive(_ token: UInt64, _ revision: UInt64) throws {
        try check(token); guard revision == liveSwitchRevision else { throw CancellationError() }
    }
    private func loadLiveCandidate(_ candidate: LiveStreamCandidate, core: MPVBackend, token: UInt64, revision: UInt64,
                                   readyTimeout: TimeInterval = 35, protectCapture: Bool = false) async throws {
        try checkLive(token, revision)
        guard model.engine == .mpv else { throw CancellationError() }
        liveLoadInProgress += 1
        defer { liveLoadInProgress -= 1 }
        if let cleanup = finishHoldPlayback(resume: false, commitRewind: false) {
            await cleanup.value
            try checkLive(token, revision)
        }
        if protectCapture && captureService.hasActiveJobs { reportSeekRefusal(.notSeekable); return }
        advancedMedia.cancel()
        if captureService.isRecording {
            do { if try await captureService.stopRecording() != nil { try checkLive(token, revision); emit(.message(FL("直播换线前的录制片段已保存"), symbol: nil)) } }
            catch { try checkLive(token, revision); emit(.error(mapError(error))) }
        }
        try checkLive(token, revision)
        if !protectCapture { await captureService.playbackWillChange() }
        try checkLive(token, revision)
        avEngine.unload()
        let shouldPlay = userWantsPlayback
        try await liveStartupPolicy.configure(live: true, core: core)
        try checkLive(token, revision)
        var target = MediaSource(url: candidate.url, kind: .url)
        target.headers = candidate.headers
        try await core.configureAppMediaProxy(mpvProxy(for: target, stable: originalSource ?? target), for: target.url)
        try checkLive(token, revision)
        // Re-check after proxy/startup configuration: a recording can start at an await.
        if protectCapture && captureService.hasActiveJobs { reportSeekRefusal(.notSeekable); return }
        streamWillBeReplaced()
        let loaded: UInt64
        do {
            loaded = try await core.load(url: candidate.url, headers: candidate.headers, autoplay: shouldPlay,
                                         confirmedDirectLive: candidate.transport != .hls && candidate.transport != .dash, openingPlaybackIntent: nil)
        } catch { await streamWasNotReplaced(core: core, token: token); throw error }
        do {
            try checkLive(token, revision); nativeGeneration = loaded
            try await core.waitUntilReady(timeout: readyTimeout); try checkLive(token, revision)
            if let audio = candidate.audioURL { try await core.performCommand(["audio-add", audio.absoluteString, "select"]); try checkLive(token, revision) }
            _ = try await advancedMedia.reapplyAfterOpen()
            try checkLive(token, revision)
            commandRuntime?.mediaService?.audioEffects.streamDidReload()
            // Pause/resume may be pressed again while the CDN is being opened. Do not
            // let the earlier value passed to load() win over a newer transport decision.
            if shouldPlay != userWantsPlayback {
                if userWantsPlayback { try await core.play() } else { try await core.pause() }
                try checkLive(token, revision)
            }
            activeLiveCandidate = candidate
            if let resolution = liveResolution { model.live = resolution.toFlayerState(selected: candidate, hasDouyinPresentationHost: douyinDanmakuPresentationHost != nil) }
            liveHealth.opened(candidate, position: model.position, wall: Date(), uptime: playbackClock())
            emit(.liveVariantChanged(candidate.label))
        } catch {
            // A failed waiter stops only its own load, never a subsequent command's player.
            if generation == token, nativeGeneration == loaded { firstFrame.setDisplaySize(nil) }
            _ = await core.stopIfGeneration(loaded)
            throw error
        }
    }
    private func startLiveWatchdog(token: UInt64) {
        liveWatchdog?.cancel()
        liveHealth.opened(activeLiveCandidate, position: model.position, wall: Date(), uptime: playbackClock())
        let revision = liveSwitchRevision
        liveWatchdog = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                guard let self, token == self.generation, revision == self.liveSwitchRevision, self.model.live != nil else { return }
                let buffering: Bool
                if case .buffering = self.model.phase { buffering = true } else { buffering = false }
                let failed: Bool
                switch self.model.phase { case .failed, .ended: failed = true; default: failed = false }
                let now = self.playbackClock(), before = self.liveHealth.progressAt
                let action = self.liveHealth.decision(position: self.model.position, wantsPlayback: self.userWantsPlayback,
                    loading: self.liveLoadInProgress > 0, recording: self.captureService.isRecording,
                    buffering: buffering, failed: failed, uptime: now)
                if !failed, self.userWantsPlayback, self.liveHealth.progressAt != before,
                   now - self.lastLiveRecovery > Self.liveRecoveryWindow / 2 { self.liveRecoveryEpisode = nil }
                if action != .wait {
                    do { try await self.recoverLive(token: token, refreshOnly: action == .renew) }
                    catch {
                        guard token == self.generation, revision == self.liveSwitchRevision, !Task.isCancelled else { return }
                        self.model.live?.isReconnecting = false
                        let mapped = self.mapError(error); self.model.phase = .failed(mapped); self.emit(.error(mapped))
                        return
                    }
                }
            }
        }
    }
    /// How long one recovery episode may go without playback holding before it reports the failure.
    nonisolated static let liveRecoveryWindow: TimeInterval = 60
    /// Playback that progresses this long after a recovery counts as working again,
    /// so a stream that keeps dropping but keeps recovering is never given up.
    nonisolated static let liveRecoveryHold: TimeInterval = 10
    /// Lines tried, room re-resolution back-off and deadline. The episode carries across
    /// watchdog runs until playback holds for half the window, so a line that loads and
    /// dies again within seconds cannot be retried forever without the room being resolved.
    private struct LiveRecoveryEpisode {
        var plan = LiveRecoveryPlan()
        var nextResolution = Date.distantPast
        var deadline: Date
        init(now: Date = Date()) { deadline = now.addingTimeInterval(PlaybackCoordinator.liveRecoveryWindow) }
    }
    /// Categories that end a live recovery: reconnecting cannot change them.
    private static let terminalLiveCategories: [FlayerError.Category] = [.liveOffline, .liveLoginRequired, .drmProtected, .liveRegionBlocked]
    /// Tests only: stands in for the room resolution of a live recovery attempt.
    var liveRecoveryResolveOverride: (@MainActor (URL) async throws -> LiveRoomResolution)?
    /// Tests only: puts the coordinator in the state of a playing mpv live stream, with the recovery
    /// episode already holding `retryBudget` and `deadline`, so `recoverLive` can be driven directly.
    func installLiveRecoveryFixtureForTesting(core: MPVBackend, original: MediaSource, resolution: LiveRoomResolution,
                                              retryBudget: LiveRetryBudget, deadline: Date) {
        mpv = core; originalSource = original; liveResolution = resolution; model.engine = .mpv
        self.retryBudget = retryBudget
        var episode = LiveRecoveryEpisode(); episode.deadline = deadline
        liveRecoveryEpisode = episode
        lastLiveRecovery = playbackClock()
    }
    func recoverLive(token: UInt64, refreshOnly: Bool) async throws {
        guard model.engine == .mpv, let original = originalSource?.url, let core = mpv else { throw CancellationError() }
        // Resolved lines are retried every LiveRecoveryPlan.pace seconds (no room-API traffic), so
        // playback resumes about a second after the network does. Re-resolving the room is the only
        // step that spends the sliding budget; its delay spaces resolutions instead of blocking lines.
        // An expiry refresh replaces a working stream; if that fails, it continues as a recovery.
        let revision = liveSwitchRevision
        func ensureCurrent() throws { try checkLive(token, revision) }
        try ensureCurrent()
        var refreshing = refreshOnly
        func carriedEpisode() -> LiveRecoveryEpisode {
            guard var episode = liveRecoveryEpisode else { return LiveRecoveryEpisode(now: liveElapsedDate()) }
            // The last recovery really played: give this drop a full window, starting again from the
            // active quality's other lines instead of walking down the qualities tried last time.
            if liveHealth.progressAt - lastLiveRecovery >= Self.liveRecoveryHold {
                episode.deadline = liveElapsedDate().addingTimeInterval(Self.liveRecoveryWindow)
                episode.plan.restartCycle()
            }
            return episode
        }
        var episode = refreshing ? LiveRecoveryEpisode(now: liveElapsedDate()) : carriedEpisode()
        var attemptInRun = 0
        do {
            while true {
                try ensureCurrent()
                if !refreshing {
                    let now = liveElapsedDate(), wallNow = Date()
                    let usable = liveResolution?.candidates.contains { $0.expiresAt.map { $0 > wallNow } ?? true } ?? false
                    // With no usable line, only a room resolution can help; give up once none can happen in time.
                    let nextResolution = max(episode.nextResolution, retryBudget.availableAt(now: now))
                    if now >= episode.deadline || (!usable && nextResolution >= episode.deadline) {
                        throw FlayerError(category: .network, message: FL("近期直播重试次数已达上限，请稍后重试"), recoveries: [.retry])
                    }
                }
                if attemptInRun > 0 { try await Task.sleep(nanoseconds: UInt64(LiveRecoveryPlan.pace * 1_000_000_000)) }
                attemptInRun += 1
                try ensureCurrent()
                // The indicator and attempt count follow real network attempts only.
                var announced = false
                func announce() {
                    guard !announced else { return }
                    announced = true
                    model.live?.isReconnecting = true; model.live?.reconnectAttempt += 1
                    emit(.liveReconnecting(attempt: model.live?.reconnectAttempt ?? 1))
                }
                var candidate = refreshing ? nil : episode.plan.next(candidates: liveResolution?.candidates ?? [], active: activeLiveCandidate)
                if candidate == nil, liveElapsedDate() >= episode.nextResolution, let spacing = retryBudget.nextDelay(now: liveElapsedDate()) {
                    episode.nextResolution = liveElapsedDate().addingTimeInterval(spacing)
                    if !refreshing { announce() }
                    do {
                        let fresh: LiveRoomResolution
                        if let override = liveRecoveryResolveOverride { fresh = try await override(original) }
                        else {
                            fresh = try await liveResolver.resolve(url: original, policy: livePolicy,
                                preferredVariantID: preferredLiveVariant, preferredLineID: nil, options: liveRankingOptions)
                        }
                        try ensureCurrent()
                        if refreshing && !liveHealth.gainedLease(fresh.selected) { return }
                        liveResolution = liveRoomStreamer.applying(to: fresh)
                        announceBrowserCookieReadFailure(fresh.browserCookieReadFailure, token: token)
                        episode.plan.restartCycle(); episode.plan.markTried(fresh.selected.id); candidate = fresh.selected
                    } catch is CancellationError { throw CancellationError() }
                    catch let error as NativeLiveError where error.browserCookieReadFailure != nil {
                        try ensureCurrent()
                        announceBrowserCookieReadFailure(error.browserCookieReadFailure, token: token)
                        // The cookie problem rides on every error of a browser-route resolution: a terminal
                        // answer (offline, login, DRM, region) still ends the reconnect.
                        if error.rateLimited || Self.terminalLiveCategories.contains(error.category) { throw error }
                    }
                    catch let error as NativeLiveError where error.rateLimited || Self.terminalLiveCategories.contains(error.category) { throw error }
                    catch { try ensureCurrent() }
                }
                if candidate == nil, !refreshing {
                    // The room API is backing off: cycle the lines already resolved meanwhile.
                    episode.plan.restartCycle()
                    candidate = episode.plan.next(candidates: liveResolution?.candidates ?? [], active: activeLiveCandidate)
                }
                // Nothing to refresh with: the working stream keeps playing and the watchdog asks again later.
                guard let candidate else { if refreshing { return }; continue }
                announce()
                do {
                    try await loadLiveCandidate(candidate, core: core, token: token, revision: revision, readyTimeout: refreshing ? 35 : 12)
                    try ensureCurrent()
                    model.live?.isReconnecting = false
                    if !refreshing { liveRecoveryEpisode = episode }
                    lastLiveRecovery = playbackClock()
                    return
                } catch is CancellationError { throw CancellationError() }
                catch {
                    try ensureCurrent()
                    if refreshing {
                        refreshing = false
                        episode = carriedEpisode()
                        episode.plan.markTried(candidate.id)
                    }
                }
            }
        } catch {
            try ensureCurrent()
            liveRecoveryEpisode = nil
            throw error
        }
    }

}

/// Pending automatic advance: the ended card shows the countdown and can skip or cancel it.
@MainActor @Observable
public final class PlaybackAutoAdvance {
    public private(set) var deadline: Date?
    public private(set) var nextTitle: String?
    private var continuation: CheckedContinuation<Bool, Never>?
    private var timer: Task<Void, Never>?

    public var isCounting: Bool { deadline != nil }

    func begin(title: String?, deadline: Date) {
        cancel()
        self.deadline = deadline; nextTitle = title
        timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, deadline.timeIntervalSinceNow) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.finish(true)
        }
    }
    /// Resolves true when the countdown completes or is skipped, false when cancelled.
    func wait() async -> Bool {
        guard deadline != nil else { return false }
        return await withCheckedContinuation { continuation = $0 }
    }
    public func advanceNow() { finish(true) }
    public func cancel() { finish(false) }
    private func finish(_ proceed: Bool) {
        timer?.cancel(); timer = nil
        deadline = nil; nextTitle = nil
        continuation?.resume(returning: proceed); continuation = nil
    }
}

@MainActor
private final class CoordinatorVideoContainer: NSView {
    private let avLayer: AVPlayerLayer
    private let imageLayer = CALayer()
    private var mpvView: NSView?
    /// Black over mpv's layer from a new open until its own first picture is there.
    private let cover = NSView()
    var playerLayer: AVPlayerLayer { avLayer }
    var coverIsVisible: Bool { !cover.isHidden }
    var mpvLayer: MPVVideoLayer? { (mpvView as? MPVVideoView)?.videoLayer }
    /// A mount only refreshes headroom; a display notification also invalidates eligibility.
    var onDisplayChange: (@MainActor (_ invalidatesEligibility: Bool) -> Void)?
    func installPiPSource(_ sample: CALayer) {
        sample.frame = bounds.isEmpty ? CGRect(x: 0, y: 0, width: 854, height: 480) : bounds
        sample.opacity = 1; sample.isHidden = false
        if sample.superlayer !== layer { layer?.addSublayer(sample) }
    }
    init(player: AVPlayer) {
        avLayer = AVPlayerLayer(player: player)
        super.init(frame: .zero); wantsLayer = true; layer?.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(avLayer); layer?.addSublayer(imageLayer)
        avLayer.videoGravity = .resizeAspect; imageLayer.contentsGravity = .resizeAspect
        cover.wantsLayer = true; cover.layer?.backgroundColor = NSColor.black.cgColor; cover.autoresizingMask = [.width, .height]
        addSubview(cover)
        clear()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(displayDidChange(_:)), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        center.addObserver(self, selector: #selector(displayDidChange(_:)), name: AVPlayer.eligibleForHDRPlaybackDidChangeNotification, object: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if let window { NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: window) }
        if let newWindow { NotificationCenter.default.addObserver(self, selector: #selector(displayDidChange(_:)), name: NSWindow.didChangeScreenNotification, object: newWindow) }
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); onDisplayChange?(false) }
    @objc nonisolated private func displayDidChange(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.onDisplayChange?(true) }
    }
    override func layout() { super.layout(); CATransaction.begin(); CATransaction.setDisableActions(true); avLayer.frame = bounds; imageLayer.frame = bounds; mpvView?.frame = bounds; cover.frame = bounds; CATransaction.commit() }
    func installMPV(_ view: NSView) { mpvView?.removeFromSuperview(); mpvView = view; view.frame = bounds; view.autoresizingMask = [.width,.height]; addSubview(view, positioned: .below, relativeTo: cover) }
    func showMPV(covered: Bool) { avLayer.isHidden = true; imageLayer.isHidden = true; mpvView?.isHidden = false; cover.isHidden = !covered }
    func uncover() { cover.isHidden = true }
    func showAVFoundation() {
        avLayer.player = nil
        uncover()
        avLayer.isHidden = false; imageLayer.isHidden = true; mpvView?.isHidden = true
    }
    func showImage(_ image: NSImage) { uncover(); avLayer.isHidden = true; mpvView?.isHidden = true; imageLayer.contents = image; imageLayer.isHidden = false }
    func clear() { uncover(); avLayer.isHidden = true; imageLayer.isHidden = true; mpvView?.isHidden = true }
}

extension PlaybackCoordinator {
    /// The style is kept even when no mpv core exists yet: it is written when the next mpv
    /// core starts, so a saved style applied at launch is neither lost nor reported as an error.
    public func setSubtitleStyle(_ style: FlayerSubtitleStyle) {
        guard style.fontSize.isFinite, style.fontSize > 0, style.outlineWidth.isFinite,
              style.shadowOffset.isFinite, style.bottomMarginPercent.isFinite else { return }
        model.subtitleStyle = style
        subtitleStyleStale = true
        // mpv options are global: an idle core keeps them for its next file.
        guard let core = mpv else { return }
        launch { c in try await c.applySubtitleStyle(to: core) }
    }
    private func applySubtitleStyle(to core: MPVBackend) async throws {
        let previous = subtitleStyleWrite
        let write = Task { [weak self] in
            _ = await previous?.result
            try await self?.writeSubtitleStyle(to: core)
        }
        subtitleStyleWrite = write
        try await write.value
    }
    private func writeSubtitleStyle(to core: MPVBackend) async throws {
        let style = model.subtitleStyle
        subtitleStyleStale = false
        do {
            let modes = assOverrideModes(overrideASS: style.overrideASS)
            try await core.setProperty("sub-ass-override", string: modes.primary)
            try await core.setProperty("secondary-sub-ass-override", string: modes.secondary)
            if let font = style.fontName { try await core.setProperty("sub-font", string: font) }
            try await core.setProperty("sub-font-size", double: style.fontSize * 2 / 3)
            try await core.setProperty("sub-color", string: PlaybackFilterBuilder.mpvColor(style.textColorRGBA))
            try await core.setProperty("sub-outline-color", string: PlaybackFilterBuilder.mpvColor(style.outlineColorRGBA))
            try await core.setProperty("sub-back-color", string: PlaybackFilterBuilder.mpvColor(style.backgroundRGBA))
            try await core.setProperty("sub-outline-size", double: max(0, style.outlineWidth * 2 / 3))
            try await core.setProperty("sub-shadow-offset", double: max(0, style.shadowOffset * 2 / 3))
            try await core.setProperty("sub-margin-y", string: String(Int((max(0, min(50, style.bottomMarginPercent)) * 7.2).rounded())))
        } catch { subtitleStyleStale = true; throw error }
    }
    /// mpv `sub-ass-override` for the ASS animation switch and the style override:
    /// "strip" drops every tag, "force" applies the user style, "scale" (mpv's default)
    /// keeps all libass effects while sub-scale, margins and style overrides still work.
    nonisolated static func assOverrideMode(animations: Bool, overrideASS: Bool) -> String {
        guard animations else { return "strip" }
        return overrideASS ? "force" : "scale"
    }
    /// Primary and secondary values. A secondary subtitle keeps its ASS styling only when
    /// the user asks for it; otherwise it is plain text, mpv's default.
    func assOverrideModes(overrideASS: Bool) -> (primary: String, secondary: String) {
        let preferences = commandRuntime?.mediaService?.preferences
        let primary = Self.assOverrideMode(animations: preferences?.assAnimations ?? true, overrideASS: overrideASS)
        return (primary, preferences?.secondaryASSStyles == true ? primary : "strip")
    }
    /// Opens `request` and loads `subtitles` into it once it is ready. Without an explicit
    /// engine preference the open uses mpv, the engine that renders styled subtitles.
    /// `selecting` false loads them unselected, so the subtitle language preference picks one;
    /// `languages` tags files whose language is known.
    func open(_ request: FlayerOpenRequest, attachingSubtitles subtitles: [URL], selecting: Bool = true,
              languages: [URL: String] = [:], expectedGeneration: UInt64? = nil) async throws {
        try await open(request, airPlayHandoff: false, expectedGeneration: expectedGeneration,
                       subtitles: subtitles, selecting: selecting, languages: languages)
    }
    private func reportSkippedFonts(_ core: MPVBackend) async {
        guard let folder = await core.takeSkippedFontsDirectory() else { return }
        emit(.message(FL("字体文件夹超过 512 MB，未加载：\(folder.lastPathComponent)"), symbol: "textformat"))
    }
    public func setVideoAdjustments(_ adjustments: FlayerVideoAdjustments) {
        do {
            try PlaybackFilterBuilder.validate(adjustments)
            if model.engine == .mpv, configuration.softwareRendering,
               adjustments.rotationDegrees != 0 || adjustments.aspectRatio != nil || adjustments.zoom != 1 {
                throw FlayerError(category: .unsupportedFormat, message: FL("软件测试显示面不支持几何变换，请使用 OpenGL 显示面"))
            }
        } catch { emit(.error(mapError(error))); return }
        // Keep an explicit boolean change across every later merged edit until
        // the latest transaction settles, even if on -> off returns to the
        // already-applied boolean before a brightness-only edit is queued.
        if videoAdjustments.deinterlace != adjustments.deinterlace {
            pendingLegacyDeinterlaceIntent = adjustments.deinterlace
        }
        let deinterlaceIntent = pendingLegacyDeinterlaceIntent
        let token = generation
        if adjustments.rotationDegrees != videoAdjustments.rotationDegrees { commandRuntime?.videoService?.rotationDidChange() }
        videoAdjustments = adjustments
        legacyVideoRevision &+= 1
        let revision = legacyVideoRevision, fence = MPVPropertyTransactionFence()
        legacyVideoFence?.cancel(); legacyVideoFence = fence
        legacyVideoPending = true
        launch { c in
            defer {
                if c.legacyVideoRevision == revision {
                    c.legacyVideoPending = false
                    c.pendingLegacyDeinterlaceIntent = nil
                }
            }
            do {
                if c.model.engine == .mpv, let core = c.mpv {
                    try await c.videoFilterGate.run {
                        guard c.generation == token, c.legacyVideoRevision == revision, c.mpv === core, !fence.isCancelled else { throw CancellationError() }
                        let deinterlace = deinterlaceIntent.map { $0 ? AdvancedDeinterlaceMode.on : .off }
                            ?? c.advancedMedia.nativeDeinterlaceMode(base: adjustments.deinterlace)
                        let filters = c.composedMPVVideoFilters(adjustments)
                        let plannedDeband = c.commandRuntime?.videoService?.pictureEffects.plannedDeband
                        c.commandRuntime?.videoService?.pictureEffects.noteDisturbance()    // the filter chain restarts: late frames are not the plan's doing
                        var mutations: [MPVPropertyMutation] = [
                            .number("brightness", adjustments.brightness), .number("contrast", adjustments.contrast),
                            .number("saturation", adjustments.saturation), .number("hue", adjustments.hue), .number("gamma", adjustments.gamma),
                            .string("video-rotate", String(adjustments.rotationDegrees)), .number("video-zoom", log2(adjustments.zoom)),
                            .number("video-aspect-override", adjustments.aspectRatio ?? -1), .string("deinterlace", deinterlace.rawValue),
                            .flag("deband", adjustments.deband || plannedDeband != nil), .string("vf", filters)]
                        // The manual toggle uses the standard set, not mpv's defaults (grain 32); it wins over the
                        // set picture-effect selection chose for the file.
                        if adjustments.deband { mutations.append(contentsOf: MPVDebandSet.standard.mutations) }
                        else if let plannedDeband { mutations.append(contentsOf: plannedDeband.mutations) }
                        _ = try await core.applyVideoFilterTransaction(mutations, filters: filters,
                            desiredDecoder: c.configuration.softwareRendering ? nil : c.mpvHWDec(for: filters),
                            expectedGeneration: nil, namespace: c.legacyPropertyNamespace,
                            domain: "legacy-video", revision: revision, fence: fence)
                    }
                } else {
                let settings = PlaybackCoordinator.avVideoSettings(adjustments)
                c.effects.apply(to: c.avEngine.player.currentItem, settings: settings, hdr: c.avEngine.metadata.hdr,
                                stereoHint: c.avEngine.metadata.stereoHint)
                if c.hdrPresentation.output == .systemEDR, c.avEngine.player.currentItem?.videoComposition != nil,
                   c.noticedGeneration.adjustments != c.generation {
                    c.noticedGeneration.adjustments = c.generation
                    c.emit(.message(FL("画面调整期间 HDR 画面可能按 SDR 处理"), symbol: nil))
                }
                }
                guard c.generation == token, c.legacyVideoRevision == revision, !fence.isCancelled else { throw CancellationError() }
                if let deinterlaceIntent { c.advancedMedia.adoptLegacyDeinterlace(deinterlaceIntent) }
                c.appliedVideoAdjustments = adjustments
            } catch {
                if c.generation == token, c.legacyVideoRevision == revision { c.videoAdjustments = c.appliedVideoAdjustments }
                throw error
            }
        }
    }
    /// AVFoundation picture adjustments. The system engine presents HDR itself (EDR or its own
    /// tone mapping), so the effect pipeline never adds its SDR tone-map cube: neutral
    /// adjustments leave the item without a video composition.
    nonisolated static func avVideoSettings(_ adjustments: FlayerVideoAdjustments) -> VideoSettings {
        var settings = VideoSettings(); settings.brightness = adjustments.brightness / 100
        settings.contrast = 1 + adjustments.contrast / 100; settings.saturation = 1 + adjustments.saturation / 100
        settings.hue = adjustments.hue / 100 * .pi; settings.gamma = 1 + adjustments.gamma / 100
        settings.rotate = adjustments.rotationDegrees; settings.flipHorizontal = adjustments.flipHorizontal
        settings.flipVertical = adjustments.flipVertical; settings.sharpen = adjustments.sharpen / 100
        settings.denoise = adjustments.denoise / 100
        settings.hdrMode = .passthrough
        return settings
    }
    public func setShaderPreset(_ preset: FlayerShaderPreset?) {
        launch { c in
            guard c.model.engine == .mpv, let core = c.mpv, !c.configuration.softwareRendering else {
                throw FlayerError(category: .unsupportedFormat, message: FL("GPU 着色器需要 mpv OpenGL 显示面"), recoveries: [.switchEngine(.mpv)])
            }
            if let service = c.commandRuntime?.videoService {
                try await service.setPreResizePreset(preset)
            } else {
                let urls = try (preset?.shaderIDs ?? []).map { try MPVShaderLibrary.resolve($0, tunables: MPVShaderLibrary.effectiveTunables($0, stored: nil)) }
                try await core.setStringListProperty("glsl-shaders", values: urls.map(\.path))
            }
        }
    }
    /// Writes the base audio settings to the mpv core as one verified transaction. The `af` value is composed inside the
    /// gate and after the native snapshot, so a slot or labelled instance set meanwhile is part of it.
    private func writeAudioSettings(_ settings: FlayerAudioSettings, to core: MPVBackend, token: UInt64,
                                    revision: UInt64, fence: MPVPropertyTransactionFence) async throws {
        let device = settings.outputDeviceUID.map { $0.contains("/") ? $0 : "coreaudio/" + $0 } ?? "auto"
        try await audioFilterGate.run {
            let native = try await core.propertySnapshot([])
            guard generation == token, legacyAudioRevision == revision, !fence.isCancelled else { throw CancellationError() }
            let filters = try advancedMedia.composedAudioFilters(base: settings)
            _ = try await core.applyPropertyTransaction([
                .string("af", filters), .flag("audio-pitch-correction", settings.preservePitch),
                .string("audio-device", device), .string("audio-spdif", settings.passthrough ? "ac3,dts,eac3,truehd,dts-hd" : "")],
                expectedGeneration: native.generation, namespace: legacyPropertyNamespace,
                domain: "legacy-audio", revision: revision, fence: fence)
        }
        if mpv === core { coreAudioSettings = settings }
    }

    /// The stored audio settings reach every mpv core before its first file: the preferences store pushes them at
    /// launch (no core exists yet, so they went to the system engine only), and changes made while the system
    /// engine played never touched an idle core. A failure is reported but never stops the open.
    private func syncAudioSettings(to core: MPVBackend, token: UInt64) async {
        guard coreAudioSettings != audioSettings else { return }
        let settings = audioSettings
        do {
            _ = try advancedMedia.composedAudioFilters(base: settings)
            legacyAudioRevision &+= 1
            let revision = legacyAudioRevision, fence = MPVPropertyTransactionFence()
            legacyAudioFence?.cancel(); legacyAudioFence = fence
            try await writeAudioSettings(settings, to: core, token: token, revision: revision, fence: fence)
            if generation == token { appliedAudioSettings = settings }
        } catch is CancellationError { return }
        catch { if generation == token { emit(.error(mapError(error))) } }
    }

    /// 允许系统空间音频 (the AVFoundation line): which source layouts the system may spatialise. See `SystemSpatialAudio`.
    public func setSystemSpatialAudio(_ allowed: Bool) { avEngine.allowSystemSpatialAudio = allowed }

    public func setAudioSettings(_ settings: FlayerAudioSettings) {
        do {
            // Validation only: the value that is written is composed again inside the gate.
            _ = try advancedMedia.composedAudioFilters(base: settings)
            if model.engine != .mpv, settings.outputDeviceUID != nil || settings.passthrough {
                throw FlayerError(category: .unsupportedFormat, message: FL("当前内核不支持此输出设备或直通设置"), recoveries: [.switchEngine(.mpv)])
            }
        } catch { emit(.error(mapError(error))); return }
        let previousSettings = audioSettings
        audioSettings = settings
        // The sound modes plan for the output the sound goes to and for passthrough: a change that does not come through the preferences store
        // (the default-device command) tells them as well.
        if previousSettings.outputDeviceUID != settings.outputDeviceUID || previousSettings.passthrough != settings.passthrough {
            commandRuntime?.mediaService?.audioEffects.audioSettingsDidChange()
        }
        legacyAudioRevision &+= 1
        let token = generation, revision = legacyAudioRevision, fence = MPVPropertyTransactionFence()
        legacyAudioFence?.cancel(); legacyAudioFence = fence
        legacyAudioPending = true
        launch { c in
            defer { if c.legacyAudioRevision == revision { c.legacyAudioPending = false } }
            do {
                if c.model.engine == .mpv, let core = c.mpv {
                    try await c.writeAudioSettings(settings, to: core, token: token, revision: revision, fence: fence)
                } else {
                var audio = AudioSettings(); audio.equalizerEnabled = settings.equalizerEnabled
                audio.equalizerBands = settings.equalizerGains.map(Float.init); audio.normalize = settings.normalize
                c.audioProcessor.apply(to: c.avEngine.player.currentItem, settings: audio)
                c.avEngine.player.currentItem?.audioTimePitchAlgorithm = settings.preservePitch ? .spectral : .varispeed
                }
                guard c.generation == token, c.legacyAudioRevision == revision, !fence.isCancelled else { throw CancellationError() }
                c.appliedAudioSettings = settings
            } catch {
                if c.generation == token, c.legacyAudioRevision == revision { c.audioSettings = c.appliedAudioSettings }
                throw error
            }
        }
    }
}

extension PlaybackCoordinator {
    /// Tests only: the context of an opened item (its source and generation) without starting an engine.
    func adoptOpenedItemForTesting(_ source: MediaSource) {
        originalSource = source
        resumedGeneration = generation
        item.begin(generation: generation)
        publishKnownItem(source)
        item.setStage(.ready)
    }

    /// Tests only: the subtitles held for a switch to mpv in the current generation.
    var subtitlesHeldForMPV: [URL] {
        subtitlesAwaitingMPV?.generation == generation ? subtitlesAwaitingMPV?.urls ?? [] : []
    }

    func retainTranscriptionFiles(_ files: TranscriptionScratchFiles) {
        if !transcriptionFiles.contains(where: { $0 === files }) { transcriptionFiles.append(files) }
    }

    func discardTranscriptionFiles(_ files: TranscriptionScratchFiles) {
        if let held = subtitlesAwaitingMPV {
            subtitlesAwaitingMPV = (held.generation, held.urls.filter { $0.deletingLastPathComponent() != files.folder })
        }
        transcriptionFiles.removeAll { $0 === files }
        files.discard()
    }

    func loadTranscriptionSubtitle(_ url: URL, for token: UInt64) async throws -> Bool {
        try check(token)
        if let operation = openTask {
            willWaitToAttachTranscription?()
            do { _ = try await operation.value }
            catch {
                try check(token)
                if error is CancellationError { throw error }
                throw TranscriptionInputError.failed
            }
        }
        try check(token)
        guard item.stage == .ready else {
            if item.stage == .failed { throw TranscriptionInputError.failed }
            throw CancellationError()
        }
        try await waitForWebQualitySwitch()
        try check(token)
        guard FileManager.default.fileExists(atPath: url.path), !transcriptCache.isDeleting(url) else {
            throw FlayerError(category: .fileNotFound, message: FL("外部轨道文件不存在"))
        }
        if let scriptedSubtitleAttach { return try scriptedSubtitleAttach(url) }
        if model.engine == .mpv, let core = mpv, let nativeGeneration {
            noteSubtitleSelection()
            try await attachAISubtitle(url, on: core, token: token, native: nativeGeneration)
            try check(token)
        } else if liveResolution != nil || sourceHDR.dolbyVisionNeedsReshaping {
            let held = subtitlesAwaitingMPV?.generation == token ? subtitlesAwaitingMPV?.urls ?? [] : []
            subtitlesAwaitingMPV = (token, held + [url])
            emit(.message(FL("系统内核不显示外挂字幕；改用 mpv 内核即可加载"), symbol: "captions.bubble"))
            return false
        } else {
            let reopensInMPV = model.engine == .avfoundation
            try await addExternalTrack(url, kind: .subtitle)
            try check(reopensInMPV ? token &+ 1 : token)
        }
        return true
    }

    func aiSubtitleResult(for track: FlayerTrackID) -> AISubtitleTrackResult? {
        guard let url = externalSubtitlePaths[track] else { return nil }
        let language = model.tracks.first { $0.id == track }?.language
        return transcriptCache.result(at: url, languageHint: language, stagingFolders: transcriptionFiles.map(\.folder))
            ?? generatedTranslations[url.resolvingSymlinksInPath()]
    }

    /// The file behind an external subtitle track (the front end compares it with a stored result; it never opens it).
    func aiSubtitleFile(for track: FlayerTrackID) -> URL? { externalSubtitlePaths[track] }

    /// Whether translations of this transcript exist, so that the delete dialog can offer to remove them too: a loaded track whose
    /// record names this transcript, or a translated variant of the same video in the cache. False for a translation.
    func translationsExist(forAIResult track: FlayerTrackID) async -> Bool {
        guard let result = aiSubtitleResult(for: track), result.record.kind == .transcript else { return false }
        let id = result.record.id
        if model.tracks.contains(where: { $0.id != track && $0.id.kind == .subtitle && aiSubtitleResult(for: $0.id)?.record.transcriptID == id }) {
            return true
        }
        guard let identity = result.record.identity else { return false }
        return await transcriptCache.lookup(identity)?.translation != nil
    }

    func previousPrimarySubtitle(forAIResult track: FlayerTrackID) -> FlayerTrackID? {
        guard let url = externalSubtitlePaths[track], let id = previousAISelections()[url.resolvingSymlinksInPath()] else { return nil }
        let previous = FlayerTrackID(kind: .subtitle, raw: String(id))
        return previous != model.secondarySubtitle && model.tracks.contains(where: { $0.id == previous }) ? previous : nil
    }

    func deleteAISubtitleResult(_ track: FlayerTrackID, includingTranslations: Bool = false) async throws {
        guard let url = externalSubtitlePaths[track] else { throw AISubtitleDeletionError.notAIResult }
        try await transcriptCache.deleteResult(at: url, includingTranslations: includingTranslations,
                                               stagingFolders: transcriptionFiles.map(\.folder)) { urls in
            await translationService.cancelWrites(to: urls)
            do { try await unloadAISubtitles(urls) }
            catch is CancellationError { throw CancellationError() }
            catch { throw AISubtitleDeletionError.couldNotDelete }
        }
    }

    @discardableResult
    private func attachAISubtitle(_ url: URL, on core: MPVBackend, token: UInt64, native: UInt64,
                                  automatic: Bool = false) async throws -> Bool {
        let old = try await core.propertyString("sid").flatMap(Int.init)
        try check(token)
        guard !transcriptCache.isDeleting(url) else { throw CancellationError() }
        let language = transcriptCache.result(at: url, stagingFolders: transcriptionFiles.map(\.folder))?.record.language
            ?? generatedTranslations[url.resolvingSymlinksInPath()]?.record.language
        let loaded = try await core.loadSubtitle(url: url, select: !automatic, language: language, expectedGeneration: native)
        try check(token)
        if automatic, !(await selectLoadedSubtitle(loaded, on: core, token: token, native: native, domain: "transcript")) { return false }
        let selected = try await core.propertyString("sid").flatMap(Int.init)
        guard generation == token, nativeGeneration == native else { return false }
        guard old != selected else { return true }
        let url = url.resolvingSymlinksInPath()
        var selections = previousAISelections()
        selections[url] = old
        previousAIPrimary = (token, native, selections)
        return true
    }

    private func previousAISelections() -> [URL: Int] {
        guard let previousAIPrimary, previousAIPrimary.playback == generation,
              previousAIPrimary.native == nativeGeneration else { return [:] }
        return previousAIPrimary.selections
    }

    private func unloadAISubtitles(_ urls: Set<URL>) async throws {
        if let held = subtitlesAwaitingMPV {
            subtitlesAwaitingMPV = (held.generation, held.urls.filter { !urls.contains($0.resolvingSymlinksInPath()) })
        }
        try await waitForWebQualitySwitch()
        guard model.engine == .mpv, let core = mpv else { return }
        let token = generation
        let tracks = try await core.currentTrackList()
        try check(token)
        let subtitleTracks = tracks.filter { $0.kind == "sub" }
        let files = Dictionary(uniqueKeysWithValues: subtitleTracks.compactMap { item -> (Int, URL)? in
            guard item.external, let path = item.externalFilename, path.hasPrefix("/") else { return nil }
            return (item.id, URL(fileURLWithPath: path).resolvingSymlinksInPath())
        })
        let removed = Set(files.compactMap { urls.contains($0.value) ? $0.key : nil })
        guard !removed.isEmpty else { return }
        let primary = try await core.propertyString("sid").flatMap(Int.init)
        let secondary = try await core.propertyString("secondary-sid").flatMap(Int.init)
        try check(token)
        noteSubtitleSelection()
        if let secondary, removed.contains(secondary) {
            try await core.selectTrack(kind: "secondary-sub", id: nil)
            try check(token)
        }
        if let primary, removed.contains(primary) {
            let previous = AISubtitleSelection.fallback(from: primary, removing: removed, secondary: secondary,
                                                        available: Set(subtitleTracks.map(\.id)), urls: files, previous: previousAISelections())
            try await core.selectTrack(kind: "sub", id: previous)
            try check(token)
        }
        for id in removed.sorted() {
            try await core.performCommand(["sub-remove", String(id)])
            try check(token)
        }
        let remaining = try await core.currentTrackList()
        try check(token)
        guard !remaining.contains(where: { $0.kind == "sub" && removed.contains($0.id) }) else {
            throw AISubtitleDeletionError.couldNotDelete
        }
        if previousAIPrimary?.playback == token, previousAIPrimary?.native == nativeGeneration {
            let remainingSelections = previousAISelections().filter { !urls.contains($0.key) && !removed.contains($0.value) }
            previousAIPrimary?.selections = remainingSelections
        }
    }

    func transcriptionInput() throws -> TranscriptionInput {
        switch item.stage {
        case .none: throw TranscriptionInputError.noMedia
        case .resolving: throw TranscriptionInputError.loading
        case .failed: throw TranscriptionInputError.failed
        case .loading, .ready: break
        }
        guard item.generation == generation, let source = originalSource else { throw TranscriptionInputError.loading }
        let kind: TranscriptionInput.Kind
        switch item.kind {
        case .live: throw AudioExtractionError.live
        case .localFile where !source.isImage: kind = .localFile
        case .driveFile: kind = .driveFile
        case .directURL: kind = .directURL
        case .webPage: kind = .webVideo
        case .mediaServer: kind = .mediaServer
        case .localFile, nil: throw TranscriptionInputError.unsupported
        }
        return .init(kind: kind, displayName: item.title ?? "", playbackGeneration: generation)
    }

    private func publishKnownItem(_ source: MediaSource) {
        let name = liveResolution?.room.title ?? titleOverride ?? source.title
        let fallback = source.url.lastPathComponent.isEmpty ? (source.url.host ?? "") : source.url.lastPathComponent
        let kind: PlaybackItemState.Kind?
        if liveResolution?.room.isLive == true || TranscriptionInput.isLive(source, webVideo: liveResolution != nil) {
            kind = .live
        } else if source.isLocalFile {
            kind = .localFile
        } else {
            switch try? TranscriptionInput.kind(of: source, webVideo: liveResolution != nil) {
            case .localFile: kind = .localFile
            case .driveFile: kind = .driveFile
            case .directURL: kind = .directURL
            case .webVideo: kind = .webPage
            case .mediaServer: kind = .mediaServer
            case nil: kind = nil
            }
        }
        item.known(title: name.isEmpty ? fallback : name, kind: kind)
    }

    /// Captures the owning drive's identity and request-time authorization requirement before
    /// `transcriptionSource` resolves, so `LoopbackAudioRelay` can re-verify every upstream request,
    /// redirect and resume (matching `RemotePosterFrameSampler`).
    func transcriptionAuthorizer(for input: TranscriptionInput) throws -> (@Sendable (MediaSource) throws -> MediaSource)? {
        try check(input.playbackGeneration)
        let current: TranscriptionInput
        do { current = try transcriptionInput() }
        catch is CancellationError { throw CancellationError() }
        catch { throw AudioExtractionError.network }
        guard current.kind == .driveFile, let stable = originalSource else { return nil }
        let resolver = drives
        let driveID = resolver.driveID(of: stable.url)
        let required = resolver.requiresRequestAuthorization(for: stable.url)
        return { candidate in
            try resolver.reauthorize(candidate, for: stable, driveID: driveID, required: required)
        }
    }

    func transcriptionDriveBodyFailure(for input: TranscriptionInput) -> DriveFileBodyFailure? {
        guard input.kind == .driveFile, input.playbackGeneration == generation, let source = originalSource else { return nil }
        let id = source.driveID ?? drives.driveID(of: source.url)
        let isQuarkFS = id == "quarkfs"
        let version = isQuarkFS ? drives.providerVersion(for: source.url, driveID: id) : nil
        return DriveFileBodyFailure(isQuarkFS: isQuarkFS, quarkFSVersion: version)
    }

    /// Uses the same proxy choice as playback's confirmation (`configuredRemoteCacheProxy ?? WebDAVClient.proxyURL`).
    func transcriptionConfirmProxy() -> URL? {
        configuredRemoteCacheProxy.resolvedURL ?? WebDAVClient.proxyURL
    }

    /// Resolves a drive on demand and borrows the rendition already in memory for a web video.
    /// The result is scoped to the caller's extraction.
    func transcriptionSource(for input: TranscriptionInput? = nil, refreshingExpiredAddress: Bool = false) async throws -> MediaSource {
        if let input { try check(input.playbackGeneration) }
        let input = try transcriptionInput()
        guard let source = originalSource else { throw CancellationError() }
        var playable = source
        do {
            if input.kind == .webVideo, let resolution = liveResolution, let candidate = activeLiveCandidate {
                if refreshingExpiredAddress {
                    let fresh = try await liveResolver.resolve(url: source.url, policy: livePolicy, options: liveRankingOptions, nonLivePolicy: .best)
                    try check(input.playbackGeneration)
                    if fresh.room.isLive == true { throw AudioExtractionError.live }
                    playable = Self.webPlayable(WebVideoQualityCatalog.counterpart(of: candidate, in: fresh, options: liveRankingOptions), of: fresh)
                } else {
                    if candidate.expiresAt.map({ $0 <= Date() }) == true { throw AudioExtractionError.expired }
                    playable = Self.webPlayable(candidate, of: resolution)
                }
            } else if input.kind == .driveFile {
                playable = try await engineSource(for: source, token: input.playbackGeneration)
            }
        } catch {
            try check(input.playbackGeneration)
            if let error = error as? AudioExtractionError { throw error }
            if DriveFileBodyFailure.isBodyFailure(error) { throw mapError(error) }
            // Some resolver errors carry request URLs. Only the classified error leaves this boundary.
            throw refreshingExpiredAddress ? AudioExtractionError.expired : AudioExtractionError.network
        }
        try check(input.playbackGeneration)
        playable.headers = mergedHeaders(playable)
        return playable
    }

    func transcriptionIdentity(for input: TranscriptionInput) async -> TranscriptIdentity? {
        guard input.playbackGeneration == generation, item.stage == .loading || item.stage == .ready,
              let source = originalSource else { return nil }
        let page = liveResolution?.room.pageURL ?? source.url
        let identity = await TranscriptIdentity.resolve(for: source, kind: input.kind, page: page,
            drives: drives, headers: mergedHeaders(source), engineSize: { @MainActor [weak self] in
                guard let self, self.model.engine == .mpv, self.generation == input.playbackGeneration,
                      let size = try? await self.mpv?.propertyJSON("file-size").double else { return nil }
                return Int64(exactly: size)
            })
        return input.playbackGeneration == generation && !Task.isCancelled ? identity : nil
    }

    private func scheduleDiscoveredSubtitles(token: UInt64) {
        guard let input = try? transcriptionInput(), let source = originalSource else { return }
        let history = configuration.persistHistory, preference = configuration.autoReuseTranscripts
        let searchesDrive = input.kind == .driveFile && model.engine == .mpv
        guard (history && preference) || searchesDrive else { return }
        let existing = attachedSubtitles(for: source, token: token) + [source.subtitleURL].compactMap { $0 }
        let existingKeys = Set(existing.map(Self.subtitleFileKey))
        let selection = openingSubtitleSelection?.revision
        let languages = configuration.preferredSubtitleLanguages
        let interfaceLanguage = FlayerL10n.current.rawValue
        // Only the current exclusive route can claim the bounded sidecar lane on its origin.
        let scheduler = remoteCache?.hostScheduler
        let sidecarScope: RemoteCacheHostScheduler.SidecarScope?
        if let scheduler, let route = remoteCacheRoute, route.generation == token, route.main.isExclusivePlayer,
           route.cache.hostScheduler === scheduler, let origin = RemoteCacheHostScheduler.originKey(for: route.main.upstream.url) {
            sidecarScope = .init(scheduler: scheduler, origin: origin)
        } else {
            sidecarScope = nil
        }
        // This task is created only after the engine has started, and the open never awaits it.
        discoveredSubtitlesTask = Task { [weak self] in
            guard let self else { return }
            async let sidecars = searchesDrive ? DriveSidecarDiscovery.find(source, using: self.drives, languages: languages,
                                                                           interfaceLanguage: interfaceLanguage,
                                                                           excluding: existingKeys,
                                                                           hostScheduler: scheduler,
                                                                           sidecarScope: sidecarScope) : []
            let cached = await self.automaticTranscript(for: input, history: history, preference: preference)
            var selectedCache = false
            if self.generation == token, !Task.isCancelled, let cached,
               self.configuration.persistHistory, self.configuration.autoReuseTranscripts {
                selectedCache = existingKeys.contains(Self.subtitleFileKey(cached.subtitle))
                if !selectedCache {
                    selectedCache = await self.attachDiscoveredSubtitles([.init(url: cached.subtitle, language: nil)], token: token,
                                                                        selection: existing.isEmpty ? selection : nil, cached: true)
                }
            }
            let downloaded = await sidecars
            let siblings = downloaded.filter { !existingKeys.contains(Self.subtitleFileKey($0.url)) }
            guard self.generation == token, !Task.isCancelled else {
                DriveSidecarDiscovery.discard(siblings)
                return
            }
            await self.attachDiscoveredSubtitles(siblings, token: token,
                selection: selectedCache ? nil : selection, explicitSubtitles: existing,
                sidecarPreferences: (languages, interfaceLanguage))
        }
    }

    @discardableResult
    private func attachMatchingSubtitles(_ items: [DiscoveredSubtitle], to core: MPVBackend, token: UInt64, native: UInt64,
                                         explicitSubtitles: [URL], languages: [String], interfaceLanguage: String,
                                         allowsSidecarSelection: Bool = true, downloaded: Bool = false) async -> Bool {
        let isCurrentOpen = generation == token && nativeGeneration == native && !Task.isCancelled
        let plan = Self.subtitleOpenDecision(isCurrentOpen: isCurrentOpen,
            userChoseSubtitle: openingSubtitleSelection?.revision != subtitleSelectionRevision,
            explicitSubtitles: explicitSubtitles, matchingSidecars: items, languages: languages, interfaceLanguage: interfaceLanguage)
        let toAdd = plan.sidecarsToAddUnselected
        if downloaded {
            let plannedURLs = Set(toAdd.map(\.url))
            DriveSidecarDiscovery.discard(items.filter { !plannedURLs.contains($0.url) })
        }
        var loaded: [DiscoveredSubtitle] = []
        for (index, item) in toAdd.enumerated() {
            guard generation == token, nativeGeneration == native, !Task.isCancelled else {
                if downloaded { DriveSidecarDiscovery.discard(Array(toAdd[index...])) }
                break
            }
            let fileKey = Self.subtitleFileKey(item.url)
            if manuallyAttachedSubtitleFiles[fileKey, default: 0] > 0 { continue }
            if let original = item.originalURL, manuallyAttachedSubtitleFiles[Self.subtitleFileKey(original), default: 0] > 0 {
                if downloaded { DriveSidecarDiscovery.discard([item]) }
                continue
            }
            do {
                let url = try await core.loadSubtitle(url: item.url, select: false, language: item.language,
                                                      expectedGeneration: native)
                loaded.append(.init(url: url, candidate: item.candidate))
            } catch {
                if downloaded { DriveSidecarDiscovery.discard([item]) }
                if generation == token, nativeGeneration == native, !Task.isCancelled {
                    Log.subtitles.debug("Skipped automatic sidecar \(item.candidate.url.lastPathComponent, privacy: .private): \(error.localizedDescription, privacy: .private)")
                }
            }
        }
        let decision = Self.subtitleOpenDecision(isCurrentOpen: generation == token && nativeGeneration == native && !Task.isCancelled,
            userChoseSubtitle: openingSubtitleSelection?.revision != subtitleSelectionRevision,
            explicitSubtitles: explicitSubtitles, loadedSidecars: loaded, allowsSidecarSelection: allowsSidecarSelection,
            languages: languages, interfaceLanguage: interfaceLanguage)
        guard case .sidecar(let url) = decision.selection else { return false }
        return await selectLoadedSubtitle(url, on: core, token: token, native: native, domain: "sidecars")
    }

    @discardableResult
    func attachDiscoveredSubtitles(_ items: [DiscoveredSubtitle], token: UInt64, selection: UInt64?, cached: Bool = false,
                                   explicitSubtitles: [URL] = [],
                                   sidecarPreferences: (languages: [String], interfaceLanguage: String)? = nil) async -> Bool {
        guard !items.isEmpty else { return false }
        try? await waitForWebQualitySwitch()
        guard generation == token, !Task.isCancelled else {
            if !cached { DriveSidecarDiscovery.discard(items) }
            return false
        }
        if cached, !configuration.persistHistory || !configuration.autoReuseTranscripts { return false }
        if model.engine == .mpv, let core = mpv, let nativeGeneration {
            if !cached {
                return await attachMatchingSubtitles(items, to: core, token: token, native: nativeGeneration,
                    explicitSubtitles: explicitSubtitles,
                    languages: sidecarPreferences?.languages ?? configuration.preferredSubtitleLanguages,
                    interfaceLanguage: sidecarPreferences?.interfaceLanguage ?? FlayerL10n.current.rawValue,
                    allowsSidecarSelection: selection == subtitleSelectionRevision, downloaded: true)
            }
            var didSelect = false
            for item in items {
                guard generation == token, !Task.isCancelled else { break }
                guard !transcriptCache.isDeleting(item.url), FileManager.default.fileExists(atPath: item.url.path) else { continue }
                let select = !didSelect && selection == subtitleSelectionRevision
                do {
                    if select {
                        didSelect = try await attachAISubtitle(item.url, on: core, token: token, native: nativeGeneration, automatic: true)
                    } else {
                        let language = transcriptCache.result(at: item.url)?.record.language
                        try await core.loadSubtitle(url: item.url, select: false, language: language, expectedGeneration: nativeGeneration)
                    }
                } catch {}
            }
            return didSelect
        } else {
            // Reopening on mpv discovers the drive sidecars again with their original ranking.
            guard cached else { DriveSidecarDiscovery.discard(items); return false }
            // The system engine cannot draw an external SRT, and switching engines after playback started would reopen
            // the item. The track waits for the user's own switch to mpv; a recognised transcript says so once.
            let held = subtitlesAwaitingMPV?.generation == token ? subtitlesAwaitingMPV?.urls ?? [] : []
            let available = items.map(\.url).filter { !transcriptCache.isDeleting($0) && FileManager.default.fileExists(atPath: $0.path) }
            subtitlesAwaitingMPV = (token, held + available)
            if heldTranscriptNoticeGeneration != token {
                heldTranscriptNoticeGeneration = token
                emit(.message(FL("已有识别好的字幕，切换到 mpv 内核后显示。"), symbol: "captions.bubble"))
            }
            return false
        }
    }
}
