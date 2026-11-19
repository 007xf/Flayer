import Foundation
import Combine

// MARK: - Settings model
// Mirrors the option taxonomy of the classic player: its option dialogs,
// menus and command IDs.

public struct GeneralSettings: Codable, Equatable {
    public init() {}
    public var language: String = "en"
    public var singleInstance: Bool = true
    public var showTrayIcon: Bool = true
    /// Not read by anything and not shown in Settings; kept so that older settings files still decode and re-encode unchanged.
    public var checkUpdates: Bool = true
    public var saveConfigOnExit: Bool = true
    public var rememberLastFolder: Bool = true
    public var lastFolder: String = ""
}

public struct PlaybackSettings: Codable, Equatable {
    public init() {}
    public var autoPlay: Bool = true
    public var resumePlayback: Bool = true
    public var seekStepSeconds: Double = 5
    public var smallSeekStepSeconds: Double = 1
    public var defaultSpeed: Float = 1.0
    public var rememberSpeed: Bool = false
    public var loopMode: LoopMode = .none
    public var startPaused: Bool = false
    public var closeAfterPlayback: Bool = false
    public var autoLoadNext: Bool = true
    public var skipForwardSeconds: Double = 30
    public var skipBackwardSeconds: Double = 10
    // FFmpeg fallback: classic players decode other containers with a bundled FFmpeg;
    // here a host ffmpeg is used for containers AVFoundation cannot demux.
    public var ffmpegFallback: Bool = true
    public var ffmpegPath: String = BackendToolLocator.executable("ffmpeg")?.path ?? ""
}

public enum LoopMode: String, Codable, CaseIterable {
    case none, one, all
}

public struct VideoSettings: Codable, Equatable {
    public init() {}
    public var renderer: String = "metal"
    public var hardwareAcceleration: Bool = true
    public var deinterlace: DeinterlaceMode = .auto
    public var scaling: String = "bilinear"
    public var aspectRatio: AspectRatioMode = .original
    public var customAspect: Double = 0
    public var rotate: Int = 0
    public var flipHorizontal: Bool = false
    public var flipVertical: Bool = false
    public var brightness: Double = 0
    public var contrast: Double = 1
    public var saturation: Double = 1
    public var hue: Double = 0
    public var gamma: Double = 1
    public var sharpen: Double = 0
    public var denoise: Double = 0
    public var nightVision: Bool = false
    public var levels: LevelsSettings = .init()
    public var procamp: ProCampSettings = .init()
    // Recovered feature set: HDR tone mapping (HDR10/HDR10+/HLG/ST2084) and 3D/VR.
    public var hdrMode: HDRMode = .auto
    public var hdrTargetNits: Double = 100
    public var threeDMode: ThreeDMode = .off
    public var anaglyphMode: AnaglyphMode = .redCyan
    public var sphericalProjection: SphericalProjection = .off
    public var projectionFOV: Double = 90
    public var projectionYaw: Double = 0
    public var projectionPitch: Double = 0
    /// Recovered 3D Video Mode option: action 1320 "Swap left/right images".
    public var threeDSwapEyes: Bool = false
    /// Recovered 3D Video Mode option: horizontal flip of the 3D output.
    public var threeDFlipHorizontal: Bool = false
    /// Recovered 3D Video Mode options 1316-1319: move the right/bottom image.
    public var threeDHorizontalOffset: Double = 0
    public var threeDVerticalOffset: Double = 0
    /// Recovered option 1311: auto-enable 3D Video Mode when a 3D source is detected.
    public var autoEnable3D: Bool = true
}

public enum DeinterlaceMode: String, Codable, CaseIterable {
    case off, auto, blend, yadif
}

public enum AspectRatioMode: String, Codable, CaseIterable {
    case original, ratio16x9, ratio4x3, fillScreen, custom
}

/// HDR handling: ST2084 (PQ),
/// ARIB STD-B67 (HLG), HDR10+ (SMPTE2094-40), CUVA Vivid, HDR mastering
/// metadata and content light level.
public enum HDRMode: String, Codable, CaseIterable {
    case auto, off, toneMapToSDR, passthrough
}

/// Stereoscopic layout of the source (3D Video Mode / Stereoscopic3DMode).
public enum ThreeDMode: String, Codable, CaseIterable {
    case off, auto, sideBySide, topAndBottom
}

/// Anaglyph output modes (red/cyan and green/magenta glasses, or one eye only).
public enum AnaglyphMode: String, Codable, CaseIterable {
    case redCyan, greenMagenta, leftEyeOnly, rightEyeOnly
    /// 3D output formats: pack both
    /// eyes into a side-by-side or top-and-bottom frame for 3D displays/VR players.
    case sideBySideOutput, topBottomOutput
}

/// 360/180 spherical projection modes (Equirectangular / Dual FishEye strings).
public enum SphericalProjection: String, Codable, CaseIterable {
    case off, equirect360, equirect180
}

public struct LevelsSettings: Codable, Equatable {
    public init() {}
    public var inputMin: Double = 0
    public var inputMax: Double = 1
    public var gamma: Double = 1
    public var outputMin: Double = 0
    public var outputMax: Double = 1
}

public struct ProCampSettings: Codable, Equatable {
    public init() {}
    public var brightness: Double = 0
    public var contrast: Double = 1
    public var saturation: Double = 1
    public var hue: Double = 0
}

public struct AudioSettings: Codable, Equatable {
    public init() {}
    public var volume: Float = 1.0
    public var muted: Bool = false
    public var equalizerEnabled: Bool = false
    public var equalizerPreset: String = "flat"
    public var equalizerBands: [Float] = Array(repeating: 0, count: 10)
    public var normalize: Bool = false
    public var audioDelayMs: Int = 0
    public var channels: String = "stereo"
    public var passthrough: Bool = false
    public var downmix: Bool = false
    public var replayGain: Bool = false
}

public struct SubtitleSettings: Codable, Equatable {
    public init() {}
    public var autoLoad: Bool = true
    public var encoding: String = "auto"
    public var fontName: String = "Helvetica Neue"
    public var fontSize: Double = 42
    public var primaryColor: String = "#FFFFFF"
    public var outlineColor: String = "#000000"
    public var outlineWidth: Double = 2
    public var shadow: Bool = true
    public var bottomMargin: Double = 40
    public var lineSpacing: Double = 1.2
    public var opacity: Double = 1.0
    public var timeOffsetSeconds: Double = 0
    public var assRendering: Bool = true
    public var strokeOnly: Bool = false
    public var aiTranscriptionEnabled: Bool = false
    public var aiModelPath: String = ""
    public var aiLanguage: String = "auto"
    public var translateEnabled: Bool = false
    public var translateTargetLanguage: String = "zh-Hans"
    // Online subtitle services
    // (OpenSubtitles XML-RPC, LibreTranslate / LM Studio translator plugins).
    public var onlineSearchEnabled: Bool = true
    public var openSubtitlesUserAgent: String = "TemporaryUserAgent"
    public var translationProvider: TranslationProviderKind = .libreTranslate
    public var translationEndpoint: String = "http://localhost:5000"
    public var translationModel: String = "local-model"
    /// 3D subtitle mode.
    public var threeDSubtitlesEnabled: Bool = false
    public var threeDSubtitleDepth: Double = 8
}

public struct CaptureSettings: Codable, Equatable {
    public init() {}
    public var snapshotFolder: String = "~/Movies"
    public var snapshotFormat: String = "png"
    public var videoFolder: String = "~/Movies"
    public var videoFormat: String = "mp4"
    public var videoBitRate: Int = 12_000_000
    public var includeAudio: Bool = true
    public var recordingFPS: Int = 30
    public var screenCapture: Bool = false
    public var screenCaptureAudio: Bool = true
    public var captureHotkey: String = "F5"
}

public struct UISettings: Codable, Equatable {
    public init() {}
    public var themeName: String = "default"
    public var darkMode: Bool = true
    public var osdEnabled: Bool = true
    public var osdDurationSeconds: Double = 2
    public var alwaysOnTop: Bool = false
    public var borderless: Bool = false
    public var miniPlayer: Bool = false
    public var controlBox: Bool = true
    public var playlistVisible: Bool = true
    public var playlistPosition: String = "right"
    public var iconPack: String = "new"
    public var showStatusBar: Bool = true
    public var fullscreenOnDoubleClick: Bool = true
    public var rememberWindowPosition: Bool = true
    /// Audio spectrum visualization (spectrum analyzer shown for audio-only media).
    public var showAudioVisualizer: Bool = true
    /// Playback statistics overlay (position/speed/buffer/stream info).
    public var showStatisticsOverlay: Bool = false
}

public struct NetworkSettings: Codable, Equatable {
    public init() {}
    public static let defaultUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X) Flayer/0.3"
    public var userAgent: String = NetworkSettings.defaultUserAgent
    public var referer: String = ""
    public var extraHeaders: String = ""
    public var proxy: String = ""
    public var bufferSeconds: Double = 8
    public var timeoutSeconds: Double = 20
}

public struct LibrarySettings: Codable, Equatable {
    public init() {}
    public var enabled: Bool = true
    public var folders: [String] = []
    public var autoScanOnLaunch: Bool = false
    public var thumbnails: Bool = true
    public var recentLimit: Int = 200
}

public struct HotkeySettings: Codable, Equatable {
    public init() {}
    public var enabled: Bool = true
    public var mappings: [String: String] = [
        "ID_PLAY_PAUSE": "space",
        "ID_STOP": ".",
        "ID_CLOSE_MEDIA": "ctrl+shift+s",
        "ID_FULLSCREEN": "return",
        "ID_SEEK_FORWARD": "right",
        "ID_SEEK_BACKWARD": "left",
        "ID_VOLUME_UP": "up",
        "ID_VOLUME_DOWN": "down",
        "ID_MUTE": "m",
        "ID_SNAPSHOT": "F5",
        "ID_PLAYLIST_WINDOW": "F6",
        "ID_OPTION_WINDOW": "F7"
    ]
}

public struct ExtensionSettings: Codable, Equatable {
    public init() {}
    public var enabled: Bool = true
    public var disabledScripts: [String] = []
    public var allowNetwork: Bool = false
    public var allowFileSystem: Bool = false
}

public struct AppSettings: Codable, Equatable {
    public init() {}
    public var version: Int = 1
    public var general = GeneralSettings()
    public var playback = PlaybackSettings()
    public var video = VideoSettings()
    public var audio = AudioSettings()
    public var subtitles = SubtitleSettings()
    public var capture = CaptureSettings()
    public var ui = UISettings()
    public var network = NetworkSettings()
    public var library = LibrarySettings()
    public var hotkeys = HotkeySettings()
    public var extensions = ExtensionSettings()
}

// MARK: - Store

@MainActor
public final class SettingsStore: ObservableObject {
    @Published public var settings: AppSettings {
        didSet { scheduleSave() }
    }

    public static let shared = SettingsStore()

    private let fileURL: URL
    private var saveTask: Task<Void, Never>?
    private let queue = DispatchQueue(label: "app.flayer.settings")

    public init(fileURL: URL? = nil) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Flayer", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        self.fileURL = fileURL ?? base.appendingPathComponent("settings.json")
        if let data = try? Data(contentsOf: self.fileURL),
           let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) {
            self.settings = decoded
        } else {
            self.settings = AppSettings()
        }
    }

    private func scheduleSave() {
        let snapshot = settings
        saveTask?.cancel()
        saveTask = Task { [fileURL] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            do {
                let data = try JSONEncoder.pretty.encode(snapshot)
                try data.write(to: fileURL, options: .atomic)
            } catch {
                Log.settings.error("Failed to save settings: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    public func flush() {
        saveTask?.cancel()
        if let data = try? JSONEncoder.pretty.encode(settings) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    public func reset() {
        settings = AppSettings()
    }
}

extension JSONEncoder {
    public static var pretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}
