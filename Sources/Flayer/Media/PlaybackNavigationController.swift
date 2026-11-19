import Foundation

public enum PlaybackNavigationDirection: Sendable { case previous, next, current }

/// Exact indexed timestamps; no fixed-second approximation for keyframes or subtitle lines.
public actor PlaybackKeyframeIndex {
    private var cache: [String: [Double]] = [:]
    public init() {}
    public func timestamps(for url: URL, videoStreamIndex: Int? = nil) async throws -> [Double] {
        guard url.isFileURL, let probe = BackendToolLocator.executable("ffprobe") else {
            throw FlayerError(category: .unsupportedFormat, message: FL("关键帧定位需要本地媒体和 FFprobe"))
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate.bitPattern ?? 0
        let key = "\(url.resolvingSymlinksInPath().path)|\(attributes[.size] ?? 0)|\(modified)|\(attributes[.systemFileNumber] ?? 0)|\(videoStreamIndex.map(String.init) ?? "v:0")"
        if let hit = cache[key] { return hit }
        let result = try await BackendProcess.run(executable: probe, arguments: ["-v", "error", "-skip_frame", "nokey", "-select_streams", videoStreamIndex.map(String.init) ?? "v:0",
            "-show_frames", "-show_entries", "frame=best_effort_timestamp_time", "-of", "json", url.path], timeout: 180, outputLimit: 16 * 1024 * 1024)
        try Task.checkCancellation()
        guard result.status == 0, let json = try? JSONSerialization.jsonObject(with: result.stdout) as? [String: Any],
              let frames = json["frames"] as? [[String: Any]] else { throw FlayerError(category: .unsupportedFormat, message: FL("无法建立关键帧时间索引")) }
        let values = Array(Set(frames.compactMap { ($0["best_effort_timestamp_time"] as? String).flatMap(Double.init) }.filter { $0.isFinite && $0 >= 0 })).sorted()
        guard !values.isEmpty else { throw FlayerError(category: .unsupportedFormat, message: FL("当前视频没有可定位的关键帧")) }
        if cache.count >= 4 { cache.removeAll() }; cache[key] = values
        return values
    }
}

@MainActor public final class PlaybackNavigationController {
    private weak var owner: PlaybackCoordinator?
    private let keyframes = PlaybackKeyframeIndex()
    private var subtitleIdentity: String?
    private var subtitleURL: URL?
    private var subtitleSignature: String?
    private var cueStarts: [Double] = []
    public init(owner: PlaybackCoordinator) { self.owner = owner }

    @discardableResult public func seekKeyframe(_ direction: PlaybackNavigationDirection) async throws -> Double {
        guard let owner, let source = owner.originalSource?.url, owner.originalSource?.isLocalFile == true, source.isFileURL, owner.model.capabilities.canSeek else { throw unavailable(FL("当前媒体不支持关键帧定位")) }
        let token = owner.generation
        var streamIndex: Int?
        if owner.model.engine == .mpv, let core = owner.mpv {
            let snapshot = await core.playbackSnapshot()
            guard owner.generation == token else { throw CancellationError() }
            guard let selected = snapshot.tracks.first(where: { $0.kind == "video" && $0.selected }), let index = selected.ffIndex else { throw unavailable(FL("当前视频轨没有可索引的流编号")) }
            streamIndex = index
        }
        let times = try await keyframes.timestamps(for: source, videoStreamIndex: streamIndex)
        try Task.checkCancellation()
        guard owner.generation == token else { throw CancellationError() }
        let target = try target(in: times, position: owner.model.position, direction: direction)
        owner.seek(.absolute(target)); return target
    }

    @discardableResult public func seekSubtitle(_ direction: PlaybackNavigationDirection) async throws -> Double {
        guard let owner, owner.model.capabilities.canSeek, let selected = owner.model.selectedTracks[.subtitle] else { throw unavailable(FL("请先选择可导出的文本字幕轨")) }
        let token = owner.generation, identity = "\(owner.generation)|\(selected.raw)"
        var url = subtitleURL
        if subtitleIdentity != identity || url == nil { url = try await owner.exportSubtitleTrack(selected) }
        try Task.checkCancellation()
        guard owner.generation == token, owner.model.selectedTracks[.subtitle] == selected, let url else { throw CancellationError() }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate.bitPattern ?? 0
        let signature = "\(attributes[.size] ?? 0)|\(modified)|\(attributes[.systemFileNumber] ?? 0)"
        if subtitleIdentity != identity || subtitleSignature != signature {
            let document = try SubtitleParser.parse(url: url)
            cueStarts = Array(Set(document.cues.filter { !$0.isComment && !$0.isDrawing }.map(\.start))).sorted()
            subtitleIdentity = identity; subtitleURL = url; subtitleSignature = signature
        }
        let delay = owner.model.subtitleDelay
        let starts = cueStarts.map { max(0, $0 + delay) }
        let target = try target(in: starts, position: owner.model.position, direction: direction)
        owner.seek(.absolute(target)); return target
    }

    private func target(in times: [Double], position: Double, direction: PlaybackNavigationDirection) throws -> Double {
        let target: Double?
        switch direction { case .previous: target = times.last { $0 < position - 0.001 }; case .next: target = times.first { $0 > position + 0.001 }; case .current: target = times.last { $0 <= position + 0.001 } }
        guard let target else { throw unavailable(FL("该方向没有更多定位点")) }; return target
    }
    private func unavailable(_ message: String) -> FlayerError { .init(category: .unsupportedFormat, message: message) }
}
