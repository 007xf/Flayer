import Foundation

/// What `stat` says about one path.
public struct ArtworkFileInfo: Equatable, Sendable {
    public var isRegularFile: Bool
    public var size: Int64
    public var modified: Date
}

/// The only file system questions the local probe asks. There is deliberately no "list a directory": the
/// probe checks exact paths, so a folder with thousands of files costs the same as an empty one.
public protocol ArtworkFileSystem: Sendable {
    /// One `stat` (following symbolic links), nil when the path does not exist.
    func info(at url: URL) -> ArtworkFileInfo?
    /// Modification date of a directory, nil when it does not exist or is not a directory.
    func directoryModified(at url: URL) -> Date?
}

public struct DiskArtworkFileSystem: ArtworkFileSystem {
    public init() {}

    public func info(at url: URL) -> ArtworkFileInfo? {
        var status = stat()
        guard stat(url.path, &status) == 0 else { return nil }
        return ArtworkFileInfo(isRegularFile: (status.st_mode & S_IFMT) == S_IFREG, size: Int64(status.st_size),
                               modified: Date(timeIntervalSince1970: Double(status.st_mtimespec.tv_sec) + Double(status.st_mtimespec.tv_nsec) / 1e9))
    }

    public func directoryModified(at url: URL) -> Date? {
        var status = stat()
        guard stat(url.path, &status) == 0, (status.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return Date(timeIntervalSince1970: Double(status.st_mtimespec.tv_sec) + Double(status.st_mtimespec.tv_nsec) / 1e9)
    }
}

public enum LocalArtworkRole: String, Sendable, Hashable {
    /// A portrait picture for the poster wall.
    case poster
    /// A landscape picture (fanart, thumb): not used by the wall, kept for a later detail surface.
    case backdrop
    /// The still of one episode.
    case episodeThumb
}

/// Where side-car artwork for a video can be, as exact paths in priority order. Names follow what Kodi, Plex,
/// Jellyfin, Emby and Infuse document (see the research notes); the extension list adds `webp`.
public enum LocalArtworkLayout {
    public static let extensions = ["jpg", "jpeg", "png", "webp", "tbn"]

    private static func expand(_ base: URL, _ names: [String]) -> [URL] {
        names.flatMap { name in extensions.map { base.appendingPathComponent(name + "." + $0) } }
    }

    private static func stem(_ video: URL) -> String { video.deletingPathExtension().lastPathComponent }

    /// Film: `D/S-poster`, `D/S`, then generic names in the folder.
    public static func filmPoster(video: URL) -> [URL] {
        let directory = video.deletingLastPathComponent()
        return expand(directory, [stem(video) + "-poster", stem(video), "poster", "folder", "cover", "default", "movie"])
    }

    public static func filmBackdrop(video: URL) -> [URL] {
        let directory = video.deletingLastPathComponent()
        let s = stem(video)
        return expand(directory, [s + "-landscape", s + "-thumb", s + "-fanart", "landscape", "thumb", "fanart", "backdrop", "background", "art"])
    }

    public static func episodeThumb(video: URL) -> [URL] {
        let directory = video.deletingLastPathComponent()
        let s = stem(video)
        return expand(directory, [s + "-thumb"]) + expand(directory.appendingPathComponent("metadata", isDirectory: true), [s]) + expand(directory, [s])
    }

    /// The folder that holds the series itself: the video's folder, or its parent when the video sits in a season folder.
    public static func seriesRoot(video: URL) -> URL {
        let directory = video.deletingLastPathComponent()
        if MediaTitleParser.seasonNumber(ofFolderName: directory.lastPathComponent) != nil { return directory.deletingLastPathComponent() }
        return directory
    }

    public static func seriesPoster(video: URL) -> [URL] {
        expand(seriesRoot(video: video), ["poster", "folder", "cover", "default", "show"])
    }

    public static func seriesBackdrop(video: URL) -> [URL] {
        expand(seriesRoot(video: video), ["fanart", "backdrop", "background", "art", "landscape", "thumb"])
    }

    /// Season N: `SR/seasonNN-poster`, `SR/season N-poster`, `D/seasonNN`, `D/SeasonNN`, `D/poster`, `D/folder`;
    /// season 0 starts with `SR/season-specials-poster`.
    public static func seasonPoster(video: URL, season: Int) -> [URL] {
        let directory = video.deletingLastPathComponent()
        let root = seriesRoot(video: video)
        let padded = String(format: "%02d", season)
        var urls: [URL] = []
        if season == 0 { urls += expand(root, ["season-specials-poster"]) }
        urls += expand(root, ["season\(padded)-poster", "season \(season)-poster"])
        if directory != root {
            urls += expand(directory, ["season\(padded)", "Season\(padded)", "poster", "folder"])
        }
        return urls
    }

    /// The paths to try for a role, in priority order, without duplicates.
    public static func candidates(video: URL, parsed: ParsedMediaTitle, role: LocalArtworkRole) -> [URL] {
        let isSeries = parsed.kind == .episode || parsed.kind == .special
        var urls: [URL]
        switch role {
        case .poster:
            if isSeries {
                urls = seriesPoster(video: video)
                if let season = parsed.season { urls += seasonPoster(video: video, season: season) }
            } else {
                urls = filmPoster(video: video)
            }
        case .backdrop:
            urls = isSeries ? seriesBackdrop(video: video) : filmBackdrop(video: video)
        case .episodeThumb:
            urls = episodeThumb(video: video)
        }
        var seen = Set<String>()
        return urls.filter { seen.insert($0.path).inserted }
    }
}

public struct LocalArtworkMatch: Equatable, Sendable {
    public var url: URL
    public var size: Int64
    public var modified: Date
}

/// Finds side-car artwork beside local videos. Works off the main actor, checks exact paths only, and remembers
/// the answer (a hit or a miss) for a video until the modification date of one of the folders it looked in changes.
public actor LocalArtworkProbe {
    private struct Entry {
        var directories: [(path: String, modified: Date?)]
        var match: LocalArtworkMatch?
    }

    private let fileSystem: any ArtworkFileSystem
    private let limit: Int
    private var cache: [String: Entry] = [:]
    private var confirmedMisses: [String:(stamp:String, at:TimeInterval)] = [:]

    public init(fileSystem: any ArtworkFileSystem = DiskArtworkFileSystem(), cacheLimit: Int = 4000) {
        self.fileSystem = fileSystem
        self.limit = max(1, cacheLimit)
    }

    /// Confirm candidates through a caller-owned directory handle rather than following symlinks with stat.
    /// Returning nil rejects just this candidate, e.g. when an earlier thumb is upright or not this title's.
    /// This overload does not hold a shared actor or cache a decision about ownership or image bytes.
    static func lookup<Value>(for video: URL, parsed: ParsedMediaTitle, role: LocalArtworkRole,
                              accepting: (URL) -> Value?) -> Value? {
        guard video.isFileURL else { return nil }
        return firstAccepted(LocalArtworkLayout.candidates(video: video, parsed: parsed, role: role), accepting)
    }

    private static func firstAccepted<Value>(_ candidates: [URL], _ accepting: (URL) -> Value?) -> Value? {
        for url in candidates { if let result = accepting(url) { return result } }
        return nil
    }

    /// Nil for anything that is not a local file, and when no candidate exists.
    public func lookup(for video: URL, parsed: ParsedMediaTitle, role: LocalArtworkRole = .poster) -> LocalArtworkMatch? {
        guard video.isFileURL else { return nil }
        let candidates = LocalArtworkLayout.candidates(video: video, parsed: parsed, role: role)
        let directories = Array(Set(candidates.map { $0.deletingLastPathComponent().path })).sorted()
        let key = role.rawValue + "|" + video.standardizedFileURL.path + "|" + (parsed.season.map(String.init) ?? "-") + (parsed.kind == .episode || parsed.kind == .special ? "s" : "f")
        let current = directories.map { (path: $0, modified: fileSystem.directoryModified(at: URL(fileURLWithPath: $0, isDirectory: true))) }
        if let entry = cache[key], entry.directories.count == current.count,
           zip(entry.directories, current).allSatisfy({ $0.path == $1.path && $0.modified == $1.modified }) {
            return entry.match
        }
        // A directory that does not exist cannot hold any candidate: skip its names.
        let existing = Set(current.filter { $0.modified != nil }.map(\.path))
        let found: LocalArtworkMatch? = Self.firstAccepted(candidates) { candidate in
            guard existing.contains(candidate.deletingLastPathComponent().path),
                  let info = fileSystem.info(at: candidate), info.isRegularFile, info.size > 0 else { return nil }
            return LocalArtworkMatch(url: candidate, size: info.size, modified: info.modified)
        }
        if cache.count >= limit { cache.removeAll(keepingCapacity: true) }
        cache[key] = Entry(directories: current, match: found)
        return found
    }

    /// Production poster selection validates the bytes from the same confined file it checked.
    /// The low-level lookup API above remains a cheap stat-only layout probe, not a claim an image decodes.
    func confirmedPoster(for video: URL, parsed: ParsedMediaTitle, keepStamp: String?) -> CatalogArtwork.PosterRead? {
        guard var scope = CatalogArtwork.automaticScope(video, parsed: parsed) else { return nil }
        let key = video.path + "\u{0}" + parsed.kind.rawValue + "\u{0}" + String(parsed.season ?? -1)
        let parent = video.deletingLastPathComponent()
        func stamp() -> String? {
            guard let leaf = scope.sidecars.directoryStamp(parent) else { return nil }
            if parent.path == scope.root.path { return leaf }
            return scope.sidecars.directoryStamp(scope.root).map { leaf + "|" + $0 }
        }
        let before = stamp(), now = ProcessInfo.processInfo.systemUptime
        if let before, let old = confirmedMisses[key], old.stamp == before, now - old.at < 2 {
            return CatalogArtwork.PosterRead()
        }
        let answer = try? CatalogArtwork.checkedPoster(video:video, parsed:parsed, scope:&scope, keepStamp:keepStamp, needStamp:true)
        // Cache only genuinely absent names. Invalid/changing/ambiguous candidates can recover in
        // place without a directory mtime change. Virtual filesystems also get a short maximum TTL.
        if let answer, answer.local == .notFound, let before, stamp() == before {
            if confirmedMisses.count >= limit { confirmedMisses.removeAll(keepingCapacity:true) }
            confirmedMisses[key] = (before,now)
        } else { confirmedMisses.removeValue(forKey:key) }
        return answer
    }

    public func forgetAll() { cache.removeAll(); confirmedMisses.removeAll() }
}

/// Local still reads can be trapped indefinitely in a kernel call on a dead mount. A suspended Swift task
/// does not release that thread. Account for actual dispatch work, not for callers waiting for its answer.
/// The pool is shared by side-cars and the frame's readable check, and is separate from image decoding.
actor StillLocalIOPool {
    static let shared = StillLocalIOPool()
    private static let workers = DispatchQueue(label: "Flayer.Still.LocalBlocking", qos: .utility, attributes: .concurrent)
    private let mounts: @Sendable () -> [NetworkShareBrowser.MountedVolumeInfo]
    private let deadline: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let perVolumeLimit = 2
    private let maxWaiting = 60

    private struct Work {
        let volume: String
        var start: (@Sendable () -> Void)?
        var abandon: (@Sendable () -> Void)?
        let timer: Task<Void, Never>
    }
    private var jobs: [UUID: Work] = [:]
    private var running: [String: Int] = [:]
    private var waiting: [String: [UUID]] = [:]

    init(mounts: @escaping @Sendable () -> [NetworkShareBrowser.MountedVolumeInfo] = { NetworkShareBrowser.systemMounts() },
         deadline: Duration = .seconds(5),
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.mounts = mounts
        self.deadline = deadline
        self.sleep = sleep
    }

    func volumeKey(for url: URL) -> String {
        volume(for: url)
    }

    private func volume(for url: URL) -> String {
        // MNT_NOWAIT mount facts, and lexical path components only. Do not stat the file to choose
        // its pool: that first stat is precisely what can hang. Use one bucket for aliases to a mount.
        let path = url.noFollowPathComponents
        let mount = mounts().filter { path.starts(with: $0.mountPoint.noFollowPathComponents) }
            .max { $0.mountPoint.noFollowPathComponents.count < $1.mountPoint.noFollowPathComponents.count }
        guard let mount else { return "/" }
        return mount.mountSource.isEmpty ? mount.mountPoint.path : mount.mountSource
    }

    func read<Value: Sendable>(at url: URL, _ operation: @escaping @Sendable () -> Value) async -> Value? {
        guard !Task.isCancelled else { return nil }
        let volume = volume(for: url), id = UUID()
        let result: Value? = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Value?, Never>) in
                guard !Task.isCancelled, (waiting[volume]?.count ?? 0) < maxWaiting else {
                    continuation.resume(returning: nil)
                    return
                }
                let sleep = self.sleep, deadline = self.deadline
                let timer = Task { [weak self] in
                    do { try await sleep(deadline) } catch { return }
                    if !Task.isCancelled { await self?.cancel(id) }
                }
                jobs[id] = Work(volume: volume, start: {
                    let value = operation()
                    Task { await self.completed(id) { continuation.resume(returning: value) } }
                }, abandon: { continuation.resume(returning: nil) }, timer: timer)
                waiting[volume, default: []].append(id)
                drain(volume)
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
        return Task.isCancelled ? nil : result
    }

    private func drain(_ volume: String) {
        while (running[volume] ?? 0) < perVolumeLimit, let id = waiting[volume]?.first {
            waiting[volume]?.removeFirst()
            guard var job = jobs[id], let start = job.start else { continue }
            job.start = nil
            jobs[id] = job
            running[volume, default: 0] += 1
            Self.workers.async(execute: start)
        }
        if waiting[volume]?.isEmpty == true { waiting[volume] = nil }
    }

    private func cancel(_ id: UUID) {
        guard var job = jobs[id], let abandon = job.abandon else { return }
        job.timer.cancel()
        job.abandon = nil
        if job.start != nil {
            // Never hand cancelled, queued work to a thread.
            waiting[job.volume]?.removeAll { $0 == id }
            jobs[id] = nil
            if waiting[job.volume]?.isEmpty == true { waiting[job.volume] = nil }
        } else {
            // Its thread may still be blocked in the kernel. The slot remains occupied until it returns.
            jobs[id] = job
        }
        abandon()
    }

    private func completed(_ id: UUID, deliver: @Sendable () -> Void) {
        guard let job = jobs.removeValue(forKey: id) else { return }
        job.timer.cancel()
        if job.abandon != nil { deliver() }
        let count = (running[job.volume] ?? 1) - 1
        running[job.volume] = count == 0 ? nil : count
        drain(job.volume)
    }
}
