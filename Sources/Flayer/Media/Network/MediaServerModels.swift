import Foundation

/// Jellyfin and Emby share most of the MediaBrowser API; they differ in the
/// authorization header and in which newer routes exist.
public enum MediaServerKind: String, Codable, Sendable, CaseIterable {
    case jellyfin, emby

    public var displayName: String { self == .jellyfin ? "Jellyfin" : "Emby" }
}

/// Image variants supported by the existing authenticated image route.
public enum MediaServerImageKind: Sendable {
    case primary, backdrop
}

/// A signed-in media server user. The access token is never part of this value:
/// it lives in the Keychain under `keychainAccount`, so the account can be
/// stored in preferences.json and printed without exposing a credential.
public struct MediaServerAccount: Codable, Identifiable, Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var id: UUID
    public var kind: MediaServerKind
    public var name: String
    public var baseURL: URL
    public var userName: String
    public var userID: String
    public var serverID: String

    public init(id: UUID = UUID(), kind: MediaServerKind, name: String, baseURL: URL,
                userName: String, userID: String = "", serverID: String = "") {
        self.id = id; self.kind = kind; self.name = name; self.baseURL = baseURL
        self.userName = userName; self.userID = userID; self.serverID = serverID
    }

    /// Keychain account name for this user's token.
    public var keychainAccount: String {
        let server = serverID.isEmpty ? id.uuidString : serverID
        return server + "/" + (userID.isEmpty ? userName : userID)
    }

    public var description: String { "MediaServerAccount(\(kind.rawValue))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["kind": kind.rawValue]) }

    /// Share the WebDAV transport policy, keeping an empty path for a server root.
    public static func validatedBaseURL(_ text: String) throws -> URL {
        try FlayerWebDAVServer.validatedBaseURL(text, rootPath: "", invalidAddressMessage: FL("请输入以 http:// 或 https:// 开头的服务器地址"))
    }

    /// Stored addresses may use transports an older version allowed. Keep their exact URL.
    var hasValidStoredBaseURL: Bool {
        guard let parts = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host, !host.isEmpty else { return false }
        return parts.user == nil && parts.password == nil && parts.query == nil && parts.fragment == nil
            && (parts.port.map { (1...65535).contains($0) } ?? true)
    }

    static func sanitizedForImport(_ accounts: [MediaServerAccount]) -> [MediaServerAccount] {
        var ids = Set<UUID>()
        var credentialAccounts = Set<String>()
        return accounts.compactMap { account in
            guard let baseURL = try? validatedBaseURL(account.baseURL.absoluteString),
                  !ids.contains(account.id), !credentialAccounts.contains(account.keychainAccount) else { return nil }
            ids.insert(account.id)
            credentialAccounts.insert(account.keychainAccount)
            var sanitized = account
            sanitized.baseURL = baseURL
            return sanitized
        }
    }

    func sharesCredentialBinding(with other: MediaServerAccount) -> Bool {
        keychainAccount == other.keychainAccount && userName == other.userName && WebDAVClient.sameOrigin(baseURL, other.baseURL)
    }

    /// Server item, user and source identifiers end up in URL paths; only plain
    /// identifier characters are accepted.
    static func isSafeIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 && value.unicodeScalars.allSatisfy {
            ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || $0 == "-" || $0 == "_"
        }
    }
}

/// One BaseItemDto as the browser needs it.
public struct MediaServerItem: Decodable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let type: String
    public let isFolder: Bool
    public let collectionType: String?
    public let runTimeTicks: Int64?
    public let playbackPositionTicks: Int64?
    public let played: Bool
    public let primaryImageTag: String?
    private let ownBackdropTag: String?
    private let parentBackdropTag: String?
    private let parentBackdropID: String?
    public let seriesName: String?
    public let seriesID: String?
    public let indexNumber: Int?
    public let parentIndexNumber: Int?
    public let productionYear: Int?
    /// Genre names, when the server was asked for them (`Fields=Genres`); empty otherwise.
    public let genres: [String]

    private enum CodingKeys: String, CodingKey {
        case id = "Id", name = "Name", type = "Type", isFolder = "IsFolder", collectionType = "CollectionType"
        case runTimeTicks = "RunTimeTicks", userData = "UserData", imageTags = "ImageTags", seriesName = "SeriesName", seriesID = "SeriesId"
        case indexNumber = "IndexNumber", parentIndexNumber = "ParentIndexNumber", productionYear = "ProductionYear"
        case genres = "Genres"
        case backdropTags = "BackdropImageTags", parentBackdropTags = "ParentBackdropImageTags", parentBackdropID = "ParentBackdropItemId"
    }
    private struct UserData: Decodable {
        let PlaybackPositionTicks: Int64?
        let Played: Bool?
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        type = (try? c.decodeIfPresent(String.self, forKey: .type)) ?? ""
        isFolder = (try? c.decodeIfPresent(Bool.self, forKey: .isFolder)) ?? false
        collectionType = try? c.decodeIfPresent(String.self, forKey: .collectionType)
        runTimeTicks = try? c.decodeIfPresent(Int64.self, forKey: .runTimeTicks)
        let user = try? c.decodeIfPresent(UserData.self, forKey: .userData)
        playbackPositionTicks = user?.PlaybackPositionTicks
        played = user?.Played ?? false
        primaryImageTag = (try? c.decodeIfPresent([String: String].self, forKey: .imageTags))?["Primary"]
        // The first tag identifies image index zero. Never send an unchecked tag or invent an item id.
        ownBackdropTag = (try? c.decode([String].self, forKey: .backdropTags))?.first
        parentBackdropTag = (try? c.decode([String].self, forKey: .parentBackdropTags))?.first
        parentBackdropID = try? c.decode(String.self, forKey: .parentBackdropID)
        seriesName = try? c.decodeIfPresent(String.self, forKey: .seriesName)
        let owner = try? c.decodeIfPresent(String.self, forKey: .seriesID)
        seriesID = type == "Episode" ? owner.flatMap { MediaServerAccount.isSafeIdentifier($0) ? $0 : nil } : nil
        indexNumber = try? c.decodeIfPresent(Int.self, forKey: .indexNumber)
        parentIndexNumber = try? c.decodeIfPresent(Int.self, forKey: .parentIndexNumber)
        productionYear = try? c.decodeIfPresent(Int.self, forKey: .productionYear)
        genres = (try? c.decodeIfPresent([String].self, forKey: .genres)) ?? []
    }

    public var backdropReference: (itemID: String, tag: String)? {
        if let tag = ownBackdropTag, MediaServerAccount.isSafeIdentifier(id), MediaServerAccount.isSafeIdentifier(tag) {
            return (id, tag)
        }
        guard type == "Episode" || type == "Season", let owner = parentBackdropID, let tag = parentBackdropTag,
              MediaServerAccount.isSafeIdentifier(owner), MediaServerAccount.isSafeIdentifier(tag) else { return nil }
        return (owner, tag)
    }

    public var isPlayable: Bool { !isFolder }
    public var resumeSeconds: Double? { playbackPositionTicks.flatMap { $0 > 0 ? Double($0) / 10_000_000 : nil } }
    public var runTimeSeconds: Double? { runTimeTicks.flatMap { $0 > 0 ? Double($0) / 10_000_000 : nil } }

    /// "剧名 S01E02 · 标题" for episodes, the plain name otherwise.
    public var displayTitle: String {
        guard type == "Episode", let series = seriesName, !series.isEmpty else { return name }
        let season = parentIndexNumber.map { String(format: "S%02d", $0) } ?? ""
        let episode = indexNumber.map { String(format: "E%02d", $0) } ?? ""
        let code = season + episode
        return code.isEmpty ? "\(series) · \(name)" : "\(series) \(code) · \(name)"
    }
}

public struct MediaServerItemsPage: Decodable, Sendable {
    public let items: [MediaServerItem]
    public let totalRecordCount: Int
    public let startIndex: Int

    private enum CodingKeys: String, CodingKey { case items = "Items", totalRecordCount = "TotalRecordCount", startIndex = "StartIndex" }

    public init(items: [MediaServerItem], totalRecordCount: Int, startIndex: Int) {
        self.items = items; self.totalRecordCount = totalRecordCount; self.startIndex = startIndex
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Items with identifiers that cannot be used in a URL are dropped rather than failing the page.
        let raw = (try? c.decode([FailableItem].self, forKey: .items)) ?? []
        items = raw.compactMap(\.item).filter { MediaServerAccount.isSafeIdentifier($0.id) }
        totalRecordCount = (try? c.decodeIfPresent(Int.self, forKey: .totalRecordCount)) ?? items.count
        startIndex = (try? c.decodeIfPresent(Int.self, forKey: .startIndex)) ?? 0
    }

    private struct FailableItem: Decodable {
        let item: MediaServerItem?
        init(from decoder: Decoder) throws { item = try? MediaServerItem(from: decoder) }
    }
}

/// What playback needs to know about an item; built from a browsed item.
public struct MediaServerItemRef: Hashable, Sendable {
    public let id: String
    public let title: String
    public let startSeconds: Double?
    public let seriesID: String?
    /// The item's genres, for picture-effect selection (an animation genre selects the anime chain).
    public let genres: [String]

    public init(id: String, title: String, startSeconds: Double? = nil, genres: [String] = []) {
        self.init(id: id, title: title, startSeconds: startSeconds, genres: genres, seriesID: nil)
    }
    public init(id: String, title: String, startSeconds: Double? = nil, genres: [String] = [], seriesID: String?) {
        self.seriesID = seriesID.flatMap { MediaServerAccount.isSafeIdentifier($0) ? $0 : nil }
        self.id = id; self.title = title; self.startSeconds = startSeconds; self.genres = genres
    }

    public init(_ item: MediaServerItem) {
        self.init(id: item.id, title: item.displayTitle, startSeconds: item.resumeSeconds, genres: item.genres, seriesID: item.seriesID)
    }
}

// MARK: - PlaybackInfo

struct MediaServerPlaybackInfo: Decodable {
    let playSessionID: String?
    let mediaSources: [MediaServerMediaSource]
    let errorCode: String?

    private enum CodingKeys: String, CodingKey { case playSessionID = "PlaySessionId", mediaSources = "MediaSources", errorCode = "ErrorCode" }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        playSessionID = try? c.decodeIfPresent(String.self, forKey: .playSessionID)
        mediaSources = (try? c.decodeIfPresent([MediaServerMediaSource].self, forKey: .mediaSources)) ?? []
        errorCode = try? c.decodeIfPresent(String.self, forKey: .errorCode)
    }
}

struct MediaServerMediaSource: Decodable {
    let id: String
    let container: String?
    let transport: String?
    let isRemote: Bool
    let path: String?
    let supportsDirectPlay: Bool
    let supportsDirectStream: Bool
    let transcodingURL: String?
    let mediaStreams: [MediaServerMediaStream]

    private enum CodingKeys: String, CodingKey {
        case id = "Id", container = "Container", transport = "Protocol", isRemote = "IsRemote", path = "Path"
        case supportsDirectPlay = "SupportsDirectPlay", supportsDirectStream = "SupportsDirectStream"
        case transcodingURL = "TranscodingUrl", mediaStreams = "MediaStreams"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        container = try? c.decodeIfPresent(String.self, forKey: .container)
        transport = try? c.decodeIfPresent(String.self, forKey: .transport)
        isRemote = (try? c.decodeIfPresent(Bool.self, forKey: .isRemote)) ?? false
        path = try? c.decodeIfPresent(String.self, forKey: .path)
        supportsDirectPlay = (try? c.decodeIfPresent(Bool.self, forKey: .supportsDirectPlay)) ?? false
        supportsDirectStream = (try? c.decodeIfPresent(Bool.self, forKey: .supportsDirectStream)) ?? false
        transcodingURL = try? c.decodeIfPresent(String.self, forKey: .transcodingURL)
        mediaStreams = (try? c.decodeIfPresent([MediaServerMediaStream].self, forKey: .mediaStreams)) ?? []
    }
}

struct MediaServerMediaStream: Decodable {
    let type: String
    let index: Int
    let codec: String?
    let language: String?
    let title: String?
    let isExternal: Bool
    let deliveryMethod: String?

    private enum CodingKeys: String, CodingKey {
        case type = "Type", index = "Index", codec = "Codec", language = "Language", title = "DisplayTitle"
        case isExternal = "IsExternal", deliveryMethod = "DeliveryMethod"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = (try? c.decodeIfPresent(String.self, forKey: .type)) ?? ""
        index = (try? c.decodeIfPresent(Int.self, forKey: .index)) ?? -1
        codec = try? c.decodeIfPresent(String.self, forKey: .codec)
        language = try? c.decodeIfPresent(String.self, forKey: .language)
        title = try? c.decodeIfPresent(String.self, forKey: .title)
        isExternal = (try? c.decodeIfPresent(Bool.self, forKey: .isExternal)) ?? false
        deliveryMethod = try? c.decodeIfPresent(String.self, forKey: .deliveryMethod)
    }
}

/// A text subtitle the server delivers as a separate file.
public struct MediaServerSubtitleStream: Hashable, Sendable {
    public let index: Int
    /// srt, ass, ssa or vtt.
    public let format: String
    public let language: String

    /// Text formats mpv loads from a file; image subtitles stay embedded in the stream.
    static func format(forCodec codec: String?) -> String? {
        switch codec?.lowercased() {
        case "srt", "subrip": return "srt"
        case "ass": return "ass"
        case "ssa": return "ssa"
        case "vtt", "webvtt": return "vtt"
        default: return nil
        }
    }
}

/// How one item will play. `headers` carries the access token for the media
/// request, so the descriptions below never include it or the stream URL.
public struct MediaServerPlaybackPlan: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public enum Method: String, Sendable { case directPlay = "DirectPlay", directStream = "DirectStream", transcode = "Transcode" }

    public let itemID: String
    public let mediaSourceID: String
    public let playSessionID: String?
    public let title: String
    public let streamURL: URL
    public let headers: [String: String]
    public let method: Method
    public let startSeconds: Double?
    public let subtitles: [MediaServerSubtitleStream]

    public var description: String { "MediaServerPlaybackPlan(\(method.rawValue), subtitles: \(subtitles.count))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["method": method.rawValue, "subtitles": subtitles.count]) }
}

// MARK: - Device profile

/// Asks the server for the original file: every common container and codec plays
/// directly, there is no bitrate or resolution cap, and text subtitles are
/// delivered as files instead of being burned in. A transcode profile is listed
/// only as the fallback for sources the server itself cannot stream.
public struct MediaServerDeviceProfile: Encodable, Sendable {
    struct DirectPlayProfile: Encodable, Sendable {
        let type: String
        let container: String?
        let videoCodec: String?
        private enum CodingKeys: String, CodingKey { case type = "Type", container = "Container", videoCodec = "VideoCodec" }
    }
    struct TranscodingProfile: Encodable, Sendable {
        let type: String, container: String, transport: String, videoCodec: String, audioCodec: String, context: String
        let maxAudioChannels: String
        private enum CodingKeys: String, CodingKey {
            case type = "Type", container = "Container", transport = "Protocol", videoCodec = "VideoCodec"
            case audioCodec = "AudioCodec", context = "Context", maxAudioChannels = "MaxAudioChannels"
        }
    }
    struct SubtitleProfile: Encodable, Sendable {
        let format: String, method: String
        private enum CodingKeys: String, CodingKey { case format = "Format", method = "Method" }
    }

    let name: String
    let maxStreamingBitrate: Int
    let maxStaticBitrate: Int
    let directPlayProfiles: [DirectPlayProfile]
    let transcodingProfiles: [TranscodingProfile]
    let containerProfiles: [String]
    let codecProfiles: [String]
    let subtitleProfiles: [SubtitleProfile]

    private enum CodingKeys: String, CodingKey {
        case name = "Name", maxStreamingBitrate = "MaxStreamingBitrate", maxStaticBitrate = "MaxStaticBitrate"
        case directPlayProfiles = "DirectPlayProfiles", transcodingProfiles = "TranscodingProfiles"
        case containerProfiles = "ContainerProfiles", codecProfiles = "CodecProfiles", subtitleProfiles = "SubtitleProfiles"
    }

    public static let maximumBitrate = 1_000_000_000

    public static let maxQuality: MediaServerDeviceProfile = {
        let videoContainers = "mkv,mp4,m4v,mov,ts,m2ts,mts,webm,avi,flv,ogg,wmv,asf"
        let videoCodecs = "h264,hevc,av1,vp9,vp8,mpeg2video,mpeg4,vc1,prores"
        let external = ["srt", "subrip", "ass", "ssa", "vtt"]
        let embedded = external + ["webvtt", "mov_text", "pgssub", "dvdsub", "dvbsub"]
        return MediaServerDeviceProfile(
            name: "Flayer", maxStreamingBitrate: maximumBitrate, maxStaticBitrate: maximumBitrate,
            directPlayProfiles: [.init(type: "Video", container: videoContainers, videoCodec: videoCodecs),
                                 .init(type: "Audio", container: nil, videoCodec: nil)],
            transcodingProfiles: [.init(type: "Video", container: "ts", transport: "hls", videoCodec: "hevc,h264",
                                        audioCodec: "aac,ac3,eac3,opus", context: "Streaming", maxAudioChannels: "8")],
            containerProfiles: [], codecProfiles: [],
            subtitleProfiles: embedded.map { .init(format: $0, method: "Embed") } + external.map { .init(format: $0, method: "External") })
    }()
}
