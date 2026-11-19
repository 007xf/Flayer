import Foundation

/// The helper executables the extractor may use. Missing tools mean "no embedded cover", never an error.
public struct EmbeddedCoverTools: Sendable {
    public var ffprobe: URL?
    public var ffmpeg: URL?

    public init(ffprobe: URL?, ffmpeg: URL?) {
        self.ffprobe = ffprobe
        self.ffmpeg = ffmpeg
    }

    /// The bundled copies (or the development fallbacks `BackendToolLocator` knows about).
    public static func locate() -> EmbeddedCoverTools {
        EmbeddedCoverTools(ffprobe: BackendToolLocator.executable("ffprobe"), ffmpeg: BackendToolLocator.executable("ffmpeg"))
    }
}

public struct EmbeddedCover: Equatable, Sendable {
    public enum Origin: String, Sendable { case attachedPicture, attachment }
    public var data: Data
    public var origin: Origin
}

/// Reads a cover picture that is stored inside a local media file: an attached-picture stream (MP4 cover atom,
/// MP3 / M4A / FLAC cover, and Matroska image attachments, which current ffmpeg exposes the same way) or an
/// older style Matroska attachment named `cover.*`. Uses ffprobe to look and ffmpeg to copy the bytes out; the
/// whole thing has a time limit and a size cap.
public enum EmbeddedCoverExtractor {
    public static let defaultMaximumBytes = ArtworkImageNormalizer.maximumInputBytes
    public static let defaultTimeout: TimeInterval = 15

    private struct Stream {
        var index: Int
        var codecType: String
        var attachedPicture: Bool
        var filename: String
        var mimetype: String
        var extradataSize: Int
    }

    /// The raw bytes of the embedded cover, nil when there is none, when it is bigger than `maximumBytes`, when
    /// the tools are missing, when the file is not a readable local file, or when anything takes too long.
    public static func extract(from url: URL, tools: EmbeddedCoverTools = .locate(), maximumBytes: Int = defaultMaximumBytes,
                               timeout: TimeInterval = defaultTimeout, workFolder: URL = FileManager.default.temporaryDirectory) async -> EmbeddedCover? {
        guard url.isFileURL, let ffprobe = tools.ffprobe, let ffmpeg = tools.ffmpeg,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        func remaining() -> TimeInterval { max(0.2, deadline.timeIntervalSinceNow) }

        guard let listing = try? await BackendProcess.run(
            executable: ffprobe,
            arguments: ["-v", "error", "-print_format", "json", "-show_entries",
                        "stream=index,codec_type,codec_name,extradata_size:stream_disposition=attached_pic:stream_tags=filename,mimetype",
                        "-i", url.path],
            timeout: remaining(), outputLimit: 256 * 1024),
              listing.status == 0, let streams = parseStreams(listing.stdout) else { return nil }

        // Attached pictures first, ones that say they are the cover before the others.
        let pictures = streams.filter { $0.codecType == "video" && $0.attachedPicture }
        let ranked = pictures.sorted { rank($0.filename) < rank($1.filename) }
        if let picture = ranked.first {
            let arguments = ["-hide_banner", "-loglevel", "error", "-nostdin", "-i", url.path, "-map", "0:\(picture.index)",
                             "-c", "copy", "-frames:v", "1", "-f", "image2pipe", "pipe:1"]
            guard let result = try? await BackendProcess.run(executable: ffmpeg, arguments: arguments, timeout: remaining(), outputLimit: maximumBytes),
                  result.status == 0, !result.stdout.isEmpty, result.stdout.count <= maximumBytes else { return nil }
            return EmbeddedCover(data: result.stdout, origin: .attachedPicture)
        }

        // An attachment named cover.* whose size is known up front from the header.
        guard let attachment = streams.first(where: { $0.codecType == "attachment" && isCoverName($0.filename) }),
              attachment.extradataSize > 0, attachment.extradataSize <= maximumBytes else { return nil }
        let folder = workFolder.appendingPathComponent("Flayer-cover-" + UUID().uuidString, isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil else { return nil }
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("cover.bin")
        let arguments = ["-hide_banner", "-loglevel", "error", "-nostdin", "-dump_attachment:\(attachment.index)", output.path,
                         "-i", url.path, "-t", "0", "-f", "null", "-"]
        guard let result = try? await BackendProcess.run(executable: ffmpeg, arguments: arguments, timeout: remaining(), outputLimit: 64 * 1024),
              result.status == 0,
              let size = (try? FileManager.default.attributesOfItem(atPath: output.path)[.size] as? NSNumber)?.intValue,
              size > 0, size <= maximumBytes,
              let handle = try? FileHandle(forReadingFrom: output), let data = try? handle.read(upToCount: maximumBytes + 1), data.count <= maximumBytes else { return nil }
        try? handle.close()
        return EmbeddedCover(data: data, origin: .attachment)
    }

    /// Extraction and validation in one step: the picture, scaled and re-encoded, or nil.
    public static func normalizedCover(from url: URL, tools: EmbeddedCoverTools = .locate(), maximumBytes: Int = defaultMaximumBytes,
                                       timeout: TimeInterval = defaultTimeout) async -> NormalizedArtwork? {
        guard let cover = await extract(from: url, tools: tools, maximumBytes: maximumBytes, timeout: timeout) else { return nil }
        return try? ArtworkImageNormalizer.normalize(cover.data)
    }

    // MARK: Parsing

    private static func parseStreams(_ data: Data) -> [Stream]? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let raw = root["streams"] as? [[String: Any]] else { return nil }
        return raw.compactMap { item in
            guard let index = (item["index"] as? NSNumber)?.intValue, index >= 0, let type = item["codec_type"] as? String else { return nil }
            let disposition = item["disposition"] as? [String: Any]
            let tags = (item["tags"] as? [String: Any]) ?? [:]
            let lowered = Dictionary(uniqueKeysWithValues: tags.map { ($0.key.lowercased(), String(describing: $0.value)) })
            let extradata = (item["extradata_size"] as? NSNumber)?.intValue ?? Int(String(describing: item["extradata_size"] ?? "")) ?? 0
            return Stream(index: index, codecType: type, attachedPicture: ((disposition?["attached_pic"] as? NSNumber)?.intValue ?? 0) == 1,
                          filename: lowered["filename"] ?? "", mimetype: lowered["mimetype"] ?? "", extradataSize: extradata)
        }
    }

    private static func isCoverName(_ filename: String) -> Bool {
        let name = filename.lowercased()
        return name.hasPrefix("cover.") || name.hasPrefix("cover_") || name == "cover"
    }

    private static func rank(_ filename: String) -> Int {
        let name = filename.lowercased()
        if name.hasPrefix("cover") { return 0 }
        if name.hasPrefix("poster") || name.hasPrefix("folder") { return 1 }
        if name.isEmpty { return 2 }
        return 3
    }
}
