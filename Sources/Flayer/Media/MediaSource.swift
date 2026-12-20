import Foundation

/// A playable item: local file, stream URL or device source.
public struct MediaSource: Identifiable, Hashable, Codable, Sendable {
    public enum Kind: String, Codable, Sendable { case file, url, device, screen, tv, dvd, cd, virtual }

    public var id: UUID = UUID()
    public var url: URL
    public var kind: Kind = .file
    public var title: String = ""
    public var userAgent: String?
    public var referer: String?
    public var headers: [String: String] = [:]
    public var isLiveStream: Bool = false
    public var startPosition: Double?
    public var subtitleURL: URL?
    public var audioURL: URL?
    /// The remote drive (`RemoteDriveProvider.id`) a network file belongs to. It marks the URL as a stable,
    /// secret-free address that may be persisted (playlist, history); decoding older files leaves it nil.
    public var driveID: String?

    public init(url: URL, kind: Kind = .file, title: String = "") {
        self.url = url
        self.kind = kind
        self.title = title
    }

    public init?(string: String, kind: Kind = .url) {
        guard let url = URL(string: string), url.scheme != nil else { return nil }
        self.url = url
        self.kind = kind
        self.title = url.lastPathComponent
    }

    public var displayTitle: String {
        if !title.isEmpty { return title }
        if url.isFileURL { return url.deletingPathExtension().lastPathComponent }
        return url.lastPathComponent.isEmpty ? url.absoluteString : url.lastPathComponent
    }

    public var isLocalFile: Bool { url.isFileURL && kind == .file }

    /// A virtual source backed by a private local EDL file. The other virtual sources are
    /// network streams registered with in-memory request headers (Jellyfin / Emby).
    public var isMergedTimeline: Bool { kind == .virtual && url.isFileURL }

    /// Recovered: supported image/still formats can be opened like media.
    public var isImage: Bool {
        guard url.isFileURL else { return false }
        let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "bmp", "gif", "tif", "tiff", "heic", "heif", "webp", "icns"]
        return imageExtensions.contains(url.pathExtension.lowercased())
    }
}

/// One selectable track (video/audio/subtitle) of the current media.
public struct MediaTrack: Identifiable, Hashable, Codable {
    public enum Kind: String, Codable { case video, audio, subtitle }

    public var id: Int
    public var kind: Kind
    public var codec: String = ""
    public var language: String = ""
    public var title: String = ""
    public var channels: Int = 0
    public var sampleRate: Double = 0
    public var width: Int = 0
    public var height: Int = 0
    public var bitRate: Double = 0
    public var frameRate: Double = 0
}

/// Lightweight metadata recovered before/without playback.
public struct MediaMetadata: Hashable {
    public var title: String = ""
    public var artist: String = ""
    public var album: String = ""
    public var duration: Double = 0
    public var videoTracks: [MediaTrack] = []
    public var audioTracks: [MediaTrack] = []
    public var subtitleTracks: [MediaTrack] = []
    public var chapters: [MediaChapter] = []
    /// A failed chapter query also leaves an empty array. Only a successful query proves zero.
    var didReadChapters = false
    var probedChapterCount: Int? { didReadChapters || !chapters.isEmpty ? chapters.count : nil }
    public var container: String = ""
    public var fileSize: Int64 = 0
    public var creationDate: Date?
    public var hdr = HDRMetadata()
    /// Stereoscopic hint from filename/metadata: "sbs", "tab", "3d".
    public var stereoHint: String = ""
    /// Spherical hint from filename/metadata: "360", "180".
    public var sphericalHint: String = ""
    public var codecIsDolbyVision: Bool = false
    /// AVAsset.isPlayable: AVFoundation has a decoder path for the tracks; nil until probed.
    public var isPlayable: Bool?
    /// Embedded cover art.
    public var artwork: Data?
}

/// HDR characteristics recovered from the video format description extensions.
public struct HDRMetadata: Hashable, Codable {
    public init() {}
    public var transferFunction: String = ""
    public var colorPrimaries: String = ""
    public var maxContentLightLevel: Double = 0
    public var maxFrameAverageLightLevel: Double = 0
    public var masteringMaxLuminance: Double = 0
    public var masteringMinLuminance: Double = 0
    public var isDolbyVision = false
    /// Dolby Vision profile when the engine reports it (mpv's track-list); nil when only the FourCC is known.
    public var dolbyVisionProfile: Int?

    /// HDR means an HDR transfer (PQ, HLG) or Dolby Vision; BT.2020 primaries alone are wide-gamut SDR.
    public var isHDR: Bool { isDolbyVision || isPQ || isHLG }

    /// Dolby Vision that only a Dolby Vision decoder shows in the right colours: profile 5
    /// (IPTPQc2, no compatible base layer) and any profile whose base layer is unknown.
    /// Profiles 4, 7, 8 and 9 carry an HDR10, HLG or SDR base layer that mpv shows as it is.
    public var dolbyVisionNeedsReshaping: Bool {
        guard isDolbyVision else { return false }
        switch dolbyVisionProfile {
        case 4?, 7?, 8?, 9?: return false
        default: return true
        }
    }

    public var isWideGamut: Bool { colorPrimaries.uppercased().contains("2020") }

    public var isPQ: Bool {
        let tf = transferFunction.uppercased()
        return tf.contains("2084") || tf.contains("PQ")
    }

    public var isHLG: Bool {
        let tf = transferFunction.uppercased()
        return tf.contains("HLG") || tf.contains("B67")
    }
}

public struct MediaChapter: Identifiable, Hashable {
    public var id: Int
    public var title: String
    public var start: Double
    public var duration: Double
}