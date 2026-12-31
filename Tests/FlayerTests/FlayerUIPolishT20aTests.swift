import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// Regression tests for the six UI polish fixes (T20a):
/// 1. FlayerBadge capsule clipping (verified visually; view builds cleanly at every scale).
/// 2. Transcription panel disabled states while running, and idle download-button availability.
/// 3. Damaged-installation warning disables Start for Whisper (not Apple Speech) and exposes installationProblem.
/// 4. Warning text contrast token (also pinned in FlayerContrastTests).
/// 5. English wording: American spelling ("Analyzing file"), system duration formatter in overLimitText matching remainingText,
///    uniform finished-run summary list composition, and line-wrap candidates with no trailing separator.
/// 6. Subtitles settings pane language rows align trailing in both Simplified Chinese and English.
@MainActor
@Suite("UI polish (T20a)")
struct FlayerUIPolishT20aTests {
    private func inLanguage<T>(_ language: FlayerL10n.Language, _ body: () throws -> T) rethrows -> T {
        try FlayerL10n.$override.withValue(language) { try body() }
    }

    private func settle<V: View>(_ view: V, width: CGFloat, height: CGFloat = 900) -> NSHostingView<AnyView> {
        let host = NSHostingView(rootView: AnyView(view.frame(width: width, alignment: .topLeading)))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        host.layoutSubtreeIfNeeded()
        return host
    }

    private func collectSubviews<T: NSView>(of type: T.Type, in view: NSView) -> [T] {
        var result: [T] = []
        if let match = view as? T { result.append(match) }
        for child in view.subviews { result.append(contentsOf: collectSubviews(of: type, in: child)) }
        return result
    }

    private func makeIsolatedSession() throws -> (FlayerSession, PlaybackCoordinator, URL) {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-T20a-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let coordinator = PlaybackCoordinator(
            configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: tempDir.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: tempDir.appendingPathComponent("library.sqlite"))
        )
        return (FlayerSession(controller: coordinator), coordinator, tempDir)
    }

    // MARK: Item 2 — Running disabled states & idle download availability

    @Test func runningStateDisablesDownloadAndTranslateSwitchAndIdleSnapshotEnablesDownload() async throws {
        let model = URL(fileURLWithPath: "/Fixture/Models/ggml-small-q5_1.bin")
        let idle = TranscriptionState(snapshot: FlayerTranscriptionSnapshot(models: [model], model: model))
        #expect(!idle.isRunning)
        #expect(idle.canDownloadModels, "idle snapshot offers model download by default, matching post-refresh app behaviour")

        let running = TranscriptionState(snapshot: FlayerTranscriptionSnapshot(models: [model], model: model, progress: 0.42))
        #expect(running.isRunning)
        #expect(!running.canDownloadModels, "running job disables model download")

        // Probe the hosted panel: during a run, the translate switch (NSSwitch) is disabled; when idle, it is enabled.
        let (session, coordinator, tempDir) = try makeIsolatedSession()
        defer {
            coordinator.library.close()
            try? FileManager.default.removeItem(at: tempDir)
        }
        let idleHost = settle(FlayerTranscriptionPanel(session: session, snapshot: FlayerTranscriptionSnapshot(models: [model], model: model)), width: 560)
        let idleSwitches = collectSubviews(of: NSSwitch.self, in: idleHost)
        #expect(!idleSwitches.isEmpty && idleSwitches.allSatisfy { $0.isEnabled }, "translate switch is enabled when idle")

        // During a run, settings collapse into 本次识别 by default; when expanded (显示全部设置), the translate switch is disabled.
        let collapsedHost = settle(FlayerTranscriptionPanel(session: session, snapshot: FlayerTranscriptionSnapshot(models: [model], model: model, progress: 0.42)), width: 560)
        #expect(collectSubviews(of: NSSwitch.self, in: collapsedHost).isEmpty, "settings collapse during a run by default")

        let runningHost = settle(FlayerTranscriptionPanel(session: session, snapshot: FlayerTranscriptionSnapshot(models: [model], model: model, progress: 0.42, runSettingsExpanded: true)), width: 560)
        let runningSwitches = collectSubviews(of: NSSwitch.self, in: runningHost)
        #expect(!runningSwitches.isEmpty && runningSwitches.allSatisfy { !$0.isEnabled }, "translate switch is disabled while running with settings expanded")
        await coordinator.shutdown()
    }

    // MARK: Item 3 — Damaged installation disables Start

    @Test func damagedInstallationBlocksStartForWhisperAndClearsForAppleSpeech() {
        let state = TranscriptionState(snapshot: FlayerTranscriptionSnapshot(installationProblem: TranscriptionState.damagedInstallationMessage))
        #expect(state.effectiveInstallationProblem == TranscriptionState.damagedInstallationMessage)
        #expect(state.startBlockReason == TranscriptionState.damagedInstallationMessage)
        #expect(state.startBlock == TranscriptionState.damagedInstallationMessage)

        // Switching to Apple Speech does not require whisper-cli/FFmpeg.
        state.engine = .apple
        #expect(state.effectiveInstallationProblem == nil)
        #expect(state.startBlockReason == AITranscriberError.spokenLanguageRequired.errorDescription)

        // Passing the damaged message via snapshot.message also routes into installationProblem.
        let viaMessage = TranscriptionState(snapshot: FlayerTranscriptionSnapshot(message: TranscriptionState.damagedInstallationMessage))
        #expect(viaMessage.effectiveInstallationProblem == TranscriptionState.damagedInstallationMessage)
        #expect(viaMessage.message == nil)
        #expect(viaMessage.startBlock == TranscriptionState.damagedInstallationMessage)
    }

    // MARK: Item 5 — English wording, duration formatter consistency, summary list & wrapping

    @Test func englishUsesAmericanSpellingForAnalyzingAndMatchesSystemDurationStyle() {
        inLanguage(.en) {
            #expect(FL("分析文件") == "Analyzing file")
            #expect(FL("正在分析文件") == "Analyzing file")
            let analysing = TranscriptionStepStatus.running(nil, detail: .init(phase: .analysing, bytesReceived: 6_200_000, bytesPerSecond: 1_100_000))
            #expect(TranscriptionStepList.statusText(analysing) == "Analyzing file")
            #expect(TranscriptionStepList.detailLine(analysing, remote: true)?.hasPrefix("Analyzing file · ") == true)

            // Both remainingText and overLimitText use the same abbreviated system Duration formatter with non-breaking spaces between numbers and units.
            let detail = TranscriptionProgressDetail(phase: .downloading, bytesReceived: 412_000_000, totalBytes: 1_100_000_000,
                                                     bytesPerSecond: 83_334, estimatedSecondsRemaining: 8_256)
            let remaining = detail.remainingText ?? ""
            let overLimit = TranscriptionStepList.overLimitText(detail) ?? ""
            #expect(remaining.contains("2\u{00A0}hr, 18\u{00A0}min"), "step detail remaining: \(remaining)")
            #expect(overLimit.contains("3\u{00A0}hr, 40\u{00A0}min"), "over-limit estimate matches system style: \(overLimit)")
            #expect(!overLimit.contains("3 h 40 min"), "old hand-built h/min format is gone")
        }
        inLanguage(.zhHans) {
            let detail = TranscriptionProgressDetail(phase: .downloading, bytesReceived: 412_000_000, totalBytes: 1_100_000_000,
                                                     bytesPerSecond: 83_334, estimatedSecondsRemaining: 8_256)
            let remaining = detail.remainingText ?? ""
            let overLimit = TranscriptionStepList.overLimitText(detail) ?? ""
            #expect(remaining.contains("2小时18分钟"), "zh step detail: \(remaining)")
            #expect(overLimit.contains("3小时40分钟"), "zh over-limit matches system style: \(overLimit)")
        }
    }

    @Test func summaryPartsReadAsOneListInEnglishAndCandidateLayoutsNeverEndWithASeparator() {
        let full = WhisperRunSummary(vadRequested: true, vadRan: true, speechSegments: 214, coarseTimingCues: 12, removedCues: 7, dtwRequested: false, dtwRan: false)
        let off = WhisperRunSummary(vadRequested: true, vadRan: false, speechSegments: nil, coarseTimingCues: 0, removedCues: 3, dtwRequested: false, dtwRan: false)

        inLanguage(.en) {
            let fullParts = TranscriptionPanelText.summaryParts(full)?.parts ?? []
            #expect(fullParts == ["Voice detection: on", "Segments found: 214", "Lines with rough timing: 12", "Repeated lines removed: 7"])
            #expect(fullParts.allSatisfy { $0.contains(": ") }, "every English summary part uses the Label: value form")

            let offParts = TranscriptionPanelText.summaryParts(off)?.parts ?? []
            #expect(offParts == ["Voice detection: inactive", "Repeated lines removed: 3"])
            #expect(offParts.allSatisfy { $0.contains(": ") })

            for parts in [fullParts, offParts, Array(fullParts.prefix(3)), Array(fullParts.prefix(1))] {
                let layouts = TranscriptionSummaryLine.candidateLayouts(for: parts)
                #expect(!layouts.isEmpty)
                for lines in layouts {
                    for line in lines {
                        #expect(!line.hasSuffix("·") && !line.hasSuffix("· "), "line must not end with separator: \(line)")
                        #expect(!line.hasPrefix("·") && !line.hasPrefix(" ·"), "line must not start with separator: \(line)")
                    }
                }
            }
        }
        inLanguage(.zhHans) {
            #expect(TranscriptionPanelText.summary(full)?.text == "人声检测已启用 · 检出 214 段 · 12 句时间较粗 · 已去掉 7 句重复")
            #expect(TranscriptionPanelText.summary(off)?.text == "人声检测未生效 · 已去掉 3 句重复")
        }
    }

    // MARK: Item 6 — Subtitles pane preferred-language rows align leading in English

    @Test func subtitlePreferredLanguageRowsAreLeftAlignedInEnglishAndChinese() async throws {
        let (session, coordinator, tempDir) = try makeIsolatedSession()
        defer {
            coordinator.library.close()
            try? FileManager.default.removeItem(at: tempDir)
        }
        for language in [FlayerL10n.Language.zhHans, .en] {
            inLanguage(language) {
                let host = settle(SubtitleSettingsPane(session: session).settingsPageForm(width: 600), width: 600, height: 700)
                let fields = collectSubviews(of: NSTextField.self, in: host).filter { $0.isEditable }
                #expect(fields.count >= 2, "\(language.rawValue): expected two editable language fields, got \(fields.count)")
                for field in fields.prefix(2) {
                    #expect(field.alignment == .natural, "\(language.rawValue): preferred-language field should be left-aligned, got \(field.alignment.rawValue)")
                }
            }
        }
        await coordinator.shutdown()
    }
}
