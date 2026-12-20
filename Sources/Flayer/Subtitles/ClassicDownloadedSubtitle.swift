import Foundation

enum ClassicDownloadInstallResult: Equatable {
    case loaded, empty, keptExisting

    func status(loaded: String) -> String {
        switch self {
        case .loaded: return loaded
        case .empty: return "Empty subtitle downloaded (no displayable cues)"
        case .keptExisting: return "Downloaded subtitle has no displayable cues; existing subtitles unchanged"
        }
    }
}

extension SubtitleController {
    /// A 2xx response and a filename are not proof of a playable subtitle. Parse the
    /// bytes before touching disk; never clear the previous track if validation or write fails.
    @MainActor
    func installClassicDownload(_ bytes: Data, to file: URL) throws -> ClassicDownloadInstallResult {
        let hint = SubtitleLocator.urlWithSubtitleExtension(file)
        let parsed = SubtitleParser.parse(data: bytes, url: hint, encodingPreference: settings.encoding)
        let displayable = parsed.cues.contains { !$0.isComment && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let fm = FileManager.default
        if !displayable {
            guard Self.recognizedEmptyDownload(parsed, bytes: bytes, hint: hint, encoding: settings.encoding) else {
                throw SubtitleError.noCues
            }
            if document != nil || fm.fileExists(atPath: file.path) { return .keptExisting }
        }
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: file, options: .atomic)
        load(document: parsed, sourceURL: file)
        return displayable ? .loaded : .empty
    }

    /// Empty SRT, header-only WebVTT/script containers and comment-only tracks are
    /// meaningful inputs. A misleading .srt extension on an HTML or JSON body is not.
    private static func recognizedEmptyDownload(_ document: SubtitleDocument, bytes: Data,
                                               hint: URL, encoding: String) -> Bool {
        guard document.format != .unknown else { return false }
        if !document.cues.isEmpty { return true } // timing or parsed comment records, but no display text
        let text = SubtitleTextDecoder.decode(data: bytes, preference: encoding).text
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        if text.isEmpty { return SubtitleFormat(fileExtension: hint.pathExtension) != nil }
        guard !document.warnings.contains(where: { $0.localizedCaseInsensitiveContains("malformed") }) else { return false }
        let head = text.prefix(8192).lowercased()
        switch document.format {
        case .webVTT: return head.split(whereSeparator: \.isWhitespace).first == "webvtt"
        case .ssa, .ass: return head.hasPrefix("[") && head.contains("[events]") && !head.contains("dialogue:")
        case .sami: return head.contains("<sami") && head.contains("</sami>")
        case .youTubeXML: return head.contains("<transcript") && (head.contains("</transcript>") || head.contains("/>"))
        case .subViewer: return head.hasPrefix("[information]") && head.contains("[subtitle]")
        default: return false
        }
    }
}
