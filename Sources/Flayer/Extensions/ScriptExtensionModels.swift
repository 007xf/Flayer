import Foundation

// MARK: - Extension types

/// Classic extension categories and the folder layout each one uses:
///   Extension/Media/PlayParse/*.as        play item (URL) resolver
///   Extension/Media/UrlList/*.as          broadcast / URL list provider
///   Extension/Subtitle/Search/*.as        online subtitle search
///   Extension/Subtitle/Translate/*.as     realtime subtitle translation
public enum ScriptExtensionType: String, CaseIterable, Codable, Sendable {
    case playParse
    case urlList
    case subtitleSearch
    case subtitleTranslate
    case generic

    public init(relativePath: String) {
        let lower = relativePath.lowercased()
        if lower.contains("media/playparse") { self = .playParse }
        else if lower.contains("media/urllist") { self = .urlList }
        else if lower.contains("subtitle/search") { self = .subtitleSearch }
        else if lower.contains("subtitle/translate") { self = .subtitleTranslate }
        else { self = .generic }
    }

    public var displayName: String {
        switch self {
        case .playParse: return "Media Play Parse"
        case .urlList: return "Media URL List"
        case .subtitleSearch: return "Subtitle Search"
        case .subtitleTranslate: return "Subtitle Translate"
        case .generic: return "Extension"
        }
    }
}

/// Script dialect of a discovered extension file.
public enum ScriptFileFormat: String, Codable, Sendable {
    /// Original classic AngelScript plugin (.as): not directly executable by
    /// JavaScriptCore; kept visible in the extension list for compatibility info.
    case angelScript
    /// JavaScript port executed by the built-in JavaScriptCore host.
    case javaScript
}

public enum ScriptExtensionStatus: String, Codable, Sendable {
    case discovered
    case loaded
    case disabled
    case unsupported
    case failed
    case finalized
}

// MARK: - Extension info

public struct ScriptExtensionInfo: Identifiable, Hashable, Codable, Sendable {
    /// Stable id: path relative to the extension root.
    public var id: String
    public var name: String
    public var version: String
    public var description: String
    public var type: ScriptExtensionType
    public var scriptURL: URL
    public var format: ScriptFileFormat
    public var status: ScriptExtensionStatus
    public var error: String?
    public var webAccountURL: String?
    public var webAccountDomain: String?
    public var broadcastListURL: String?
    public var languages: [String]
    public var requiresLogin: Bool
    public var loadedAt: Date?

    public init(id: String, scriptURL: URL, type: ScriptExtensionType, format: ScriptFileFormat) {
        self.id = id
        self.name = scriptURL.deletingPathExtension().lastPathComponent
        self.version = ""
        self.description = ""
        self.type = type
        self.scriptURL = scriptURL
        self.format = format
        self.status = .discovered
        self.error = nil
        self.webAccountURL = nil
        self.webAccountDomain = nil
        self.broadcastListURL = nil
        self.languages = []
        self.requiresLogin = false
        self.loadedAt = nil
    }

    public var isLoaded: Bool { status == .loaded }
    public var isEnabled: Bool { status == .loaded || status == .discovered }
}

// MARK: - Console

public enum ExtensionConsoleLevel: String, Codable, Sendable {
    case info
    case print
    case warning
    case error
}

public struct ExtensionConsoleEntry: Identifiable, Hashable, Sendable {
    public var id = UUID()
    public var date = Date()
    public var extensionID: String
    public var extensionName: String
    public var level: ExtensionConsoleLevel
    public var message: String

    public init(extensionID: String, extensionName: String, level: ExtensionConsoleLevel, message: String) {
        self.extensionID = extensionID
        self.extensionName = extensionName
        self.level = level
        self.message = message
    }
}

// MARK: - Events

/// Lifecycle events dispatched to extension scripts. Classic scripts declare
/// these as plain global functions (no registration).
public enum ScriptEvent: String, CaseIterable, Codable, Sendable {
    case onInitialize = "OnInitialize"
    case onFinalize = "OnFinalize"
    case onOpenMedia = "OnOpenMedia"
    case onCloseMedia = "OnCloseMedia"
    case onPlay = "OnPlay"
    case onPause = "OnPause"
    case onStop = "OnStop"
    case onSeek = "OnSeek"
    case onCommand = "OnCommand"
    case onTimer = "OnTimer"
    case onLoad = "OnLoad"
    case onUnload = "OnUnload"

    /// Maps the AppState event strings to strongly typed events.
    public init?(eventName: String) {
        let normalized = eventName.hasPrefix("On") ? eventName : "On" + eventName.prefix(1).uppercased() + eventName.dropFirst()
        guard let event = ScriptEvent(rawValue: normalized) else { return nil }
        self = event
    }
}

// MARK: - Play item results (PlayitemParse MetaData)

/// Metadata returned by MediaPlayParse extension scripts.
public struct PlayItemMetadata: Codable, Sendable {
    public var vid: String = ""
    public var webURL: String = ""
    public var title: String = ""
    public var author: String = ""
    public var content: String = ""
    public var date: String = ""
    public var fileExtension: String = ""
    public var thumbnail: String = ""
    public var viewCount: String = ""
    public var likeCount: String = ""
    public var dislikeCount: String = ""
    public var errorMessage: String = ""
    /// Milliseconds (classic scripts use int duration in ms).
    public var durationMilliseconds: Int64 = 0
    /// Start position in seconds (takes priority over remembered position).
    public var seekSeconds: Double = 0
    /// 1 SBS half, 2 SBS full, 3 T&B half, 4 T&B full.
    public var type3D: Int = 0
    public var is360: Bool = false
    public var is180: Bool = false
    public var chatURL: String = ""
    public var chatScript: String = ""
    public var subtitles: [PlayItemSubtitle] = []
    public var chapters: [PlayItemChapter] = []
    /// Raw dictionary from the script, including unknown keys.
    public var raw: [String: String] = [:]

    public init() {}

    public var durationSeconds: Double { Double(durationMilliseconds) / 1000 }

    public func merging(rawDictionary: [String: String]) -> PlayItemMetadata {
        var copy = self
        copy.raw.merge(rawDictionary) { _, new in new }
        return copy
    }
}

public struct PlayItemSubtitle: Codable, Sendable, Hashable {
    public var name: String = ""
    public var languageTranslated: String = ""
    public var languageOriginal: String = ""
    public var languageCode: String = ""
    /// "asr" for auto generated captions.
    public var kind: String = ""
    public var url: String = ""
    public var fileContent: String = ""

    public init() {}
}

public struct PlayItemChapter: Codable, Sendable, Hashable {
    public var title: String = ""
    public var timeMilliseconds: Int64 = 0

    public init() {}
}

/// A stream URL + quality description returned in the play parse quality list.
public struct PlayItemQuality: Codable, Sendable, Hashable {
    public var title: String
    public var url: String
    public var extra: [String: String]

    public init(title: String, url: String, extra: [String: String] = [:]) {
        self.title = title
        self.url = url
        self.extra = extra
    }
}

/// Full play parse result: metadata + alternate qualities.
public struct PlayItemResult: Sendable {
    public var metadata: PlayItemMetadata
    public var qualities: [PlayItemQuality]

    public init(metadata: PlayItemMetadata = PlayItemMetadata(), qualities: [PlayItemQuality] = []) {
        self.metadata = metadata
        self.qualities = qualities
    }

    public var playableURL: URL? {
        let candidate = metadata.webURL.isEmpty ? (qualities.first?.url ?? "") : metadata.webURL
        guard let url = URL(string: candidate), url.scheme != nil else { return nil }
        return url
    }
}

// MARK: - Subtitle search results

public struct ScriptSubtitleCandidate: Identifiable, Codable, Sendable, Hashable {
    public var id: String
    public var title: String = ""
    public var language: String = ""
    public var format: String = ""
    public var url: String = ""
    public var downloads: Int = 0
    public var rating: Double = 0
    public var author: String = ""
    public var extra: [String: String] = [:]

    public init(id: String) { self.id = id }

    public var downloadURL: URL? { URL(string: url) }
}

// MARK: - Player snapshot

/// Thread-safe snapshot of playback state published to HostPlay/HostGetPlayTime
/// style functions. Refreshed by the host on the main actor before dispatch.
public struct ScriptPlayerSnapshot: Sendable, Equatable {
    public var fileName: String = ""
    public var title: String = ""
    public var sourceURL: String = ""
    public var duration: Double = 0
    public var position: Double = 0
    public var volume: Double = 1
    public var muted: Bool = false
    public var isPlaying: Bool = false
    public var isPaused: Bool = false
    public var videoWidth: Int = 0
    public var videoHeight: Int = 0
    public var state: String = "stopped"

    public init() {}
}

// MARK: - Errors

public enum ScriptExtensionError: LocalizedError {
    case scriptNotFound(URL)
    case compileFailed(String)
    case executionFailed(String)
    case timedOut(String)
    case unsupportedFormat(String)
    case sandboxViolation(String)

    public var errorDescription: String? {
        switch self {
        case .scriptNotFound(let url): return "Extension script not found: " + url.lastPathComponent
        case .compileFailed(let message): return "Extension compile error: " + message
        case .executionFailed(let message): return "Extension error: " + message
        case .timedOut(let name): return "Extension timed out: " + name
        case .unsupportedFormat(let format): return "Unsupported extension format: " + format
        case .sandboxViolation(let path): return "Extension sandbox violation: " + path
        }
    }
}
