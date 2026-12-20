import Foundation

/// Preserve argument order, including entries expanded from a local address list. The
/// share candidates stay ordinary media unless the session can actually hand them off.
enum LaunchHandoffInput: Equatable {
    case item(HandoffItem)
    case share(text: String, address: URL?, playlist: URL?)
}

/// Parsed classic-style command line (see `CLI/CLIParser.swift`).
public struct LaunchOptions: Equatable {
    public var files: [MediaSource] = []
    public var playlistFiles: [URL] = []
    /// What the command line named, in order: media files (folders expanded), links, playlist
    /// files themselves (not their entries) and empty folders. `files` additionally holds the
    /// entries parsed from playlists, so forwarding or reopening from `files + playlistFiles`
    /// would open a playlist's items twice.
    public var directItems: [URL] = []
    var handoffInputs: [LaunchHandoffInput] = []
    /// Unconditional hand-offs: magnet links and .torrent files never reach the player.
    var handoffItems: [HandoffItem] {
        handoffInputs.compactMap { input in
            guard case .item(let item) = input else { return nil }
            return item
        }
    }
    /// Arguments that look like a magnet link but are not valid ones; they are refused with a notice.
    var invalidMagnetCount = 0
    public var autoplay: Bool = true
    /// /autoplay was given: play the last played item when the launch names nothing.
    public var autoplayRequested = false
    public var seekTo: Double?
    public var subtitleURLs: [URL] = []
    public var audioURLs: [URL] = []
    public var volume: Float?
    public var add: Bool = false
    public var insert: Bool = false
    public var sort: Bool = false
    public var randomize: Bool = false
    public var same: Bool = false
    public var title: String?
    /// Titles given explicitly (/title= for a single item, or "URL\title"), unlike the
    /// file-name defaults in `files`.
    public var explicitTitles: [URL: String] = [:]
    public var configName: String?
    public var userAgent: String?
    public var referer: String?
    public var headers: [String: String] = [:]
    public var newInstance: Bool = false
    public var currentInstance: Bool = false
    public var fromClipboard: Bool = false
    public var showFileDialog: Bool = false
    public var showURLDialog: Bool = false
    public var showFolderDialog: Bool = false
    public var simpleOpen: Bool = false
    public var screenshot: Bool = false
    public var camera: Bool = false
    public var analogTVChannel: String?
    public var digitalTVChannel: String?
    public var dvd: Bool = false
    public var cdDrive: String?

    public init() {}
}

extension LaunchOptions {
    /// Launch details per URL for `PlaybackCoordinator.setSourceOverrides`. Every named item gets an
    /// entry, an empty one when it carries nothing, so stale details of an earlier launch are cleared.
    var sourceOverrides: [URL: PlaybackSourceOverride] {
        var overrides: [URL: PlaybackSourceOverride] = [:]
        for url in directItems + playlistFiles { overrides[url] = PlaybackSourceOverride() }
        for source in files {
            overrides[source.url] = PlaybackSourceOverride(title: explicitTitles[source.url], userAgent: source.userAgent,
                                                           referer: source.referer, headers: source.headers)
        }
        return overrides
    }

    /// Switches that act instead of naming media (dialogs, clipboard, capture devices, /autoplay,
    /// notices for unsupported devices and presets), so a launch made only of them still counts.
    var hasLaunchActions: Bool {
        fromClipboard || showFileDialog || showURLDialog || showFolderDialog || simpleOpen || screenshot || camera
            || !handoffInputs.isEmpty || invalidMagnetCount > 0 || autoplayRequested || dvd || cdDrive != nil || analogTVChannel != nil || digitalTVChannel != nil || configName != nil
    }

    /// Switches that choose what to play (clipboard, open dialogs, capture devices); reopening
    /// the last played item at launch yields to them. A magnet link or .torrent file on the command line is one too: it is
    /// handed to another application, and the last file must not start behind that sheet.
    var requestsOtherSource: Bool {
        fromClipboard || showFileDialog || showURLDialog || showFolderDialog || simpleOpen || screenshot || camera
            || !handoffInputs.isEmpty || invalidMagnetCount > 0
    }
}
