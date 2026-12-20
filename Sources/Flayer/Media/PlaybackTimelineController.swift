import Foundation

public struct PlaybackTimelineSegment: Sendable, Equatable {
    public var source: URL
    public var start: Double
    public var duration: Double?
    public init(source: URL, start: Double = 0, duration: Double? = nil) { self.source = source; self.start = start; self.duration = duration }
}
public struct PlaybackTimeline: Sendable, Equatable {
    public let segments: [PlaybackTimelineSegment]
    public let offsets: [Double]
    public let duration: Double
    public let title: String
    public func sourcePosition(at seconds: Double) -> (url: URL, seconds: Double)? {
        guard seconds.isFinite, seconds >= 0, seconds < duration,
              let index = offsets.lastIndex(where: { $0 <= seconds }) else { return nil }
        return (segments[index].source, segments[index].start + seconds - offsets[index])
    }
}

/// mpv's documented EDL virtual timeline; no full-media copying/transcoding.
/// The private EDL contains local source paths, and is never added to history,
/// the persistent playlist, automatic matching or source-only FFmpeg workflows.
@MainActor public final class PlaybackTimelineController {
    public private(set) var current: PlaybackTimeline?
    public private(set) var currentURL: URL?
    private weak var owner: PlaybackCoordinator?
    private var directory: URL?
    private var pendingTask: Task<PlaybackTimeline, Error>?
    private var pendingSourceURL: URL?
    private var pendingID: UUID?
    var durationProbe: (URL, URL) async throws -> Double? = { probe, source in
        let result = try await BackendProcess.run(executable: probe, arguments: ["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", source.path], timeout: 30, outputLimit: 64 * 1024)
        guard result.status == 0 else { return nil }
        return Double(String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
    public init(owner: PlaybackCoordinator) { self.owner = owner }

    @discardableResult public func open(_ requested: [PlaybackTimelineSegment], title: String = FL("合并播放"), autoplay: Bool = true) async throws -> PlaybackTimeline {
        guard !requested.isEmpty, requested.count <= 256, !title.isEmpty, title.count <= 160,
              !title.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw failure(FL("合并播放最多256段，需要有效标题")) }
        pendingTask?.cancel()
        let id = UUID(); pendingID = id; pendingSourceURL = nil
        let task = Task { @MainActor () throws -> PlaybackTimeline in
            guard let owner = self.owner, let probe = BackendToolLocator.executable("ffprobe") else { throw self.failure(FL("合并播放需要 FFprobe 和 mpv")) }
            var segments: [PlaybackTimelineSegment] = [], offsets: [Double] = [], total = 0.0
            // Open-local only: never reuse durations across requests or after a file replacement.
            struct ProbeKey: Hashable { let url: URL; let size: Int?; let modified: Date?; let identity: AnyHashable? }
            var rawDurations: [ProbeKey: Double] = [:]
            for request in requested {
                try Task.checkCancellation()
                let source = request.source.resolvingSymlinksInPath().standardizedFileURL
                guard source.isFileURL, PlaylistStore.isMediaFile(source),
                      !source.path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                      request.start.isFinite, request.start >= 0,
                      request.duration.map({ $0.isFinite && $0 > 0 }) ?? true,
                      let props = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .fileResourceIdentifierKey]),
                      props.isRegularFile == true else { throw self.failure(FL("合并播放仅接受可访问的本地媒体和有效区间")) }
                let key = ProbeKey(url: source, size: props.fileSize, modified: props.contentModificationDate,
                                   identity: props.fileResourceIdentifier as? AnyHashable)
                let duration: Double
                if let cached = rawDurations[key] { duration = cached }
                else {
                    guard let value = try await self.durationProbe(probe, source), value.isFinite else {
                        throw self.failure(FL("无法读取其中一个本地媒体的时长"))
                    }
                    duration = value
                    if key.modified != nil, key.size != nil, key.identity != nil { rawDurations[key] = duration }
                }
                guard duration > request.start else { throw self.failure(FL("无法读取其中一个本地媒体的时长")) }
                let length = request.duration ?? (duration - request.start)
                guard request.start + length <= duration + 0.001, total + length <= 86400 else { throw self.failure(FL("合并区间超出源时长，或总长度超过24小时")) }
                offsets.append(total); total += length
                segments.append(.init(source: source, start: request.start, duration: length))
            }
            try Task.checkCancellation()
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-Timeline-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let edl = folder.appendingPathComponent("01 合并播放.edl")  // l10n-ignore
            var committed = false
            defer {
                if !committed { owner.unregisterVirtualSource(edl); try? FileManager.default.removeItem(at: folder) }
            }
            var text = "# mpv EDL v0\n"
            for segment in segments {
                // Length is in UTF-8 bytes; commas, percent signs and Unicode
                // cannot inject additional EDL parameters or file entries.
                let path = segment.source.path
                text += "%\(path.utf8.count)%\(path),\(Self.decimal(segment.start)),\(Self.decimal(segment.duration!))\n"
            }
            guard FileManager.default.createFile(atPath: edl.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else { throw self.failure(FL("无法创建私有合并时间线")) }
            owner.registerVirtualSource(edl, title: title)
            self.pendingSourceURL = edl
            let expected = owner.generation &+ 1
            try await owner.open(.init(source: .url(edl), autoplay: autoplay, enginePreference: .mpv))
            try Task.checkCancellation()
            guard self.pendingID == id, owner.generation == expected, owner.originalSource?.url == edl else { throw CancellationError() }
            self.releaseActive()
            let timeline = PlaybackTimeline(segments: segments, offsets: offsets, duration: total, title: title)
            self.current = timeline; self.currentURL = edl; self.directory = folder; committed = true
            return timeline
        }
        pendingTask = task
        defer { if pendingID == id { pendingTask = nil; pendingID = nil; pendingSourceURL = nil } }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }
    public func willOpen(_ source: FlayerOpenRequest.Source) {
        if case .url(let url) = source, url == pendingSourceURL { return }
        pendingTask?.cancel(); pendingTask = nil; pendingID = nil; pendingSourceURL = nil
    }
    /// A normal open releases the old EDL after the new source has become ready.
    public func didSwitchToSource(_ source: URL) { if let currentURL, currentURL != source { releaseActive() } }
    public func close() { pendingTask?.cancel(); pendingID = nil; pendingTask = nil; pendingSourceURL = nil; releaseActive() }
    private func releaseActive() {
        if let currentURL { owner?.unregisterVirtualSource(currentURL) }
        if let directory { try? FileManager.default.removeItem(at: directory) }
        current = nil; currentURL = nil; directory = nil
    }
    private static func decimal(_ value: Double) -> String { String(format: "%.9f", locale: Locale(identifier: "en_US_POSIX"), value) }
    private func failure(_ message: String) -> FlayerError { .init(category: .unsupportedFormat, message: message) }
}
