import Foundation

/// Whether bytes from the subtitle service, just downloaded or cached earlier, may go to the player.
///
/// The rule keeps the answer of a failing server out of the subtitle cache, where it would be used again on every click.
/// mpv recognises an external subtitle by its content and ignores its name, so the name is not an input here either.
/// A refused file costs another download on the next click. A format that mpv knows and Flayer cannot read is therefore accepted.
///
/// | Content                                                             | Verdict |
/// |---------------------------------------------------------------------|---------|
/// | nothing but white space or a byte order mark                        | refused |
/// | a ZIP, RAR, 7z or tar archive, also one that stores a subtitle uncompressed | refused |
/// | text that starts as JSON does, whatever follows                     | refused |
/// | markup with a SAMI tag, or that starts with a RealText window       | accepted |
/// | markup with a TTML or YouTube tag and one line with a time, however late | accepted |
/// | any other markup, also a subtitle that starts with a tag (mpv refuses it too) | refused |
/// | the WebVTT signature in capitals, an ASS/SSA header on a line of its own (only an initial [Script Info] may have a trailing remark); with or without a cue | accepted |
/// | SubRip, WebVTT without its signature: one line with a time range and a text below it, whatever the text says and also after blank lines | accepted |
/// | MicroDVD, MPL2 (also without an end time), SubViewer 1 and 2, LRC, SBV, JACOsub, AQTitle, MPSub, PJS: one line in that format | accepted |
/// | TMPlayer, VPlayer, Spruce STL: two lines that start with a clock time | accepted |
/// | one line that starts with a clock time: more likely a log or an error | refused |
/// | a VobSub pack or index, a PGS segment                               | accepted |
/// | anything else                                                       | refused |
///
/// The lines are looked for in the first 8192 characters. No parser takes part: the ones for playback read far more than
/// a player accepts, take the words of a line for a format, and can need a minute for a few hundred kilobytes.
enum DownloadedSubtitleContent {
    /// The only way in, because a large file takes about a second: `read` and the check run off the main thread.
    /// Bytes that cannot be read are not a subtitle.
    static func isSubtitle(_ read: @escaping @Sendable () -> Data?) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: read().map(isSubtitle) ?? false)
            }
        }
    }

    private static func isSubtitle(_ bytes: Data) -> Bool {
        if SubtitleParser.isVobSub(bytes) || isPGS(bytes) { return true }
        if isArchive(bytes) { return false }
        let text = SubtitleTextDecoder.decode(data: bytes).text
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        let head = text.prefix(8192).lowercased()

        if text.first == "<" {
            return head.hasPrefix("<window") || head.contains("<sami") || matches(timedText, in: head) > 0 && matches(timedLine, in: text) > 0
        }
        return matches(json, in: head) == 0
            && (text.hasPrefix("WEBVTT") || matches(oneLine, in: head) > 0 || matches(clockLine, in: head) > 1)
    }

    /// An archive that stores a subtitle uncompressed shows its cues to a parser.
    private static func isArchive(_ bytes: Data) -> Bool {
        let signatures: [[UInt8]] = [[0x50, 0x4B, 0x03, 0x04], [0x52, 0x61, 0x72, 0x21], [0x37, 0x7A, 0xBC, 0xAF]] // ZIP, RAR, 7z
        return signatures.contains { bytes.starts(with: $0) } || bytes.dropFirst(257).starts(with: Data("ustar".utf8))
    }

    private static func isPGS(_ bytes: Data) -> Bool {
        let head = [UInt8](bytes.prefix(13)) // "PG", two times, the segment type, its size
        return head.count == 13 && head[0] == 0x50 && head[1] == 0x47 && [0x14, 0x15, 0x16, 0x17, 0x80].contains(head[10])
    }

    // All patterns but `timedLine` meet lower case text.
    private static let json = #"\A(?:\{\s*["}]|\[\s*(?:["\[{\]]|(?:true|false|null|[-+.e\d]+)\s*,))"#
    private static let timedText = #"<(?:tt|transcript|timedtext)[\s>/]"#
    private static let timedLine = #"(?i)<(?:p|text)\s(?:[^<>]*\s)?(?:begin|start|t)\s*=\s*["']"#
    private static let clock = #"\d{1,2}:\d{2}:\d{2}"#
    private static let rangeTime = #"-?\d{1,3}(?:: ?\d{1,2}){1,2}(?:[,.:] ?\d{1,3})?"#
    private static let oneLine = "(?m)^(?:" + [
        #"\[(?:script info|events)\][ \t]*$"#, #"\A(?:\[script info\]|# vobsub index file)"#,
        "[ \\t]*" + rangeTime + "[ \\t]*-->[ \\t]*" + rangeTime + #".*\R\s*\S"#, // SubRip, WebVTT; blank lines between come from line breaks that were converted twice
        #"\{\d+\}\{\d*\}"#, #"\[\d+\]\[\d*\]"#, #"\[\d{1,3}:\d{2}\.\d{1,3}\]"#, // MicroDVD, MPL2, LRC
        "[ \\t]*" + clock + #"\.\d{2,3}(?:,|[ \t]+)"# + clock + #"\.\d{2,3}"#, #"@\d+[ \t]+@\d+"#, // SubViewer 2, SBV and JACOsub, JACOsub in frames
        #"\*+ start script \*+"#, #"-->> ?\d"#, #"format=time[ \t]*$"#, #"[ \t]*\d+,[ \t]*\d+,[ \t]*""# // SubViewer 1, AQTitle, MPSub, PJS
    ].joined(separator: "|") + ")"
    private static let clockLine = "(?m)^" + clock + #"(?:\.\d{1,2})?[:= ]"#

    private static func matches(_ pattern: String, in text: String) -> Int {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return 0 }
        return expression.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }
}
