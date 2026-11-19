import Combine
import Darwin
import Foundation

public enum PlaybackSubtitleEditingState: Equatable, Sendable {
    case idle, exporting, converting, loadingResult(URL), saved(URL)
    /// A published user output is retained even if loading was superseded.
    case cancelled(URL?)
    case failed(String)
}

/// Additive backend API for the currently selected text subtitle. Timing edits
/// retain the source document's authored syntax and always create a new file.
@MainActor public final class PlaybackSubtitleEditingController: ObservableObject {
    @Published public private(set) var state: PlaybackSubtitleEditingState = .idle
    public private(set) var lastPublishedURL: URL?
    private weak var owner: PlaybackCoordinator?
    private var task: Task<URL, Error>?
    private var taskID: UUID?
    private var fence: MPVPropertyTransactionFence?
    private var job = UUID()
    public init(owner: PlaybackCoordinator) { self.owner = owner }
    deinit { fence?.cancel(); task?.cancel() }
    public var isExporting: Bool { task != nil }
    public var canExportTiming: Bool { unavailableReason == nil }
    public var unavailableReason: String? {
        guard let owner, owner.originalSource?.isLocalFile == true, owner.model.live == nil else { return FL("字幕时间编辑需要真实的本地媒体，直播和合并时间线暂不支持") }
        guard owner.model.engine == .mpv, owner.mpv != nil else { return FL("请切换至 mpv 内核后编辑当前字幕轨") }
        guard let selected = owner.model.selectedTracks[.subtitle],
              let track = owner.model.tracks.first(where: { $0.id == selected }) else { return FL("请先选择文本字幕轨") }
        let codec = track.codec?.lowercased() ?? ""
        guard Self.textCodecs.contains(codec) else { return FL("该字幕轨是图像或不支持的格式，需要先转换为文本字幕") }
        if track.isExternal && !["ass", "ssa", "subrip", "srt", "webvtt"].contains(codec) { return FL("保留格式的外挂字幕时间编辑支持 ASS、SSA、SRT 和 WebVTT") }
        return nil
    }

    public func cancel() {
        fence?.cancel(); task?.cancel(); job = UUID()
        if task != nil { state = .cancelled(lastPublishedURL) }
    }

    /// The media command service can atomically relocate a validated private
    /// output after an explicitly confirmed replacement. Keep progress truthful.
    func didRelocatePublishedOutput(from source: URL, to destination: URL) {
        guard lastPublishedURL == source else { return }
        lastPublishedURL = destination
        if state == .saved(source) { state = .saved(destination) }
        else if state == .cancelled(source) { state = .cancelled(destination) }
    }

    func didAbandonStagedOutput(_ source: URL) {
        guard lastPublishedURL == source else { return }
        lastPublishedURL = nil
        if state == .cancelled(source) { state = .cancelled(nil) }
        else if state == .saved(source) { state = .failed(FL("字幕未发布，目标已变化或保存操作已取消")) }
    }

    /// Useful before presenting a save dialog. Embedded text uses the existing
    /// exporter's ASS/SRT format; external documents retain their extension.
    public func suggestedFileExtension() async throws -> String {
        guard let owner, let core = owner.mpv, let selected = owner.model.selectedTracks[.subtitle],
              unavailableReason == nil, let raw = Int(selected.raw) else { throw Self.failure(unavailableReason ?? FL("当前字幕不可编辑")) }
        let token = owner.generation
        let snapshot = try await core.propertySnapshot(["sid", "track-list", "path"])
        try Task.checkCancellation()
        guard owner.generation == token, owner.mpv === core, owner.model.selectedTracks[.subtitle] == selected,
              snapshot.strings["path"] == owner.originalSource?.url.path, snapshot.values["sid"]?.double == Double(raw),
              let track = snapshot.values["track-list"]?.items.first(where: { $0["type"].text == "sub" && $0["id"].double == Double(raw) }),
              let codec = track["codec"].text?.lowercased(), Self.textCodecs.contains(codec) else { throw CancellationError() }
        if track["external"].bool == true {
            guard let path = track["external-filename"].text else { throw Self.failure(FL("无法确定外挂字幕源格式")) }
            let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
            guard let format = SubtitleFormat(fileExtension: ext), [.ass, .ssa, .srt, .webVTT].contains(format) else { throw Self.failure(FL("保留格式的时间编辑支持 ASS、SSA、SRT 和 WebVTT")) }
            return ext
        }
        return ["ass", "ssa"].contains(codec) ? "ass" : "srt"
    }

    @discardableResult public func exportTiming(adjustment: SubtitleTimingAdjustment, destination: URL,
                                               loadResult: Bool = true) async throws -> URL {
        try Task.checkCancellation()
        guard let owner, let core = owner.mpv, let selected = owner.model.selectedTracks[.subtitle],
              unavailableReason == nil else { throw Self.failure(unavailableReason ?? FL("当前字幕不可编辑")) }
        guard destination.isFileURL, !destination.path.contains("\0"),
              !FileManager.default.fileExists(atPath: destination.path) else { throw Self.failure(FL("请选择不存在的新字幕文件，不能覆盖已有文件")) }
        cancel()
        let id = UUID(), token = owner.generation, fence = MPVPropertyTransactionFence()
        job = id; self.fence = fence; state = .exporting; lastPublishedURL = nil
        let operation = Task { [weak self] () throws -> URL in
            guard let self else { throw CancellationError() }
            return try await self.perform(owner: owner, core: core, selected: selected, token: token, id: id,
                                          fence: fence, adjustment: adjustment, destination: destination, loadResult: loadResult)
        }
        task = operation; taskID = id
        do {
            let result = try await withTaskCancellationHandler(operation: { try await operation.value }, onCancel: { fence.cancel(); operation.cancel() })
            try Task.checkCancellation()
            guard job == id, !fence.isCancelled, owner.generation == token else { throw CancellationError() }
            if taskID == id { task = nil; taskID = nil; self.fence = nil }
            state = .saved(result)
            return result
        } catch {
            if taskID == id { task = nil; taskID = nil; self.fence = nil }
            let superseded: Bool
            if case MPVBackendError.superseded = error { superseded = true } else { superseded = false }
            if job == id {
                if error is CancellationError || superseded || fence.isCancelled || owner.generation != token {
                    state = .cancelled(lastPublishedURL)
                } else { state = .failed(FL("字幕时间编辑失败，请检查所选轨道、时间参数和输出位置")) }
            }
            if error is CancellationError || superseded || fence.isCancelled || owner.generation != token { throw CancellationError() }
            throw error
        }
    }

    private func perform(owner: PlaybackCoordinator, core: MPVBackend, selected: FlayerTrackID, token: UInt64, id: UUID,
                         fence: MPVPropertyTransactionFence, adjustment: SubtitleTimingAdjustment,
                         destination: URL, loadResult: Bool) async throws -> URL {
        try check(owner, core: core, selected: selected, token: token, id: id, fence: fence)
        let before = try await core.propertySnapshot(["sid", "track-list", "path"])
        try check(owner, core: core, selected: selected, token: token, id: id, fence: fence)
        guard before.strings["path"] == owner.originalSource?.url.path else { throw CancellationError() }
        guard let raw = Int(selected.raw), before.values["sid"]?.double == Double(raw),
              let native = before.values["track-list"]?.items.first(where: { $0["type"].text == "sub" && $0["id"].double == Double(raw) }),
              Self.textCodecs.contains(native["codec"].text?.lowercased() ?? "") else { throw Self.failure(FL("字幕轨道已变化或不是可编辑的文本字幕，请重新选择")) }
        let source = try await owner.exportSubtitleTrack(selected)
        try check(owner, core: core, selected: selected, token: token, id: id, fence: fence)
        guard source.standardizedFileURL != destination.standardizedFileURL,
              let format = SubtitleFormat(fileExtension: source.pathExtension), [.ass, .ssa, .srt, .webVTT].contains(format),
              source.pathExtension.lowercased() == destination.pathExtension.lowercased() else { throw Self.failure(FL("请选择与导出源格式相同的新 ASS、SSA、SRT 或 WebVTT 文件")) }
        let directory = destination.deletingLastPathComponent().appendingPathComponent(".Flayer-SubtitleTiming-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let privateSource = directory.appendingPathComponent("source." + source.pathExtension)
        let privateOutput = directory.appendingPathComponent("output." + source.pathExtension)
        state = .converting
        let worker = Task.detached(priority: .userInitiated) {
            try Self.copyRegularSource(source, to: privateSource)
            try Task.checkCancellation()
            try SubtitleTimingEditor.export(source: privateSource, destination: privateOutput, adjustment: adjustment)
            try Task.checkCancellation()
        }
        try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
        try check(owner, core: core, selected: selected, token: token, id: id, fence: fence)
        let ready = try await core.propertySnapshot(["sid"], expectedGeneration: before.generation)
        try check(owner, core: core, selected: selected, token: token, id: id, fence: fence)
        guard ready.values["sid"]?.double == Double(raw) else { throw CancellationError() }
        // No suspension between the final owner check and atomic publication.
        // A later cancellation must retain this explicitly requested user file.
        try BackendFilePublication.moveExclusively(privateOutput, to: destination)
        lastPublishedURL = destination
        if !loadResult { return destination }
        state = .loadingResult(destination)
        try check(owner, core: core, selected: selected, token: token, id: id, fence: fence)
        try await core.loadSubtitle(url: destination, expectedGeneration: before.generation,
                                    expectedPrimarySubtitleID: raw, fence: fence)
        try Task.checkCancellation()
        guard job == id, !fence.isCancelled, owner.generation == token, owner.mpv === core else { throw CancellationError() }
        return destination
    }

    private func check(_ owner: PlaybackCoordinator, core: MPVBackend, selected: FlayerTrackID,
                       token: UInt64, id: UUID, fence: MPVPropertyTransactionFence) throws {
        try Task.checkCancellation()
        guard job == id, !fence.isCancelled, owner.generation == token, owner.mpv === core,
              owner.model.engine == .mpv, owner.model.selectedTracks[.subtitle] == selected,
              owner.originalSource?.isLocalFile == true else { throw CancellationError() }
    }
    private static let textCodecs: Set<String> = ["ass", "ssa", "subrip", "srt", "webvtt", "mov_text", "text", "ttml", "sami"]
    private nonisolated static func failure(_ message: String) -> FlayerError { .init(category: .unsupportedFormat, message: message) }

    /// The editor reads a private regular-file copy, never a changing external
    /// path or FIFO. Source replacements/modifications are rejected before use.
    private nonisolated static func copyRegularSource(_ source: URL, to destination: URL) throws {
        guard source.isFileURL else { throw failure(FL("字幕源必须是本地普通文件")) }
        let descriptor = source.path.withCString { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC) }
        guard descriptor >= 0 else { throw failure(FL("无法读取字幕源文件")) }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? input.close() }
        var before = stat(), after = stat(), pathAfter = stat()
        guard fstat(descriptor, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_size > 0,
              before.st_size <= SubtitleTranslationService.maximumInputBytes else { throw failure(FL("字幕源不是普通文件、为空或超过大小限制")) }
        guard FileManager.default.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw failure(FL("无法创建私有字幕副本")) }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var remaining = before.st_size
        while remaining > 0 {
            try Task.checkCancellation()
            guard let data = try input.read(upToCount: Int(min(65536, remaining))), !data.isEmpty else { throw failure(FL("字幕源在读取时发生变化")) }
            try output.write(contentsOf: data); remaining -= Int64(data.count)
        }
        guard fstat(descriptor, &after) == 0, stat(source.path, &pathAfter) == 0,
              sameFile(before, after), sameFile(before, pathAfter) else { throw failure(FL("字幕源在读取时发生变化")) }
    }
    private nonisolated static func sameFile(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
        a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
        a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }
}
