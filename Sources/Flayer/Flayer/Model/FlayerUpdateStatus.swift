import AppKit
import Observation

/// What the update rows (Settings, About) and the automatic notice show about Flayer's own update check. The checker does the
/// work (`FlayerUpdateChecker`); this keeps the result of the last manual check for the rows and maps it to text and actions.
@MainActor
@Observable
final class FlayerUpdateStatusModel {
    enum Phase: Equatable {
        case idle
        case checking
        case finished(FlayerUpdateChecker.Result)
    }

    /// The model the application's windows share, so that a check started from the menu is seen in Settings and About.
    static let shared = FlayerUpdateStatusModel()

    private(set) var phase: Phase

    @ObservationIgnored let checker: FlayerUpdateChecker
    @ObservationIgnored let runningVersion: String
    @ObservationIgnored let openPage: @MainActor (URL) -> Void

    init(checker: FlayerUpdateChecker = .shared, phase: Phase = .idle,
         runningVersion: String = FlayerUpdateStatusModel.bundleVersion,
         openPage: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        self.checker = checker
        self.phase = phase
        self.runningVersion = runningVersion
        self.openPage = openPage
    }

    /// The version of the running application ("0.6.1"); the package's constant when run unbundled.
    nonisolated static var bundleVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? AppInfo.version
    }

    var isChecking: Bool { phase == .checking || checker.isChecking }

    /// The line the rows show; nil before the first manual check of this run.
    var line: FlayerUpdateLine? { FlayerUpdateLine(phase: isChecking ? .checking : phase, runningVersion: runningVersion) }

    /// Runs a manual check. A second request while one is under way does nothing.
    func check() async {
        guard phase != .checking else { return }
        phase = .checking
        let result = await checker.checkManually()
        phase = .finished(result)
    }

    func openReleasePage(_ release: FlayerUpdateChecker.Release) { openPage(release.pageURL) }
}

/// The text, tone and actions of one update result. Pure: the rows draw it, the tests read it.
struct FlayerUpdateLine: Equatable {
    enum Tone: Equatable { case neutral, success, newer, failure, quiet }

    /// The headline: the checker's own message for the result, or `Labels.checking`.
    var text: String
    /// A second, smaller line (the running version, the publication date); nil when there is none.
    var caption: String?
    var symbol: String?
    var tone: Tone
    var showsProgress = false
    /// Set when a newer release is on offer: the release page button and the notes belong to it.
    var release: FlayerUpdateChecker.Release?
    /// The first lines of the release notes, for the settings row.
    var notes: [String] = []

    /// Lines of the release notes the row shows, and the longest such line.
    static let noteLineLimit = 4
    static let noteCharacterLimit = 160

    init?(phase: FlayerUpdateStatusModel.Phase, runningVersion: String) {
        switch phase {
        case .idle:
            return nil
        case .checking:
            self.init(text: FlayerUpdateChecker.Labels.checking, caption: nil, symbol: nil, tone: .neutral, showsProgress: true)
        case .finished(let result):
            self.init(result: result, runningVersion: runningVersion)
        }
    }

    private init(text: String, caption: String?, symbol: String?, tone: Tone, showsProgress: Bool = false,
                 release: FlayerUpdateChecker.Release? = nil, notes: [String] = []) {
        self.text = text; self.caption = caption; self.symbol = symbol; self.tone = tone
        self.showsProgress = showsProgress; self.release = release; self.notes = notes
    }

    init(result: FlayerUpdateChecker.Result, runningVersion: String) {
        switch result {
        case .upToDate:
            self.init(text: result.message, caption: FL("当前版本 \(runningVersion)"), symbol: "checkmark.circle.fill", tone: .success)
        case .newerAvailable(let release):
            self.init(text: result.message, caption: FL("发布于 \(Self.date(release.publishedAt))"), symbol: "arrow.down.circle.fill", tone: .newer,
                      release: release, notes: Self.noteLines(release.notes))
        case .couldNotCheck(.noPublicRelease):
            // Nothing went wrong: there is simply no public release yet, so this is a plain statement and not a warning.
            self.init(text: result.message, caption: nil, symbol: "info.circle", tone: .quiet)
        case .couldNotCheck:
            self.init(text: result.message, caption: nil, symbol: "exclamationmark.triangle.fill", tone: .failure)
        }
    }

    /// The publication date in the interface language.
    static func date(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: FlayerFileFacts.locale))
    }

    /// The first non-empty lines of the notes with Markdown markers removed from their start, each cut to a readable length.
    static func noteLines(_ notes: String) -> [String] {
        var lines: [String] = []
        for raw in notes.split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            // A Markdown heading ("What is new") only repeats the 更新说明 heading the row already has.
            if line.hasPrefix("#") { continue }
            while let first = line.first, "#>*-+ ".contains(first) { line.removeFirst() }
            line = line.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if line.count > noteCharacterLimit { line = String(line.prefix(noteCharacterLimit)) + "…" }
            lines.append(line)
            if lines.count == noteLineLimit { break }
        }
        return lines
    }

    /// The footer line under the automatic-check switch.
    static func lastCheckText(_ date: Date?) -> String {
        guard let date else { return FL("尚未检查") }
        return FL("上次检查：\(FlayerFileFacts.date(date))")
    }
}

/// The automatic notice about a newer release: shown once on the home screen, with two actions.
struct FlayerUpdateNotice: Equatable {
    let release: FlayerUpdateChecker.Release

    /// The checker's message for a newer release ("发现 Flayer 新版本 0.3.2").
    var text: String { FlayerUpdateChecker.Result.newerAvailable(release).message }
    var openTitle: String { FlayerUpdateChecker.Labels.releasePage }
    var laterTitle: String { FL("稍后") }
}
