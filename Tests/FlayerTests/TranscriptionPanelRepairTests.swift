import AppKit
import CoreText
import Foundation
import Testing
@testable import Flayer

@Suite("Transcription panel: remembered choices and kept-whole file names")
struct TranscriptionPanelRepairTests {

    @MainActor @Test func changingFromWhisperAutoToAppleClearsLanguageAndExplainsWhy() {
        let state = TranscriptionState(snapshot: FlayerTranscriptionSnapshot())
        #expect(state.supportsAutomaticLanguage && state.language == "auto")
        state.engine = .apple
        #expect(!state.supportsAutomaticLanguage)
        #expect(state.language.isEmpty)
        #expect(state.spokenLanguageProblem == AITranscriberError.spokenLanguageRequired.localizedDescription)
        state.language = "ja"
        #expect(state.spokenLanguageProblem == nil)
        state.engine = .whisper
        #expect(state.supportsAutomaticLanguage && state.language == "auto")
        state.engine = .apple
        #expect(state.language == "ja")
    }

    @MainActor
    private final class MemoryDefaults: TranscriptionStateDefaults {
        private var values: [String: Any] = [:]
        func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
        func string(forKey key: String) -> String? { values[key] as? String }
        func set(_ value: Any?, forKey key: String) { values[key] = value }
    }

    @MainActor
    private static func state(defaults: MemoryDefaults, snapshot: FlayerTranscriptionSnapshot? = nil) -> TranscriptionState {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return TranscriptionState(snapshot: snapshot, defaults: defaults,
                                  discovery: WhisperModelDiscovery(modelFolder: folder, roots: []))
    }

    @MainActor @Test func theSwitchTheLanguageAndTheOutputAreRememberedAndTheDefaultIsOff() {
        let defaults = MemoryDefaults()
        let first = Self.state(defaults: defaults)
        #expect(!first.translates, "off until the person turns it on")
        first.translates = true
        first.targetLanguage = "de"
        first.mode = .translatedOnly
        let second = Self.state(defaults: defaults)
        #expect(second.translates && second.targetLanguage == "de" && second.mode == .translatedOnly)
        // A snapshot state reads and writes nothing.
        let other = MemoryDefaults()
        let shown = Self.state(defaults: other, snapshot: FlayerTranscriptionSnapshot(translates: true, targetLanguage: "fr"))
        shown.targetLanguage = "ru"
        #expect(other.string(forKey: TranscriptionState.Remembered.target) == nil)
        // Turning it off is remembered too.
        second.translates = false
        #expect(!Self.state(defaults: defaults).translates)
    }

    @MainActor @Test func recognitionSettingsRememberExplicitLanguagePerEngineAndLimitThePrompt() {
        let defaults = MemoryDefaults()
        let first = Self.state(defaults: defaults)
        #expect(first.quality == .balanced && first.initialPrompt.isEmpty)
        #expect(first.language == "auto" && first.automaticLanguageNote != nil)
        first.language = "ja"
        #expect(first.automaticLanguageNote == nil)
        first.engine = .apple
        #expect(first.language.isEmpty && first.automaticLanguageNote == nil)
        first.language = "en"
        first.engine = .whisper
        #expect(first.language == "ja")
        first.language = "auto"
        first.quality = .precise
        first.initialPrompt = "Ada "
        #expect(first.initialPrompt == "Ada ")
        first.initialPrompt += "Lovelace\n" + String(repeating: "x", count: 200)
        #expect(first.initialPrompt.hasPrefix("Ada Lovelace "))
        #expect(first.initialPrompt.count == TranscriptionPrompt.maximumCharacters)
        let reopened = Self.state(defaults: defaults)
        #expect(reopened.language == "ja" && reopened.automaticLanguageNote == nil)
        #expect(reopened.quality == .precise && reopened.initialPrompt == first.initialPrompt)
        reopened.engine = .apple
        #expect(reopened.language == "en")
    }

    @Test func aKeptWholeNameHasNoBreakOpportunityInsideItAndReadsBackAsTheName() {
        let name = "Alpine Trail.ai.auto.zh-Hans.双语.srt"
        let kept = FlayerKeepTogether.text(name)
        #expect(kept.replacingOccurrences(of: "\u{2060}", with: "").replacingOccurrences(of: "\u{00A0}", with: " ") == name)
        let sentence = "Transcript saved and loaded: "
        let font = NSFont.systemFont(ofSize: 11)
        func breaks(_ text: String, width: Double) -> [Int] {
            let attributed = NSAttributedString(string: text, attributes: [.font: font])
            let typesetter = CTTypesetterCreateWithAttributedString(attributed)
            var starts: [Int] = [], start = 0
            while start < attributed.length {
                start += max(CTTypesetterSuggestLineBreak(typesetter, start, width), 1)
                if start < attributed.length { starts.append(start) }
            }
            return starts
        }
        // The name is about 200 points wide here: at a line width that holds it, it moves whole to the next line.
        let plain = sentence + name
        let plainInside = (sentence.utf16.count + 1)..<(plain.utf16.count)
        #expect(breaks(plain, width: 260).contains { plainInside.contains($0) }, "the plain name is torn inside at 260 points")
        let together = sentence + kept
        let range = (sentence.utf16.count + 1)..<(together.utf16.count)
        for width in [240.0, 260, 300, 400] {
            #expect(!breaks(together, width: width).contains { range.contains($0) }, "the kept name stays whole at \(width) points")
        }
    }

    @Test func theNamesInAMessageAreReplacedLongestFirstAndOtherTextIsUntouched() {
        let message = "Done: 412 lines, saved to a.zh.双语.srt\nKept: a.srt"
        let shown = FlayerKeepTogether.text(message, keeping: ["a.srt", "a.zh.双语.srt", ""])
        #expect(shown.contains(FlayerKeepTogether.text("a.zh.双语.srt")) && shown.contains(FlayerKeepTogether.text("a.srt")))
        #expect(shown.hasPrefix("Done: 412 lines, saved to "))
        #expect(shown.replacingOccurrences(of: "\u{2060}", with: "") == message)
    }
}

extension TranscriptionPanelRepairTests {
    /// The engine pop-up stacks full width at the window's narrowest and must show its value whole (a pop-up title is never wrapped, so
    /// it is the window that has to be wide enough): the widest value of the ten languages plus the form's insets (73 points, measured
    /// at the old minimum of 448: card 375 wide inside it) fits the minimum width.
    @MainActor @Test func theWindowIsNeverNarrowerThanTheLongestEngineNameOfAnyLanguage() {
        var widest: (String, CGFloat) = ("", 0)
        for language in FlayerL10n.Language.allCases {
            FlayerL10n.$override.withValue(language) {
                let titles = [FL("Whisper.cpp（本机，支持 Metal 加速）"), FL("Apple 语音识别（本机）")]
                let width = FlayerFit.popupNaturalWidth(titles: titles, scale: 1)
                if width > widest.1 { widest = (language.rawValue, width) }
            }
        }
        #expect(widest.1 + 73 <= FlayerMetrics.utilityTranscriptionMinimum.width, "\(widest.0) needs \(widest.1 + 73) points")
        #expect(FlayerMetrics.utilityTranscriptionMinimum.width <= FlayerMetrics.utilityTranscriptionSize.width)
    }
}
