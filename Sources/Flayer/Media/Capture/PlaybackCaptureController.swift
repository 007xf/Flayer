import Combine
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum PlaybackImageFormat: String, Sendable, CaseIterable {
    case png, jpeg, tiff, heic, bmp
    var type: UTType {
        switch self { case .png: return .png; case .jpeg: return .jpeg; case .tiff: return .tiff; case .heic: return .heic; case .bmp: return .bmp }
    }
}
public struct PlaybackSnapshotRequest: Sendable {
    public var destination: URL
    public var format: PlaybackImageFormat
    public var includeSubtitles: Bool
    public var renderedDisplay: Bool
    /// 按调整后的比例保存: display size after aspect correction (false = coded pixel size).
    public var correctAspect: Bool
    public init(destination: URL, format: PlaybackImageFormat = .png, includeSubtitles: Bool = true, renderedDisplay: Bool = false, correctAspect: Bool = true) {
        self.destination = destination; self.format = format; self.includeSubtitles = includeSubtitles; self.renderedDisplay = renderedDisplay
        self.correctAspect = correctAspect
    }
}
public enum PlaybackRecordingFormat: String, Sendable {
    /// Remuxes packets arriving after recording starts. Effects and external audio are not included.
    case nativePackets
    /// Exports the local source interval between start and stop playback positions.
    case mp4, audioM4A, audioWAV
    var fileExtension: String { switch self { case .nativePackets: return "mkv"; case .mp4: return "mp4"; case .audioM4A: return "m4a"; case .audioWAV: return "wav" } }
}
public struct PlaybackRecordingRequest: Sendable {
    public var destination: URL
    public var format: PlaybackRecordingFormat
    public init(destination: URL, format: PlaybackRecordingFormat = .mp4) { self.destination = destination; self.format = format }
}
public struct PlaybackFrameExportRequest: Sendable {
    public var destinationFolder: URL
    public var times: [Double]
    public var maxPixelWidth: Int
    public var format: PlaybackImageFormat
    public var contactSheetColumns: Int?
    public init(destinationFolder: URL, times: [Double], maxPixelWidth: Int = 640,
                format: PlaybackImageFormat = .png, contactSheetColumns: Int? = nil) {
        self.destinationFolder = destinationFolder; self.times = times; self.maxPixelWidth = maxPixelWidth
        self.format = format; self.contactSheetColumns = contactSheetColumns
    }
}
public enum PlaybackRecordingState: Equatable, Sendable {
    case idle, recording, exporting, saved(URL), cancelled, failed(String)
}

/// Additive backend API. Every output is staged privately and published without replacing files.
/// Source-interval exports intentionally retain source pixels, rather than implying display filters are baked in.
@MainActor public final class PlaybackCaptureController: ObservableObject {
    @Published public private(set) var state: PlaybackRecordingState = .idle
    @Published public private(set) var progress: Double = 0
    private let avCapture = CaptureService()
    private weak var owner: PlaybackCoordinator?
    private struct Recording {
        let request: PlaybackRecordingRequest
        let source: URL
        let generation: UInt64
        let position: Double
        let directory: URL
        let staging: URL
        let core: MPVBackend?
        let videoIndex: Int?
        let audioIndex: Int?
    }
    private var recording: Recording?
    private var exportTaskID: UUID?
    private var frameTaskID: UUID?
    private var cleanupTaskID: UUID?
    private var exportTask: Task<URL, Error>?
    // A packet finalizer owns the file. Reusing mpv must wait for stream close, not for ffprobe or publication.
    private var packetClose: Task<Void, Error>?
    private var frameTask: Task<[URL], Error>?
    private var cleanupTask: Task<Void, Never>?
    private var job = UUID()
    private var starting = false
    /// Test barrier after mpv has relinquished the packet file; absent in normal playback.
    var didClosePacketStream: (@MainActor (URL) async -> Void)?
    public init(owner: PlaybackCoordinator) { self.owner = owner }
    public var supportsRenderedSnapshot: Bool { owner?.model.engine == .mpv && owner?.configuration.softwareRendering == false }
    public var hasActiveJobs: Bool { starting || recording != nil || exportTask != nil || frameTask != nil }
    public var isRecording: Bool { state == .recording }
    var isFinishingPackets: Bool { packetClose != nil && state == .exporting }

    public func snapshot(_ request: PlaybackSnapshotRequest) async throws -> URL {
        guard let owner, owner.model.capabilities.canSnapshot else { throw failure(FL("当前媒体没有可截图的视频画面")) }
        try validateDestination(request.destination, extension: request.format.rawValue)
        let token = owner.generation
        let directory = try stagingDirectory(beside: request.destination)
        defer { try? FileManager.default.removeItem(at: directory) }
        let png = directory.appendingPathComponent("frame.png")
        if owner.model.engine == .mpv, let core = owner.mpv {
            if request.renderedDisplay {
                guard !owner.configuration.softwareRendering else { throw failure(FL("显示效果截图需要 OpenGL 显示面")) }
                guard request.includeSubtitles || owner.model.selectedTracks[.subtitle] == nil else { throw failure(FL("显示效果截图保留当前已显示的字幕，请选择源画面截图以排除字幕")) }
                let bounds = owner.videoView.convertToBacking(owner.videoView.bounds)
                let size = await core.playbackSnapshot()
                let width = bounds.width > 1 ? Int(bounds.width.rounded()) : size.width
                let height = bounds.height > 1 ? Int(bounds.height.rounded()) : size.height
                guard (1...8192).contains(width), (1...8192).contains(height), width * height <= 33_554_432 else { throw failure(FL("显示画面尺寸超出截图限制")) }
                let frame = try core.renderer.readFrame(width: width, height: height)
                try frame.writePNG(to: png)
            } else if !request.correctAspect {
                try await gpuSourceSnapshot(core: core, owner: owner, to: png, includeSubtitles: request.includeSubtitles, coded: true)
            } else {
                do { try await core.snapshot(to: png, includeSubtitles: request.includeSubtitles) }
                catch is CancellationError { throw CancellationError() }
                catch {
                    // Zero-copy VideoToolbox frames cannot use mpv's software screenshot (libswscale has no
                    // videotoolbox input) and the VO path needs advanced render control, which could stall the
                    // core while the layer is hidden. Read the frame back through the GL renderer instead.
                    try await gpuSourceSnapshot(core: core, owner: owner, to: png, includeSubtitles: request.includeSubtitles)
                }
            }
        } else {
            // AVFoundation's source image generator does not render text overlays.
            guard !request.includeSubtitles || owner.model.selectedTracks[.subtitle] == nil else {
                throw failure(FL("AVFoundation 截图不能合成字幕，请切换 mpv 或关闭截图字幕"))
            }
            var settings = CaptureSettings(); settings.snapshotFolder = directory.path
            let captured = try await avCapture.snapshot(from: owner.avEngine.player, settings: settings)
            if captured != png { try FileManager.default.moveItem(at: captured, to: png) }
        }
        try Task.checkCancellation()
        guard owner.generation == token else { throw CancellationError() }
        let output = directory.appendingPathComponent("output." + request.format.rawValue)
        let image = try readImage(png)
        try writeImage(image, to: output, format: request.format)
        try publish(output, to: request.destination)
        owner.snapshotDidSave(request.destination)
        return request.destination
    }

    public func startRecording(_ request: PlaybackRecordingRequest) async throws {
        guard !starting else { throw failure(FL("正在启动录制")) }
        guard recording == nil, exportTask == nil else { throw failure(FL("请先结束当前录制并打开媒体")) }
        starting = true
        defer { starting = false }
        let startJob = UUID(); job = startJob
        await awaitCleanup()
        guard recording == nil, exportTask == nil, let owner, let source = owner.originalSource else { throw failure(FL("请先结束当前录制并打开媒体")) }
        try validateDestination(request.destination, extension: request.format.fileExtension)
        guard source.kind != .virtual else {
            throw failure(source.isMergedTimeline ? FL("合并时间线不支持源片段录制，请对原始媒体分别导出") : FL("媒体服务器的流不支持录制"))
        }
        guard request.format == .nativePackets || source.isLocalFile else { throw failure(FL("网络直播请使用原始数据包 MKV 录制")) }
        if request.format != .nativePackets, BackendToolLocator.executable("ffmpeg") == nil { throw failure(FL("未找到 FFmpeg")) }
        let token = owner.generation
        let directory = try stagingDirectory(beside: request.destination)
        let staging = directory.appendingPathComponent("record." + request.format.fileExtension)
        var core: MPVBackend?, video: Int?, audio: Int?
        do {
            if owner.model.engine == .mpv, let native = owner.mpv {
                let snapshot = await native.playbackSnapshot()
                guard owner.generation == token, job == startJob else { throw CancellationError() }
                guard !snapshot.tracks.contains(where: { $0.selected && $0.external && $0.kind == "audio" }) else {
                    throw failure(FL("录制暂不支持外部音轨；请切回媒体内音轨"))
                }
                video = snapshot.tracks.first(where: { $0.selected && $0.kind == "video" })?.ffIndex
                audio = snapshot.tracks.first(where: { $0.selected && $0.kind == "audio" })?.ffIndex
                if request.format == .nativePackets { core = native }
            }
            if request.format == .nativePackets {
                guard let core else { throw failure(FL("数据包录制需要 mpv 内核")) }
                try await core.setProperty("stream-record", string: staging.path)
                guard owner.generation == token, job == startJob, !Task.isCancelled else {
                    try? await core.setProperty("stream-record", string: ""); throw CancellationError()
                }
            }
            guard owner.generation == token, job == startJob, !Task.isCancelled else { throw CancellationError() }
            recording = .init(request: request, source: source.url, generation: token, position: owner.model.position,
                              directory: directory, staging: staging, core: core, videoIndex: video, audioIndex: audio)
            state = .recording; progress = 0
        } catch { try? FileManager.default.removeItem(at: directory); throw error }
    }

    public func stopRecording() async throws -> URL? {
        guard let record = recording, let owner else { return nil }
        recording = nil; state = .exporting
        let id = UUID(); job = id
        let end = owner.model.position
        let close = record.core.map { core in Task<Void, Error> { try await core.setProperty("stream-record", string: "") } }
        packetClose = close
        let task = Task { @MainActor () throws -> URL in
            if let close {
                try await close.value
                if let didClose = self.didClosePacketStream { await didClose(record.staging) }
            } else {
                guard owner.generation == record.generation, end.isFinite, end > record.position + 0.04, end - record.position <= 21600 else {
                    throw self.failure(FL("录制区间无效；定位或切换媒体会取消当前录制"))
                }
                guard let ffmpeg = BackendToolLocator.executable("ffmpeg") else { throw self.failure(FL("未找到 FFmpeg")) }
                var args = ["-hide_banner", "-nostdin", "-loglevel", "error", "-i", record.source.path,
                            "-ss", String(record.position), "-t", String(end - record.position)]
                if record.request.format == .mp4 {
                    args += ["-map", record.videoIndex.map { "0:\($0)" } ?? "0:v:0?", "-map", record.audioIndex.map { "0:\($0)" } ?? "0:a:0?",
                             "-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-movflags", "+faststart"]
                } else {
                    args += ["-map", record.audioIndex.map { "0:\($0)" } ?? "0:a:0", "-vn", "-c:a", record.request.format == .audioWAV ? "pcm_s16le" : "aac"]
                }
                args += ["-map_metadata", "-1", "-sn", "-n", record.staging.path]
                let result = try await BackendProcess.run(executable: ffmpeg, arguments: args, timeout: 10800)
                guard result.status == 0 else { throw self.failure(FL("录制片段导出失败，媒体或输出编码可能不受支持")) }
            }
            try Task.checkCancellation()
            try await self.validateMedia(record.staging)
            try Task.checkCancellation()
            try self.publish(record.staging, to: record.request.destination)
            return record.request.destination
        }
        exportTask = task; exportTaskID = id
        defer { if exportTaskID == id { exportTask = nil; exportTaskID = nil; packetClose = nil } }
        do {
            // A player command can be torn down on close or quit. Only an explicit recording cancel
            // should discard already captured packets. Interval encodes still belong to playback.
            let output = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: {
                if close == nil { task.cancel() }
            })
            try? FileManager.default.removeItem(at: record.directory)
            if job == id { state = .saved(output); progress = 1 }
            return output
        } catch {
            var reported = error
            if close != nil, !task.isCancelled, FileManager.default.fileExists(atPath: record.staging.path) {
                let relative = record.directory.lastPathComponent + "/" + record.staging.lastPathComponent
                let notice = FL("录制未能完成，已在所选文件夹中保留暂存文件：") + "\n" + relative
                reported = failure([(error as? FlayerError)?.message, notice].compactMap { $0 }.joined(separator: "\n"))
            } else { try? FileManager.default.removeItem(at: record.directory) }
            if job == id { state = reported is CancellationError ? .cancelled : .failed(reported.localizedDescription) }
            throw reported
        }
    }

    /// Called synchronously before seek, close, engine/track changes. Cleanup is awaited before the next open/record.
    public func invalidate() {
        frameTask?.cancel()
        avCapture.clearSnapshotOutput(from: owner?.avEngine.player.currentItem)
        guard packetClose == nil else { return }
        exportTask?.cancel()
        let previous = cleanupTask, current = recording
        let wasActive = recording != nil || exportTask != nil || frameTask != nil
        recording = nil; job = UUID(); if wasActive { state = .cancelled }
        cleanupTaskID = UUID()
        cleanupTask = Task {
            await previous?.value
            if let core = current?.core { try? await core.setProperty("stream-record", string: "") }
            if let current { try? FileManager.default.removeItem(at: current.directory) }
        }
    }
    func playbackWillChange(waitForSave: Bool = false) async {
        guard let close = packetClose else { await cancelRecording(); return }
        let save = exportTask, frames = frameTask
        invalidate()
        _ = try? await close.value
        if waitForSave { _ = try? await save?.value }
        _ = try? await frames?.value
        await awaitCleanup()
    }

    public func cancelRecording() async {
        packetClose = nil
        let oldExport = exportTask, exportID = exportTaskID
        let oldFrames = frameTask, frameID = frameTaskID
        invalidate()
        if let oldExport { _ = try? await oldExport.value }
        if exportTaskID == exportID { exportTask = nil; exportTaskID = nil }
        if let oldFrames { _ = try? await oldFrames.value }
        if frameTaskID == frameID { frameTask = nil; frameTaskID = nil }
        await awaitCleanup()
    }
    private func awaitCleanup() async {
        while let task = cleanupTask {
            let id = cleanupTaskID
            await task.value
            if cleanupTaskID == id { cleanupTask = nil; cleanupTaskID = nil }
        }
    }

    /// Independent source decoding never seeks the playing engine. No subtitles or display filters are baked in.
    public func exportFrames(_ request: PlaybackFrameExportRequest) async throws -> [URL] {
        guard frameTask == nil, owner?.originalSource?.isLocalFile == true, let source = owner?.originalSource?.url, source.isFileURL else { throw failure(FL("批量截图需要本地媒体，且一次只运行一个任务")) }
        guard !request.times.isEmpty, request.times.count <= 200, request.times.allSatisfy({ $0.isFinite && $0 >= 0 }),
              (16...3840).contains(request.maxPixelWidth), request.contactSheetColumns.map({ (1...10).contains($0) }) ?? true else {
            throw failure(FL("批量截图参数无效：最多 200 帧，宽度 16–3840，联系表最多 10 列"))
        }
        guard request.destinationFolder.isFileURL, let ffmpeg = BackendToolLocator.executable("ffmpeg") else { throw failure(FL("请选择本地输出文件夹并安装 FFmpeg")) }
        let task = Task { @MainActor () throws -> [URL] in
            let destination = request.destinationFolder.appendingPathComponent("01 帧导出 " + UUID().uuidString, isDirectory: true)  // l10n-ignore
            let directory = try self.stagingDirectory(beside: destination)
            defer { try? FileManager.default.removeItem(at: directory) }
            var names: [String] = [], images: [CGImage] = []
            var pixels = 0
            for (index, time) in request.times.enumerated() {
                try Task.checkCancellation()
                let raw = directory.appendingPathComponent(".frame.png")
                let result = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-nostdin", "-loglevel", "error", "-ss", String(time), "-i", source.path,
                    "-map", "0:v:0", "-frames:v", "1", "-vf", "scale=min(\(request.maxPixelWidth)\\,iw):-2", "-y", raw.path], timeout: 60)
                guard result.status == 0 else { throw self.failure(FL("无法解码指定时间的视频帧")) }
                let image = try self.readImage(raw)
                if request.contactSheetColumns != nil {
                    pixels += image.width * image.height
                    guard pixels <= 48_000_000 else { throw self.failure(FL("联系表像素总量超过 4800 万，请减少帧数或宽度")) }
                    images.append(image)
                }
                let name = String(format: "%03d %.3f.%@", index + 1, time, request.format.rawValue)
                try self.writeImage(image, to: directory.appendingPathComponent(name), format: request.format)
                try FileManager.default.removeItem(at: raw)
                names.append(name); self.progress = Double(index + 1) / Double(request.times.count)
            }
            if let columns = request.contactSheetColumns {
                let sheet = try self.contactSheet(images, columns: columns)
                let name = "00 联系表." + request.format.rawValue  // l10n-ignore
                try self.writeImage(sheet, to: directory.appendingPathComponent(name), format: request.format); names.append(name)
            }
            try Task.checkCancellation()
            try BackendFilePublication.moveExclusively(directory, to: destination)
            return names.map { destination.appendingPathComponent($0) }
        }
        let frameID = UUID(); frameTaskID = frameID; frameTask = task
        defer { if frameTaskID == frameID { frameTask = nil; frameTaskID = nil } }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }
    private func validateMedia(_ url: URL) async throws {
        guard let probe = BackendToolLocator.executable("ffprobe") else { throw failure(FL("未找到 FFprobe，无法验证录制结果")) }
        let result = try await BackendProcess.run(executable: probe, arguments: ["-v", "error", "-show_entries", "stream=codec_type", "-of", "json", url.path], timeout: 20)
        guard result.status == 0, let json = try? JSONSerialization.jsonObject(with: result.stdout) as? [String: Any],
              let streams = json["streams"] as? [[String: Any]], streams.contains(where: { ["video", "audio"].contains($0["codec_type"] as? String ?? "") }) else {
            throw failure(FL("录制结果没有可解码的音视频数据"))
        }
        guard let ffmpeg = BackendToolLocator.executable("ffmpeg") else { throw failure(FL("未找到 FFmpeg，无法验证录制解码")) }
        let video = streams.contains { $0["codec_type"] as? String == "video" }
        let arguments = ["-hide_banner", "-nostdin", "-v", "error", "-i", url.path, "-map", video ? "0:v:0" : "0:a:0"]
            + (video ? ["-frames:v", "1"] : ["-t", "0.2"])
            + ["-f", "framecrc", "-"]
        let decoded = try await BackendProcess.run(executable: ffmpeg, arguments: arguments, timeout: 30, outputLimit: 256 * 1024)
        let packets = String(decoding: decoded.stdout, as: UTF8.self).split(separator: "\n").filter { !$0.hasPrefix("#") && $0.split(separator: ",").count >= 6 }
        guard decoded.status == 0, !packets.isEmpty else { throw failure(FL("录制文件只有头信息或无法解码，未保存无效结果")) }
    }
    /// Source-resolution frame rendered by the GPU renderer (display size after aspect correction).
    private func gpuSourceSnapshot(core: MPVBackend, owner: PlaybackCoordinator, to png: URL, includeSubtitles: Bool, coded: Bool = false) async throws {
        guard !owner.configuration.softwareRendering else { throw failure(FL("软件渲染模式无法截取硬件解码画面，请关闭硬件解码后重试")) }
        let native = try await core.propertySnapshot(["dwidth", "dheight", "width", "height", "sub-visibility", "secondary-sub-visibility"])
        var width = Int(native.values[coded ? "width" : "dwidth"]?.double ?? 0), height = Int(native.values[coded ? "height" : "dheight"]?.double ?? 0)
        if width <= 0 || height <= 0 {
            let snapshot = await core.playbackSnapshot()
            width = snapshot.width; height = snapshot.height
        }
        guard width > 0, height > 0 else { throw failure(FL("当前没有可截图的视频画面")) }
        let scale = min(1, 8192 / Double(max(width, height)), (33_554_432 / Double(width * height)).squareRoot())
        width = max(1, Int((Double(width) * scale).rounded())); height = max(1, Int((Double(height) * scale).rounded()))
        let primary = native.values["sub-visibility"]?.bool ?? true
        let secondary = native.values["secondary-sub-visibility"]?.bool ?? true
        let hide = !includeSubtitles && (primary || secondary)
        if hide {
            try await core.setProperty("sub-visibility", flag: false)
            try? await core.setProperty("secondary-sub-visibility", flag: false)
        }
        let result = Result { try core.renderer.readFrame(width: width, height: height) }
        if hide {
            try? await core.setProperty("sub-visibility", flag: primary)
            try? await core.setProperty("secondary-sub-visibility", flag: secondary)
        }
        try result.get().writePNG(to: png)
    }

    private func validateDestination(_ url: URL, extension suffix: String) throws {
        guard url.isFileURL, url.pathExtension.lowercased() == suffix, !FileManager.default.fileExists(atPath: url.path) else { throw failure(FL("输出扩展名应为 .\(suffix)，且不能覆盖已有文件")) }
    }
    private func stagingDirectory(beside destination: URL) throws -> URL {
        let parent = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let url = parent.appendingPathComponent(".Flayer-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }
    private func publish(_ staging: URL, to destination: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staging.path)
        try BackendFilePublication.moveExclusively(staging, to: destination)
    }
    private func readImage(_ url: URL) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...16384).contains(width), (1...16384).contains(height), width * height <= 48_000_000,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw failure(FL("没有读到有效视频帧")) }; return image
    }
    private func writeImage(_ image: CGImage, to url: URL, format: PlaybackImageFormat) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, format.type.identifier as CFString, 1, nil) else { throw failure(FL("系统不支持所选图片格式")) }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw failure(FL("图片写入失败")) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    private func contactSheet(_ images: [CGImage], columns requestedColumns: Int) throws -> CGImage {
        guard let first = images.first else { throw failure(FL("没有可合成的截图")) }
        let columns = min(requestedColumns, images.count)
        let width = first.width, height = images.map(\.height).max() ?? first.height
        let rows = (images.count + columns - 1) / columns
        guard width * columns * height * rows <= 48_000_000 else { throw failure(FL("联系表像素总量超过 4800 万")) }
        guard let context = CGContext(data: nil, width: width * columns, height: height * rows, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw failure(FL("联系表内存不足")) }
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1); context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        for (index, image) in images.enumerated() { context.draw(image, in: CGRect(x: (index % columns) * width, y: (rows - 1 - index / columns) * height, width: image.width, height: image.height)) }
        guard let output = context.makeImage() else { throw failure(FL("联系表合成失败")) }; return output
    }
    private func failure(_ message: String) -> FlayerError { .init(category: .unsupportedFormat, message: message) }
}
