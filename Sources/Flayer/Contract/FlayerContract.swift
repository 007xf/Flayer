// Flayer frontend ↔ backend contract (v1, 2026-10-27).
//
// GPT: copy this file verbatim to Sources/Flayer/Contract/FlayerContract.swift.
// Changing a public signature requires a note in the interface change log and
// Claude's sign-off, because the redesigned frontend binds only to these types.
//
// Rules:
// - FlayerPlayerModel is written ONLY by the backend, always on the main actor.
//   The frontend reads it (SwiftUI observes it through Observation) and never assigns.
// - Position updates are throttled by the backend to <= 20 Hz while playing and
//   stop when paused; other properties change only when their value changes.
// - All user-visible strings in errors are Chinese, already redacted (no signed
//   stream URLs, cookies, tokens or subtitle text).
// - Exactly one engine is audible at any time.

import AppKit
import CoreGraphics
import Observation

// MARK: - Identity

public enum FlayerEngineKind: String, Codable, Sendable, CaseIterable {
    case mpv
    case avfoundation
}

public enum FlayerTrackKind: String, Codable, Sendable, CaseIterable {
    case video
    case audio
    case subtitle
}

public struct FlayerTrackID: Hashable, Codable, Sendable {
    public let kind: FlayerTrackKind
    /// Engine-native identifier (mpv track id, AVMediaSelectionOption index...). Opaque to the frontend.
    public let raw: String
    public init(kind: FlayerTrackKind, raw: String) {
        self.kind = kind
        self.raw = raw
    }
}

// MARK: - Phase and errors

public enum FlayerOpenStage: String, Equatable, Sendable {
    case detectingPlatform
    case resolvingRoom
    case fetchingStreams
    case selectingVariant
    case probingMedia
    case startingPlayback
}

public enum FlayerPhase: Equatable, Sendable {
    case idle
    case opening(FlayerOpenStage)
    case loading
    case playing
    case paused
    /// `progress` is 0...1 when the cache target is known.
    case buffering(progress: Double?)
    case ended
    case failed(FlayerError)
}

public enum FlayerRecovery: Equatable, Sendable {
    case retry
    case switchEngine(FlayerEngineKind)
    case chooseLowerQuality
    case switchLiveLine
    case openLiveBrowserLogin(URL)
    case installDependency(String)
    case openSettings(FlayerSettingsPane)
    case revealFile(URL)
}

public enum FlayerSettingsPane: String, Codable, Sendable, CaseIterable {
    case general, playback, engine, video, audio, subtitles, translation, live
    case library, capture, network, input, appearance, extensions, advanced
}

public struct FlayerError: Error, Equatable, Sendable {
    public enum Category: String, Codable, Sendable {
        case fileNotFound, unsupportedFormat, decoderFailure, network, timeout, cancelled
        case liveOffline, liveLoginRequired, liveRegionBlocked, livePlatformChanged
        case liveDependencyMissing, liveUnsupportedSite, liveNoPlayableStream, drmProtected
        case translationEngineUnavailable, translationModelMissing, translationAuth
        case translationRateLimited, translationInvalidResponse
        case permissionDenied, engineUnavailable, internalError
    }

    public let category: Category
    /// One-sentence Chinese message for the user.
    public let message: String
    /// Copyable, redacted diagnostic detail.
    public let detail: String?
    public let recoveries: [FlayerRecovery]

    public init(category: Category, message: String, detail: String? = nil, recoveries: [FlayerRecovery] = []) {
        self.category = category
        self.message = message
        self.detail = detail
        self.recoveries = recoveries
    }
}

// MARK: - Media description

public enum FlayerHDRKind: String, Codable, Sendable {
    case sdr, hdr10, hdr10Plus, hlg, dolbyVision
}

public struct FlayerMediaInfo: Equatable, Sendable {
    public var title: String
    /// Artist, album, streamer name...
    public var subtitle: String?
    /// File URL or the ORIGINAL webpage URL for live streams — never the signed CDN URL.
    public var sourceURL: URL?
    public var isLive: Bool
    public var isAudioOnly: Bool
    public var isStillImage: Bool
    public var container: String?
    public var videoCodec: String?
    public var videoProfile: String?
    public var bitDepth: Int?
    public var width: Int?
    public var height: Int?
    public var framesPerSecond: Double?
    public var hdr: FlayerHDRKind
    public var audioCodec: String?
    public var audioChannels: Int?
    public var audioSampleRate: Int?
    public var bitrate: Double?
    /// True only when hardware decoding is actually active (e.g. mpv hwdec-current != "no").
    public var hardwareDecoding: Bool
    public var engine: FlayerEngineKind
    /// e.g. "mpv gpu-next · Metal", "AVPlayerLayer".
    public var renderer: String
    public var artwork: Data?

    public init(title: String, subtitle: String? = nil, sourceURL: URL? = nil, isLive: Bool = false,
                isAudioOnly: Bool = false, isStillImage: Bool = false, container: String? = nil,
                videoCodec: String? = nil, videoProfile: String? = nil, bitDepth: Int? = nil,
                width: Int? = nil, height: Int? = nil, framesPerSecond: Double? = nil,
                hdr: FlayerHDRKind = .sdr, audioCodec: String? = nil, audioChannels: Int? = nil,
                audioSampleRate: Int? = nil, bitrate: Double? = nil, hardwareDecoding: Bool = false,
                engine: FlayerEngineKind, renderer: String, artwork: Data? = nil) {
        self.title = title; self.subtitle = subtitle; self.sourceURL = sourceURL; self.isLive = isLive
        self.isAudioOnly = isAudioOnly; self.isStillImage = isStillImage; self.container = container
        self.videoCodec = videoCodec; self.videoProfile = videoProfile; self.bitDepth = bitDepth
        self.width = width; self.height = height; self.framesPerSecond = framesPerSecond; self.hdr = hdr
        self.audioCodec = audioCodec; self.audioChannels = audioChannels; self.audioSampleRate = audioSampleRate
        self.bitrate = bitrate; self.hardwareDecoding = hardwareDecoding; self.engine = engine
        self.renderer = renderer; self.artwork = artwork
    }
}

public struct FlayerTrack: Identifiable, Equatable, Sendable {
    public let id: FlayerTrackID
    public var title: String
    public var language: String?
    public var codec: String?
    public var isDefault: Bool
    public var isForced: Bool
    public var isExternal: Bool
    public var channels: Int?
    public var width: Int?
    public var height: Int?

    public init(id: FlayerTrackID, title: String, language: String? = nil, codec: String? = nil,
                isDefault: Bool = false, isForced: Bool = false, isExternal: Bool = false,
                channels: Int? = nil, width: Int? = nil, height: Int? = nil) {
        self.id = id; self.title = title; self.language = language; self.codec = codec
        self.isDefault = isDefault; self.isForced = isForced; self.isExternal = isExternal
        self.channels = channels; self.width = width; self.height = height
    }
}

public struct FlayerChapter: Identifiable, Equatable, Sendable {
    public let id: Int
    public var title: String
    public var start: Double
    public init(id: Int, title: String, start: Double) { self.id = id; self.title = title; self.start = start }
}

public struct FlayerBookmark: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var title: String
    public var time: Double
    public init(id: UUID = UUID(), title: String, time: Double) { self.id = id; self.title = title; self.time = time }
}

public struct FlayerABLoop: Equatable, Sendable {
    public var start: Double?
    public var end: Double?
    public init(start: Double? = nil, end: Double? = nil) { self.start = start; self.end = end }
}

public struct FlayerPlaybackStats: Equatable, Sendable {
    public var droppedFrames: Int
    public var decoderDroppedFrames: Int
    public var displayFPS: Double?
    public var avSyncSeconds: Double?
    public var videoBitrate: Double?
    public var audioBitrate: Double?
    public var cacheSeconds: Double?
    public var downloadBytesPerSecond: Double?
    public init(droppedFrames: Int = 0, decoderDroppedFrames: Int = 0, displayFPS: Double? = nil,
                avSyncSeconds: Double? = nil, videoBitrate: Double? = nil, audioBitrate: Double? = nil,
                cacheSeconds: Double? = nil, downloadBytesPerSecond: Double? = nil) {
        self.droppedFrames = droppedFrames; self.decoderDroppedFrames = decoderDroppedFrames
        self.displayFPS = displayFPS; self.avSyncSeconds = avSyncSeconds; self.videoBitrate = videoBitrate
        self.audioBitrate = audioBitrate; self.cacheSeconds = cacheSeconds
        self.downloadBytesPerSecond = downloadBytesPerSecond
    }
}

/// What the current engine + media can do; the frontend disables controls accordingly.
public struct FlayerCapabilities: Equatable, Sendable {
    public var canSeek = false
    public var canStepFrame = false
    public var canChangeRate = false
    public var canPictureInPicture = false
    public var canSnapshot = false
    public var canRecord = false
    public var supportsSecondarySubtitle = false
    public var supportsSubtitleStyleOverride = false
    public var supportsVideoFilters = false
    public var supportsShaders = false
    public var supportsAudioFilters = false
    public var supportsHDROutput = false
    public var supportsThumbnails = false
    /// True when subtitles are composited by the engine (libass); otherwise the
    /// frontend draws `FlayerPlayerModel.subtitleCue`.
    public var rendersSubtitlesInEngine = false
    public init() {}
}

// MARK: - Live

public struct FlayerLivePlatformInfo: Equatable, Sendable {
    public let id: String          // "bilibili", "douyu", "huya", "twitch"...
    public let displayName: String // "哔哩哔哩直播"
    public let brandColorHex: UInt32
    public init(id: String, displayName: String, brandColorHex: UInt32) {
        self.id = id; self.displayName = displayName; self.brandColorHex = brandColorHex
    }
}

/// Synchronous, offline URL classification for instant UI feedback (no network).
public struct FlayerLivePlatformMatch: Equatable, Sendable {
    public let platform: FlayerLivePlatformInfo
    /// May be nil for short links that need a redirect to resolve.
    public let roomID: String?
    public let normalizedURL: URL
    public init(platform: FlayerLivePlatformInfo, roomID: String?, normalizedURL: URL) {
        self.platform = platform; self.roomID = roomID; self.normalizedURL = normalizedURL
    }
}

public struct FlayerLiveVariant: Identifiable, Equatable, Sendable {
    public let id: String
    public var label: String       // "原画", "蓝光 1080p60"
    public var height: Int?
    public var framesPerSecond: Double?
    public var bitrate: Double?
    public var codec: String?
    public var requiresLogin: Bool
    public init(id: String, label: String, height: Int? = nil, framesPerSecond: Double? = nil,
                bitrate: Double? = nil, codec: String? = nil, requiresLogin: Bool = false) {
        self.id = id; self.label = label; self.height = height; self.framesPerSecond = framesPerSecond
        self.bitrate = bitrate; self.codec = codec; self.requiresLogin = requiresLogin
    }
}

public struct FlayerLiveLine: Identifiable, Equatable, Sendable {
    public let id: String
    public var label: String       // "线路 2 · 腾讯云"
    public init(id: String, label: String) { self.id = id; self.label = label }
}

public struct FlayerLiveState: Equatable, Sendable {
    public var platform: FlayerLivePlatformInfo
    public var roomID: String
    public var roomTitle: String
    public var streamer: String?
    public var avatarURL: URL?
    public var viewerCount: Int?
    public var startedAt: Date?
    public var variants: [FlayerLiveVariant]
    public var selectedVariantID: String?
    public var lines: [FlayerLiveLine]
    public var selectedLineID: String?
    public var latencySeconds: Double?
    public var reconnectAttempt: Int
    public var isReconnecting: Bool
    public var danmakuAvailable: Bool
    public init(platform: FlayerLivePlatformInfo, roomID: String, roomTitle: String, streamer: String? = nil,
                avatarURL: URL? = nil, viewerCount: Int? = nil, startedAt: Date? = nil,
                variants: [FlayerLiveVariant] = [], selectedVariantID: String? = nil,
                lines: [FlayerLiveLine] = [], selectedLineID: String? = nil, latencySeconds: Double? = nil,
                reconnectAttempt: Int = 0, isReconnecting: Bool = false, danmakuAvailable: Bool = false) {
        self.platform = platform; self.roomID = roomID; self.roomTitle = roomTitle; self.streamer = streamer
        self.avatarURL = avatarURL; self.viewerCount = viewerCount; self.startedAt = startedAt
        self.variants = variants; self.selectedVariantID = selectedVariantID; self.lines = lines
        self.selectedLineID = selectedLineID; self.latencySeconds = latencySeconds
        self.reconnectAttempt = reconnectAttempt; self.isReconnecting = isReconnecting
        self.danmakuAvailable = danmakuAvailable
    }
}

public enum FlayerLiveQualityPolicy: Equatable, Sendable {
    /// Highest quality the network sustains (default).
    case best
    /// Cap at a height, e.g. 720.
    case maximumHeight(Int)
    case dataSaver
}

// MARK: - Danmaku

public struct FlayerDanmakuItem: Identifiable, Equatable, Sendable {
    public enum Mode: String, Sendable { case scroll, top, bottom }
    public let id: String
    public var text: String
    public var colorRGB: UInt32
    public var mode: Mode
    /// 1.0 = normal size.
    public var fontScale: Double
    /// Live: arrival time. File danmaku: media time in seconds.
    public var time: Double
    public var senderHash: String?
    public init(id: String, text: String, colorRGB: UInt32 = 0xFFFFFF, mode: Mode = .scroll,
                fontScale: Double = 1, time: Double, senderHash: String? = nil) {
        self.id = id; self.text = text; self.colorRGB = colorRGB; self.mode = mode
        self.fontScale = fontScale; self.time = time; self.senderHash = senderHash
    }
}

// MARK: - Subtitles drawn by the frontend (AVFoundation path only)

public struct FlayerSubtitleCue: Equatable, Sendable {
    public var primary: AttributedString
    public var secondary: AttributedString?
    public init(primary: AttributedString, secondary: AttributedString? = nil) {
        self.primary = primary; self.secondary = secondary
    }
}

public struct FlayerSubtitleStyle: Equatable, Codable, Sendable {
    public var fontName: String?
    public var fontSize: Double = 46            // scaled to 1080p
    public var textColorRGBA: UInt32 = 0xFFFFFFFF
    public var outlineColorRGBA: UInt32 = 0x000000FF
    public var outlineWidth: Double = 2.5
    public var shadowOffset: Double = 1
    public var backgroundRGBA: UInt32 = 0x00000000
    public var bottomMarginPercent: Double = 6
    /// Apply this style over ASS styles (mpv sub-ass-override).
    public var overrideASS: Bool = false
    public init() {}
}

// MARK: - Translation jobs

public enum FlayerTranslationEngine: String, Codable, Sendable { case apple, deepLX, openAICompatible }
public enum FlayerTranslationMode: String, Codable, Sendable { case bilingual, translatedOnly }

public struct FlayerTranslationJob: Identifiable, Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case preparing, running, finished(outputURL: URL), failed(FlayerError), cancelled
    }
    public let id: UUID
    public var sourceName: String
    public var engine: FlayerTranslationEngine
    public var targetLanguage: String
    public var mode: FlayerTranslationMode
    public var completedSegments: Int
    public var totalSegments: Int
    public var skippedCues: Int
    public var warnings: [String]
    public var state: State
    public init(id: UUID = UUID(), sourceName: String, engine: FlayerTranslationEngine, targetLanguage: String,
                mode: FlayerTranslationMode, completedSegments: Int = 0, totalSegments: Int = 0,
                skippedCues: Int = 0, warnings: [String] = [], state: State = .preparing) {
        self.id = id; self.sourceName = sourceName; self.engine = engine; self.targetLanguage = targetLanguage
        self.mode = mode; self.completedSegments = completedSegments; self.totalSegments = totalSegments
        self.skippedCues = skippedCues; self.warnings = warnings; self.state = state
    }
}

public enum FlayerAppleLanguageStatus: Equatable, Sendable {
    case installed
    /// Supported but the model must be downloaded through the system UI session.
    case downloadable
    case unsupported
}

// MARK: - Commands (classic parity bridge)

public struct FlayerCommandID: Hashable, Codable, Sendable, RawRepresentable {
    public let rawValue: String   // stable id, e.g. "flayer.10010" or "flayer.live.open"
    public init(rawValue: String) { self.rawValue = rawValue }
}

public enum FlayerCommandAvailability: Equatable, Sendable {
    case implemented
    case partial(String)
    /// Windows-only; `alternative` explains the macOS equivalent if any.
    case notApplicable(alternative: String?)
    case planned(String)
}

public struct FlayerCommandEntry: Identifiable, Equatable, Sendable {
    public let id: FlayerCommandID
    public var titleZH: String
    public var titleEN: String
    /// Breadcrumb, e.g. ["字幕", "同步"].
    public var path: [String]
    public var symbolName: String?
    public var defaultShortcut: String?
    public var availability: FlayerCommandAvailability
    /// Ids of the classic feature records this command covers (FEATURE_MATRIX F-numbers).
    public var featureIDs: [String]
    public init(id: FlayerCommandID, titleZH: String, titleEN: String, path: [String], symbolName: String? = nil,
                defaultShortcut: String? = nil, availability: FlayerCommandAvailability, featureIDs: [String] = []) {
        self.id = id; self.titleZH = titleZH; self.titleEN = titleEN; self.path = path
        self.symbolName = symbolName; self.defaultShortcut = defaultShortcut
        self.availability = availability; self.featureIDs = featureIDs
    }
}

public struct FlayerCommandState: Equatable, Sendable {
    public var isEnabled: Bool
    public var isChecked: Bool
    /// Overrides the catalog title when dynamic (e.g. "暂停" vs "播放").
    public var title: String?
    public var disabledReason: String?
    public init(isEnabled: Bool = true, isChecked: Bool = false, title: String? = nil, disabledReason: String? = nil) {
        self.isEnabled = isEnabled; self.isChecked = isChecked; self.title = title; self.disabledReason = disabledReason
    }
}

// MARK: - Events for OSD

public enum FlayerEvent: Equatable, Sendable {
    case message(String, symbol: String?)
    case volumeChanged(Double, muted: Bool)
    case rateChanged(Double)
    case seeked(to: Double)
    case trackChanged(FlayerTrackKind, title: String)
    case delayChanged(FlayerTrackKind, seconds: Double)
    case snapshotSaved(URL)
    case liveReconnecting(attempt: Int)
    case liveVariantChanged(String)
    case translationFinished(UUID)
    case error(FlayerError)
}

// MARK: - Model

/// Single source of truth for the UI. Backend-owned; written on the main actor only.
@MainActor
@Observable
public final class FlayerPlayerModel {
    public var phase: FlayerPhase = .idle
    public var engine: FlayerEngineKind = .mpv
    public var media: FlayerMediaInfo?
    public var position: Double = 0
    /// nil for live streams without a DVR window.
    public var duration: Double?
    public var bufferedRanges: [ClosedRange<Double>] = []
    public var seekableRange: ClosedRange<Double>?
    public var rate: Double = 1
    /// 0...1 normal, up to 2 with software boost.
    public var volume: Double = 1
    public var isMuted = false
    public var tracks: [FlayerTrack] = []
    public var selectedTracks: [FlayerTrackKind: FlayerTrackID] = [:]
    public var secondarySubtitle: FlayerTrackID?
    public var subtitleDelay: Double = 0
    public var audioDelay: Double = 0
    public var subtitleStyle = FlayerSubtitleStyle()
    public var subtitleCue: FlayerSubtitleCue?
    public var chapters: [FlayerChapter] = []
    public var currentChapterIndex: Int?
    public var abLoop = FlayerABLoop()
    public var bookmarks: [FlayerBookmark] = []
    public var live: FlayerLiveState?
    public var stats: FlayerPlaybackStats?
    public var capabilities = FlayerCapabilities()
    public var translationJobs: [FlayerTranslationJob] = []

    public init() {}
}

// MARK: - Requests

public enum FlayerSeekTarget: Equatable, Sendable {
    case absolute(Double)
    case relative(Double)
    case percent(Double)
    case chapter(Int)
    case frames(Int)
    case liveEdge
}

public struct FlayerOpenRequest: Sendable {
    public enum Source: Sendable {
        case files([URL])
        case folder(URL)
        case playlist(URL)
        /// Direct media URL or a live/video webpage.
        case url(URL)
        /// Pasted or typed text; the backend classifies it.
        case text(String)
    }
    public var source: Source
    public var autoplay: Bool
    public var startTime: Double?
    public var appendToPlaylist: Bool
    public var livePolicy: FlayerLiveQualityPolicy
    public var enginePreference: FlayerEngineKind?
    public init(source: Source, autoplay: Bool = true, startTime: Double? = nil, appendToPlaylist: Bool = false,
                livePolicy: FlayerLiveQualityPolicy = .best, enginePreference: FlayerEngineKind? = nil) {
        self.source = source; self.autoplay = autoplay; self.startTime = startTime
        self.appendToPlaylist = appendToPlaylist; self.livePolicy = livePolicy
        self.enginePreference = enginePreference
    }
}

public struct FlayerSnapshotOptions: Sendable {
    public var includeSubtitles: Bool
    public var copyToPasteboard: Bool
    public var destinationFolder: URL?
    public init(includeSubtitles: Bool = true, copyToPasteboard: Bool = false, destinationFolder: URL? = nil) {
        self.includeSubtitles = includeSubtitles; self.copyToPasteboard = copyToPasteboard
        self.destinationFolder = destinationFolder
    }
}

public struct FlayerVideoAdjustments: Equatable, Codable, Sendable {
    public var brightness: Double = 0   // -100...100
    public var contrast: Double = 0
    public var saturation: Double = 0
    public var hue: Double = 0
    public var gamma: Double = 0
    public var sharpen: Double = 0      // 0...100
    public var denoise: Double = 0
    public var deband = false
    public var deinterlace = false
    public var rotationDegrees = 0      // 0/90/180/270
    public var flipHorizontal = false
    public var flipVertical = false
    /// nil = source aspect; e.g. 16/9.
    public var aspectRatio: Double?
    public var zoom: Double = 1
    public init() {}
}

public struct FlayerShaderPreset: Identifiable, Equatable, Codable, Sendable {
    public let id: String
    public var name: String
    /// Ordered shader identifiers from the backend shader catalog.
    public var shaderIDs: [String]
    public init(id: String, name: String, shaderIDs: [String]) { self.id = id; self.name = name; self.shaderIDs = shaderIDs }
}

public struct FlayerAudioSettings: Equatable, Codable, Sendable {
    public var equalizerEnabled = false
    /// dB per band, 10 or 20 bands.
    public var equalizerGains: [Double] = Array(repeating: 0, count: 10)
    public var normalize = false
    public var preservePitch = true
    public var outputDeviceUID: String?
    public var passthrough = false
    public init() {}
}

// MARK: - Controller

@MainActor
public protocol FlayerPlayerControlling: AnyObject {
    var model: FlayerPlayerModel { get }
    /// Stable for the controller's lifetime; engine switches swap layers inside it.
    var videoView: NSView { get }
    /// OSD-worthy events. A single consumer (the frontend) is expected.
    var events: AsyncStream<FlayerEvent> { get }

    func open(_ request: FlayerOpenRequest) async throws
    func cancelOpen()
    func close()

    func play()
    func pause()
    func togglePlayPause()
    func stop()
    func seek(_ target: FlayerSeekTarget)
    func setRate(_ rate: Double)
    func setVolume(_ volume: Double)
    func setMuted(_ muted: Bool)
    func setABLoop(_ loop: FlayerABLoop)

    func select(track: FlayerTrackID?, kind: FlayerTrackKind)
    func selectSecondarySubtitle(_ track: FlayerTrackID?)
    func addExternalTrack(_ url: URL, kind: FlayerTrackKind) async throws
    func setSubtitleDelay(_ seconds: Double)
    func setAudioDelay(_ seconds: Double)
    func setSubtitleStyle(_ style: FlayerSubtitleStyle)

    func setVideoAdjustments(_ adjustments: FlayerVideoAdjustments)
    func setShaderPreset(_ preset: FlayerShaderPreset?)
    func setAudioSettings(_ settings: FlayerAudioSettings)
    func switchEngine(_ engine: FlayerEngineKind) async throws

    func selectLiveVariant(_ id: String) async throws
    func selectLiveLine(_ id: String) async throws
    func danmakuStream() -> AsyncStream<FlayerDanmakuItem>?

    func snapshot(_ options: FlayerSnapshotOptions) async throws -> URL
    /// Scrubber preview; nil when unavailable. Must be cancellable and cached by the backend.
    func thumbnail(at seconds: Double, maxPixelWidth: Int) async -> CGImage?

    func addBookmark(title: String?)
    func removeBookmark(_ id: UUID)

    /// Classic command bridge: every catalog entry is executable here.
    func perform(_ command: FlayerCommandID)
    func state(of command: FlayerCommandID) -> FlayerCommandState
}

// MARK: - Services

public protocol FlayerLiveDetecting: Sendable {
    /// Offline, synchronous, < 1 ms. Used for instant platform badges and the live browser.
    func detect(_ url: URL) -> FlayerLivePlatformMatch?
    var supportedPlatforms: [FlayerLivePlatformInfo] { get }
}

@MainActor
public protocol FlayerTranslationServicing: AnyObject {
    func appleLanguageStatus(source: String, target: String) async -> FlayerAppleLanguageStatus
    /// Validates endpoint + Keychain token with a tiny request; never logs the token.
    func testDeepLX(endpoint: URL, tokenAccount: String?) async throws
    func saveDeepLXToken(_ token: String?, account: String) throws
    /// Starts a job; progress is published in FlayerPlayerModel.translationJobs.
    func startTranslation(source: URL, sourceLanguage: String, targetLanguage: String,
                          engine: FlayerTranslationEngine, mode: FlayerTranslationMode) throws -> UUID
    /// Exports an embedded subtitle track to a temporary file first.
    func startTranslation(track: FlayerTrackID, sourceLanguage: String, targetLanguage: String,
                          engine: FlayerTranslationEngine, mode: FlayerTranslationMode) throws -> UUID
    func cancelTranslation(_ id: UUID)
}

public protocol FlayerCommandCataloging: Sendable {
    var entries: [FlayerCommandEntry] { get }
}
