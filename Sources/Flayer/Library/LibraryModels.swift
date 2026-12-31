import Foundation

// MARK: - Media item

/// One indexed media file in the SQLite library.
public struct LibraryItem: Identifiable, Hashable, Codable, Sendable {
    public var id: Int64 = 0
    public var url: URL
    public var title: String = ""
    /// MediaSource.Kind raw value: video/audio kinds are mapped to file/url/device...
    public var kind: String = "file"
    public var container: String = ""
    public var duration: Double = 0
    public var width: Int = 0
    public var height: Int = 0
    public var videoCodec: String = ""
    public var audioCodec: String = ""
    public var fileSize: Int64 = 0
    public var artist: String = ""
    public var album: String = ""
    public var dateAdded: Date = .init()
    public var dateModified: Date?
    public var lastPlayed: Date?
    public var playCount: Int = 0
    public var resumePosition: Double = 0
    public var watched: Bool = false
    public var rating: Int = 0
    public var thumbnailPath: String?
    public var folderID: Int64?

    public init(url: URL, title: String = "") {
        self.url = url
        self.title = title.isEmpty ? url.deletingPathExtension().lastPathComponent : title
    }

    static let audioExtensions: Set<String> = ["mp3", "m4a", "aac", "flac", "wav", "wma", "ogg", "oga", "opus", "ape", "wv", "mpc", "tak", "tta", "alac", "aiff", "aif", "dsf", "dff", "mka", "amr", "ra", "au"]

    public var isAudio: Bool {
        Self.audioExtensions.contains(url.pathExtension.lowercased())
    }

    public var resumeDescription: String? {
        guard resumePosition > 1, duration > 0 else { return nil }
        return PlayerTime.string(from: resumePosition) + " / " + PlayerTime.string(from: duration)
    }
}

// MARK: - Folders

public struct LibraryFolder: Identifiable, Hashable, Codable, Sendable {
    public var id: Int64 = 0
    public var url: URL
    public var recursive: Bool = true
    public var dateAdded: Date = .init()
    public var lastScan: Date?
    public var itemCount: Int = 0

    public init(url: URL, recursive: Bool = true) {
        self.url = url
        self.recursive = recursive
    }
}

// MARK: - History

public struct LibraryHistoryEntry: Identifiable, Hashable, Codable, Sendable {
    public var id: Int64 = 0
    public var mediaID: Int64?
    public var url: URL
    public var title: String = ""
    public var playedAt: Date = .init()
    public var position: Double = 0

    public init(url: URL, title: String = "", playedAt: Date = .init(), position: Double = 0) {
        self.url = url
        self.title = title
        self.playedAt = playedAt
        self.position = position
    }
}

// MARK: - Bookmarks

public struct LibraryBookmark: Identifiable, Hashable, Codable, Sendable {
    public var id: Int64 = 0
    public var mediaID: Int64?
    public var url: URL
    public var time: Double = 0
    public var title: String = ""
    public var dateAdded: Date = .init()
    public var thumbnailPath: String?

    public init(url: URL, time: Double, title: String = "") {
        self.url = url
        self.time = time
        self.title = title
    }
}

// MARK: - Playlists

public struct LibraryPlaylistRecord: Identifiable, Hashable, Codable, Sendable {
    public var id: Int64 = 0
    public var name: String = ""
    public var path: URL?
    public var format: String = "m3u8"
    public var dateAdded: Date = .init()
    public var dateModified: Date = .init()
    public var itemCount: Int = 0

    public init(name: String, path: URL? = nil, format: String = "m3u8") {
        self.name = name
        self.path = path
        self.format = format
    }
}

// MARK: - Subtitles

public struct LibrarySubtitleRecord: Identifiable, Hashable, Codable, Sendable {
    public var id: Int64 = 0
    public var mediaID: Int64?
    public var url: URL
    public var language: String = ""
    public var format: String = ""
    public var dateAdded: Date = .init()
    public var autoLoaded: Bool = false

    public init(url: URL, language: String = "", format: String = "", autoLoaded: Bool = false) {
        self.url = url
        self.language = language
        self.format = format
        self.autoLoaded = autoLoaded
    }
}

// MARK: - Statistics

public struct LibraryStatistics: Equatable, Sendable {
    public var itemCount: Int = 0
    public var watchedCount: Int = 0
    public var favoriteCount: Int = 0
    public var folderCount: Int = 0
    public var totalDuration: Double = 0
    public var totalFileSize: Int64 = 0
    public var totalPlayCount: Int = 0

    public init() {}

    public var totalDurationDescription: String {
        PlayerTime.string(from: totalDuration)
    }

    public var totalFileSizeDescription: String {
        ByteCountFormatter.string(fromByteCount: totalFileSize, countStyle: .file)
    }
}
