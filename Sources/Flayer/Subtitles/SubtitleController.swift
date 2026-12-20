import Foundation
import AVFoundation

/// Errors surfaced by the subtitle subsystem.
public enum SubtitleError: LocalizedError {
    case unreadable(URL)
    case noCues
    case unsupportedFormat(String)
    case transcriptionUnavailable
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unreadable(let url): return "Cannot read subtitle " + url.lastPathComponent
        case .noCues: return "No subtitle cues found"
        case .unsupportedFormat(let ext): return "Unsupported subtitle format: " + ext
        case .transcriptionUnavailable: return "Speech recognition is not available on this Mac"
        case .writeFailed(let reason): return "Saving subtitles failed: " + reason
        }
    }
}

/// Subtitle engine used by AppState and the player UI.
///
/// Owns the active subtitle document, current cue lookup with user delay,
/// styling values for the renderer, external subtitle auto-matching, embedded
/// track selection, import/export and AI transcription hooks.
@MainActor
public final class SubtitleController: ObservableObject {
    // MARK: Published state

    @Published public private(set) var cues: [SubtitleCue] = []
    // Max end time in each balanced interval; searches the latest active cue without a lookback cap.
    private var cueEndTree: [Double] = []
    // Presentation cues may be sorted and omit comments. Retain their original
    // document positions so a text-only translation needn't rebuild the timing tree.
    private var sourceCueIndices: [Int] = []
    private(set) var documentRevision: UInt64 = 0
    var onDocumentRevisionChanged: (() -> Void)?

    private func advanceDocumentRevision() {
        documentRevision &+= 1
        onDocumentRevisionChanged?()
    }
    @Published public private(set) var currentText: String = ""
    @Published public private(set) var currentCue: SubtitleCue?
    @Published public private(set) var styles: [SubtitleStyle] = []
    @Published public private(set) var format: SubtitleFormat = .unknown
    @Published public private(set) var externalURL: URL?
    @Published public private(set) var document: SubtitleDocument?
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var delay: Double = 0
    @Published public private(set) var selectedEmbeddedTrack: Int?
    @Published public private(set) var isTranscribing: Bool = false
    @Published public private(set) var transcriptionProgress: Double = 0
    @Published public var settings: SubtitleSettings

    // MARK: Callbacks

    /// Implemented by the playback layer: select/deselect an embedded subtitle
    /// track on the current AVPlayerItem (nil = subtitles off).
    public var onEmbeddedTrackSelected: ((Int?) -> Void)?
    /// Fired when the cue list changes (UI can refresh the subtitle list).
    public var onCuesChanged: (() -> Void)?

    // MARK: Private

    private var lastTime: Double = 0
    private weak var associatedAsset: AVAsset?
    private var activeTranscriber: AITranscriber?

    public init() {
        self.settings = SubtitleSettings()
        self.delay = 0
    }

    // MARK: Loading

    /// Loads an external subtitle file for the given media asset.
    public func load(url: URL, for asset: AVAsset) {
        associatedAsset = asset
        load(url: url)
    }

    /// Alias matching the original task contract.
    public func load(subtitleURL: URL, for asset: AVAsset) {
        load(url: subtitleURL, for: asset)
    }

    public func load(url: URL) {
        do {
            let parsed = SubtitleParser.parse(data: try Data(contentsOf: url),
                                              url: SubtitleLocator.urlWithSubtitleExtension(url),
                                              encodingPreference: settings.encoding)
            apply(document: parsed, sourceURL: url)
            Log.subtitles.info("Loaded subtitle \(url.lastPathComponent, privacy: .public) (\(parsed.cues.count) cues)")
        } catch {
            errorMessage = error.localizedDescription
            Log.subtitles.error("Subtitle load failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Loads a parsed document (used by extensions / AI transcription).
    public func load(document: SubtitleDocument, sourceURL: URL? = nil) {
        apply(document: document, sourceURL: sourceURL)
    }

    /// Loads subtitle content from a string (clipboard / extension download).
    public func load(text: String, format: SubtitleFormat, sourceURL: URL? = nil) {
        var parsed = SubtitleParser.parse(text: text, format: format)
        if parsed.format == .unknown { parsed.format = format }
        apply(document: parsed, sourceURL: sourceURL)
    }

    /// Auto-matches and loads an external subtitle placed next to the media.
    @discardableResult
    public func autoLoad(for mediaURL: URL, preferredLanguage: String? = nil) -> URL? {
        let language = preferredLanguage ?? Locale.current.language.languageCode?.identifier ?? ""
        guard let match = SubtitleLocator.bestMatch(for: mediaURL, preferredLanguage: language) else { return nil }
        load(url: match)
        return match
    }

    public func unload() {
        advanceDocumentRevision()
        sourceCueIndices = []
        cueEndTree = []
        cues = []
        currentText = ""
        currentCue = nil
        styles = []
        format = .unknown
        externalURL = nil
        document = nil
        errorMessage = nil
        lastTime = 0
        onCuesChanged?()
    }

    // MARK: Playback sync

    /// Called by AppState on every player time update.
    public func update(time: Double) {
        lastTime = time
        guard !cues.isEmpty else {
            if !currentText.isEmpty { currentText = "" }
            if currentCue != nil { currentCue = nil }
            return
        }
        guard let cue = cue(at: time) else {
            if !currentText.isEmpty { currentText = "" }
            if currentCue != nil { currentCue = nil }
            return
        }
        if currentCue?.id != cue.id || currentCue?.start != cue.start {
            currentCue = cue
            currentText = cue.text
        }
    }

    /// Cue shown at the given player time, applying the user subtitle delay.
    public func cue(at time: Double) -> SubtitleCue? {
        cueIndex(at: time - delay).map { cues[$0] }
    }

    /// Cue at the raw subtitle timeline position (delay not applied).
    public func rawCue(at time: Double) -> SubtitleCue? {
        cueIndex(at: time).map { cues[$0] }
    }

    public func cueIndex(at time: Double) -> Int? {
        guard !cues.isEmpty else { return nil }
        var low = 0
        var high = cues.count - 1
        var best: Int?
        while low <= high {
            let middle = (low + high) / 2
            if cues[middle].start <= time {
                best = middle
                low = middle + 1
            } else {
                high = middle - 1
            }
        }
        guard let best, time.isFinite, !cueEndTree.isEmpty else { return nil }
        func latest(_ node: Int, _ lo: Int, _ hi: Int) -> Int? {
            guard lo <= best, cueEndTree[node] > time else { return nil }
            if lo == hi { return lo }
            let mid = (lo + hi) / 2
            return latest(node * 2 + 1, mid + 1, hi) ?? latest(node * 2, lo, mid)
        }
        return latest(1, 0, cueEndTree.count / 2 - 1)
    }

    // MARK: Delay

    /// Positive values show subtitles later (classic subtitle delay +/-).
    public func adjustDelay(by delta: Double) {
        setDelay(delay + delta)
    }

    public func setDelay(_ value: Double) {
        delay = max(-600, min(600, value))
        settings.timeOffsetSeconds = delay
        refreshCurrentCue()
    }

    public func resetDelay() {
        setDelay(0)
    }

    private func refreshCurrentCue() {
        guard !cues.isEmpty else {
            currentText = ""
            currentCue = nil
            return
        }
        let cue = cue(at: lastTime)
        currentCue = cue
        currentText = cue?.text ?? ""
    }

    // MARK: Settings / styling

    public func apply(settings: SubtitleSettings) {
        self.settings = settings
        if abs(delay - settings.timeOffsetSeconds) > 0.001 {
            delay = settings.timeOffsetSeconds
        }
        refreshCurrentCue()
    }

    public var hasSubtitles: Bool { !cues.isEmpty }

    public var duration: Double { cues.map(\.end).max() ?? 0 }

    /// Effective rendering values for the current cue (or a specific one).
    /// videoHeight lets ASS fonts scale from script pixels (PlayResY) to points.
    public func renderStyle(for cue: SubtitleCue? = nil, videoHeight: Double = 0) -> SubtitleRenderStyle {
        var style = SubtitleRenderStyle()
        style.fontName = settings.fontName
        style.fontSize = settings.fontSize
        style.primaryColor = SubtitleColor(hex: settings.primaryColor)
        style.outlineColor = SubtitleColor(hex: settings.outlineColor)
        style.outlineWidth = settings.outlineWidth
        style.shadow = settings.shadow
        style.shadowOffset = max(1, settings.outlineWidth * 0.8)
        style.marginBottom = settings.bottomMargin
        style.marginLeft = 40
        style.marginRight = 40
        style.opacity = settings.opacity
        style.lineSpacing = settings.lineSpacing
        style.strokeOnly = settings.strokeOnly
        style.playResX = document?.playResX ?? 0
        style.playResY = document?.playResY ?? 0
        style.isASS = settings.assRendering && (format == .ass || format == .ssa)

        guard settings.assRendering, let cue else {
            if let cue, cue.alignment != 0 { style.alignment = cue.alignment }
            return style
        }
        let styleName = cue.styleName
        guard let assStyle = styles.first(where: { $0.name.caseInsensitiveCompare(styleName) == .orderedSame })
                ?? styles.first(where: { $0.name.caseInsensitiveCompare("Default") == .orderedSame }) else {
            if cue.alignment != 0 { style.alignment = cue.alignment }
            return style
        }
        if !assStyle.fontName.isEmpty { style.fontName = assStyle.fontName }
        style.bold = assStyle.bold
        style.italic = assStyle.italic
        style.underline = assStyle.underline
        if assStyle.primaryColor.alpha > 0.01 { style.primaryColor = assStyle.primaryColor }
        if assStyle.outlineColor.alpha > 0.01 { style.outlineColor = assStyle.outlineColor }
        style.outlineWidth = assStyle.outline
        style.shadow = assStyle.shadow > 0
        style.shadowOffset = max(1, assStyle.shadow)
        style.alignment = cue.alignment != 0 ? cue.alignment : assStyle.alignment
        if assStyle.marginLeft > 0 { style.marginLeft = assStyle.marginLeft }
        if assStyle.marginRight > 0 { style.marginRight = assStyle.marginRight }
        if assStyle.marginVertical > 0 { style.marginBottom = assStyle.marginVertical }
        if videoHeight > 0, let playResY = document?.playResY, playResY > 0 {
            style.fontSize = assStyle.fontSize * videoHeight / playResY
        } else if assStyle.fontSize > 0, abs(assStyle.fontSize - 20) > 0.01 {
            style.fontSize = max(10, settings.fontSize * (assStyle.fontSize / 20))
        }
        return style
    }

    // MARK: Embedded tracks

    /// Selects an embedded subtitle track index (nil disables embedded subtitles).
    public func selectEmbeddedTrack(index: Int) {
        advanceDocumentRevision()
        selectedEmbeddedTrack = index
        onEmbeddedTrackSelected?(index)
        Log.subtitles.info("Selected embedded subtitle track \(index)")
    }

    public func disableEmbeddedTrack() {
        advanceDocumentRevision()
        selectedEmbeddedTrack = nil
        onEmbeddedTrackSelected?(nil)
    }

    /// Lists embedded subtitle tracks of an asset (used by the track menu).
    public func embeddedSubtitleTracks(in asset: AVAsset) async -> [MediaTrack] {
        let tracks = (try? await asset.loadTracks(withMediaType: .subtitle)) ?? []
        var result: [MediaTrack] = []
        for (index, track) in tracks.enumerated() {
            var info = MediaTrack(id: index, kind: .subtitle)
            if let language = try? await track.load(.languageCode) { info.language = language ?? "" }
            result.append(info)
        }
        return result
    }

    // MARK: Editing / AI results

    /// Updates text only. Keep the original cue ordering, comments, ASS fields,
    /// document metadata and interval index. Do not partially translate a track.
    @discardableResult
    func applyTranslatedLines(_ lines: [String]) -> Bool {
        guard var doc = document, !lines.isEmpty,
              lines.count == cues.count, lines.count == sourceCueIndices.count else { return false }
        var display = cues
        for i in lines.indices {
            display[i].text = lines[i]
            doc.cues[sourceCueIndices[i]].text = lines[i]
        }
        advanceDocumentRevision()
        document = doc
        cues = display
        refreshCurrentCue()
        onCuesChanged?()
        return true
    }

    public func replaceCues(_ newCues: [SubtitleCue], format: SubtitleFormat = .srt) {
        var document = SubtitleDocument(format: format, cues: newCues, styles: styles)
        if self.document != nil {
            document.playResX = self.document?.playResX ?? 0
            document.playResY = self.document?.playResY ?? 0
        }
        apply(document: document, sourceURL: externalURL)
    }

    public func appendCues(_ newCues: [SubtitleCue]) {
        var combined = cues + newCues
        combined = combined.enumerated().sorted { lhs, rhs in
            if lhs.element.start == rhs.element.start { return lhs.offset < rhs.offset }
            return lhs.element.start < rhs.element.start
        }.enumerated().map { offset, pair in
            var cue = pair.element
            cue.id = offset
            return cue
        }
        replaceCues(combined)
    }

    public func removeCue(id: Int) {
        replaceCues(cues.filter { $0.id != id })
    }

    // MARK: Export / save

    /// Serializes the current cues. ASS/SSA are converted to SRT on export.
    public func export(format exportFormat: SubtitleFormat? = nil) -> String {
        let target = exportFormat ?? (format == .unknown ? .srt : format)
        switch target {
        case .ass, .ssa:
            return exportASS()
        case .webVTT:
            return exportVTT()
        default:
            return exportSRT()
        }
    }

    public func exportSRT() -> String {
        var lines: [String] = []
        for (index, cue) in cues.enumerated() {
            lines.append("\(index + 1)")
            lines.append(SubtitleTime.formatSRT(cue.start) + " --> " + SubtitleTime.formatSRT(cue.end))
            lines.append(cue.text)
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    public func exportVTT() -> String {
        var lines = ["WEBVTT", ""]
        if let title = document?.title, !title.isEmpty { lines[0] = "WEBVTT - " + title }
        for (index, cue) in cues.enumerated() {
            lines.append("\(index + 1)")
            lines.append(SubtitleTime.formatVTT(cue.start) + " --> " + SubtitleTime.formatVTT(cue.end))
            lines.append(cue.text)
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    public func exportASS() -> String {
        let title = (document?.title.isEmpty == false) ? (document?.title ?? "") : "Flayer export"
        let playResX = document?.playResX ?? 384
        let playResY = document?.playResY ?? 288
        var lines: [String] = [
            "[Script Info]",
            "Title: " + title,
            "ScriptType: v4.00+",
            "WrapStyle: 0",
            "ScaledBorderAndShadow: yes",
            "PlayResX: \(Int(playResX))",
            "PlayResY: \(Int(playResY))",
            "YCbCr Matrix: TV.601",
            "",
            "[V4+ Styles]",
            "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding"
        ]
        let exportStyles = styles.isEmpty ? [SubtitleStyle.fallback] : styles
        for style in exportStyles {
            let bold = style.bold ? "-1" : "0"
            let italic = style.italic ? "-1" : "0"
            let underline = style.underline ? "-1" : "0"
            let strike = style.strikeOut ? "-1" : "0"
            lines.append("Style: " + [
                style.name, style.fontName, String(format: "%.1f", style.fontSize),
                style.primaryColor.assString, style.secondaryColor.assString,
                style.outlineColor.assString, style.backColor.assString,
                bold, italic, underline, strike,
                String(format: "%.1f", style.scaleX), String(format: "%.1f", style.scaleY),
                String(format: "%.1f", style.spacing), String(format: "%.1f", style.angle),
                String(style.borderStyle), String(format: "%.1f", style.outline),
                String(format: "%.1f", style.shadow), String(style.alignment),
                String(Int(style.marginLeft)), String(Int(style.marginRight)),
                String(Int(style.marginVertical)), String(style.encoding)
            ].joined(separator: ","))
        }
        lines.append("")
        lines.append("[Events]")
        lines.append("Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text")
        for cue in cues {
            let text = cue.text.replacingOccurrences(of: "\n", with: "\\N")
            let styleName = cue.styleName.isEmpty ? exportStyles[0].name : cue.styleName
            lines.append("Dialogue: " + [
                String(cue.layer), SubtitleTime.formatASS(cue.start), SubtitleTime.formatASS(cue.end),
                styleName, cue.actor, String(Int(cue.marginLeft)), String(Int(cue.marginRight)),
                String(Int(cue.marginVertical)), "", text
            ].joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Saves the current cues next to the source or elsewhere.
    public func save(to url: URL) throws {
        let target = SubtitleFormat(fileExtension: url.pathExtension) ?? .srt
        let text = export(format: target)
        guard let data = text.data(using: .utf8) else { throw SubtitleError.writeFailed("encoding") }
        try data.write(to: url, options: .atomic)
    }

    // MARK: AI transcription

    /// Transcribes the audio track of a media file into new cues.
    /// Uses the Speech framework by default; pass a custom AITranscriber for
    /// future Whisper models.
    public func transcribe(mediaURL: URL,
                           language: String? = nil,
                           transcriber: AITranscriber? = nil) async {
        guard !isTranscribing else { return }
        isTranscribing = true
        transcriptionProgress = 0
        defer {
            isTranscribing = false
            activeTranscriber = nil
        }
        let service = transcriber ?? AppleSpeechTranscriber()
        activeTranscriber = service
        let requestedLanguage = language ?? settings.aiLanguage
        do {
            let generated = try await service.transcribe(mediaURL: mediaURL, language: requestedLanguage) { [weak self] progress in
                Task { @MainActor in self?.transcriptionProgress = progress }
            }
            transcriptionProgress = 1
            externalURL = nil
            styles = [SubtitleStyle.fallback]
            replaceCues(generated, format: .srt)
            Log.subtitles.info("AI transcription produced \(generated.count) cues")
        } catch {
            errorMessage = error.localizedDescription
            Log.subtitles.error("AI transcription failed")
        }
    }

    public func cancelTranscription() {
        activeTranscriber?.cancel()
        activeTranscriber = nil
        isTranscribing = false
    }

    // MARK: Private helpers

    private func apply(document: SubtitleDocument, sourceURL: URL?) {
        advanceDocumentRevision()
        self.document = document
        self.format = document.format
        self.styles = document.styles
        self.externalURL = sourceURL
        let input = document.cues
        sourceCueIndices = input.indices.filter { !input[$0].isComment }.sorted { a, b in
            if input[a].start == input[b].start { return a < b }
            return input[a].start < input[b].start
        }
        let sorted = sourceCueIndices.enumerated().map { offset, original in
            var cue = input[original]
            cue.id = offset
            return cue
        }
        var leaves = 1
        while leaves < sorted.count { leaves *= 2 }
        var tree = [Double](repeating: -.infinity, count: leaves * 2)
        for (i, cue) in sorted.enumerated() { tree[leaves + i] = cue.end.isNaN ? -.infinity : cue.end }
        for i in (1..<leaves).reversed() { tree[i] = max(tree[2*i], tree[2*i + 1]) }
        cueEndTree = tree
        self.cues = sorted
        if document.cues.isEmpty {
            errorMessage = document.warnings.first ?? SubtitleError.noCues.localizedDescription
        } else {
            errorMessage = document.warnings.isEmpty ? nil : document.warnings.joined(separator: "\n")
        }
        refreshCurrentCue()
        onCuesChanged?()
    }
}
