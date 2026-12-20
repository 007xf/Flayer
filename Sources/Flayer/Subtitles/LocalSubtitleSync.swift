import Foundation
import Darwin
import CryptoKit

/// Opt-in fixed-offset estimates. Speech-like activity is estimated acoustically; there is no
/// language model, transcription, remote fallback, automatic player delay or file replacement.
public enum LocalSubtitleSync {
    public struct Example: Sendable {
        public let text: String, oldStart: Double, newStart: Double
    }
    public struct Preview: Sendable {
        public let offsetSeconds: Double, correlation: Double, supportingRegions: Int, examples: [Example]
        /// Stable only for this exact input version, selected audio stream and proposed copy.
        public let approvalID: String
        fileprivate let source: URL, asset: LocalSignalDecoder.Asset, sourceStamp: SignalFileStamp
        fileprivate let original: Data, result: Data
    }

    /// Separate from export. Only UTF-8 SRT and the chosen local audio track are examined.
    public static func preview(media: URL, srt: URL, audioOrdinal: Int = 0) async throws -> Preview {
        try Task.checkCancellation()
        guard srt.pathExtension.lowercased() == "srt" else { throw LocalSignalError.invalidSubtitle }
        let stamp = try SignalFileStamp(srt)
        let original = try readSubtitle(srt, stamp)
        guard String(data: original, encoding: .utf8) != nil else { throw LocalSignalError.invalidSubtitle }
        let text = String(decoding: original, as: UTF8.self)
        let timingLines = text.components(separatedBy: "-->").count - 1
        guard (1...6000).contains(timingLines), text.utf8.lazy.filter({ $0 == 10 }).prefix(35001).count <= 35000
        else { throw LocalSignalError.invalidSubtitle }
        let doc = SubtitleParser.parse(text: text, format: .srt)
        guard doc.warnings.isEmpty, doc.cues.count == timingLines,
              doc.cues.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start && $0.end <= 36_012 })
        else { throw LocalSignalError.invalidSubtitle }
        let cues = doc.cues.sorted { $0.start < $1.start }
        guard cues.count >= 8 else { throw LocalSignalError.insufficientSpeech }
        let decoder = try LocalSignalDecoder()
        let asset = try await decoder.inspect(media, audioOrdinal: audioOrdinal)
        guard cues[0].start < Double(asset.durationTicks)/10, let lastEnd = cues.map(\.end).max(),
              lastEnd <= Double(asset.durationTicks)/10 + 12.1 else { throw LocalSignalError.invalidSubtitle }
        // Independent, nonoverlapping evidence near the beginning/middle/end of the authored timeline.
        let count = min(asset.durationTicks, 900)
        var ranges: [Range<Int>] = []
        for i in [cues.count / 6, cues.count / 2, 5 * cues.count / 6] {
            let start = min(max(0, Int(cues[i].start * 10) - count / 2), asset.durationTicks - count)
            let r = start..<(start + count)
            if let previous = ranges.last, previous.upperBound >= r.lowerBound {
                ranges[ranges.count-1] = previous.lowerBound..<max(previous.upperBound, r.upperBound)
            } else { ranges.append(r) }
        }
        var windows = [SignalWindow]()
        for range in ranges {
            var start = range.lowerBound
            while start < range.upperBound {
                let count = min(900, range.upperBound - start)
                windows.append(try await decoder.window(asset, startTick: start, count: count))
                start += count
            }
        }
        let estimate = try correlate(cues.map { $0.start..<$0.end }, windows, duration: asset.durationTicks)
        let offset = Double(estimate.tick)/10
        guard cues[0].start + offset >= 0, lastEnd + offset <= Double(asset.durationTicks)/10 + 0.101
        else { throw LocalSignalError.ambiguousAlignment }
        let adjusted = try SubtitleTimingEditor.adjust(text, format: .srt, using: .init(offset: offset))
        let check = SubtitleParser.parse(text: adjusted, format: .srt)
        guard check.warnings.isEmpty, check.cues.count == doc.cues.count,
              zip(doc.cues, check.cues).allSatisfy({ lhs, rhs in lhs.text == rhs.text
                  && abs(lhs.start + offset - rhs.start) < 0.002 && abs(lhs.end + offset - rhs.end) < 0.002 })
        else { throw LocalSignalError.invalidSubtitle }
        try Task.checkCancellation(); try stamp.check(srt); try asset.stamp.check(media)
        let examples = [0, cues.count/2, cues.count-1].map {
            Example(text: String(cues[$0].text.prefix(240)), oldStart: cues[$0].start, newStart: cues[$0].start + offset)
        }
        var digest = SHA256()
        func include(_ s: String) { digest.update(data: Data(s.utf8)); digest.update(data: Data([0])) }
        include("flayer-subtitle-sync-v1")
        for (file, id) in [(srt,stamp),(media,asset.stamp)] {
            include(file.standardizedFileURL.path)
            include("\(id.device):\(id.inode):\(id.bytes):\(id.seconds):\(id.nanos)")
        }
        include(String(audioOrdinal)); digest.update(data: original); digest.update(data: Data(adjusted.utf8))
        let approvalID = digest.finalize().map { String(format:"%02x",$0) }.joined()
        return Preview(offsetSeconds: offset, correlation: estimate.score, supportingRegions: estimate.regions, examples: examples,
                       approvalID: approvalID, source: srt, asset: asset, sourceStamp: stamp, original: original, result: Data(adjusted.utf8))
    }

    /// Call only after the user accepts a preview and names a new .srt. Publish atomically and never overwrite.
    public static func confirm(_ preview: Preview, to destination: URL) throws {
        try Task.checkCancellation()
        guard SignalFileStamp.validURL(destination), destination.pathExtension.lowercased() == "srt",
              destination.standardizedFileURL != preview.source.standardizedFileURL,
              destination.standardizedFileURL != preview.asset.file.standardizedFileURL else { throw LocalSignalError.confirmNewSRT }
        let parent = destination.deletingLastPathComponent()
        guard (try? parent.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true else {
            throw LocalSignalError.localFileRequired
        }
        try preview.asset.stamp.check(preview.asset.file)
        guard try readSubtitle(preview.source, preview.sourceStamp) == preview.original else { throw LocalSignalError.sourceChanged }
        let scratch = parent.appendingPathComponent(".Flayer-Sync-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let staging = scratch.appendingPathComponent("subtitle.srt")
        guard FileManager.default.createFile(atPath: staging.path, contents: preview.result, attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
        try Task.checkCancellation()
        try BackendFilePublication.moveExclusively(staging, to: destination)
    }

    private static func readSubtitle(_ url: URL, _ stamp: SignalFileStamp) throws -> Data {
        let limit = 2 * 1024 * 1024
        try stamp.check(url)
        guard stamp.bytes <= limit else { throw LocalSignalError.invalidSubtitle }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw LocalSignalError.sourceChanged }
        let f = FileHandle(fileDescriptor: fd, closeOnDealloc: true); defer { try? f.close() }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG,
              opened.st_dev == stamp.device, opened.st_ino == stamp.inode, opened.st_size == stamp.bytes else {
            throw LocalSignalError.sourceChanged
        }
        let data = try f.read(upToCount: limit + 1) ?? Data()
        try stamp.check(url)
        guard data.count == Int(stamp.bytes), data.count <= limit else { throw LocalSignalError.sourceChanged }
        return data
    }

    struct Estimate { let tick: Int, score: Double, regions: Int }
    private struct Slice { let start: Int, speech: [Bool] }
    private struct Counts {
        var tp = 0, tn = 0, fp = 0, fn = 0
        var score: Double? {
            let n = tp+tn+fp+fn
            guard n >= 90, min(tp+fp, tn+fn, tp+fn, tn+fp) >= max(8, n/16) else { return nil }
            let divisor = (Double(tp+fp) * Double(tp+fn) * Double(tn+fp) * Double(tn+fn)).squareRoot()
            return (Double(tp*tn) - Double(fp*fn)) / divisor
        }
        mutating func add(_ c: Counts) { tp += c.tp; tn += c.tn; fp += c.fp; fn += c.fn }
    }
    /// Positive tick moves subtitles later. Distinct maxima, consistent separated regions, sufficient
    /// silence/voice contrast and distinct cue onsets must all agree. Periodic/noisy clips fail closed.
    static func correlate(_ cues: [Range<Double>], _ windows: [SignalWindow], duration: Int) throws -> Estimate {
        let bound = 120
        guard duration >= 340, duration <= 360_000, cues.count >= 8 else { throw LocalSignalError.insufficientSpeech }
        var delta = [Int](repeating: 0, count: duration + 1)
        var onsets = Set<Int>()
        for c in cues where c.lowerBound.isFinite && c.upperBound.isFinite && c.lowerBound >= 0 && c.lowerBound <= 36_012 && c.upperBound <= 36_012 {
            let start = min(duration, Int((c.lowerBound*10).rounded())), end = min(duration, Int((c.upperBound*10).rounded()))
            if end > start { delta[start] += 1; delta[end] -= 1; onsets.insert(start) }
        }
        var n = 0
        let mask = delta.dropLast().map { n += $0; return n > 0 }
        var slices = [Slice]()
        for window in windows where window.frames.count >= 100 {
            let sorted = window.frames.map(\.db).sorted()
            let floor = sorted[sorted.count/8], loud = sorted[sorted.count*4/5]
            guard loud > -54, loud - floor >= 7 else { continue }
            let threshold = max(Float(-55), min(floor + 10, loud - 5))
            // Conservative acoustic proxy, not semantic speech or an engine-provided VAD.
            let voice = window.frames.map { $0.db > threshold && $0.zcr >= 0.018 && $0.zcr <= 0.48 }
            let half = voice.count/2
            for r in [0..<half, half..<voice.count] where r.count >= 90 {
                let absolute = (window.startTick + r.lowerBound)..<(window.startTick + r.upperBound)
                guard onsets.filter({ absolute.contains($0) }).count >= 3,
                      voice[r].filter({ $0 }).count >= max(12,r.count/12),
                      voice[r].filter({ !$0 }).count >= max(12,r.count/12) else { continue }
                slices.append(.init(start: absolute.lowerBound, speech: Array(voice[r])))
            }
        }
        guard slices.count >= 2, let first = slices.first, let last = slices.last,
              last.start - first.start >= 120 else { throw LocalSignalError.insufficientSpeech }
        func counts(_ slice: Slice, _ shift: Int) -> Counts {
            var counts = Counts()
            for i in slice.speech.indices {
                let j = slice.start+i-shift
                guard mask.indices.contains(j) else { continue }
                if slice.speech[i] { if mask[j] { counts.tp += 1 } else { counts.fn += 1 } }
                else { if mask[j] { counts.fp += 1 } else { counts.tn += 1 } }
            }
            return counts
        }
        var total = [Double](), each = slices.map { _ in [Double]() }
        for shift in -bound...bound {
            if shift % 16 == 0 { try Task.checkCancellation() }
            var all = Counts()
            for index in slices.indices {
                let c = counts(slices[index], shift); all.add(c); each[index].append(c.score ?? -1)
            }
            total.append(all.score ?? -1)
        }
        guard let best = total.indices.max(by: { total[$0] < total[$1] }),
              best > 0 && best < total.count-1, total[best] >= 0.48,
              let alternative = total.indices.filter({ abs($0-best) >= 7 }).map({ total[$0] }).max(),
              total[best] - alternative >= 0.075 else { throw LocalSignalError.ambiguousAlignment }
        var supporting = [Int]()
        for i in slices.indices {
            guard let local = each[i].indices.max(by: { each[i][$0] < each[i][$1] }) else { continue }
            if each[i][local] >= 0.47 && abs(local-best) > 5 && each[i][local] - each[i][best] > 0.065 {
                throw LocalSignalError.ambiguousAlignment
            }
            if each[i][best] >= 0.38 && abs(local-best) <= 5 { supporting.append(slices[i].start) }
        }
        guard supporting.count >= 2, supporting.last! - supporting.first! >= 120 else {
            throw LocalSignalError.ambiguousAlignment
        }
        return Estimate(tick: best-bound, score: total[best], regions: supporting.count)
    }
}
