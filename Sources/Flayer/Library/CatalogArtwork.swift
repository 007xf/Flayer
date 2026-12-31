import Foundation

public enum LibraryWallPosterSource: String, Sendable { case missing, sidecar, tmdb }
public enum LibraryWallOnlineState: String, Sendable { case notRequested, completeLocally, ineligible, unavailable, noMatch, matched, failed, superseded }
public enum LibraryWallLocalArtState: String, Sendable {
    case notFound, invalidOrUnreadable, unverifiedDirectory, ambiguousDirectory, found
}
public enum LibraryWallPlaceholderReason: String, Sendable {
    case noLocalPoster, invalidLocalPoster, unverifiedOwnership, ambiguousOwnership
    case onlineUnavailable, noTrustedMatch, requestFailed, noUsableImage, ineligibleTitle, localIdentityChanged
}
/// No pixels or provider ID are invented. A frontend can render a consistent local tile and
/// explain its cause without parsing error text or using an image from a different work.
public struct LibraryWallPlaceholder: Equatable, Sendable {
    public let mediaID: Int64
    public let displayTitle: String
    public let year: Int?
    public let reason: LibraryWallPlaceholderReason
    public let local: LibraryWallLocalArtState
    public let online: LibraryWallOnlineState
}
public struct LibraryWallDetail: Sendable {
    public let id: Int64
    public var title: String
    public var year: Int?
    public var season: Int?
    public var episode: Int?
    public var usedNFO: Bool
    public var poster: NormalizedArtwork?
    public var posterSource: LibraryWallPosterSource
    public var online: LibraryWallOnlineState
    public var localArtwork: LibraryWallLocalArtState
    public var placeholder: LibraryWallPlaceholder? {
        guard poster == nil else { return nil }
        let reason: LibraryWallPlaceholderReason
        switch online {
        case .unavailable: reason = .onlineUnavailable
        case .noMatch: reason = .noTrustedMatch
        case .failed: reason = .requestFailed
        case .matched: reason = .noUsableImage
        case .superseded: reason = .localIdentityChanged
        case .ineligible: reason = .ineligibleTitle
        case .completeLocally, .notRequested:
            switch localArtwork {
            case .ambiguousDirectory: reason = .ambiguousOwnership
            case .unverifiedDirectory: reason = .unverifiedOwnership
            case .invalidOrUnreadable: reason = .invalidLocalPoster
            case .notFound, .found: reason = .noLocalPoster
            }
        }
        let label = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return .init(mediaID: id, displayTitle: label.isEmpty ? FL("未命名影片") : label,
                     year: year, reason: reason, local: localArtwork, online: online)
    }
}

enum CatalogArtwork {
    struct Remote: Sendable {
        var title: String
        var year: Int?
        var bytes: Data?
    }
    typealias Lookup = @Sendable (ArtworkQuery, Bool) async throws -> Remote?
    struct Local: Sendable {
        var detail: LibraryWallDetail
        var query: ArtworkQuery?
        var needsTitle: Bool
        var needsYear: Bool
    }

    static func inspect(id: Int64, url: URL, root: URL) throws -> Local {
        try MediaLibrary.requireCatalogDirectoryScope(url)
        guard let relative = CatalogDisk.relative(url, to: root), CatalogDisk.isRegular(url, root: root),
              let sidecars = CatalogDisk.Sidecars(root: root) else {
            throw LibraryCatalogError.itemUnavailable
        }
        // Only actual components *below* the chosen root may inform an online title. A username,
        // mountpoint or unrelated enclosing folder name is not title evidence.
        let evidenceURL = relative.reduce(URL(fileURLWithPath: "/", isDirectory: true)) { $0.appendingPathComponent($1) }
        let initial = MediaTitleParser.parse(url: evidenceURL)
        var scope = CatalogSidecarScope(video: url, root: root, initial: initial, sidecars: sidecars)
        var nfoMetadata: [String: NFOMetadata] = [:]
        let parsed = NFOReader.apply(to: initial, videoURL: url, loadNFO: { candidate in
            guard sidecars.presence(candidate) == .regular, scope.decision(candidate) == .found,
                  let bytes = sidecars.read(candidate, limit: NFOReader.maximumBytes),
                  let record = NFOReader.parse(data: bytes) else { return nil }
            nfoMetadata[candidate.path] = record
            return record
        })
        let series = [.episode, .special, .seriesFolder].contains(parsed.kind)
        let own = NFOReader.candidatePaths(forVideo: url).compactMap { path -> NFOMetadata? in
            let name = path.lastPathComponent
            if name == "tvshow.nfo" || (series && name == "movie.nfo") { return nil }
            return nfoMetadata[path.path]
        }.first
        let show = NFOReader.candidatePaths(forVideo: url).filter { $0.lastPathComponent == "tvshow.nfo" }
            .compactMap { nfoMetadata[$0.path] }.first
        let titleIsLocal = series ? (show?.title != nil || show?.originalTitle != nil || own?.showTitle != nil) :
            (own?.title != nil || own?.originalTitle != nil)
        let yearIsLocal = series ? (show?.year != nil) : (own?.year != nil)
        let usedNFO = (series && show != nil) || own != nil
        let title = parsed.title.isEmpty ? url.deletingPathExtension().lastPathComponent : parsed.title
        let picked = try checkedPoster(video:url, parsed:parsed, scope:&scope)
        let poster = picked.image, localArt = picked.local
        let detail = LibraryWallDetail(id: id, title: title, year: parsed.year, season: parsed.season, episode: parsed.episode,
                                       usedNFO: usedNFO, poster: poster, posterSource: poster == nil ? .missing : .sidecar,
                                       online: .notRequested, localArtwork: localArt)
        func safeTitle(_ s: String) -> Bool {
            guard !s.isEmpty, s.count <= 160, PreparedTitle.looksLikeATitle(s),
                  !s.contains("/"), !s.contains("\\"), !s.contains("@"), !s.contains("?"), !s.contains("://"),
                  !s.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return false }
            return true
        }
        let eligible = [.movie, .episode, .seriesFolder, .special].contains(parsed.kind) || (parsed.kind == .unknown && usedNFO)
        let q: ArtworkQuery? = eligible && safeTitle(parsed.title) ?
            ArtworkQuery(title: parsed.title, alternateTitle: parsed.alternateTitle.flatMap { safeTitle($0) ? $0 : nil },
                         year: parsed.year, kind: parsed.kindGuess,
                         providerIDs: parsed.providerIDs.filter { ["tmdb", "imdb", "tvdb"].contains($0.key) }) : nil
        return Local(detail: detail, query: q, needsTitle: !titleIsLocal, needsYear: !yearIsLocal)
    }

    struct PosterRead: Sendable {
        var local: LibraryWallLocalArtState = .notFound
        var image: NormalizedArtwork?
        var stamp: String?
        var reused = false
    }
    static func checkedPoster(video url: URL, parsed: ParsedMediaTitle, scope: inout CatalogSidecarScope,
                              keepStamp: String? = nil, needStamp: Bool = false) throws -> PosterRead {
        var result = PosterRead()
        let priority: [LibraryWallLocalArtState] = [.notFound,.invalidOrUnreadable,.unverifiedDirectory,.ambiguousDirectory,.found]
        func report(_ state: LibraryWallLocalArtState) {
            if (priority.firstIndex(of: state) ?? 0) > (priority.firstIndex(of: result.local) ?? 0) { result.local = state }
        }
        var paths = LocalArtworkLayout.candidates(video: url, parsed: parsed, role: .poster)
        if CatalogSidecarScope.isSeries(parsed) {
            let stem = url.deletingPathExtension().lastPathComponent
            paths = LocalArtworkLayout.extensions.map { url.deletingLastPathComponent().appendingPathComponent(stem + "-poster." + $0) } + paths
        }
        for candidate in paths {
            try Task.checkCancellation()
            switch scope.sidecars.presence(candidate) {
            case .missing: continue
            case .unusable: report(.invalidOrUnreadable); continue
            case .regular: break
            }
            let ownership = scope.decision(candidate)
            guard ownership == .found else { report(ownership); continue }
            let stamp = needStamp ? scope.sidecars.stamp(candidate) : nil
            if let stamp, stamp == keepStamp { return PosterRead(local:.found, image:nil, stamp:stamp, reused:true) }
            guard let bytes = scope.sidecars.read(candidate, limit: ArtworkImageNormalizer.maximumInputBytes),
                  let image = try? ArtworkImageNormalizer.normalize(bytes),
                  !needStamp || (stamp != nil && scope.sidecars.stamp(candidate) == stamp) else {
                report(.invalidOrUnreadable); continue
            }
            return PosterRead(local:.found, image:image, stamp:stamp)
        }
        return result
    }

    /// The older local player may consult the selected file's own directory, or its named series
    /// root above a conventional season. Never infer authority to look farther up the filesystem.
    static func automaticScope(_ file: URL, parsed: ParsedMediaTitle) -> CatalogSidecarScope? {
        let root = CatalogSidecarScope.isSeries(parsed) ? LocalArtworkLayout.seriesRoot(video: file) : file.deletingLastPathComponent()
        guard file.isFileURL, CatalogDisk.isRegular(file, root: root), let session = CatalogDisk.Sidecars(root: root) else { return nil }
        return .init(video:file, root:root, initial:parsed, sidecars:session)
    }

    enum BackdropResult: Sendable {
        case found(file: URL, artwork: NormalizedArtwork, stamp: String)
        case absent
        case unavailable
    }

    /// Preserve existing callers; a new service must distinguish an unreachable source from no image.
    static func backdrop(for video: URL, parsed: ParsedMediaTitle) async -> (file: URL, artwork: NormalizedArtwork)? {
        if case .found(let file, let artwork, _) = await backdropResult(for: video, parsed: parsed) {
            return (file, artwork)
        }
        return nil
    }

    /// Reopens the confined file and rechecks ownership for every subscription. A dead share cannot
    /// hold a cooperative Swift thread or take another volume's two read slots.
    static func backdropResult(for video: URL, parsed: ParsedMediaTitle, pool: StillLocalIOPool = .shared,
                               read: @escaping @Sendable (URL, ParsedMediaTitle) -> BackdropResult = readBackdrop) async -> BackdropResult {
        await backdropProbe(for: video, parsed: parsed, pool: pool, read: read).result
    }

    /// Distinguishes an unresponsive volume (pool timeout/saturation) from a local per-file issue on a healthy volume.
    static func backdropProbe(for video: URL, parsed: ParsedMediaTitle, pool: StillLocalIOPool = .shared,
                              read: @escaping @Sendable (URL, ParsedMediaTitle) -> BackdropResult = readBackdrop) async -> (result: BackdropResult, volumeUnresponsive: Bool) {
        guard video.isFileURL else { return (.absent, false) }
        guard !Task.isCancelled else { return (.unavailable, false) }
        guard let value = await pool.read(at: video, { read(video, parsed) }) else {
            return (.unavailable, !Task.isCancelled)
        }
        guard !Task.isCancelled else { return (.unavailable, false) }
        return (value, false)
    }

    @Sendable static func readBackdrop(_ video: URL, _ parsed: ParsedMediaTitle) -> BackdropResult {
        guard var scope = automaticScope(video, parsed: parsed) else { return .unavailable }
        // A missing candidate is affirmative only in a directory we could inspect. Capture both
        // the video's directory and the series parent, since generic art can depend on both.
        let parent = video.deletingLastPathComponent()
        let directories = scope.root.path == parent.path ? [parent] : [parent, scope.root]
        let before = directories.compactMap { scope.sidecars.directoryStamp($0) }
        guard before.count == directories.count else { return .unavailable }
        var unavailable = false
        let found: BackdropResult? = LocalArtworkProbe.lookup(for: video, parsed: parsed, role: .backdrop) { url in
            switch scope.sidecars.presence(url) {
            case .missing: return nil
            case .unusable: unavailable = true; return nil
            case .regular: break
            }
            switch scope.backdropDecision(url) {
            case .found: break
            case .ambiguousDirectory, .notFound: return nil
            case .unverifiedDirectory, .invalidOrUnreadable: unavailable = true; return nil
            }
            guard let stamp = scope.sidecars.stamp(url),
                  let data = scope.sidecars.read(url, limit: ArtworkImageNormalizer.maximumInputBytes),
                  scope.sidecars.stamp(url) == stamp else { unavailable = true; return nil }
            guard let artwork = try? ArtworkImageNormalizer.normalize(data, boxWidth: 2400, boxHeight: 2400),
                  artwork.width >= 960, artwork.width * 10 >= artwork.height * 13 else { return nil }
            guard scope.sidecars.stamp(url) == stamp else { unavailable = true; return nil }
            return .found(file: url, artwork: artwork, stamp: stamp)
        }
        guard directories.compactMap({ scope.sidecars.directoryStamp($0) }) == before else { return .unavailable }
        return found ?? (unavailable ? .unavailable : .absent)
    }

    static func automaticNFO(_ parsed: ParsedMediaTitle, video: URL) -> ParsedMediaTitle {
        guard var scope = automaticScope(video, parsed:parsed) else { return parsed }
        return NFOReader.apply(to: parsed, videoURL: video, loadNFO: { candidate in
            guard scope.sidecars.presence(candidate) == .regular, scope.decision(candidate) == .found,
                  let data = scope.sidecars.read(candidate, limit:NFOReader.maximumBytes) else { return nil }
            return NFOReader.parse(data:data)
        })
    }

    static func resolve(id: Int64, url: URL, root: URL, lookup: Lookup? = nil) async throws -> LibraryWallDetail {
        func snapshot() async throws -> Local {
            let task = Task.detached(priority: .utility) { try Self.inspect(id: id, url: url, root: root) }
            let value = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
            try Task.checkCancellation(); return value
        }
        let first = try await snapshot()
        var result = first.detail
        if result.poster != nil && !first.needsTitle && !first.needsYear { result.online = .completeLocally; return result }
        guard let lookup else { return result }
        guard let query = first.query else { result.online = .ineligible; return result }
        let remote: Remote?, failure: LibraryWallOnlineState?
        do { remote = try await lookup(query, result.poster == nil); failure = nil }
        catch is CancellationError { throw CancellationError() }
        catch ArtworkOnlineError.disabled { remote = nil; failure = .unavailable }
        catch ArtworkOnlineError.unavailable { remote = nil; failure = .unavailable }
        catch { remote = nil; failure = .failed }
        try Task.checkCancellation()
        // A network response can arrive after someone corrects a local NFO/poster. Read the
        // authoritative local snapshot again before applying any remote field (including errors).
        let fresh = try await snapshot()
        result = fresh.detail
        if result.poster != nil && !fresh.needsTitle && !fresh.needsYear { result.online = .completeLocally; return result }
        guard fresh.query == query else { result.online = .superseded; return result }
        if let failure { result.online = failure; return result }
        guard let remote else { result.online = .noMatch; return result }
        if fresh.needsTitle, !remote.title.isEmpty { result.title = remote.title }
        if fresh.needsYear, let year = remote.year { result.year = year }
        if result.poster == nil, let bytes = remote.bytes, let normalized = try? ArtworkImageNormalizer.normalize(bytes) {
            result.poster = normalized; result.posterSource = .tmdb
        }
        result.online = .matched
        return result
    }

}

extension MediaLibrary {
    /// Local by default. To explicitly fill missing fields, pass BOTH consent and the existing
    /// OnlineArtworkService. It supplies the application's switch, credential and rate-limited
    /// TMDB client. No browser, other provider, video-frame probe or implicit account lookup.
    public func catalogDetail(id: Int64, allowTMDB: Bool = false, service: OnlineArtworkService? = nil) async throws -> LibraryWallDetail {
        let loc = try catalogLocation(id)
        var lookup: CatalogArtwork.Lookup?
        if allowTMDB, let service {
            lookup = { [weak self] query, needsImage in
                let gate: @Sendable () async -> Bool = { [weak self] in
                    guard !Task.isCancelled, service.isEnabled, let self else { return false }
                    return (try? await self.catalogLocation(id)).map { $0 == loc } == true
                }
                guard await gate(), let tmdb = service.tmdbClient(), tmdb.isAvailable else { throw ArtworkOnlineError.unavailable }
                try Task.checkCancellation()
                guard let match = try await tmdb.match(for: query, maySend: gate, catalog: true) else { return nil }
                var image: Data?
                if needsImage {
                    do { image = try await tmdb.fetchImage(at: match.imageURL, maySend: gate) }
                    catch ArtworkOnlineError.http(404) { /* Keep the match without a poster. */ }
                }
                guard service.isEnabled else { throw ArtworkOnlineError.disabled }
                return CatalogArtwork.Remote(title: match.title, year: match.year, bytes: image)
            }
        }
        var result = try await CatalogArtwork.resolve(id: id, url: loc.url, root: loc.root, lookup: lookup)
        if allowTMDB && service == nil && result.online == .notRequested { result.online = .unavailable }
        guard try catalogLocation(id) == loc else { throw LibraryCatalogError.sourceChanged }
        return result
    }
}
