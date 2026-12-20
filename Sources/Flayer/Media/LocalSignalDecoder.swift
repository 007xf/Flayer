import Foundation
import Darwin

/// An explicit local analysis request. Never opens a stream, playlist, provider URL or model download.
public enum LocalSignalError: Error, Equatable, LocalizedError, Sendable {
    case localFileRequired, sourceChanged, decoderUnavailable, unsupportedMedia, invalidSubtitle
    case insufficientSpeech, ambiguousAlignment, confirmNewSRT, invalidEpisodeGroup

    public var errorDescription: String? {
        switch self {
        case .localFileRequired: return FL("请先选择一个本地文件")
        case .sourceChanged: return FL("字幕未发布，目标已变化或保存操作已取消")
        case .decoderUnavailable: return FL("未找到 FFmpeg")
        case .unsupportedMedia: return FL("无法提取音频。")
        case .invalidSubtitle: return FL("没有找到可编辑的字幕时间戳")
        case .insufficientSpeech: return FL("对白或停顿太少，无法可靠对齐。可手动调整字幕。")
        case .ambiguousAlignment: return FL("不同片段的偏移不一致，没有修改字幕。")
        case .confirmNewSRT: return FL("请选择同格式的新字幕文件，不能覆盖原文件")
        case .invalidEpisodeGroup: return FL("请选择同一剧集、同一版本的三至六个不同分集，且均无章节。")
        }
    }
}

struct SignalFileStamp: Equatable, Sendable {
    let device: dev_t, inode: ino_t, bytes: off_t
    let seconds: Int, nanos: Int

    static func validURL(_ url: URL) -> Bool {
        url.isFileURL && (url.host ?? "").isEmpty && url.query == nil && url.fragment == nil
            && !url.path.isEmpty && !url.path.contains("\0")
    }
    init(_ url: URL) throws {
        guard Self.validURL(url) else { throw LocalSignalError.localFileRequired }
        var s = stat()
        guard Darwin.lstat(url.path, &s) == 0, s.st_mode & S_IFMT == S_IFREG,
              s.st_flags & UInt32(SF_DATALESS) == 0, s.st_size > 0,
              (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true else {
            throw LocalSignalError.localFileRequired
        }
        device = s.st_dev; inode = s.st_ino; bytes = s.st_size
        seconds = s.st_mtimespec.tv_sec; nanos = s.st_mtimespec.tv_nsec
    }
    func check(_ url: URL) throws {
        guard (try? Self(url)) == self else { throw LocalSignalError.sourceChanged }
    }
}

struct SignalFrame: Sendable {
    let db: Float, zcr: Float, lag3: Float, lag7: Float
}
struct SignalWindow: Sendable {
    let startTick: Int, frames: [SignalFrame] // 10 ticks/second
}

struct LocalSignalDecoder: Sendable {
    let ffmpeg: URL, ffprobe: URL
    init() throws {
        var env = ["PATH": "/usr/bin:/opt/homebrew/bin:/usr/local/bin"]
        if ProcessInfo.processInfo.environment["FLAYER_BUNDLED_DEPENDENCIES_ONLY"] == "1" {
            env["FLAYER_BUNDLED_DEPENDENCIES_ONLY"] = "1"
        }
        guard let ffmpeg = BackendToolLocator.executable("ffmpeg", environment: env),
              let ffprobe = BackendToolLocator.executable("ffprobe", environment: env) else {
            throw LocalSignalError.decoderUnavailable
        }
        self.ffmpeg = ffmpeg; self.ffprobe = ffprobe
    }

    private static let demuxers = "mov,matroska,webm,avi,ogg,mp3,wav,flac,aiff"
    private static let restrictions = ["-protocol_whitelist", "file", "-format_whitelist", demuxers]
    private static let environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C", "AV_LOG_FORCE_NOCOLOR": "1"]
    struct Asset: Sendable {
        let file: URL, audioOrdinal: Int, stamp: SignalFileStamp, durationTicks: Int, hasChapters: Bool
    }

    func inspect(_ file: URL, audioOrdinal: Int) async throws -> Asset {
        try Task.checkCancellation()
        let stamp = try SignalFileStamp(file)
        guard (0..<32).contains(audioOrdinal) else { throw LocalSignalError.unsupportedMedia }
        let args = ["-v", "error"] + Self.restrictions + ["-select_streams", "a:\(audioOrdinal)",
            "-show_entries", "format=duration,start_time:stream=index,start_time:chapter=id", "-of", "json", file.path]
        let r = try await BackendProcess.run(executable: ffprobe, arguments: args, timeout: 12, outputLimit: 65536,
                                              killProcessGroup: true, environment: Self.environment)
        try Task.checkCancellation(); try stamp.check(file)
        struct Info: Decodable {
            struct Stream: Decodable { let index: Int; let start_time: String? }
            struct Format: Decodable { let duration: String?; let start_time: String? }
            struct Chapter: Decodable { let id: Int }
            let streams: [Stream]; let format: Format; let chapters: [Chapter]
        }
        guard r.status == 0, let info = try? JSONDecoder().decode(Info.self, from: r.stdout),
              info.streams.count == 1, let audio = info.streams.first,
              let value = info.format.duration.flatMap(Double.init), value.isFinite, (1...36_000).contains(value)
        else { throw LocalSignalError.unsupportedMedia }
        let containerStart = info.format.start_time.flatMap(Double.init) ?? 0
        let audioStart = audio.start_time.flatMap(Double.init) ?? containerStart
        // Raw samples have no presentation timestamps. Decline delayed tracks rather than shift the wrong timeline.
        guard containerStart.isFinite, audioStart.isFinite, abs(audioStart - containerStart) <= 0.10 else {
            throw LocalSignalError.unsupportedMedia
        }
        return Asset(file: file, audioOrdinal: audioOrdinal, stamp: stamp, durationTicks: Int(floor(value * 10)), hasChapters: !info.chapters.isEmpty)
    }

    /// 4 kHz mono signed 16-bit; each window <= 240 s (1.92 MB). No PCM retained by the service.
    func window(_ asset: Asset, startTick: Int, count: Int) async throws -> SignalWindow {
        try Task.checkCancellation(); try asset.stamp.check(asset.file)
        guard startTick >= 0, count > 0, count <= 2400, startTick <= asset.durationTicks - count else {
            throw LocalSignalError.unsupportedMedia
        }
        func seconds(_ ticks: Int) -> String { "\(ticks / 10).\(ticks % 10)" }
        let args = ["-nostdin", "-hide_banner", "-v", "error", "-threads", "1"] + Self.restrictions
            + ["-ss", seconds(startTick), "-i", asset.file.path, "-map", "0:a:\(asset.audioOrdinal)",
               "-t", seconds(count), "-vn", "-sn", "-dn", "-ac", "1", "-ar", "4000", "-c:a", "pcm_s16le",
               "-map_metadata", "-1", "-f", "s16le", "pipe:1"]
        let r = try await BackendProcess.run(executable: ffmpeg, arguments: args, timeout: 35,
            outputLimit: count * 800 + 8192, killProcessGroup: true, environment: Self.environment)
        try Task.checkCancellation(); try asset.stamp.check(asset.file)
        guard r.status == 0, r.stdout.count <= count * 800 + 2, r.stdout.count / 800 >= count - 1 else {
            throw LocalSignalError.unsupportedMedia
        }
        let frames: [SignalFrame] = try r.stdout.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: UInt8.self)
            var out = [SignalFrame](); out.reserveCapacity(samples.count / 800)
            var buffer = [Int32](repeating: 0, count: 400)
            for tick in 0..<(samples.count / 800) {
                if tick % 32 == 0 { try Task.checkCancellation() }
                var power: Int64 = 0, p3: Int64 = 0, p7: Int64 = 0, crossings = 0
                for i in 0..<400 {
                    let offset = tick * 800 + i * 2
                    let x = Int32(Int16(bitPattern: UInt16(samples[offset]) | UInt16(samples[offset+1]) << 8))
                    buffer[i] = x; power += Int64(x) * Int64(x)
                    if i > 0 && ((x < 0) != (buffer[i-1] < 0)) { crossings += 1 }
                    if i >= 3 { p3 += Int64(x) * Int64(buffer[i-3]) }
                    if i >= 7 { p7 += Int64(x) * Int64(buffer[i-7]) }
                }
                let p = Double(max(1, power))
                out.append(.init(db: Float(10 * log10(p / (400.0 * 32768 * 32768))),
                                 zcr: Float(crossings) / 399, lag3: Float(Double(p3) / p), lag7: Float(Double(p7) / p)))
            }
            return out
        }
        return .init(startTick: startTick, frames: frames)
    }
}
