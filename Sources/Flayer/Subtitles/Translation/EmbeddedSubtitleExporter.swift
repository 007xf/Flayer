import Foundation

/// Exports the engine's real FFmpeg stream index, never the displayed ordinal.
/// Bitmap PGS/VobSub tracks remain playable through libass/mpv but require a
/// separate OCR workflow for translation and are explicitly rejected here.
public actor EmbeddedSubtitleExporter {
    public let ffmpegExecutable: URL
    public let temporaryDirectory: URL
    public init(ffmpegExecutable: URL? = nil, temporaryDirectory: URL? = nil) throws {
        let executable = ffmpegExecutable ?? BackendToolLocator.executable("ffmpeg")
        guard let executable, executable.isFileURL,
              FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw FlayerError(category: .liveDependencyMissing, message: FL("未找到 FFmpeg，无法导出内嵌字幕。"), recoveries: [.installDependency("ffmpeg")])
        }
        self.ffmpegExecutable = executable
        self.temporaryDirectory = temporaryDirectory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("Flayer-Subtitles-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: self.temporaryDirectory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
    }
    public func export(mediaURL: URL, streamIndex: Int, codec: String, displayName: String = FL("内嵌字幕")) async throws -> URL {
        guard mediaURL.isFileURL, FileManager.default.fileExists(atPath: mediaURL.path), (0...1024).contains(streamIndex) else {
            throw FlayerError(category: .unsupportedFormat, message: FL("内嵌字幕导出需要可访问的本地媒体文件和有效轨道。"))
        }
        let normalized = codec.lowercased()
        let isASS = ["ass", "ssa"].contains(normalized)
        guard isASS || ["subrip", "srt", "webvtt", "mov_text", "text", "ttml", "sami"].contains(normalized) else {
            throw FlayerError(category: .unsupportedFormat, message: FL("该字幕轨是图像或不支持的格式，需要先 OCR 后才能翻译。"))
        }
        let format = isASS ? "ass" : "srt"
        let stem = mediaURL.deletingPathExtension().lastPathComponent
        let destination = temporaryDirectory.appendingPathComponent(stem + ".track-\(streamIndex)." + UUID().uuidString + "." + format)
        let staging = temporaryDirectory.appendingPathComponent(".extract-" + UUID().uuidString + "." + format)
        defer { try? FileManager.default.removeItem(at: staging) }
        let arguments = ["-hide_banner", "-nostdin", "-loglevel", "error", "-y", "-i", mediaURL.path,
                         "-map", "0:\(streamIndex)", "-c:s", isASS ? "copy" : "srt", staging.path]
        let result = try await BackendProcess.run(executable: ffmpegExecutable, arguments: arguments,
                                                  timeout: 120, outputLimit: 1024 * 1024)
        try Task.checkCancellation()
        guard result.status == 0, let size = (try? staging.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
              size > 0, size <= SubtitleTranslationService.maximumInputBytes else {
            throw FlayerError(category: .unsupportedFormat, message: FL("内嵌字幕未能导出，文件或字幕轨可能不受支持。"))
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staging.path)
        try FileManager.default.moveItem(at: staging, to: destination)
        return destination
    }
    public func clearTemporaryExports() throws {
        let files = try FileManager.default.contentsOfDirectory(at: temporaryDirectory, includingPropertiesForKeys: nil)
        for file in files { try FileManager.default.removeItem(at: file) }
    }
}
