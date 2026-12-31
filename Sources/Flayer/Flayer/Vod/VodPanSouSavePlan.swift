import Foundation

/// A saved video and where the WebDAV server of QuarkFS serves it.
struct VodPanSouSavedVideo: Equatable, Sendable, VodPanSouRedacted {
    /// Below the folder the share was saved in, for example `第一季/01.mkv`.
    let relativePath: String
    let sizeBytes: Int64
    let path: String
}

/// What the listing of its folder says about a saved video.
enum VodPanSouListedVideo: Equatable {
    case ready(NetworkShareEntry)
    /// Listed, with another size than the one saved: the server still holds an earlier file.
    case notReady
    case missing
}

/// How saved files are found on the WebDAV server. No reading and no waiting here.
enum VodPanSouSavePlan {
    /// The drive of QuarkFS in the list of drives.
    static let driveID = "quarkfs"

    /// Whether an open file comes from the server at `base`, also when the user added that server by hand as a drive of its own.
    static func isServed(_ url: URL, driveID: String?, base: URL?) -> Bool {
        if driveID == Self.driveID { return true }
        guard let base, let host = url.host?.lowercased(), ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) else { return false }
        return WebDAVClient.effectivePort(url) == WebDAVClient.effectivePort(base)
    }

    /// The address of a path of the drive below `base`, which ends with a slash. Each segment is encoded by itself (RFC 3986 `pchar`).
    static func address(_ path: String, base: URL) -> URL? {
        guard VodPanSouDestination.validPath(path) else { return nil }
        let segments = path.utf8.dropFirst().split(separator: 47).map { $0.map(encoded).joined() }
        return URL(string: base.absoluteString + segments.joined(separator: "/"))
    }
    private static func encoded(_ byte: UInt8) -> String {
        switch byte {
        case 65...90, 97...122, 48...57: String(UnicodeScalar(byte))
        default: "-._~!$&'()*+,;=:@".utf8.contains(byte) ? String(UnicodeScalar(byte)) : String(format: "%%%02X", byte)
        }
    }

    /// The folder that holds the file at `path`, with the slash at its end.
    static func folder(of path: String, base: URL) -> URL? {
        guard let slash = path.utf8.lastIndex(of: 47) else { return nil }
        let parent = String(decoding: path.utf8[..<slash], as: UTF8.self)
        guard !parent.isEmpty else { return base }
        return address(parent, base: base).flatMap { URL(string: $0.absoluteString + "/") }
    }

    /// The videos of a save in the order of the drive browser. QuarkFS sorts its list by bytes, which puts 10 before 2.
    static func videos(_ saved: VodPanSouSavedShare, in folder: VodPanSouDestination) -> [VodPanSouSavedVideo] {
        let prefix = folder.pathPrefix.utf8.count
        return saved.items.filter(\.isVideo).map {
            VodPanSouSavedVideo(relativePath: String(decoding: $0.path.utf8.dropFirst(prefix), as: UTF8.self), sizeBytes: $0.sizeBytes, path: $0.path)
        }.filter { video in
            let parts = segments(video.relativePath)
            return !parts.contains(where: NetworkShareBrowser.isIgnored(name:)) && parts.last.map(isPlayable) == true
        }.sorted { comesBefore(segments($0.relativePath), segments($1.relativePath)) }
    }
    private static func segments(_ path: String) -> [String] { path.utf8.split(separator: 47).map { String(decoding: $0, as: UTF8.self) } }
    private static func isPlayable(_ name: String) -> Bool {
        let file = URL(fileURLWithPath: "/" + name)
        return NetworkShareBrowser.kind(of: file, isFolder: false) == .media && !PlaylistStore.isPlaylistFile(file)
    }
    private static func comesBefore(_ a: [String], _ b: [String]) -> Bool {
        for (x, y) in zip(a, b) {
            switch x.localizedStandardCompare(y) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame: continue
            }
        }
        return a.count < b.count
    }

    /// Finds a video in the listing of its folder. The server may spell a character another way, so equal text is enough;
    /// two files that differ in the spelling alone are told apart by their addresses.
    static func find(_ video: VodPanSouSavedVideo, in listing: [NetworkShareEntry], base: URL) -> VodPanSouListedVideo {
        guard let address = address(video.path, base: base) else { return .missing }
        let wanted = WebDAVClient.pathComponents(address)
        var found = listing.filter { $0.kind == .media && WebDAVClient.pathComponents($0.url) == wanted }
        if found.count > 1 { found = found.filter { $0.url.absoluteString == address.absoluteString } }
        guard found.count == 1, let entry = found.first else { return .missing }
        // An empty answer for a file with content is a copy of an earlier one.
        if video.sizeBytes > 0, let size = entry.size, size != video.sizeBytes { return .notReady }
        return .ready(entry)
    }

    /// What the playlist gets for a video whose folder was not listed.
    static func entry(for video: VodPanSouSavedVideo, base: URL) -> NetworkShareEntry? {
        address(video.path, base: base).map {
            NetworkShareEntry(url: $0, name: segments(video.path).last ?? "", kind: .media, size: video.sizeBytes, modified: nil)
        }
    }
}
