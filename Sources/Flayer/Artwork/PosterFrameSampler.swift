import Foundation

/// What ffprobe says about the first video stream, as far as picking frames needs it.
public struct PosterVideoInfo: Equatable, Sendable {
    public var width = 0
    public var height = 0
    public var duration: Double = 0
    public var colorTransfer = ""
    public var colorPrimaries = ""
    public var colorSpace = ""
    /// Dolby Vision profile from the stream's side data, when there is one.
    public var dolbyVisionProfile: Int?

    public var hdrTransfer: PosterHDRConversion.Transfer? {
        switch colorTransfer {
        case "smpte2084": return .pq
        case "arib-std-b67": return .hlg
        default: return nil
        }
    }

    /// Dolby Vision profile 5 stores its picture in a private colour space that ordinary conversion shows as
    /// green and purple; frames of such a file are not used.
    public var isUnrenderable: Bool { dolbyVisionProfile == 5 }
}

public enum PosterFrameHandling: Equatable, Sendable {
    case sdr
    case toneMapped(PosterHDRConversion.Transfer)
}

public struct PosterFrameCandidate: Equatable, Sendable {
    public var position: Double
    public var score: FrameScore?
}

public struct PosterFrameChoice: Sendable {
    public var frame: RGBFrame
    public var position: Double
    public var score: FrameScore
    public var handling: PosterFrameHandling
    public var candidates: [PosterFrameCandidate]
}

public enum PosterFrameOutcome: Sendable {
    case chosen(PosterFrameChoice)
    /// No frame could be used; the reason is for reports and tests.
    case none(reason: String, candidates: [PosterFrameCandidate])

    public var choice: PosterFrameChoice? { if case .chosen(let value) = self { return value }; return nil }
}

/// Picks the picture for a generated poster: about five positions across the file, each read as a small frame
/// with the bundled or discovered ffmpeg, scored, the best kept. Independent of where the user stopped watching.
/// HDR (PQ, HLG) frames are tone-mapped here, see `PosterHDRConversion`.
public enum PosterFrameSampler {
    public static let positionFractions: [Double] = [0.12, 0.28, 0.45, 0.62, 0.80]
    /// Used when the container gives no duration.
    public static let fallbackSeconds: [Double] = [4, 12, 25, 45, 70]
    public static let frameWidth = 640
    public static let frameTimeout: TimeInterval = 12
    static let concurrentReads = 3

    /// Size and modification date: what "this version of the file" means for caching.
    public static func fileStamp(of url: URL) -> String {
        // A fresh URL: a URL object keeps the resource values it read first, which go stale when a file is replaced.
        guard url.isFileURL, let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return "" }
        return "\(values.fileSize ?? 0)-\(Int(values.contentModificationDate?.timeIntervalSince1970 ?? 0))"
    }

    public static func choose(from url: URL, tools: EmbeddedCoverTools = .locate(), fractions: [Double] = positionFractions) async -> PosterFrameOutcome {
        guard url.isFileURL, (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            return .none(reason: "not a local file", candidates: [])
        }
        guard let ffprobe = tools.ffprobe, let ffmpeg = tools.ffmpeg else { return .none(reason: "ffmpeg tools unavailable", candidates: []) }
        guard let info = await probe(url, ffprobe: ffprobe) else { return .none(reason: "no video stream", candidates: []) }
        if info.isUnrenderable { return .none(reason: "dolby vision profile 5", candidates: []) }

        let positions: [Double]
        if info.duration > 0.5 { positions = fractions.map { ($0 * info.duration * 1000).rounded() / 1000 } }
        else { positions = fallbackSeconds }
        let handling: PosterFrameHandling = info.hdrTransfer.map { .toneMapped($0) } ?? .sdr

        var frames: [Int: RGBFrame] = [:]
        await withTaskGroup(of: (Int, RGBFrame?).self) { group in
            var next = 0, running = 0
            func launch() {
                let index = next
                next += 1
                running += 1
                group.addTask { (index, await readFrame(url, at: positions[index], info: info, ffmpeg: ffmpeg)) }
            }
            while next < positions.count, running < concurrentReads { launch() }
            while let (index, frame) = await group.next() {
                running -= 1
                if let frame { frames[index] = frame }
                if next < positions.count { launch() }
            }
        }

        var candidates: [PosterFrameCandidate] = []
        var best: (index: Int, frame: RGBFrame, score: FrameScore)?
        for (index, position) in positions.enumerated() {
            guard let raw = frames[index] else { candidates.append(PosterFrameCandidate(position: position, score: nil)); continue }
            let frame = raw.croppingBlackBars()
            let score = PosterFrameScorer.score(frame)
            candidates.append(PosterFrameCandidate(position: position, score: score))
            guard score.isAcceptable, frame.width >= 64, frame.height >= 36 else { continue }
            if best == nil || score.value > best!.score.value { best = (index, frame, score) }
        }
        guard let best else {
            return .none(reason: frames.isEmpty ? "no frame could be read" : "every frame was black, white or flat", candidates: candidates)
        }
        return .chosen(PosterFrameChoice(frame: best.frame, position: positions[best.index], score: best.score, handling: handling, candidates: candidates))
    }

    // MARK: ffprobe

    static func probe(_ url: URL, ffprobe: URL) async -> PosterVideoInfo? {
        let arguments = ["-v", "error", "-select_streams", "v:0", "-print_format", "json",
                         "-show_entries", "stream=width,height,duration,color_transfer,color_primaries,color_space:stream_side_data=dv_profile:format=duration",
                         "-i", url.path]
        guard let result = try? await BackendProcess.run(executable: ffprobe, arguments: arguments, timeout: 20, outputLimit: 256 * 1024),
              result.status == 0 else { return nil }
        return parseProbe(result.stdout)
    }

    static func parseProbe(_ data: Data) -> PosterVideoInfo? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let stream = (root["streams"] as? [[String: Any]])?.first else { return nil }
        func number(_ value: Any?) -> Double? {
            if let n = value as? NSNumber { return n.doubleValue }
            if let s = value as? String { return Double(s) }
            return nil
        }
        var info = PosterVideoInfo()
        info.width = Int(number(stream["width"]) ?? 0)
        info.height = Int(number(stream["height"]) ?? 0)
        guard info.width > 0, info.height > 0 else { return nil }
        let format = root["format"] as? [String: Any]
        let duration = number(format?["duration"]) ?? number(stream["duration"]) ?? 0
        info.duration = duration.isFinite && duration > 0 ? duration : 0
        info.colorTransfer = (stream["color_transfer"] as? String) ?? ""
        info.colorPrimaries = (stream["color_primaries"] as? String) ?? ""
        info.colorSpace = (stream["color_space"] as? String) ?? ""
        for side in (stream["side_data_list"] as? [[String: Any]]) ?? [] {
            if let profile = number(side["dv_profile"]) { info.dolbyVisionProfile = Int(profile) }
        }
        return info
    }

    // MARK: Frames

    static func filter(for info: PosterVideoInfo) -> String {
        // Square pixels first (the display shape of anamorphic files), then at most 640 wide, then a matrix that
        // matches the tags; HD files with no tag are BT.709, which is not swscale's default.
        var scale = "scale='min(\(frameWidth),iw)':-2:flags=bicubic"
        let space = info.colorSpace.lowercased()
        if space.hasPrefix("bt2020") { scale += ":in_color_matrix=bt2020" }
        else if space.isEmpty || space == "unknown" || space == "reserved" { if info.height >= 720 { scale += ":in_color_matrix=bt709" } }
        return "scale=iw*sar:ih,setsar=1," + scale
    }

    static func readFrame(_ url: URL, at seconds: Double, info: PosterVideoInfo, ffmpeg: URL) async -> RGBFrame? {
        let hdr = info.hdrTransfer
        let arguments = ["-hide_banner", "-loglevel", "error", "-nostdin", "-ss", String(format: "%.3f", seconds), "-i", url.path,
                         "-an", "-sn", "-dn", "-frames:v", "1", "-vf", filter(for: info),
                         "-c:v", "ppm", "-pix_fmt", hdr == nil ? "rgb24" : "rgb48be", "-f", "image2pipe", "pipe:1"]
        guard let result = try? await BackendProcess.run(executable: ffmpeg, arguments: arguments, timeout: frameTimeout, outputLimit: 8 * 1024 * 1024),
              result.status == 0, !result.stdout.isEmpty,
              let parsed = RGBFrame.parsePPM(result.stdout) else { return nil }
        if let hdr {
            guard let wide = parsed.wide else { return nil }
            return PosterHDRConversion.toneMap(wide: wide, width: parsed.width, height: parsed.height, transfer: hdr)
        }
        return parsed.frame
    }
}
