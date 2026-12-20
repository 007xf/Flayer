import Darwin
import Foundation

/// Scans consume passive directory listings and stable identities only. This seam
/// deliberately offers no playback resolution, authorization or helper-start method.
protocol CinemaRemoteListing: Sendable {
    func root(for source: CinemaSource) throws -> RemoteDriveFolder
    func listIfReady(_ folder: RemoteDriveFolder, source: CinemaSource) async throws -> [NetworkShareEntry]
    func stableURL(for entry: NetworkShareEntry, source: CinemaSource) throws -> URL
    var revision: UInt64 { get }
}

extension CinemaRemoteListing {
    var revision: UInt64 { 0 }
    func root(for source: CinemaSource) throws -> RemoteDriveFolder {
        if source.kind == .mountedShare {
            return RemoteDriveFolder(url: try CinemaPath.localRoot(source.path))
        }
        guard let url = URL(string: source.path), CinemaPath.remote(url, kind: source.kind) else {
            throw CinemaError.invalidSource
        }
        return RemoteDriveFolder(url: url, itemID: source.itemID)
    }
    func stableURL(for entry: NetworkShareEntry, source: CinemaSource) throws -> URL { entry.url }
}

typealias LiveCinemaRemoteListing = CinemaLiveRemoteListing

struct CinemaLiveRemoteListing: CinemaRemoteListing {
    let registry: RemoteDriveRegistry
    init(registry: RemoteDriveRegistry = .live) { self.registry = registry }
    var revision: UInt64 { registry.resolutionCacheRevision }

    private func provider(_ source: CinemaSource) throws -> any RemoteDriveProvider {
        guard let id = source.shareID, let provider = registry.provider(id: id),
              provider.availability == .ready,
              (id == "quarkfs") == (source.kind == .quarkFS) else {
            throw CinemaError.sourceUnavailable
        }
        return provider
    }

    func root(for source: CinemaSource) throws -> RemoteDriveFolder {
        if source.kind == .mountedShare {
            let root = try CinemaPath.localRoot(source.path)
            guard CinemaVolumeResolver.isMountedShare(root) else { throw CinemaError.sourceUnavailable }
            return RemoteDriveFolder(url: root)
        }
        let owner = try provider(source)
        let base = owner.rootFolder
        if source.path.isEmpty { return base }
        guard let url = URL(string: source.path), owner.owns(url),
              CinemaPath.contains(url, in: base.url, kind: source.kind) else { throw CinemaError.invalidSource }
        if source.kind == .googleDrive {
            guard url == base.url, source.itemID == nil else { throw CinemaError.invalidSource }
            return base
        }
        return RemoteDriveFolder(url: url, itemID: source.itemID)
    }

    func listIfReady(_ folder: RemoteDriveFolder, source: CinemaSource) async throws -> [NetworkShareEntry] {
        try Task.checkCancellation()
        if source.kind == .mountedShare {
            let root = try CinemaPath.localRoot(source.path)
            guard CinemaVolumeResolver.isMountedShare(root),
                  folder.url == root || CatalogDisk.relative(folder.url, to: root) != nil else {
                throw CinemaError.sourceUnavailable
            }
            // Reuse the application's cancellable SMB lane, with the same no-follow
            // reader as local scans rather than following Finder aliases/symlinks.
            return try await NetworkShareBrowser.list(folder.url, volumeKey: source.shareID ?? root.path) {
                try CinemaDirectory.read($0, limit: CinemaScanner.hardEntryLimit).rows
            }
        }
        let owner = try provider(source)
        guard owner.owns(folder.url), registry.driveID(of: folder.url) == owner.id else {
            throw CinemaError.sourceUnavailable
        }
        guard let rows = await owner.listIfReady(folder) else {
            try Task.checkCancellation()
            throw CinemaError.incompleteScan
        }
        return rows
    }

    func stableURL(for entry: NetworkShareEntry, source: CinemaSource) throws -> URL {
        if source.kind == .mountedShare { return entry.url }
        let owner = try provider(source)
        guard owner.owns(entry.url) else { throw CinemaError.unsafePath }
        let stable = owner.stableSource(for: entry)
        guard stable.driveID == owner.id, owner.owns(stable.url), registry.driveID(of: stable.url) == owner.id else {
            throw CinemaError.unsafePath
        }
        return stable.url
    }
}

/// An actor method that simply awaits listIfReady would be re-entrant. Hold a
/// cancellable FIFO lease across the whole traversal, even across scanner instances.
private actor CinemaQuarkLane {
    static let shared = CinemaQuarkLane()
    private var busy = false
    private var waiting: [(UUID, CheckedContinuation<Bool, Never>)] = []

    func enter() async throws {
        try Task.checkCancellation()
        guard busy else { busy = true; return }
        let id = UUID()
        let acquired: Bool = await withTaskCancellationHandler {
            await withCheckedContinuation { waiting.append((id, $0)) }
        } onCancel: { Task { await self.cancel(id) } }
        guard acquired else { throw CancellationError() }
        if Task.isCancelled { leave(); throw CancellationError() }
    }
    private func cancel(_ id: UUID) {
        if let index = waiting.firstIndex(where: { $0.0 == id }) {
            waiting.remove(at: index).1.resume(returning: false)
        }
    }
    func leave() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().1.resume(returning: true) }
    }
}

/// Catalogue-specific bounds include non-video and hidden children. An incomplete
/// directory must fail the scan, never silently shrink a previous good snapshot.
private enum CinemaDirectory {
    struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        init(_ fd: Int32) throws {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw CinemaError.incompleteScan }
            device = info.st_dev
            inode = info.st_ino
        }
        init(_ folder: URL) throws {
            guard let parts = CatalogDisk.components(folder), !parts.isEmpty,
                  let fd = CatalogDisk.openDirectory(parts) else { throw CinemaError.sourceUnavailable }
            defer { close(fd) }
            try self.init(fd)
        }
    }

    static func read(_ folder: URL, limit: Int, root: Identity? = nil) throws -> (rows: [NetworkShareEntry], visited: Int) {
        try Task.checkCancellation()
        guard let parts = CatalogDisk.components(folder), !parts.isEmpty,
              let fd = CatalogDisk.openDirectory(parts) else { throw CinemaError.incompleteScan }
        guard let directory = fdopendir(fd) else { close(fd); throw CinemaError.incompleteScan }
        defer { closedir(directory) }
        let identity = try Identity(fd)
        if let root, identity.device != root.device { throw CinemaError.incompleteScan }
        var result: [NetworkShareEntry] = [], count = 0
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let raw = readdir(directory) else {
                guard errno == 0 else { throw CinemaError.incompleteScan }
                break
            }
            let length = Int(raw.pointee.d_namlen)
            guard let name = withUnsafeBytes(of: &raw.pointee.d_name, { String(bytes: $0.prefix(length), encoding: .utf8) })
            else { throw CinemaError.incompleteScan }
            if name == "." || name == ".." { continue }
            count += 1
            guard count <= limit else { throw CinemaError.scanLimitExceeded }
            if NetworkShareBrowser.isIgnored(name: name) { continue }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw CinemaError.incompleteScan }
            let type = info.st_mode & S_IFMT
            guard info.st_dev == identity.device, type == S_IFDIR || type == S_IFREG else { continue }
            let url = folder.appendingPathComponent(name, isDirectory: type == S_IFDIR)
            if type == S_IFDIR {
                guard CatalogDisk.mayDescend(name) else { continue }
            } else if !CatalogDisk.isVideo(url) { continue }
            result.append(NetworkShareEntry(url: url, name: name, kind: type == S_IFDIR ? .folder : .media,
                                            size: nil, modified: nil))
        }
        guard try Identity(folder) == identity else { throw CinemaError.incompleteScan }
        return (result, count)
    }
}

/// Use NFOReader's existing identity precedence and descriptor-confined bytes.
/// Genre tags are not part of NFOMetadata, so extract only direct children of
/// recognized roots. Never pass an unchecked declaration to a second XML parser.
private final class CinemaGenreReader: NSObject, XMLParserDelegate {
    private var depth = 0
    private var nodes = 0
    private var field: String?
    private var genres: [CinemaGenre] = []
    private var root = ""

    static func read(_ data: Data) -> (String, [CinemaGenre]) {
        guard !data.isEmpty, data.count <= NFOReader.maximumBytes,
              var text = String(data: data, encoding: .utf8), !text.utf8.contains(0),
              text.range(of: "<!DOCTYPE", options: .caseInsensitive) == nil,
              text.range(of: "<!ENTITY", options: .caseInsensitive) == nil else { return ("", []) }
        if text.first == "\u{FEFF}" { text.removeFirst() }
        if text.hasPrefix("<?xml") {
            guard let end = text.range(of: "?>"), text[..<end.upperBound].utf8.count <= 512 else { return ("", []) }
            text.removeSubrange(..<end.upperBound)
        }
        let parser = XMLParser(data: Data(text.utf8))
        let delegate = CinemaGenreReader()
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = delegate
        guard parser.parse() else { return ("", []) }
        return (delegate.root, delegate.genres)
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        depth += 1
        nodes += 1
        guard depth <= 32, nodes <= 4000 else { parser.abortParsing(); return }
        if depth == 1 {
            root = elementName.lowercased()
            if !["movie", "tvshow", "episodedetails"].contains(root) { parser.abortParsing() }
        }
        field = depth == 2 && elementName.lowercased() == "genre" && genres.count < 32 ? "" : nil
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if field != nil { field?.append(contentsOf: string.prefix(128)) }
        if (field?.utf8.count ?? 0) > 256 { field = nil }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard field != nil, CDATABlock.count <= 256, let value = String(data: CDATABlock, encoding: .utf8) else { return }
        self.parser(parser, foundCharacters: value)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if depth == 2, let name = CinemaMetadata.text(field, limit: 64) { genres.append(CinemaGenre(name)) }
        field = nil
        depth -= 1
    }
}

private final class CinemaSidecars {
    private struct NFO {
        let metadata: NFOMetadata?
        let root: String
        let genres: [CinemaGenre]
    }
    private let files: CatalogDisk.Sidecars?
    private var cache: [URL: NFO] = [:]

    init(root: URL) { files = CatalogDisk.Sidecars(root: root) }

    private func load(_ url: URL) -> NFO? {
        if let previous = cache[url] { return previous }
        guard !Task.isCancelled else { return nil }
        let value: NFO
        if let data = files?.read(url, limit: NFOReader.maximumBytes) {
            let (root, genres) = CinemaGenreReader.read(data)
            value = NFO(metadata: NFOReader.parse(data: data), root: root, genres: genres)
        } else { value = NFO(metadata: nil, root: "", genres: []) }
        // Cache only shared show/movie sidecars, not every filename in a large directory.
        if url.lastPathComponent == "tvshow.nfo" || url.lastPathComponent == "movie.nfo" { cache[url] = value }
        return value
    }

    func entry(source: CinemaSource, url: URL, relativePath: String) throws -> CinemaEntry {
        let name = MediaTitleParser.parse(url: url)
        let series = name.kind == .episode || name.kind == .special || name.kind == .seriesFolder
        var own: NFO?, show: NFO?
        let parsed = NFOReader.apply(to: name, videoURL: url) { candidate in
            guard let info = load(candidate) else { return nil }
            if candidate.lastPathComponent == "tvshow.nfo" {
                if show == nil && info.root == "tvshow" { show = info }
            } else if own == nil, !info.root.isEmpty, candidate.lastPathComponent != "movie.nfo" || !series {
                own = info
            }
            return info.metadata
        }
        try Task.checkCancellation()
        var item = try CinemaEntry.file(source: source, url: url, relativePath: relativePath, parsed: parsed)
        if series || own?.root == "episodedetails" {
            item.genres = show?.genres.isEmpty == false ? (show?.genres ?? []) : (own?.genres ?? [])
            if show != nil || own?.root == "episodedetails" { item.isFilm = false }
        } else if let own {
            item.genres = own.genres
            if own.root == "movie" { item.isFilm = true }
        }
        return item
    }
}

/// Completed listings and accepted (unique) videos; never contains a path, title or drive identity.
struct CinemaScanProgress: Equatable, Sendable {
    var foldersScanned: Int = 0
    var videosFound: Int = 0
}

struct CinemaScanner: Sendable {
    typealias ProgressHandler = @Sendable (CinemaScanProgress) async -> Void

    /// Owned by a single traversal. There is no task fan-out or unbounded queue of UI updates.
    private struct Reporter {
        let publish: ProgressHandler
        private var folders = 0
        private var lastFolders = 0
        private var lastTime = ContinuousClock.now

        init(_ publish: @escaping ProgressHandler) { self.publish = publish }

        mutating func finishedFolder(videos: Int, final: Bool) async {
            folders += 1
            let now = ContinuousClock.now
            guard folders == 1 || final || folders - lastFolders >= 10
                    || lastTime.duration(to: now) >= .milliseconds(250) else { return }
            lastTime = now
            lastFolders = folders
            await publish(CinemaScanProgress(foldersScanned: folders, videosFound: videos))
        }
    }

    static let hardEntryLimit = 50_000
    private let volumeResolver: CinemaVolumeResolver
    private let remoteListing: any CinemaRemoteListing
    private let maxDepth: Int
    private let maxEntries: Int

    init(volumeResolver: CinemaVolumeResolver = .init(), remoteListing: any CinemaRemoteListing = CinemaLiveRemoteListing(),
         maxDepth: Int = 24, maxEntries: Int = 10_000) {
        self.volumeResolver = volumeResolver
        self.remoteListing = remoteListing
        self.maxDepth = min(64, max(0, maxDepth))
        self.maxEntries = min(Self.hardEntryLimit, max(0, maxEntries))
    }

    func scan(_ source: CinemaSource, onProgress: ProgressHandler? = nil) async throws -> [CinemaEntry] {
        try Task.checkCancellation()
        try CinemaPath.validate(source)
        if source.kind == .localFolder || source.kind == .removableVolume {
            return try await scanDisk(source, onProgress: onProgress)
        }
        if source.kind != .quarkFS && source.shareID != "quarkfs" {
            return try await scanRemote(source, onProgress: onProgress)
        }
        let lane = CinemaQuarkLane.shared
        try await lane.enter()
        do {
            let entries = try await scanRemote(source, onProgress: onProgress)
            await lane.leave()
            return entries
        } catch {
            await lane.leave()
            throw error
        }
    }

    private func scanDisk(_ source: CinemaSource, onProgress: ProgressHandler?) async throws -> [CinemaEntry] {
        var reporter = onProgress.map(Reporter.init)
        let root = try volumeResolver.resolve(source)
        let identity = try CinemaDirectory.Identity(root)
        var folders = [(root, 0)], result: [CinemaEntry] = [], remaining = maxEntries
        while let (folder, depth) = folders.popLast() {
            let page = try CinemaDirectory.read(folder, limit: remaining, root: identity)
            remaining -= page.visited
            // One short-lived descriptor cache per folder; never open the media payload.
            lazy var sidecars = CinemaSidecars(root: root)
            for row in page.rows {
                try Task.checkCancellation()
                if row.kind == .folder {
                    guard depth < maxDepth else { throw CinemaError.scanLimitExceeded }
                    folders.append((row.url, depth + 1))
                    continue
                }
                guard let parts = CatalogDisk.relative(row.url, to: root) else { throw CinemaError.unsafePath }
                result.append(try sidecars.entry(source: source, url: row.url, relativePath: parts.joined(separator: "/")))
            }
            await reporter?.finishedFolder(videos: result.count, final: folders.isEmpty)
        }
        try Task.checkCancellation()
        guard try volumeResolver.resolve(source) == root, try CinemaDirectory.Identity(root) == identity else {
            throw CinemaError.incompleteScan
        }
        return result.sorted { $0.id < $1.id }
    }

    private func scanRemote(_ source: CinemaSource, onProgress: ProgressHandler?) async throws -> [CinemaEntry] {
        var reporter = onProgress.map(Reporter.init)
        try Task.checkCancellation()
        let revision = remoteListing.revision
        let root = try remoteListing.root(for: source)
        let mounted = source.kind == .mountedShare
        if mounted {
            guard root.url == (try CinemaPath.localRoot(source.path)) else { throw CinemaError.unsafePath }
        } else {
            guard CinemaPath.remote(root.url, kind: source.kind) else { throw CinemaError.unsafePath }
        }
        var folders: [(RemoteDriveFolder, [String])] = [(root, [])]
        var seen = Set([root.url]), ids = Set<String>()
        var result: [CinemaEntry] = [], remaining = maxEntries
        while let (folder, path) = folders.popLast() {
            try Task.checkCancellation()
            guard revision == remoteListing.revision else { throw CinemaError.staleSource }
            let rows = try await remoteListing.listIfReady(folder, source: source)
            try Task.checkCancellation()
            guard rows.count <= remaining else { throw CinemaError.scanLimitExceeded }
            remaining -= rows.count
            for row in rows {
                try Task.checkCancellation()
                if row.kind == .subtitle || NetworkShareBrowser.isIgnored(name: row.name) { continue }
                // drive.file is a picked-item list, never an account-wide folder walk.
                if source.kind == .googleDrive && row.kind == .folder { continue }
                guard !row.name.contains("/"), CinemaPath.relative(row.name) else { throw CinemaError.unsafePath }
                if mounted {
                    guard CatalogDisk.relative(row.url, to: folder.url)?.count == 1 else { throw CinemaError.unsafePath }
                } else {
                    guard CinemaPath.contains(row.url, in: root.url, kind: source.kind) else { throw CinemaError.unsafePath }
                }
                if row.kind == .folder {
                    guard CatalogDisk.mayDescend(row.name), seen.insert(row.url).inserted else { continue }
                    guard path.count < maxDepth else { throw CinemaError.scanLimitExceeded }
                    folders.append((RemoteDriveFolder(url: row.url, itemID: row.itemID), path + [row.name]))
                    continue
                }
                guard CatalogDisk.isVideo(URL(fileURLWithPath: row.name, isDirectory: false)) else { continue }
                let stable = try remoteListing.stableURL(for: row, source: source)
                if mounted {
                    guard stable == row.url else { throw CinemaError.unsafePath }
                } else {
                    guard CinemaPath.contains(stable, in: root.url, kind: source.kind) else { throw CinemaError.unsafePath }
                }
                let relativePath = (path + [row.name]).joined(separator: "/")
                let entry = try CinemaEntry.file(source: source, url: stable, relativePath: relativePath,
                                                parsed: MediaTitleParser.parse(path: relativePath))
                if ids.insert(entry.id).inserted { result.append(entry) }
            }
            await reporter?.finishedFolder(videos: result.count, final: folders.isEmpty)
        }
        try Task.checkCancellation()
        guard revision == remoteListing.revision, try remoteListing.root(for: source) == root else {
            throw CinemaError.staleSource
        }
        return result.sorted { $0.id < $1.id }
    }
}

extension CinemaEntry {
    static func localFile(_ url: URL, source: CinemaSource,
                          volumeResolver: CinemaVolumeResolver = .init()) throws -> Self {
        guard !source.kind.isRemote else { throw CinemaError.invalidSource }
        let root = try volumeResolver.resolve(source)
        guard let path = CatalogDisk.relative(url, to: root), CatalogDisk.isVideo(url),
              CatalogDisk.isRegular(url, root: root) else { throw CinemaError.unsafePath }
        return try CinemaSidecars(root: root).entry(source: source, url: url, relativePath: path.joined(separator: "/"))
    }

    static func remoteFile(_ url: URL, source: CinemaSource, name: String) throws -> Self {
        try CinemaPath.validate(source)
        guard source.kind.isRemote, !name.contains("/"), CinemaPath.relative(name),
              CatalogDisk.isVideo(URL(fileURLWithPath: name, isDirectory: false)),
              CinemaPath.remote(url, kind: source.kind) else { throw CinemaError.unsafePath }
        if !source.path.isEmpty {
            guard let root = URL(string: source.path), CinemaPath.contains(url, in: root, kind: source.kind) else {
                throw CinemaError.unsafePath
            }
        }
        return try file(source: source, url: url, relativePath: name, parsed: MediaTitleParser.parse(name: name))
    }

    fileprivate static func file(source: CinemaSource, url: URL, relativePath: String,
                                 parsed: ParsedMediaTitle) throws -> Self {
        guard CinemaPath.relative(relativePath) else { throw CinemaError.unsafePath }
        let id: String
        switch source.kind {
        case .removableVolume:
            id = CinemaMetadata.key("usb-file", source.volumeUUID?.lowercased() ?? "", source.path, relativePath)
        case .localFolder, .mountedShare:
            id = CinemaMetadata.key(source.id, relativePath)
        default:
            let stable = CloudDriveAddress.resourceRoot(for: url.absoluteString) ?? url.absoluteString
            id = CinemaMetadata.key(source.id, stable)
        }
        let film: Bool?
        if parsed.kind == .movie || parsed.isSeriesMovie { film = true }
        else if parsed.kindGuess == .series || parsed.kindGuess == .anime || parsed.episode != nil { film = false }
        else { film = nil }
        let fallback = ((relativePath as NSString).lastPathComponent as NSString).deletingPathExtension
        return Self(id: id, sourceID: source.id, relativePath: relativePath,
                    title: parsed.title.isEmpty ? fallback : parsed.title, year: parsed.year,
                    season: parsed.season, episode: parsed.episode, isFilm: film,
                    category: parsed.kindGuess == .anime ? .anime : nil,
                    providerID: CinemaMetadata.providerID(parsed.providerIDs, isFilm: film),
                    identityKey: parsed.titleKey.isEmpty ? nil : parsed.titleKey, stableURL: url)
    }
}
