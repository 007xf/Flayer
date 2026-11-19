import Foundation

public struct SubtitleTimingAdjustment: Sendable {
    public var scale: Double
    public var offset: Double
    public init(scale: Double = 1, offset: Double = 0) { self.scale = scale; self.offset = offset }
    /// Only event boundaries change. ASS animation/karaoke tags remain byte-for-byte intact.
    public static func frameRate(source: Double, target: Double, offset: Double = 0) throws -> Self {
        guard source.isFinite, target.isFinite, (1...240).contains(source), (1...240).contains(target) else { throw error(FL("字幕帧率必须在 1–240 之间")) }
        return .init(scale: source / target, offset: offset)
    }
}

/// Lexical edit: retains line endings, BOM, styles, comments, cue identifiers and override tags.
/// Rejecting negative/invalid intervals avoids silently truncating or dropping authored content.
public enum SubtitleTimingEditor {
    public static func adjust(_ text: String, format: SubtitleFormat, using adjustment: SubtitleTimingAdjustment) throws -> String {
        guard text.utf8.count <= SubtitleTranslationService.maximumInputBytes, adjustment.scale.isFinite,
              adjustment.offset.isFinite, (0.01...100).contains(adjustment.scale) else { throw error(FL("字幕时间调整参数无效")) }
        let original = text as NSString
        var edits: [(NSRange, String)] = []
        func replacement(_ range: NSRange, ass: Bool) throws -> String {
            let raw = original.substring(with: range)
            guard let time = SubtitleTime.parseTimestamp(raw) else { throw error(FL("字幕含有无效时间戳")) }
            let value = time * adjustment.scale + adjustment.offset
            guard value.isFinite, value >= 0, value <= 3_599_999 else { throw error(FL("调整会产生负数或超出范围的时间，请修改偏移量")) }
            if value == time { return raw }
            if ass { return SubtitleTime.formatASS(value) }
            let ms = Int((value * 1000).rounded()), hours = ms / 3_600_000, minutes = ms / 60_000 % 60, seconds = ms / 1000 % 60
            let separator = raw.contains(",") ? "," : "."
            return raw.split(separator: ":").count == 2 && ms < 3_600_000
                ? String(format: "%02d:%02d%@%03d", ms / 60_000, seconds, separator, ms % 1000)
                : String(format: "%02d:%02d:%02d%@%03d", hours, minutes, seconds, separator, ms % 1000)
        }
        func validateInterval(start: NSRange, end: NSRange, ass: Bool) throws {
            guard let beforeStart = SubtitleTime.parseTimestamp(original.substring(with: start)),
                  let beforeEnd = SubtitleTime.parseTimestamp(original.substring(with: end)), beforeEnd > beforeStart,
                  let afterStart = SubtitleTime.parseTimestamp(try replacement(start, ass: ass)),
                  let afterEnd = SubtitleTime.parseTimestamp(try replacement(end, ass: ass)), afterEnd > afterStart else {
                throw error(FL("字幕开始/结束时间无效，或舍入后区间已塌缩"))
            }
        }
        switch format {
        case .ass, .ssa:
            var inEvents = false, fields = ["layer", "start", "end", "style", "name", "marginl", "marginr", "marginv", "effect", "text"]
            let lines = try NSRegularExpression(pattern: #"(?m)^[^\r\n]*"#).matches(in: text, range: NSRange(location: 0, length: original.length))
            for match in lines {
                let line = original.substring(with: match.range), trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("[") { inEvents = trimmed.lowercased() == "[events]"; continue }
                guard inEvents else { continue }
                if trimmed.lowercased().hasPrefix("format:") {
                    fields = trimmed.dropFirst(7).split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }; continue
                }
                guard let colon = line.firstIndex(of: ":"), ["dialogue", "comment"].contains(line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()) else { continue }
                guard let startIndex = fields.firstIndex(of: "start"), let endIndex = fields.firstIndex(of: "end") else { throw error(FL("ASS Events 缺少 Start/End 字段")) }
                // Text must be last to avoid treating commas inside override tags as fields.
                guard fields.last == "text" else { throw error(FL("ASS Text 字段位置不受支持")) }
                let payload = line.index(after: colon), prefix = line[..<payload].utf16.count
                let components = line[payload...].split(separator: ",", maxSplits: fields.count - 1, omittingEmptySubsequences: false)
                guard components.count == fields.count else { throw error(FL("ASS 事件字段数量无效")) }
                var timingRanges: [Int: NSRange] = [:]
                var offset = match.range.location + prefix
                for (index, component) in components.enumerated() {
                    let raw = String(component), leading = raw.prefix { $0.isWhitespace }.utf16.count
                    let value = raw.trimmingCharacters(in: .whitespaces)
                    if index == startIndex || index == endIndex {
                        let range = NSRange(location: offset + leading, length: value.utf16.count)
                        timingRanges[index] = range
                        edits.append((range, try replacement(range, ass: true)))
                    }
                    offset += raw.utf16.count + 1
                }
                guard let start = timingRanges[startIndex], let end = timingRanges[endIndex] else { throw error(FL("ASS 缺少时间字段")) }
                try validateInterval(start: start, end: end, ass: true)
            }
        case .srt, .webVTT:
            let pattern = #"(?m)^([ \t]*)(\d{1,3}:\d{2}:\d{2}[,.]\d{3}|\d{2}:\d{2}\.\d{3})([ \t]+-->[ \t]+)(\d{1,3}:\d{2}:\d{2}[,.]\d{3}|\d{2}:\d{2}\.\d{3})"#
            for match in try NSRegularExpression(pattern: pattern).matches(in: text, range: NSRange(location: 0, length: original.length)) {
                try validateInterval(start: match.range(at: 2), end: match.range(at: 4), ass: false)
                for index in [2, 4] { let range = match.range(at: index); edits.append((range, try replacement(range, ass: false))) }
            }
        default: throw error(FL("保留源格式的时间编辑目前支持 ASS、SSA、SRT 和 WebVTT"))
        }
        guard !edits.isEmpty else { throw error(FL("没有找到可编辑的字幕时间戳")) }
        let output = NSMutableString(string: text)
        for (range, replacement) in edits.sorted(by: { $0.0.location > $1.0.location }) { output.replaceCharacters(in: range, with: replacement) }
        return output as String
    }
    public static func export(source: URL, destination: URL, adjustment: SubtitleTimingAdjustment) throws {
        guard source.isFileURL, destination.isFileURL, source.standardizedFileURL != destination.standardizedFileURL,
              let format = SubtitleFormat(fileExtension: source.pathExtension), destination.pathExtension.lowercased() == source.pathExtension.lowercased() else { throw error(FL("请选择同格式的新字幕文件，不能覆盖原文件")) }
        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        guard ((attributes[.size] as? NSNumber)?.intValue ?? Int.max) <= SubtitleTranslationService.maximumInputBytes else { throw error(FL("字幕文件过大")) }
        let data = try Data(contentsOf: source)
        guard String(data: data, encoding: .utf8) != nil else { throw error(FL("请先将字幕转为 UTF-8 后进行保留格式的编辑")) }
        // Foundation's encoding initializer consumes a UTF-8 BOM. Validate
        // strictly above, then decode without dropping authored scalar bytes.
        let text = String(decoding: data, as: UTF8.self)
        let result = try adjust(text, format: format, using: adjustment)
        let directory = destination.deletingLastPathComponent().appendingPathComponent(".Flayer-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let staging = directory.appendingPathComponent("subtitle")
        FileManager.default.createFile(atPath: staging.path, contents: Data(result.utf8), attributes: [.posixPermissions: 0o600])
        try BackendFilePublication.moveExclusively(staging, to: destination)
    }
}

private func error(_ message: String) -> FlayerError { .init(category: .unsupportedFormat, message: message) }
