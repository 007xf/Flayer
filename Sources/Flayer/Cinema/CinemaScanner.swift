import Darwin
import Foundation
import os

/// Scans consume passive directory listings and stable identities only. This seam
/// deliberately offers no playback resolution, authorization or helper-start method.
protocol CinemaRemoteListing: Sendable {
    func root(for source: CinemaSource) throws -> RemoteDriveFolder
    /// Closing check: compares the configured root without requiring live readiness after an early stop.
    func configuredRoot(for source: CinemaSource) throws -> RemoteDriveFolder
    /// Whether the underlying drive/share is still ready right now.
    func isReady(for source: CinemaSource) -> Bool
    func readings(for sources: [CinemaSource], mounts: [URL]) -> CinemaDriveReadings
    func listForScan(_ folder: RemoteDriveFolder, source: CinemaSource, options: RemoteDriveScanOptions) async throws -> RemoteDriveScanListing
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
    func configuredRoot(for source: CinemaSource) throws -> RemoteDriveFolder { try root(for: source) }
    func isReady(for source: CinemaSource) -> Bool { true }
    func readings(for sources: [CinemaSource], mounts: [URL]) -> CinemaDriveReadings {
        var result = CinemaDriveReadings()
        for source in sources where source.kind.isRemote || source.kind == .mountedShare {
            result.sources[source.id] = .init(state: isReady(for: source) ? .usable : .unavailable,
                stamp: .init(registration: source.registrationID, revision: revision, generation: nil))
        }
        return result
    }
    func stableURL(for entry: NetworkShareEntry, source: CinemaSource) throws -> URL { entry.url }
}

typealias LiveCinemaRemoteListing = CinemaLiveRemoteListing

struct CinemaLiveRemoteListing: CinemaRemoteListing {
    let registry: RemoteDriveRegistry
    let mountedShares: @Sendable () -> [URL]
    init(registry: RemoteDriveRegistry = .live,
         mountedShares: @escaping @Sendable () -> [URL] = { NetworkShareBrowser.mountedNetworkVolumes() }) {
        self.registry = registry
        self.mountedShares = mountedShares
    }
    var revision: UInt64 { registry.resolutionCacheRevision }

    func registeredProvider(_ source: CinemaSource) throws -> any RemoteDriveProvider {
        guard let id = source.shareID, let provider = registry.provider(id: id),
              (id == "quarkfs") == (source.kind == .quarkFS) else {
            throw CinemaError.sourceUnavailable
        }
        return provider
    }

    private func checkReady(_ provider: any RemoteDriveProvider, source: CinemaSource) throws {
        if let dav = provider as? WebDAVDriveProvider, let notReady = dav.passiveScanNotReadyReason {
            throw CinemaScanListingError(reason: CinemaScanReason(notReady))
        }
        switch provider.availability {
        case .ready:
            return
        case .needsAttention:
            throw CinemaScanListingError(reason: .signInNeeded)
        case .hidden:
            if source.kind == .quarkFS {
                throw CinemaScanListingError(reason: .notRunning)
            }
            throw CinemaError.sourceUnavailable
        }
    }

    func resolvedFolder(for source: CinemaSource, owner: any RemoteDriveProvider,
                                requireOwnership: Bool) throws -> RemoteDriveFolder {
        let base = owner.rootFolder
        if source.path.isEmpty { return base }
        guard let url = URL(string: source.path),
              CinemaPath.contains(url, in: base.url, kind: source.kind) else {
            throw CinemaError.invalidSource
        }
        if requireOwnership {
            guard owner.owns(url) else { throw CinemaError.invalidSource }
        }
        if source.kind == .googleDrive {
            guard url == base.url, source.itemID == nil else { throw CinemaError.invalidSource }
            return base
        }
        return RemoteDriveFolder(url: url, itemID: source.itemID)
    }

    func root(for source: CinemaSource) throws -> RemoteDriveFolder {
        if source.kind == .mountedShare {
            let root = try CinemaPath.localRoot(source.path)
            guard CinemaVolumeResolver.isMountedShare(root, among: mountedShares()) else { throw CinemaError.sourceUnavailable }
            return RemoteDriveFolder(url: root)
        }
        let owner = try registeredProvider(source)
        try checkReady(owner, source: source)
        return try resolvedFolder(for: source, owner: owner, requireOwnership: true)
    }

    func configuredRoot(for source: CinemaSource) throws -> RemoteDriveFolder {
        if source.kind == .mountedShare {
            let root = try CinemaPath.localRoot(source.path)
            guard CinemaVolumeResolver.isMountedShare(root, among: mountedShares()) else { throw CinemaError.sourceUnavailable }
            return RemoteDriveFolder(url: root)
        }
        let owner = try registeredProvider(source)
        return try resolvedFolder(for: source, owner: owner, requireOwnership: false)
    }

    func isReady(for source: CinemaSource) -> Bool {
        readings(for: [source], mounts: source.kind == .mountedShare ? mountedShares() : [])
            .sources[source.id]?.state == .usable
    }

    func listForScan(_ folder: RemoteDriveFolder, source: CinemaSource,
                     options: RemoteDriveScanOptions) async throws -> RemoteDriveScanListing {
        try Task.checkCancellation()
        if source.kind == .mountedShare {
            let root = try CinemaPath.localRoot(source.path)
            guard CinemaVolumeResolver.isMountedShare(root, among: mountedShares()),
                  folder.url == root || CatalogDisk.relative(folder.url, to: root) != nil else {
                throw CinemaError.sourceUnavailable
            }
            let skipped = OSAllocatedUnfairLock(initialState: 0)
            // Reuse the application's cancellable SMB lane, with the same no-follow
            // reader as local scans rather than following Finder aliases/symlinks.
            let rows = try await NetworkShareBrowser.list(folder.url, volumeKey: source.shareID ?? root.path) {
                let page = try CinemaDirectory.read($0, limit: CinemaScanner.hardEntryLimit)
                skipped.withLock { $0 = page.skippedInvalidUTF8 }
                return page.rows
            }
            return RemoteDriveScanListing(entries: rows, skippedRows: skipped.withLock { $0 })
        }
        let owner = try registeredProvider(source)
        try checkReady(owner, source: source)
        guard owner.owns(folder.url), registry.driveID(of: folder.url) == owner.id else {
            throw CinemaError.sourceUnavailable
        }
        do {
            return try await owner.listForScan(folder, options: options)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as RemoteDriveScanError {
            throw CinemaScanListingError(error)
        }
    }

    func stableURL(for entry: NetworkShareEntry, source: CinemaSource) throws -> URL {
        if source.kind == .mountedShare { return entry.url }
        let owner = try registeredProvider(source)
        guard owner.owns(entry.url) else { throw CinemaError.unsafePath }
        let stable = owner.stableSource(for: entry)
        guard stable.driveID == owner.id, owner.owns(stable.url), registry.driveID(of: stable.url) == owner.id else {
            throw CinemaError.unsafePath
        }
        return stable.url
    }
}

/// An actor method that simply awaits listForScan would be re-entrant. Hold a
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

/// Catalogue-specific bounds include non-video and hidden children. A folder that
/// cannot be read cleanly throws a typed `CinemaScanListingError` (preserving errno)
/// so the caller can mark that folder missed without silently dropping known entries.
enum CinemaDirectory {
    struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        init(_ fd: Int32) throws {
            var info = stat()
            guard fstat(fd, &info) == 0 else {
                let err = errno
                throw CinemaScanListingError(reason: CinemaScanReason.forErrno(err), posixErrno: err)
            }
            device = info.st_dev
            inode = info.st_ino
        }
        init(_ folder: URL, isRoot: Bool = false) throws {
            guard let parts = CatalogDisk.components(folder), !parts.isEmpty else { throw CinemaError.unsafePath }
            switch CinemaDirectory.openDirectory(parts) {
            case .opened(let fd):
                defer { close(fd) }
                try self.init(fd)
            case .failed(let err):
                if isRoot && (err == ENOENT || err == ENOTDIR) {
                    throw CinemaError.sourceUnavailable
                }
                throw CinemaScanListingError(reason: CinemaScanReason.forErrno(err), posixErrno: err)
            }
        }
    }

    private enum OpenOutcome {
        case opened(Int32)
        case failed(Int32)
    }

    private static func openDirectory(_ parts: [String]) -> OpenOutcome {
        var parent = Darwin.open("/", CatalogDisk.directoryFlags)
        guard parent >= 0 else { return .failed(errno) }
        for name in parts {
            let child = openat(parent, name, CatalogDisk.directoryFlags)
            let err = child < 0 ? errno : 0
            close(parent)
            guard child >= 0 else { return .failed(err) }
            parent = child
        }
        return .opened(parent)
    }

    /// Decodes a raw `d_name` byte slice as UTF-8, returning nil for invalid byte sequences
    /// so non-UTF-8 directory entries are skipped individually without failing the folder.
    static func decodeEntryName(_ bytes: UnsafeRawBufferPointer) -> String? {
        String(bytes: bytes, encoding: .utf8)
    }

    enum DirectoryName { case dot, invalidUTF8, child(String) }

    /// Budget the raw dirent, including an undecodable one; only the two structural dot entries are free.
    static func budgetedName(_ bytes: UnsafeRawBufferPointer, visited: inout Int, limit: Int) throws -> DirectoryName {
        if bytes.count == 1 && bytes[0] == 46 || bytes.count == 2 && bytes[0] == 46 && bytes[1] == 46 { return .dot }
        visited += 1
        guard visited <= limit else { throw CinemaError.scanLimitExceeded }
        return decodeEntryName(bytes).map(DirectoryName.child) ?? .invalidUTF8
    }

    static func read(_ folder: URL, limit: Int, root: Identity? = nil,
                     afterReaddir: (@Sendable (URL, String) -> Void)? = nil) throws
        -> (rows: [NetworkShareEntry], visited: Int, skippedInvalidUTF8: Int) {
        try Task.checkCancellation()
        guard let parts = CatalogDisk.components(folder), !parts.isEmpty else { throw CinemaError.unsafePath }
        let fd: Int32
        switch openDirectory(parts) {
        case .opened(let opened): fd = opened
        case .failed(let err):
            throw CinemaScanListingError(reason: CinemaScanReason.forErrno(err), posixErrno: err)
        }
        guard let directory = fdopendir(fd) else {
            let err = errno
            close(fd)
            throw CinemaScanListingError(reason: CinemaScanReason.forErrno(err), posixErrno: err)
        }
        defer { closedir(directory) }
        let identity = try Identity(fd)
        if let root, identity.device != root.device {
            throw CinemaScanListingError(reason: .vanished)
        }
        var result: [NetworkShareEntry] = [], count = 0, skippedInvalidUTF8 = 0
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let raw = readdir(directory) else {
                let err = errno
                guard err == 0 else {
                    throw CinemaScanListingError(reason: CinemaScanReason.forErrno(err), posixErrno: err)
                }
                break
            }
            let length = Int(raw.pointee.d_namlen)
            let entryName = try withUnsafeBytes(of: &raw.pointee.d_name) {
                try budgetedName(UnsafeRawBufferPointer(rebasing: $0.prefix(length)), visited: &count, limit: limit)
            }
            let name: String
            switch entryName {
            case .dot: continue
            case .invalidUTF8: skippedInvalidUTF8 += 1; continue
            case .child(let value): name = value
            }
            if NetworkShareBrowser.isIgnored(name: name) { continue }
            afterReaddir?(folder, name)
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                let err = errno
                throw CinemaScanListingError(reason: CinemaScanReason.forErrno(err), posixErrno: err)
            }
            let type = info.st_mode & S_IFMT
            guard info.st_dev == identity.device, type == S_IFDIR || type == S_IFREG else { continue }
            let url = folder.appendingPathComponent(name, isDirectory: type == S_IFDIR)
            if type == S_IFDIR {
                guard CatalogDisk.mayDescend(name) else { continue }
            } else if !CatalogDisk.isVideo(url) { continue }
            result.append(NetworkShareEntry(url: url, name: name, kind: type == S_IFDIR ? .folder : .media,
                                            size: nil, modified: nil))
        }
        guard try Identity(folder, isRoot: false) == identity else {
            throw CinemaScanListingError(reason: .vanished)
        }
        return (result, count, skippedInvalidUTF8)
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

private enum CinemaScanLogOutcome: String, Sendable {
    case complete, partial, failed, cancelled
}

private struct CinemaScanDurationHistogram: Sendable {
    var le0_5 = 0
    var le1 = 0
    var le2 = 0
    var le5 = 0
    var le10 = 0
    var le30 = 0
    var gt30 = 0

    mutating func record(_ duration: Duration) {
        if duration <= .milliseconds(500) { le0_5 += 1 }
        else if duration <= .seconds(1) { le1 += 1 }
        else if duration <= .seconds(2) { le2 += 1 }
        else if duration <= .seconds(5) { le5 += 1 }
        else if duration <= .seconds(10) { le10 += 1 }
        else if duration <= .seconds(30) { le30 += 1 }
        else { gt30 += 1 }
    }
}

/// Structured diagnostics for cinema scans. Only numbers and our own enum names enter `Logger`
/// — never an error description, file name, path, host, account, or source name.
private struct CinemaScanLog: Sendable {
    private static let logger = Logger(subsystem: "app.flayer", category: "cinema-scan")
    let sink: (@Sendable (String) -> Void)?

    static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        let ms = parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000
        return Int(max(0, ms))
    }

    static func formatFolderMissed(kind: CinemaSourceKind, reason: CinemaScanReason,
                                   httpStatus: Int?, posixErrno: Int32?, durationMs: Int) -> String {
        let status = httpStatus ?? 0
        let err = posixErrno ?? 0
        let ms = max(0, durationMs)
        return "folder_missed kind=\(kind.rawValue) reason=\(reason.rawValue) status=\(status) errno=\(err) duration_ms=\(ms)"
    }

    static func formatScanFinished(kind: CinemaSourceKind, outcome: CinemaScanLogOutcome,
                                   listed: Int, missed: Int, skipped: Int,
                                   durations: CinemaScanDurationHistogram) -> String {
        "scan_finished kind=\(kind.rawValue) outcome=\(outcome.rawValue) listed=\(listed) missed=\(missed) skipped=\(skipped) le_0_5=\(durations.le0_5) le_1=\(durations.le1) le_2=\(durations.le2) le_5=\(durations.le5) le_10=\(durations.le10) le_30=\(durations.le30) gt_30=\(durations.gt30)"
    }

    func folderMissed(kind: CinemaSourceKind, reason: CinemaScanReason,
                      httpStatus: Int?, posixErrno: Int32?, durationMs: Int) {
        let line = Self.formatFolderMissed(kind: kind, reason: reason, httpStatus: httpStatus,
                                           posixErrno: posixErrno, durationMs: durationMs)
        Self.logger.notice("\(line, privacy: .public)")
        sink?(line)
    }

    func scanFinished(kind: CinemaSourceKind, outcome: CinemaScanLogOutcome,
                      listed: Int, missed: Int, skipped: Int,
                      durations: CinemaScanDurationHistogram) {
        let line = Self.formatScanFinished(kind: kind, outcome: outcome, listed: listed,
                                           missed: missed, skipped: skipped, durations: durations)
        Self.logger.notice("\(line, privacy: .public)")
        sink?(line)
    }
}

struct CinemaScanner: Sendable {
    typealias ProgressHandler = @Sendable (CinemaScanProgress) async -> Void

    struct ScanTiming: Sendable {
        var quarkFSFirstTryTimeout: TimeInterval? = CinemaScanner.quarkFSFirstTryTimeout
        var quarkFSSecondTryTimeout: TimeInterval? = CinemaScanner.quarkFSSecondTryTimeout
        var webDAVTimeout: TimeInterval? = CinemaScanner.webDAVListingTimeout
        var maximumRetryWait: TimeInterval = CinemaScanner.maximumRetryAfterWait
        var maxSecondTries: Int = CinemaScanner.maxSecondTries
        var maxSecondTryBudget: Duration = CinemaScanner.maxSecondTryBudget
        var now: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    }

    /// Owned by a single traversal. There is no task fan-out or unbounded queue of UI updates.
    private struct Reporter {
        let publish: ProgressHandler
        private var folders = 0
        private var lastFolders = 0
        private var lastTime = ContinuousClock.now

        init(_ publish: @escaping ProgressHandler) { self.publish = publish }

        mutating func finishedFolder(count: Int = 1, videos: Int, final: Bool) async {
            guard count > 0 || final else { return }
            folders += count
            let now = ContinuousClock.now
            guard folders == 1 || final || folders - lastFolders >= 10
                    || lastTime.duration(to: now) >= .milliseconds(250) else { return }
            lastTime = now
            lastFolders = folders
            await publish(CinemaScanProgress(foldersScanned: folders, videosFound: videos))
        }
    }

    static let hardEntryLimit = 50_000
    /// First-try timeout for a QuarkFS folder listing during scans (passive picture reads keep 2 s).
    static let quarkFSFirstTryTimeout: TimeInterval = 10
    /// Second-try timeout for a QuarkFS folder listing after a timeout (matches WebDAVClient's 20 s cap).
    static let quarkFSSecondTryTimeout: TimeInterval = 20
    /// Whole-listing timeout for non-QuarkFS WebDAV drives on both first and second tries.
    static let webDAVListingTimeout: TimeInterval = 20
    static let maximumRetryAfterWait: TimeInterval = 30
    static let maxSecondTries = 20
    static let maxSecondTryBudget: Duration = .seconds(300)
    static let consecutiveFailureStopLimit = 3

    private let volumeResolver: CinemaVolumeResolver
    private let remoteListing: any CinemaRemoteListing
    private let maxDepth: Int
    private let maxEntries: Int
    private let timing: ScanTiming
    private let diskAfterReaddir: (@Sendable (URL, String) -> Void)?
    private let logSink: (@Sendable (String) -> Void)?

    init(volumeResolver: CinemaVolumeResolver = .init(),
         remoteListing: any CinemaRemoteListing = CinemaLiveRemoteListing(),
         maxDepth: Int = 24, maxEntries: Int = 10_000,
         timing: ScanTiming = .init(),
         diskAfterReaddir: (@Sendable (URL, String) -> Void)? = nil,
         logSink: (@Sendable (String) -> Void)? = nil) {
        self.volumeResolver = volumeResolver
        self.remoteListing = remoteListing
        self.maxDepth = min(64, max(0, maxDepth))
        self.maxEntries = min(Self.hardEntryLimit, max(0, maxEntries))
        self.timing = timing
        self.diskAfterReaddir = diskAfterReaddir
        self.logSink = logSink
    }

    var readinessRevision: UInt64 { remoteListing.revision }

    func readings(for sources: [CinemaSource], mounts: [URL]) -> CinemaDriveReadings {
        remoteListing.readings(for: sources, mounts: mounts)
    }

    func scan(_ source: CinemaSource, onFirstListed: (@Sendable () async -> Void)? = nil,
              onProgress: ProgressHandler? = nil) async throws -> CinemaScanResult {
        let log = CinemaScanLog(sink: logSink)
        func runBeforeWalk(_ body: () async throws -> Void) async throws {
            do { try await body() }
            catch is CancellationError {
                log.scanFinished(kind: source.kind, outcome: .cancelled, listed: 0, missed: 0, skipped: 0, durations: .init())
                throw CancellationError()
            } catch {
                log.scanFinished(kind: source.kind, outcome: .failed, listed: 0, missed: 0, skipped: 0, durations: .init())
                throw error
            }
        }
        try await runBeforeWalk {
            try Task.checkCancellation()
            try CinemaPath.validate(source)
        }
        if source.kind == .localFolder || source.kind == .removableVolume {
            return try await scanDisk(source, onProgress: onProgress, log: log)
        }
        if source.kind != .quarkFS && source.shareID != "quarkfs" {
            return try await scanRemote(source, onProgress: onProgress, onFirstListed: onFirstListed, log: log)
        }
        let lane = CinemaQuarkLane.shared
        try await runBeforeWalk { try await lane.enter() }
        do {
            let result = try await scanRemote(source, onProgress: onProgress, onFirstListed: onFirstListed, log: log)
            await lane.leave()
            return result
        } catch {
            await lane.leave()
            throw error
        }
    }

    /// Byte-exact folder identity so sibling folders differing only in Unicode normalization
    /// (e.g. NFC vs NFD `Café`) are never collapsed during the walk or the invariant check.
    enum FolderKey: Hashable, Sendable {
        case disk([[UInt8]])
        case remote(urlUTF8: [UInt8], itemIDUTF8: [UInt8]?)

        static func diskPath(_ components: [String]) -> Self {
            .disk(components.map { Array($0.utf8) })
        }

        static func remoteFolder(_ folder: RemoteDriveFolder) -> Self {
            .remote(urlUTF8: Array(folder.url.absoluteString.utf8),
                    itemIDUTF8: folder.itemID.map { Array($0.utf8) })
        }
    }

    /// Checks the walk invariant before returning: every accepted folder ends in `listed` xor `missed`,
    /// the root is in `listed`, every missed folder is recorded in `missedPaths`, and no missed path is empty.
    static func verifyWalkInvariant<Key: Hashable>(
        root: Key,
        accepted: Set<Key>,
        listed: Set<Key>,
        missed: Set<Key>,
        missedPaths: [CinemaMissedPath]
    ) throws {
        guard listed.isDisjoint(with: missed),
              listed.union(missed) == accepted,
              listed.contains(root), !missed.contains(root),
              missedPaths.allSatisfy({ !$0.components.isEmpty }),
              missed.count <= missedPaths.filter(\.isFolder).count else {
            throw CinemaScanListingError(reason: .other)
        }
    }

    private func scanOptions(for source: CinemaSource, isRetry: Bool) -> RemoteDriveScanOptions {
        switch source.kind {
        case .quarkFS:
            let timeout = isRetry ? timing.quarkFSSecondTryTimeout : timing.quarkFSFirstTryTimeout
            return RemoteDriveScanOptions(timeout: timeout, maximumRetryWait: timing.maximumRetryWait, isRetry: isRetry)
        case .webDAV:
            return RemoteDriveScanOptions(timeout: timing.webDAVTimeout, maximumRetryWait: timing.maximumRetryWait, isRetry: isRetry)
        default:
            return RemoteDriveScanOptions(timeout: nil, maximumRetryWait: timing.maximumRetryWait, isRetry: isRetry)
        }
    }

    private static func isStreakTransient(_ error: CinemaScanListingError) -> Bool {
        switch error.reason {
        case .unreachable, .timedOut, .serverBusy:
            return true
        default:
            return false
        }
    }

    /// Mirrors every validation check in `CinemaRecord.init` so a single un-storable filename
    /// is skipped individually instead of rolling back the whole source commit.
    private static func isStorable(_ entry: CinemaEntry, for source: CinemaSource) -> Bool {
        guard CinemaPath.identifier(entry.id),
              entry.addedAt.timeIntervalSince1970.isFinite,
              entry.sourceID == source.id,
              CinemaPath.relative(entry.relativePath),
              CatalogDisk.isVideo(URL(fileURLWithPath: entry.relativePath, isDirectory: false)),
              CinemaMetadata.text(entry.title) != nil else { return false }
        if source.kind.isRemote {
            guard let url = entry.stableURL,
                  CinemaPath.remote(url, kind: source.kind),
                  CinemaMetadata.text(entry.relativePath, limit: 8192) == entry.relativePath else { return false }
            if !source.path.isEmpty {
                guard let root = URL(string: source.path),
                      CinemaPath.contains(url, in: root, kind: source.kind) else { return false }
            }
        } else if source.kind == .removableVolume {
            if let url = entry.stableURL {
                let relParts = CinemaPath.scalarComponents(entry.relativePath)
                guard let parts = CatalogDisk.components(url),
                      Array(parts.suffix(relParts.count)) == relParts else { return false }
            }
        } else if let url = entry.stableURL {
            guard let root = try? CinemaPath.localRoot(source.path),
                  CatalogDisk.relative(url, to: root)?.joined(separator: "/") == entry.relativePath else { return false }
        }
        return true
    }

    private struct WalkFolder: Sendable {
        let key: FolderKey
        let folder: RemoteDriveFolder
        let path: [String]
    }

    private struct StagedFolder {
        let visited: Int
        let entries: [CinemaEntry]
        let childFolders: [WalkFolder]
        let refusedChildren: [CinemaMissedPath]
        let skippedRows: Int
        let preservedSkippedPaths: [[String]]
        let preservedSkippedIDs: Set<String>
        var preservedDescendantsOf: Set<[String]> = []
    }

    private func scanDisk(_ source: CinemaSource, onProgress: ProgressHandler?, log: CinemaScanLog) async throws -> CinemaScanResult {
        var resolvedRoot: URL?
        var rootIdentity: CinemaDirectory.Identity?
        return try await walk(
            source, onProgress: onProgress, log: log,
            prepare: {
                let root = try volumeResolver.resolve(source)
                let identity = try CinemaDirectory.Identity(root, isRoot: true)
                resolvedRoot = root
                rootIdentity = identity
                return WalkFolder(key: .diskPath([]), folder: RemoteDriveFolder(url: root), path: [])
            },
            isReady: { true },
            listFolder: { item, _, remaining, _ in
                guard let root = resolvedRoot, let identity = rootIdentity else { throw CinemaError.staleSource }
                let page = try CinemaDirectory.read(item.folder.url, limit: remaining, root: identity, afterReaddir: diskAfterReaddir)
                var stageEntries: [CinemaEntry] = []
                var stageFolders: [WalkFolder] = []
                var stageSkippedRows = page.skippedInvalidUTF8
                var stageSkippedPaths: [[String]] = []
                // One short-lived descriptor cache per folder; never open the media payload.
                lazy var sidecars = CinemaSidecars(root: root)
                for row in page.rows {
                    try Task.checkCancellation()
                    if row.kind == .folder {
                        guard item.path.count < maxDepth else { throw CinemaError.scanLimitExceeded }
                        let childPath = item.path + [row.name]
                        stageFolders.append(WalkFolder(key: .diskPath(childPath), folder: RemoteDriveFolder(url: row.url), path: childPath))
                        continue
                    }
                    guard let parts = CatalogDisk.relative(row.url, to: root) else {
                        stageSkippedRows += 1
                        if !row.name.isEmpty { stageSkippedPaths.append(item.path + [row.name]) }
                        continue
                    }
                    let relPath = parts.joined(separator: "/")
                    do {
                        let entry = try sidecars.entry(source: source, url: row.url, relativePath: relPath)
                        if Self.isStorable(entry, for: source) {
                            stageEntries.append(entry)
                        } else {
                            stageSkippedRows += 1
                            stageSkippedPaths.append(parts)
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        stageSkippedRows += 1
                        stageSkippedPaths.append(parts)
                    }
                }
                return StagedFolder(visited: page.visited, entries: stageEntries, childFolders: stageFolders,
                                    refusedChildren: [], skippedRows: stageSkippedRows,
                                    preservedSkippedPaths: stageSkippedPaths, preservedSkippedIDs: [])
            },
            closingCheck: { _ in
                guard let root = resolvedRoot, let identity = rootIdentity,
                      try volumeResolver.resolve(source) == root,
                      try CinemaDirectory.Identity(root, isRoot: true) == identity else {
                    throw CinemaScanListingError(reason: .vanished)
                }
            }
        )
    }

    private func scanRemote(_ source: CinemaSource, onProgress: ProgressHandler?,
                            onFirstListed: (@Sendable () async -> Void)?, log: CinemaScanLog) async throws -> CinemaScanResult {
        let mounted = source.kind == .mountedShare
        var startRevision: UInt64 = 0
        var startRoot: RemoteDriveFolder?
        var mountedRootIdentity: CinemaDirectory.Identity?
        return try await walk(
            source, onProgress: onProgress, onFirstListed: onFirstListed, log: log,
            prepare: {
                startRevision = remoteListing.revision
                let root = try remoteListing.root(for: source)
                if mounted {
                    guard root.url == (try CinemaPath.localRoot(source.path)) else { throw CinemaError.unsafePath }
                    mountedRootIdentity = try CinemaDirectory.Identity(root.url, isRoot: true)
                } else {
                    guard CinemaPath.remote(root.url, kind: source.kind) else { throw CinemaError.unsafePath }
                }
                startRoot = root
                return WalkFolder(key: .remoteFolder(root), folder: root, path: [])
            },
            isReady: { remoteListing.isReady(for: source) },
            listFolder: { item, isRetry, remaining, alreadyAccepted in
                guard let root = startRoot, startRevision == remoteListing.revision else { throw CinemaError.staleSource }
                let listing: RemoteDriveScanListing
                do {
                    listing = try await remoteListing.listForScan(item.folder, source: source,
                                                                  options: scanOptions(for: source, isRetry: isRetry))
                } catch let error as RemoteDriveScanError {
                    throw CinemaScanListingError(error)
                }
                try Task.checkCancellation()
                // Names passed over by the DAV listing (e.g. untyped metadata files) were never
                // counted toward the walk limit; the per-response listing cap bounds them instead.
                guard listing.entries.count <= remaining else {
                    throw CinemaError.scanLimitExceeded
                }

                var stageEntries: [CinemaEntry] = []
                var stageFolders: [WalkFolder] = []
                var stageSeen = Set<FolderKey>()
                var stageRefused: [CinemaMissedPath] = []
                var stageRefusedNames = Set<[UInt8]>()
                var stageSkippedPaths = listing.preservedNames.compactMap { name -> [String]? in
                    guard !name.isEmpty, !name.contains("/"), name != ".", name != "..",
                          !NetworkShareBrowser.isIgnored(name: name), CatalogDisk.mayDescend(name) else { return nil }
                    return item.path + [name]
                }
                // The provider's skip count includes these named rows; catalogue-ignored packages are not errors.
                var stageSkippedRows = max(0, listing.skippedRows - listing.preservedNames.count) + stageSkippedPaths.count
                var stageSkippedIDs = Set<String>()

                func skip(_ row: NetworkShareEntry, knownStable: URL? = nil, resolveStable: Bool = false) throws {
                    stageSkippedRows += 1
                    if !row.name.isEmpty { stageSkippedPaths.append(item.path + [row.name]) }
                    guard !mounted, row.kind == .media else { return }
                    let stable: URL
                    if let knownStable { stable = knownStable }
                    else if resolveStable {
                        do { stable = try remoteListing.stableURL(for: row, source: source) }
                        catch is CancellationError { throw CancellationError() }
                        catch { return }
                    } else { return }
                    // The item key survives a display-name change. Even an overlong display leaf may have
                    // a short valid cloud ID; validate that identity against this source, never another account.
                    let identity = CinemaEntry.remoteIdentityURL(stable)
                    guard let identityURL = URL(string: identity),
                          CinemaPath.contains(identityURL, in: root.url, kind: source.kind) else { return }
                    stageSkippedIDs.insert(CinemaMetadata.key(source.id, identity))
                }

                for refused in listing.refusedChildren {
                    guard !refused.name.isEmpty, refused.name != ".", refused.name != "..", !refused.name.contains("/") else {
                        throw CinemaScanListingError(reason: CinemaScanReason(refused.reason), httpStatus: refused.httpStatus)
                    }
                    if NetworkShareBrowser.isIgnored(name: refused.name) || !CatalogDisk.mayDescend(refused.name) { continue }
                    stageRefusedNames.insert(Array(refused.name.utf8))
                    stageRefused.append(CinemaMissedPath(
                        components: item.path + [refused.name], isFolder: refused.isFolder,
                        reason: CinemaScanReason(refused.reason), httpStatus: refused.httpStatus
                    ))
                }

                for row in listing.entries {
                    try Task.checkCancellation()
                    if stageRefusedNames.contains(Array(row.name.utf8)) { continue }
                    if row.name.contains("/") || row.name == "." || row.name == ".." {
                        try skip(row, resolveStable: true)
                        continue
                    }
                    if row.kind == .subtitle || NetworkShareBrowser.isIgnored(name: row.name) { continue }
                    // drive.file is a picked-item list, never an account-wide folder walk.
                    if source.kind == .googleDrive && row.kind == .folder { continue }
                    let urlAllowed = CinemaPath.relative(row.name) && (mounted
                        ? CatalogDisk.relative(row.url, to: item.folder.url)?.count == 1
                        : CinemaPath.contains(row.url, in: root.url, kind: source.kind))
                    guard urlAllowed else {
                        try skip(row, resolveStable: true)
                        continue
                    }
                    if row.kind == .folder {
                        guard CatalogDisk.mayDescend(row.name) else { continue }
                        let childFolder = RemoteDriveFolder(url: row.url, itemID: row.itemID)
                        let childKey = FolderKey.remoteFolder(childFolder)
                        guard !alreadyAccepted(childKey), stageSeen.insert(childKey).inserted else { continue }
                        guard item.path.count < maxDepth else { throw CinemaError.scanLimitExceeded }
                        stageFolders.append(WalkFolder(key: childKey, folder: childFolder, path: item.path + [row.name]))
                        continue
                    }
                    guard CatalogDisk.isVideo(URL(fileURLWithPath: row.name, isDirectory: false)) else { continue }
                    let stable: URL
                    do {
                        stable = try remoteListing.stableURL(for: row, source: source)
                    } catch CinemaError.unsafePath {
                        try skip(row)
                        continue
                    }
                    guard mounted ? (stable == row.url) : CinemaPath.contains(stable, in: root.url, kind: source.kind) else {
                        try skip(row, knownStable: stable)
                        continue
                    }
                    let entryPath = item.path + [row.name]
                    let relativePath = entryPath.joined(separator: "/")
                    do {
                        let entry = try CinemaEntry.file(source: source, url: stable, relativePath: relativePath,
                                                         parsed: MediaTitleParser.parse(path: relativePath))
                        if Self.isStorable(entry, for: source) {
                            stageEntries.append(entry)
                        } else {
                            try skip(row, knownStable: stable)
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        try skip(row, knownStable: stable)
                    }
                }
                let inferred = Set(listing.inferredMediaNames.compactMap { name -> [String]? in
                    guard CinemaPath.relative(name), !NetworkShareBrowser.isIgnored(name: name), CatalogDisk.mayDescend(name) else { return nil }
                    return item.path + [name]
                })
                return StagedFolder(visited: listing.entries.count, entries: stageEntries, childFolders: stageFolders,
                                    refusedChildren: stageRefused, skippedRows: stageSkippedRows,
                                    preservedSkippedPaths: stageSkippedPaths, preservedSkippedIDs: stageSkippedIDs, preservedDescendantsOf: inferred)
            },
            closingCheck: { stoppedForOffline in
                guard let root = startRoot, startRevision == remoteListing.revision else { throw CinemaError.staleSource }
                let configured: RemoteDriveFolder
                do { configured = try remoteListing.configuredRoot(for: source) }
                catch CinemaError.sourceUnavailable where mounted && stoppedForOffline && !remoteListing.isReady(for: source) {
                    // The mount table may change before its root is detached. Keep previously
                    // accepted rows only if the original root's physical identity is still provable.
                    guard let identity = mountedRootIdentity,
                          (try? CinemaDirectory.Identity(root.url, isRoot: true)) == identity else {
                        throw CinemaScanListingError(reason: .vanished)
                    }
                    return
                }
                if mounted {
                    guard configured == root, let identity = mountedRootIdentity,
                          try CinemaDirectory.Identity(root.url, isRoot: true) == identity else {
                        throw CinemaScanListingError(reason: .vanished)
                    }
                } else {
                    guard configured == root else { throw CinemaError.staleSource }
                }
            }
        )
    }

    private func walk(
        _ source: CinemaSource,
        onProgress: ProgressHandler?,
        onFirstListed: (@Sendable () async -> Void)? = nil,
        log: CinemaScanLog,
        prepare: () throws -> WalkFolder,
        isReady: () -> Bool,
        listFolder: (WalkFolder, Bool, Int, (FolderKey) -> Bool) async throws -> StagedFolder,
        closingCheck: (_ stoppedForOffline: Bool) throws -> Void
    ) async throws -> CinemaScanResult {
        var reporter = onProgress.map(Reporter.init)
        var listedFolders = Set<FolderKey>()
        var missedByKey: [FolderKey: CinemaMissedPath] = [:]
        var refusedChildMissed: [CinemaMissedPath] = []
        var skippedRows = 0
        var durations = CinemaScanDurationHistogram()
        var lastAttemptDurationMs = 0

        func missedFolderCount() -> Int {
            CinemaScanResult(entries: [], missedPaths: Array(missedByKey.values) + refusedChildMissed).missedFolderCount
        }

        do {
            try Task.checkCancellation()
            let root = try prepare()
            var folders: [WalkFolder] = [root]
            var acceptedFolders = Set<FolderKey>([root.key])
            var pendingRetries: [(item: WalkFolder, error: CinemaScanListingError, durationMs: Int)] = []
            var ids = Set<String>()
            var result: [CinemaEntry] = []
            var remaining = maxEntries
            var preservedSkippedPaths: [[String]] = []
            var preservedSkippedIDs = Set<String>()
            var preservedDescendantsOf = Set<[String]>()
            var secondTriesUsed = 0
            var secondTryElapsed: Duration = .zero
            var earlyStopped = false
            var stoppedForOffline = false

            func recordMissed(_ item: WalkFolder, _ error: CinemaScanListingError, durationMs: Int) {
                let isNew = missedByKey[item.key] == nil
                missedByKey[item.key] = CinemaMissedPath(components: item.path, isFolder: true, reason: error.reason,
                                                         httpStatus: error.httpStatus, posixErrno: error.posixErrno)
                if isNew {
                    log.folderMissed(kind: source.kind, reason: error.reason,
                                     httpStatus: error.httpStatus, posixErrno: error.posixErrno,
                                     durationMs: durationMs)
                }
            }

            func immediateEarlyStop(_ error: CinemaScanListingError) -> (stop: Bool, offline: Bool) {
                switch error.reason {
                case .signInNeeded, .notRunning: return (true, true)
                case .serverBusy where error.httpStatus == 429: return (true, false)
                default: return isReady() ? (false, false) : (true, true)
                }
            }

            func putAsidePending(extraCount: Int = 0) async {
                let count = extraCount + pendingRetries.count
                for (item, firstError, durationMs) in pendingRetries { recordMissed(item, firstError, durationMs: durationMs) }
                pendingRetries.removeAll()
                if count > 0 { await reporter?.finishedFolder(count: count, videos: result.count, final: true) }
            }

            func stopEarly(failed item: WalkFolder, error: CinemaScanListingError, offline: Bool) async {
                recordMissed(item, error, durationMs: lastAttemptDurationMs)
                earlyStopped = true
                stoppedForOffline = stoppedForOffline || offline
                let queued = folders.count
                for waiting in folders { recordMissed(waiting, error, durationMs: 0) }
                folders.removeAll()
                await putAsidePending(extraCount: 1 + queued)
            }

            func processFolder(_ item: WalkFolder, isRetry: Bool) async throws {
                let started = timing.now()
                let staged: StagedFolder
                do {
                    staged = try await listFolder(item, isRetry, remaining) { acceptedFolders.contains($0) }
                } catch {
                    let elapsed = started.duration(to: timing.now())
                    durations.record(elapsed)
                    lastAttemptDurationMs = CinemaScanLog.milliseconds(elapsed)
                    throw error
                }
                let elapsed = started.duration(to: timing.now())
                durations.record(elapsed)
                let folderDurationMs = CinemaScanLog.milliseconds(elapsed)
                lastAttemptDurationMs = folderDurationMs
                // Commit staged outputs atomically only after the folder finished cleanly.
                remaining -= staged.visited
                for entry in staged.entries where ids.insert(entry.id).inserted { result.append(entry) }
                refusedChildMissed.append(contentsOf: staged.refusedChildren)
                for refused in staged.refusedChildren where refused.isFolder {
                    log.folderMissed(kind: source.kind, reason: refused.reason,
                                     httpStatus: refused.httpStatus, posixErrno: refused.posixErrno,
                                     durationMs: folderDurationMs)
                }
                skippedRows += staged.skippedRows
                preservedSkippedPaths.append(contentsOf: staged.preservedSkippedPaths)
                preservedSkippedIDs.formUnion(staged.preservedSkippedIDs)
                preservedDescendantsOf.formUnion(staged.preservedDescendantsOf)
                for child in staged.childFolders where acceptedFolders.insert(child.key).inserted { folders.append(child) }
                let first = listedFolders.isEmpty
                listedFolders.insert(item.key)
                if first { try Task.checkCancellation(); await onFirstListed?() }
            }

            func runFirstPass() async throws {
                var consecutiveTransient = 0
                while !earlyStopped, let item = folders.popLast() {
                    try Task.checkCancellation()
                    do {
                        try await processFolder(item, isRetry: false)
                        consecutiveTransient = 0
                        await reporter?.finishedFolder(videos: result.count, final: folders.isEmpty && pendingRetries.isEmpty)
                    } catch let error as CinemaScanListingError {
                        if item.path.isEmpty {
                            guard error.reason == .timedOut,
                                  secondTriesUsed < timing.maxSecondTries,
                                  secondTryElapsed < timing.maxSecondTryBudget else { throw error }
                            secondTriesUsed += 1
                            let started = timing.now()
                            defer { secondTryElapsed += started.duration(to: timing.now()) }
                            try await processFolder(item, isRetry: true)
                            consecutiveTransient = 0
                            await reporter?.finishedFolder(videos: result.count, final: folders.isEmpty && pendingRetries.isEmpty)
                            continue
                        }
                        let immediate = immediateEarlyStop(error)
                        if immediate.stop {
                            await stopEarly(failed: item, error: error, offline: immediate.offline)
                            break
                        }
                        if Self.isStreakTransient(error) {
                            consecutiveTransient += 1
                            if consecutiveTransient >= Self.consecutiveFailureStopLimit {
                                await stopEarly(failed: item, error: error, offline: false)
                                break
                            }
                            if error.reason == .timedOut {
                                pendingRetries.append((item, error, lastAttemptDurationMs))
                                continue
                            }
                        } else {
                            consecutiveTransient = 0
                        }
                        recordMissed(item, error, durationMs: lastAttemptDurationMs)
                        await reporter?.finishedFolder(videos: result.count, final: folders.isEmpty && pendingRetries.isEmpty)
                    }
                }
            }

            try await runFirstPass()

            var retryConsecutiveTransient = 0
            while !earlyStopped && !pendingRetries.isEmpty {
                try Task.checkCancellation()
                if secondTriesUsed >= timing.maxSecondTries || secondTryElapsed >= timing.maxSecondTryBudget {
                    await putAsidePending()
                    break
                }
                let (item, _, _) = pendingRetries.removeFirst()
                secondTriesUsed += 1
                let started = timing.now()
                do {
                    try await processFolder(item, isRetry: true)
                    secondTryElapsed += started.duration(to: timing.now())
                    retryConsecutiveTransient = 0
                    await reporter?.finishedFolder(videos: result.count, final: folders.isEmpty && pendingRetries.isEmpty)
                    if !folders.isEmpty { try await runFirstPass() }
                } catch let error as CinemaScanListingError {
                    secondTryElapsed += started.duration(to: timing.now())
                    let immediate = immediateEarlyStop(error)
                    if immediate.stop {
                        await stopEarly(failed: item, error: error, offline: immediate.offline)
                        break
                    }
                    if Self.isStreakTransient(error) {
                        retryConsecutiveTransient += 1
                        if retryConsecutiveTransient >= Self.consecutiveFailureStopLimit {
                            await stopEarly(failed: item, error: error, offline: false)
                            break
                        }
                    } else {
                        retryConsecutiveTransient = 0
                    }
                    recordMissed(item, error, durationMs: lastAttemptDurationMs)
                    await reporter?.finishedFolder(videos: result.count, final: pendingRetries.isEmpty)
                }
            }

            try Task.checkCancellation()
            try closingCheck(stoppedForOffline)
            let sourceIsOnline = !stoppedForOffline && isReady()
            let missedPaths = missedByKey.values.sorted { $0.components.lexicographicallyPrecedes($1.components) }
                + refusedChildMissed
            try Self.verifyWalkInvariant(root: root.key, accepted: acceptedFolders, listed: listedFolders,
                                         missed: Set(missedByKey.keys), missedPaths: missedPaths)
            let scan = CinemaScanResult(entries: result.sorted { $0.id < $1.id }, missedPaths: missedPaths,
                                        sourceIsOnline: sourceIsOnline, skippedRows: skippedRows,
                                        preservedSkippedPaths: preservedSkippedPaths, preservedSkippedIDs: preservedSkippedIDs, preservedDescendantsOf: preservedDescendantsOf,
                                        listedFolders: listedFolders.count)
            log.scanFinished(kind: source.kind, outcome: scan.isPartial ? .partial : .complete,
                             listed: scan.listedFolders, missed: scan.missedFolderCount,
                             skipped: scan.skippedRows, durations: durations)
            return scan
        } catch is CancellationError {
            log.scanFinished(kind: source.kind, outcome: .cancelled, listed: listedFolders.count,
                             missed: missedFolderCount(), skipped: skippedRows, durations: durations)
            throw CancellationError()
        } catch let listingError as CinemaScanListingError {
            let rootFailed = listedFolders.isEmpty && missedByKey.isEmpty
            if rootFailed {
                log.folderMissed(kind: source.kind, reason: listingError.reason,
                                 httpStatus: listingError.httpStatus, posixErrno: listingError.posixErrno,
                                 durationMs: lastAttemptDurationMs)
            }
            log.scanFinished(kind: source.kind, outcome: .failed, listed: listedFolders.count,
                             missed: max(missedFolderCount(), rootFailed ? 1 : 0),
                             skipped: skippedRows, durations: durations)
            throw listingError
        } catch {
            log.scanFinished(kind: source.kind, outcome: .failed, listed: listedFolders.count,
                             missed: missedFolderCount(), skipped: skippedRows, durations: durations)
            throw error
        }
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

    fileprivate static func remoteIdentityURL(_ url: URL) -> String {
        CloudDriveAddress.resourceRoot(for: url.absoluteString) ?? url.absoluteString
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
            id = CinemaMetadata.key(source.id, remoteIdentityURL(url))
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
