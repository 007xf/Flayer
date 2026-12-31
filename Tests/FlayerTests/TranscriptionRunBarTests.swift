import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// Tests for the AI transcription panel's pinned bottom bar, collapsed run summary, announcements,
/// window minimum size, localization keys, and layout/render invariants (trial 4 spec sections 3-7, 9, 11).
@MainActor
@Suite("Transcription pinned run bar and summary")
struct TranscriptionRunBarTests {

    private func zh<T>(_ body: () -> T) -> T { FlayerL10n.$override.withValue(.zhHans) { body() } }

    private static let localSource = TranscriptionSourceStatus.ready(name: "Alpine Trail 4K.mkv", kind: .localFile)
    private static let driveSource = TranscriptionSourceStatus.ready(name: "Season 1/Episode 04.mkv", kind: .driveFile)
    private static let transcriptFile = URL(fileURLWithPath: "/Movies/Alpine Trail.ai.auto.srt")
    private static let translatedFile = URL(fileURLWithPath: "/Movies/Alpine Trail.ai.auto.zh-Hans.双语.srt")

    private static func foundModel(_ file: String, bytes: Int64, catalogue: Bool = true) -> WhisperAvailableModel {
        WhisperAvailableModel(
            url: URL(fileURLWithPath: "/Fixture/Models", isDirectory: true).appendingPathComponent(file),
            bytes: bytes, source: .flayer,
            entry: catalogue ? WhisperModelCatalog.entry(forFileName: file) : nil,
            vadURL: nil
        )
    }

    private static var sampleModels: [WhisperAvailableModel] {
        [foundModel("ggml-small-q5_1.bin", bytes: 190_085_487, catalogue: true),
         foundModel("ggml-base-q5_1.bin", bytes: 59_707_625, catalogue: true)]
    }

    private static func makeSession() throws -> (FlayerSession, PlaybackCoordinator, URL) {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-runbar-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let coordinator = PlaybackCoordinator(
            configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        )
        return (FlayerSession(controller: coordinator), coordinator, folder)
    }

    private static func pipelineState(_ steps: (inout TranscriptionPipelineState) -> Void) -> TranscriptionPipelineState {
        var state = TranscriptionPipelineState(translates: true, separatesAudioExtraction: true)
        state.begin()
        steps(&state)
        return state
    }

    private static func transcribed(_ state: inout TranscriptionPipelineState) {
        state.transcribed(TranscriptionOutput(cues: Array(repeating: SubtitleCue(start: 0, end: 1, text: "x"), count: 412), detectedLanguage: "en", note: nil))
        state.transcriptSaved(transcriptFile)
        state.transcriptLoaded(transcriptFile)
    }

    // MARK: Minimum window size (spec section 5)

    @Test func utilityTranscriptionMinimumIs480By460() {
        #expect(FlayerMetrics.utilityTranscriptionMinimum == CGSize(width: 480, height: 460))
    }

    // MARK: Button roles per state (spec section 3.3)

    @Test func buttonRolesMatchSpecForEveryState() {
        zh {
            // Idle, ready (no stored result): Start prominent & default
            let idle = TranscriptionRunBarModel.buttons(
                isRunning: false, isCancelling: false, showsStartButton: true, canRetryTranslation: false,
                run: nil, noModel: false, startBlock: nil, translates: false, engineProblem: nil, retryLanguageProblem: nil
            )
            #expect(idle.count == 1)
            #expect(idle[0].title == "开始识别并加载字幕" && idle[0].prominent && idle[0].isDefault && !idle[0].isCancel && idle[0].isEnabled)
            #expect(idle[0].accessibilityIdentifier == TranscriptionRunBarModel.primaryIdentifier)

            // Idle, no model: Start secondary, not default
            let noModel = TranscriptionRunBarModel.buttons(
                isRunning: false, isCancelling: false, showsStartButton: true, canRetryTranslation: false,
                run: nil, noModel: true, startBlock: nil, translates: false, engineProblem: nil, retryLanguageProblem: nil
            )
            #expect(noModel.count == 1)
            #expect(!noModel[0].prominent && !noModel[0].isDefault && noModel[0].isEnabled)

            // Idle, blocked: Start disabled, not default
            let blocked = TranscriptionRunBarModel.buttons(
                isRunning: false, isCancelling: false, showsStartButton: true, canRetryTranslation: false,
                run: nil, noModel: false, startBlock: "直播不支持", translates: false, engineProblem: nil, retryLanguageProblem: nil
            )
            #expect(blocked.count == 1)
            #expect(!blocked[0].isEnabled && !blocked[0].isDefault)

            // Running: Cancel with isCancel, no default
            let running = TranscriptionRunBarModel.buttons(
                isRunning: true, isCancelling: false, showsStartButton: true, canRetryTranslation: false,
                run: Self.pipelineState { _ in }, noModel: false, startBlock: nil, translates: true, engineProblem: nil, retryLanguageProblem: nil
            )
            #expect(running.count == 1)
            #expect(running[0].title == "取消" && running[0].role == .cancel && running[0].isCancel && !running[0].isDefault && running[0].isEnabled)

            // Cancelling: disabled, no cancel shortcut, no default
            let cancelling = TranscriptionRunBarModel.buttons(
                isRunning: true, isCancelling: true, showsStartButton: true, canRetryTranslation: false,
                run: Self.pipelineState { _ in }, noModel: false, startBlock: nil, translates: true, engineProblem: nil, retryLanguageProblem: nil
            )
            #expect(cancelling.count == 1)
            #expect(cancelling[0].title == "正在取消…" && !cancelling[0].isEnabled && !cancelling[0].isCancel && !cancelling[0].isDefault)

            // Finished OK: Start secondary and NOT default (Return must not restart accidentally)
            var finishedRun = Self.pipelineState { Self.transcribed(&$0); $0.beginTranslation()
                $0.translated(TranscriptionTranslationOutput(output: Self.translatedFile, translatedLines: 412, warnings: [])) }
            finishedRun.lineCount = 412
            let finished = TranscriptionRunBarModel.buttons(
                isRunning: false, isCancelling: false, showsStartButton: true, canRetryTranslation: false,
                run: finishedRun, noModel: false, startBlock: nil, translates: true, engineProblem: nil, retryLanguageProblem: nil
            )
            #expect(finished.count == 1)
            #expect(finished[0].title == "开始识别并加载字幕" && !finished[0].prominent && !finished[0].isDefault && finished[0].isEnabled)

            // Translate failed: Retry Translation prominent & default + Start secondary & not default
            var failedTranslate = Self.pipelineState { Self.transcribed(&$0); $0.beginTranslation() }
            failedTranslate.fail(.translate, reason: "Auth error")
            let translateFailed = TranscriptionRunBarModel.buttons(
                isRunning: false, isCancelling: false, showsStartButton: true, canRetryTranslation: true,
                run: failedTranslate, noModel: false, startBlock: nil, translates: true, engineProblem: nil, retryLanguageProblem: nil
            )
            #expect(translateFailed.count == 2)
            #expect(translateFailed[0].title == "重试翻译" && translateFailed[0].prominent && translateFailed[0].isDefault && translateFailed[0].accessibilityIdentifier == TranscriptionRunBarModel.primaryIdentifier)
            #expect(translateFailed[1].title == "开始识别并加载字幕" && !translateFailed[1].prominent && !translateFailed[1].isDefault && translateFailed[1].accessibilityIdentifier == TranscriptionRunBarModel.secondaryIdentifier)

            // Translate failed with stored result offered: only Retry Translation
            let translateFailedStored = TranscriptionRunBarModel.buttons(
                isRunning: false, isCancelling: false, showsStartButton: false, canRetryTranslation: true,
                run: failedTranslate, noModel: false, startBlock: nil, translates: true, engineProblem: nil, retryLanguageProblem: nil
            )
            #expect(translateFailedStored.count == 1 && translateFailedStored[0].kind == .retryTranslation)

            // Cancelled run: Start prominent & default
            var cancelledRun = Self.pipelineState { _ in }
            cancelledRun.cancel()
            let cancelled = TranscriptionRunBarModel.buttons(
                isRunning: false, isCancelling: false, showsStartButton: true, canRetryTranslation: false,
                run: cancelledRun, noModel: false, startBlock: nil, translates: true, engineProblem: nil, retryLanguageProblem: nil
            )
            #expect(cancelled.count == 1 && cancelled[0].prominent && cancelled[0].isDefault)

            // Stored result offered and nothing runs: no buttons and bar hidden
            let storedButtons = TranscriptionRunBarModel.buttons(
                isRunning: false, isCancelling: false, showsStartButton: false, canRetryTranslation: false,
                run: nil, noModel: false, startBlock: nil, translates: false, engineProblem: nil, retryLanguageProblem: nil
            )
            #expect(storedButtons.isEmpty)
            #expect(!TranscriptionRunBarModel.showsBar(
                showsStartButton: false, isRunning: false, run: nil, pageStatus: nil,
                installationProblem: nil, canRetryTranslation: false
            ))
        }
    }

    // MARK: Announcements (spec section 6)

    @Test func announcementsCoverStepStartEndFailureCancelAndIgnorePercentUpdates() {
        zh {
            var s0 = TranscriptionPipelineState(translates: true, separatesAudioExtraction: true)
            s0.begin()
            #expect(TranscriptionAnnouncements.text(old: nil, new: s0, remote: true) == "获取音频：进行中")

            // Percent-only update inside the same running step produces no announcement.
            var s1 = s0
            s1.audioExtractionProgress(0.37, detail: .init(phase: .downloading, bytesReceived: 412_000_000, totalBytes: 1_100_000_000, bytesPerSecond: 900_000))
            #expect(TranscriptionAnnouncements.text(old: s0, new: s1, remote: true) == nil)

            // Step 1 finishes AND step 2 starts in the same transition -> both are announced in order (U3).
            var s2 = s1
            s2.transcriptionProgress(0.25)
            #expect(TranscriptionAnnouncements.messages(old: s1, new: s2, remote: true) == ["获取音频：完成", "转写：进行中"])
            #expect(TranscriptionAnnouncements.text(old: s1, new: s2, remote: true) == "获取音频：完成，转写：进行中")

            // Step 2 finishes with 412 cues -> announces count.
            var s3 = s2
            Self.transcribed(&s3)
            #expect(TranscriptionAnnouncements.messages(old: s2, new: s3, remote: true) == ["转写：412 句"])
            #expect(TranscriptionAnnouncements.text(old: s2, new: s3, remote: true) == "转写：412 句")

            // Step 3 starts -> announces running.
            var s4 = s3
            s4.beginTranslation()
            #expect(TranscriptionAnnouncements.text(old: s3, new: s4, remote: true) == "翻译：进行中")

            // Step 3 fails -> announces failure + run end notice combined so VoiceOver never interrupts the step announcement (U3).
            var s5 = s4
            s5.fail(.translate, reason: "密钥无效")
            #expect(TranscriptionAnnouncements.text(old: s4, new: s5, remote: true) == "翻译：失败")
            #expect(TranscriptionAnnouncements.runEndNoticeText(old: s4, new: s5, message: "翻译失败：密钥无效\n原文字幕已保留。") == "翻译失败：密钥无效")
            #expect(TranscriptionAnnouncements.combinedAnnouncement(old: s4, new: s5, remote: true, message: "翻译失败：密钥无效\n原文字幕已保留。")
                    == "翻译：失败，翻译失败：密钥无效")

            // Cancel requested -> announces cancelling.
            #expect(TranscriptionAnnouncements.cancellingText(wasCancelling: false, isCancelling: true) == "正在取消…")
            #expect(TranscriptionAnnouncements.cancellingText(wasCancelling: true, isCancelling: true) == nil)

            // Step cancelled -> announces cancelled.
            var sCancel = s4
            sCancel.cancel()
            #expect(TranscriptionAnnouncements.text(old: s4, new: sCancel, remote: true) == "翻译：已取消")
        }
    }

    // MARK: Run settings summary rows (spec section 4)

    @Test func runSettingsSummaryBuildsExpectedRowsForWhisperAppleTranslationAndExternalModel() {
        zh {
            let languages: [(String, String)] = [("auto", "自动检测"), ("ja", "日语"), ("en", "英语")]
            let models = Self.sampleModels

            // Whisper with translation and prompt: all 6 rows
            let full = TranscriptionRunSettingsSummary.rows(
                engine: .whisper, model: models[0].url, availableModels: models, quality: .precise,
                language: "ja", languageItems: languages, initialPrompt: "雾港旅人",
                translates: true, targetLanguage: "zh-Hans", mode: .bilingual,
                translationEngine: .openAICompatible, openAISummary: "DeepSeek · deepseek-chat"
            )
            #expect(full.map(\.label) == ["引擎", "模型", "识别质量", "语言", "提示词", "翻译"])
            #expect(full[1].value == models[0].displayName)
            #expect(full[2].value == "精确")
            #expect(full[3].value == "日语")
            #expect(full[4].value == "雾港旅人")
            #expect(full[5].value == "简体中文 · 双语 · OpenAI 兼容接口 · DeepSeek")

            // Apple speech, translation off, no prompt: no 模型, no 识别质量, no 提示词, no 翻译
            let apple = TranscriptionRunSettingsSummary.rows(
                engine: .apple, model: nil, availableModels: [], quality: .balanced,
                language: "en", languageItems: languages, initialPrompt: "",
                translates: false, targetLanguage: "zh-Hans", mode: .bilingual,
                translationEngine: .apple, openAISummary: nil
            )
            #expect(apple.map(\.label) == ["引擎", "语言"])
            #expect(apple[0].value == "Apple 语音识别（本机）")
            #expect(apple[1].value == "英语")

            // Whisper with translation off and model not in discovered list: falls back to file name, no 翻译 row
            let externalURL = URL(fileURLWithPath: "/Custom/my-custom-whisper.bin")
            let external = TranscriptionRunSettingsSummary.rows(
                engine: .whisper, model: externalURL, availableModels: models, quality: .balanced,
                language: "auto", languageItems: languages, initialPrompt: "   ",
                translates: false, targetLanguage: "zh-Hans", mode: .translatedOnly,
                translationEngine: .apple, openAISummary: nil
            )
            #expect(external.map(\.label) == ["引擎", "模型", "识别质量", "语言"])
            #expect(external[1].value == "my-custom-whisper.bin")
            #expect(external[3].value == "自动检测")
        }
    }

    // MARK: fittingHeight includes the bar (spec section 11)

    @Test func fittingHeightIncludesThePinnedBarWithinOnePoint() async throws {
        let (session, coordinator, folder) = try Self.makeSession()
        defer { try? FileManager.default.removeItem(at: folder) }

        let models = Self.sampleModels
        let state = Self.pipelineState { $0.audioExtractionProgress(0.37, detail: .init(phase: .downloading, bytesReceived: 412_000_000, totalBytes: 1_100_000_000, bytesPerSecond: 900_000, estimatedSecondsRemaining: 780)) }
        let snapshot = FlayerTranscriptionSnapshot(
            models: models.map(\.url), model: models[0].url, progress: 0.037,
            translates: true, run: state, available: models, canDownload: true, source: Self.driveSource
        )
        let width: CGFloat = 560

        // Measure the full panel fitting height vs the same form without footer + standalone bar height.
        let fullHeight = try #require(FlayerUtilityWindows.fittingHeight(of: FlayerTranscriptionPanel(session: session, snapshot: snapshot), width: width))
        let formOnly = UtilityPanelPage(title: FL("AI 字幕识别"), status: nil, inRoom: true,
                                        subtitle: FL("听“\(verbatim: "Season 1/Episode 04.mkv")”里的对白，生成一份字幕。识别在这台 Mac 上完成。")) {
            TranscriptionRunSettingsSummary(
                rows: TranscriptionRunSettingsSummary.rows(
                    engine: .whisper, model: models[0].url, availableModels: models, quality: .balanced,
                    language: "auto", languageItems: [("auto", FL("自动检测"))], initialPrompt: "",
                    translates: true, targetLanguage: "zh-Hans", mode: .bilingual,
                    translationEngine: .openAICompatible, openAISummary: nil
                ),
                expanded: false, toggleExpanded: {}
            )
            Section(FL("当前媒体")) {
                LabeledContent(FL("文件")) { Text(verbatim: "Season 1/Episode 04.mkv") }
                LabeledContent(FL("来源"), value: TranscriptionSourceStatus.kindText(.driveFile))
            }
        }
        let formOnlyHeight = try #require(FlayerUtilityWindows.fittingHeight(of: formOnly, width: width))
        let bar = TranscriptionRunBar(
            run: state, showsSteps: true, remoteSource: true, isRunning: true, progress: 0.037,
            reportsInCard: false, message: nil, runSummary: nil, pageStatus: nil, installationProblem: nil,
            caption: nil,
            buttons: TranscriptionRunBarModel.buttons(
                isRunning: true, isCancelling: false, showsStartButton: true, canRetryTranslation: false,
                run: state, noModel: false, startBlock: nil, translates: true, engineProblem: nil, retryLanguageProblem: nil
            ),
            focusedButton: FocusState<TranscriptionRunBarButton.Kind?>().projectedValue,
            onAction: { _ in }
        )
        let barHost = NSHostingView(rootView: bar.flayerTextScaleRoot().flayerHostedRoot().frame(width: width))
        barHost.layoutSubtreeIfNeeded()
        let barHeight = barHost.fittingSize.height
        #expect(barHeight > 80, "bar has meaningful height: \(barHeight)")
        let diff = abs((fullHeight - formOnlyHeight) - ceil(barHeight))
        #expect(diff <= 1.5, "full \(fullHeight) - formOnly \(formOnlyHeight) = \(fullHeight - formOnlyHeight) vs bar \(barHeight)")

        await coordinator.shutdown()
        coordinator.library.close()
    }

    // MARK: Fixed-size layout tests (spec section 11)

    @Test func runBarButtonsAndRunningStepStayInsideBoundsAtShortAndMinimumSizes() async throws {
        let (session, coordinator, folder) = try Self.makeSession()
        defer { try? FileManager.default.removeItem(at: folder) }

        let models = Self.sampleModels
        let overLimit = Self.pipelineState {
            $0.audioExtractionProgress(0.37, detail: .init(phase: .downloading, bytesReceived: 412_000_000, totalBytes: 1_100_000_000, bytesPerSecond: 83_334, estimatedSecondsRemaining: 8_256))
        }
        var failedTranslate = Self.pipelineState { Self.transcribed(&$0); $0.beginTranslation() }
        let reason = OpenAICompatibleFailure.authentication.humanMessage
        failedTranslate.fail(.translate, reason: reason)

        let fixtures: [(String, FlayerTranscriptionSnapshot, Bool)] = [
            ("idle", .init(models: models.map(\.url), model: models[0].url, available: models, canDownload: true, source: Self.localSource), false),
            ("over-limit", .init(models: models.map(\.url), model: models[0].url, progress: 0.037, translates: true, run: overLimit, available: models, canDownload: true, source: Self.driveSource), true),
            ("translate-failed", .init(models: models.map(\.url), model: models[0].url, message: TranscriptionPipelineMessages.failure(step: .translate, reason: reason, state: failedTranslate), translates: true, run: failedTranslate, available: models, canDownload: true, source: Self.localSource), false),
        ]

        func hostAndMeasure(_ snapshot: FlayerTranscriptionSnapshot, size: CGSize, textSize: FlayerTextSize = .standard) -> TranscriptionRunBarGeometryRecorder {
            let preferences = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences-\(UUID().uuidString).json"))
            preferences.value.interfaceTextSize = textSize
            return FlayerPreferencesStore.$scopedStore.withValue(preferences) {
                let recorder = TranscriptionRunBarGeometryRecorder()
                let view = FlayerTranscriptionPanel(session: session, snapshot: snapshot)
                    .environment(\.transcriptionRunBarGeometry, recorder)
                    .tint(FlayerPalette.accent)
                    .flayerTextScaleRoot()
                    .flayerHostedRoot()
                let host = NSHostingView(rootView: view)
                host.sizingOptions = []
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: FlayerUtilityWindows.windowStyle, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.titlebarAppearsTransparent = true
                window.titleVisibility = .hidden
                window.contentView = host
                window.setContentSize(size)
                host.frame = NSRect(origin: .zero, size: size)
                for _ in 0..<8 {
                    host.layoutSubtreeIfNeeded()
                    RunLoop.main.run(until: Date().addingTimeInterval(0.03))
                }
                window.contentView = nil
                window.close()
                return recorder
            }
        }

        for size in [CGSize(width: 560, height: 700), CGSize(width: 480, height: 700)] {
            for (name, snapshot, hasRunningStep) in fixtures {
                let recorder = hostAndMeasure(snapshot, size: size)
                let primary = try #require(recorder.buttonFrames[TranscriptionRunBarModel.primaryIdentifier], "\(name) at \(size): missing primary button frame")
                #expect(primary.minX >= 0 && primary.maxX <= size.width + 0.5 && primary.minY >= 0 && primary.maxY <= size.height + 0.5,
                        "\(name) at \(size): primary \(primary) outside \(size)")
                if let secondary = recorder.buttonFrames[TranscriptionRunBarModel.secondaryIdentifier] {
                    #expect(secondary.minX >= 0 && secondary.maxX <= size.width + 0.5 && secondary.minY >= 0 && secondary.maxY <= size.height + 0.5,
                            "\(name) at \(size): secondary \(secondary) outside \(size)")
                }
                if let barFrame = recorder.barFrame, let bodyHeight = recorder.bodyHeight {
                    #expect(barFrame.height <= bodyHeight * 0.5 + 1.0,
                            "\(name) at \(size): bar height \(barFrame.height) exceeds 50 % cap \(bodyHeight * 0.5)")
                }
                if hasRunningStep {
                    let stepFrame = try #require(recorder.runningStepFrame, "\(name) at \(size): missing running step frame")
                    let barFrame = try #require(recorder.barFrame, "\(name) at \(size): missing bar frame")
                    let statusTop = barFrame.minY + FlayerMetrics.outlineWidth + FlayerSpace.md
                    #expect(stepFrame.minY >= statusTop - 0.5 && stepFrame.maxY <= size.height + 0.5,
                            "\(name) at \(size): running step \(stepFrame) outside status viewport top \(statusTop) .. \(size.height)")
                }
            }
        }

        // Minimum height 560 x 460 at largest text scale (1.5x): action row stays fully inside, bar <= 50 % cap,
        // running step's top stays inside the status viewport, and statusScrolls is active (U1, U8).
        let minSize = CGSize(width: 560, height: 460)
        let minRecorder = hostAndMeasure(fixtures[1].1, size: minSize, textSize: .largest)
        let cancelFrame = try #require(minRecorder.buttonFrames[TranscriptionRunBarModel.primaryIdentifier], "min large-text: missing Cancel frame")
        #expect(cancelFrame.minX >= 0 && cancelFrame.maxX <= minSize.width + 0.5 && cancelFrame.minY >= 0 && cancelFrame.maxY <= minSize.height + 0.5,
                "min large-text: Cancel \(cancelFrame) outside \(minSize)")
        let minBar = try #require(minRecorder.barFrame, "min large-text: missing bar frame")
        let minBody = try #require(minRecorder.bodyHeight, "min large-text: missing body height")
        #expect(minBar.height <= minBody * 0.5 + 1.0, "min large-text: bar height \(minBar.height) exceeds 50 % cap \(minBody * 0.5)")
        let minStep = try #require(minRecorder.runningStepFrame, "min large-text: missing running step frame")
        let minStatusTop = minBar.minY + FlayerMetrics.outlineWidth + FlayerSpace.md
        #expect(minStep.minY >= minStatusTop - 0.5, "min large-text: running step top \(minStep.minY) clipped above status viewport \(minStatusTop)")
        #expect(minRecorder.statusScrolls, "min large-text: expected statusScrolls to be true when capped")

        await coordinator.shutdown()
        coordinator.library.close()
    }

    // MARK: Utility window sizing, single default, installation precedence, duration NBSP, and synthetic band controls (U5-U9)

    @Test func utilityWindowSizingOptionsOnlyOverridesTranscriptionPanel() {
        #expect(FlayerOnlineSubtitlePanel.windowSizingOptions == nil)
        #expect(FlayerDandanplayPanel.windowSizingOptions == nil)
        #expect(FlayerTranscriptionPanel.windowSizingOptions == [])
    }

    @Test func exactlyOneDefaultButtonAcrossFormAndBarInEveryStateFixture() {
        let storedReady = StoredTranscriptInfo(name: "Stored.srt", date: nil, lineCount: 412, inUse: false, entry: nil)
        let storedInUse = StoredTranscriptInfo(name: "Stored.srt", date: nil, lineCount: 412, inUse: true, entry: nil)
        var finished = Self.pipelineState { Self.transcribed(&$0); $0.beginTranslation()
            $0.translated(TranscriptionTranslationOutput(output: Self.translatedFile, translatedLines: 412, warnings: [])) }
        finished.lineCount = 412
        var failedTranslate = Self.pipelineState { Self.transcribed(&$0); $0.beginTranslation() }
        failedTranslate.fail(.translate, reason: "Auth")
        var cancelled = Self.pipelineState { _ in }
        cancelled.cancel()

        struct Case {
            let name: String
            let isRunning: Bool
            let isCancelling: Bool
            let stored: StoredTranscriptInfo?
            let sourceReady: Bool
            let run: TranscriptionPipelineState?
            let canRetry: Bool
            let noModel: Bool
            let startBlock: String?
            let expectedDefaults: Int
            let expectedWinner: String?
        }

        let cases: [Case] = [
            .init(name: "idle-ready", isRunning: false, isCancelling: false, stored: nil, sourceReady: true, run: nil, canRetry: false, noModel: false, startBlock: nil, expectedDefaults: 1, expectedWinner: "开始识别并加载字幕"),
            .init(name: "idle-no-model", isRunning: false, isCancelling: false, stored: nil, sourceReady: true, run: nil, canRetry: false, noModel: true, startBlock: nil, expectedDefaults: 0, expectedWinner: nil),
            .init(name: "idle-blocked", isRunning: false, isCancelling: false, stored: nil, sourceReady: true, run: nil, canRetry: false, noModel: false, startBlock: "blocked", expectedDefaults: 0, expectedWinner: nil),
            .init(name: "running", isRunning: true, isCancelling: false, stored: nil, sourceReady: true, run: Self.pipelineState { _ in }, canRetry: false, noModel: false, startBlock: nil, expectedDefaults: 0, expectedWinner: nil),
            .init(name: "cancelling", isRunning: true, isCancelling: true, stored: nil, sourceReady: true, run: Self.pipelineState { _ in }, canRetry: false, noModel: false, startBlock: nil, expectedDefaults: 0, expectedWinner: nil),
            .init(name: "finished-ok", isRunning: false, isCancelling: false, stored: nil, sourceReady: true, run: finished, canRetry: false, noModel: false, startBlock: nil, expectedDefaults: 0, expectedWinner: nil),
            .init(name: "idle-stored", isRunning: false, isCancelling: false, stored: storedReady, sourceReady: true, run: nil, canRetry: false, noModel: false, startBlock: nil, expectedDefaults: 1, expectedWinner: "使用已有结果"),
            .init(name: "idle-stored-in-use", isRunning: false, isCancelling: false, stored: storedInUse, sourceReady: true, run: nil, canRetry: false, noModel: false, startBlock: nil, expectedDefaults: 0, expectedWinner: nil),
            .init(name: "finished-stored", isRunning: false, isCancelling: false, stored: storedReady, sourceReady: true, run: finished, canRetry: false, noModel: false, startBlock: nil, expectedDefaults: 1, expectedWinner: "使用已有结果"),
            .init(name: "translate-failed", isRunning: false, isCancelling: false, stored: nil, sourceReady: true, run: failedTranslate, canRetry: true, noModel: false, startBlock: nil, expectedDefaults: 1, expectedWinner: "重试翻译"),
            .init(name: "translate-failed-with-stored", isRunning: false, isCancelling: false, stored: storedReady, sourceReady: true, run: failedTranslate, canRetry: true, noModel: false, startBlock: nil, expectedDefaults: 1, expectedWinner: "重试翻译"),
            .init(name: "cancelled", isRunning: false, isCancelling: false, stored: nil, sourceReady: true, run: cancelled, canRetry: false, noModel: false, startBlock: nil, expectedDefaults: 1, expectedWinner: "开始识别并加载字幕"),
        ]

        zh {
            for c in cases {
                let showsStart = c.stored == nil || !c.sourceReady
                let barButtons = TranscriptionRunBarModel.buttons(
                    isRunning: c.isRunning, isCancelling: c.isCancelling, showsStartButton: showsStart,
                    canRetryTranslation: c.canRetry, run: c.run, noModel: c.noModel, startBlock: c.startBlock,
                    translates: c.run?.translates ?? false, engineProblem: nil, retryLanguageProblem: nil
                )
                let barDefaults = barButtons.filter(\.isDefault).map(\.title)
                let storedDefault = TranscriptionRunBarModel.storedCardHasDefault(
                    stored: c.stored, sourceIsReady: c.sourceReady, isRunning: c.isRunning, canRetryTranslation: c.canRetry
                ) ? ["使用已有结果"] : []
                let allDefaults = storedDefault + barDefaults
                #expect(allDefaults.count <= 1, "\(c.name): multiple defaults on screen: \(allDefaults)")
                #expect(allDefaults.count == c.expectedDefaults, "\(c.name): got \(allDefaults)")
                #expect(allDefaults.first == c.expectedWinner, "\(c.name): winner \(String(describing: allDefaults.first)) != \(String(describing: c.expectedWinner))")
            }
        }
    }

    @Test func germanLargeTextDetailLineSplitsIntoWrappablePartsAndPreservesRemainingTime() {
        FlayerL10n.$override.withValue(.de) {
            let detail = TranscriptionProgressDetail(
                phase: .downloading,
                bytesReceived: 412_000_000,
                totalBytes: 1_100_000_000,
                bytesPerSecond: 83_334,
                estimatedSecondsRemaining: 8_256
            )
            let parts = TranscriptionStepList.detailParts(.running(0.37, detail: detail), remote: true) ?? []
            #expect(parts.count == 4, "expected 4 distinct parts for clean wrapping: \(parts)")
            #expect(parts.last?.contains("Noch etwa") == true, "last part must carry remaining time: \(parts)")
            let layouts = TranscriptionSummaryLine.candidateLayouts(for: parts)
            #expect(layouts.contains { $0.count == 2 && $0[1].contains("Noch etwa") },
                    "candidate layouts must offer a clean 2-line wrap keeping remaining time untruncated: \(layouts)")
            // Verify detailLine stays the exact joined form for VoiceOver / existing callers.
            #expect(TranscriptionStepList.detailLine(.running(0.37, detail: detail), remote: true) == parts.joined(separator: " · "))
        }
    }

    @Test func storedCardYieldsDefaultAndProminenceWhenRetryTranslationIsOffered() {
        let storedReady = StoredTranscriptInfo(name: "Clip.srt", date: nil, lineCount: 100, inUse: false, entry: nil)
        #expect(TranscriptionRunBarModel.storedCardHasDefault(stored: storedReady, sourceIsReady: true, isRunning: false, canRetryTranslation: false))
        #expect(!TranscriptionRunBarModel.storedCardHasDefault(stored: storedReady, sourceIsReady: true, isRunning: false, canRetryTranslation: true))
        #expect(SettingsButton.style(role: nil, prominent: true) == .prominent)
        #expect(SettingsButton.style(role: nil, prominent: false) == .secondary)
    }

    @Test func installationProblemTakesPrecedenceOverStaleStepListAndClearsOnEngineChangeOrRefresh() {
        var staleRun = Self.pipelineState { Self.transcribed(&$0); $0.beginTranslation() }
        staleRun.fail(.translate, reason: "old")
        let kind = TranscriptionRunBarModel.statusKind(
            installationProblem: TranscriptionState.damagedInstallationMessage,
            showsSteps: true, run: staleRun, isRunning: false, progress: nil, pageStatus: nil
        )
        #expect(kind == .installationNotice, "installation problem must show ahead of a stale step list")

        let state = TranscriptionState(snapshot: FlayerTranscriptionSnapshot(installationProblem: TranscriptionState.damagedInstallationMessage))
        #expect(state.effectiveInstallationProblem != nil)
        state.engine = .apple
        #expect(state.installationProblem == nil, "switching engine clears installationProblem")

        let state2 = TranscriptionState(snapshot: FlayerTranscriptionSnapshot(installationProblem: TranscriptionState.damagedInstallationMessage))
        let task = state2.refreshModels()
        #expect(state2.installationProblem == nil, "refreshModels clears installationProblem")
        task.cancel()
    }

    @Test func bottomBandDetectorPassesCleanBitmapAndFailsOccupiedBitmap() throws {
        func makeBitmap(drawBarCutOff: Bool) throws -> NSBitmapImageRep {
            let w = 1120, h = 1400
            let rep = try #require(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSColor(srgbRed: 0.95, green: 0.95, blue: 0.95, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: w, height: h).fill()
            if drawBarCutOff {
                // Draw a button/card rectangle intruding into the bottom 16 pt (32 px) band (AppKit origin is bottom-left).
                NSColor(srgbRed: 0.1, green: 0.45, blue: 0.95, alpha: 1).setFill()
                NSRect(x: 700, y: 8, width: 240, height: 44).fill()
            }
            NSGraphicsContext.restoreGraphicsState()
            return rep
        }

        let clean = try Self.bottomBandIsCleanBackground(makeBitmap(drawBarCutOff: false))
        #expect(clean.ok && clean.mismatchCount == 0, "clean bottom 16 pt band must pass: \(clean)")

        let dirty = try Self.bottomBandIsCleanBackground(makeBitmap(drawBarCutOff: true))
        #expect(!dirty.ok && dirty.mismatchCount > 0, "occupied bottom 16 pt band must fail: \(dirty)")
    }

    @Test func englishHeadersUseTitleCaseAndDurationUnitsUseNonBreakingSpaces() {
        FlayerL10n.$override.withValue(.en) {
            #expect(FL("本次识别") == "This Run")
            #expect(FL("已有识别结果") == "Existing Result")
        }
        let detail = TranscriptionProgressDetail(phase: .downloading, bytesReceived: 412_000_000, totalBytes: 1_100_000_000,
                                                 bytesPerSecond: 83_334, estimatedSecondsRemaining: 8_256)
        for lang in [FlayerL10n.Language.en, .de, .ru] {
            FlayerL10n.$override.withValue(lang) {
                let overLimit = TranscriptionStepList.overLimitText(detail) ?? ""
                let remaining = detail.remainingText ?? ""
                #expect(overLimit.contains("\u{00A0}"), "\(lang.rawValue) overLimitText lacks NBSP: \(overLimit)")
                #expect(remaining.contains("\u{00A0}"), "\(lang.rawValue) remainingText lacks NBSP: \(remaining)")
            }
        }
    }

    // MARK: Strings and surfaces (spec sections 7 and 9)

    static let newKeys = ["本次识别", "显示全部设置", "收起全部设置", "正在准备…", "识别进度", "%@：进行中"]

    static let newSurfaces = [
        "panel-transcription-short",
        "panel-transcription-running-short",
        "panel-transcription-drive-preparing-short",
        "panel-transcription-drive-connecting-short",
        "panel-transcription-drive-analysing-short",
        "panel-transcription-drive-running-short",
        "panel-transcription-drive-over-limit-short",
        "panel-transcription-drive-cancelling-short",
        "panel-transcription-translate-running-short",
        "panel-transcription-translate-finished-short",
        "panel-transcription-translate-failed-short",
        "panel-transcription-translate-failed-narrow-short",
        "panel-transcription-finished-summary-short",
        "panel-transcription-finished-vad-off-short",
        "panel-transcription-finished-warning-short",
        "panel-transcription-error-short",
        "panel-transcription-loading-short",
        "panel-transcription-live-refused-short",
        "panel-transcription-same-language-short",
        "panel-transcription-web-stored-short",
        "panel-transcription-running-settings-expanded",
        "panel-transcription-drive-over-limit-min",
        "panel-transcription-translate-failed-narrow-min",
        "panel-transcription-finished-summary-large-text-short",
        "panel-transcription-drive-over-limit-large-text-min",
    ]

    @Test func allSixNewStringsHaveRealTranslationsInAllNineTables() throws {
        let folder = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Resources/Localization")
        for name in ["en", "de", "es", "fr", "ja", "ko", "pt-BR", "ru", "zh-Hant"] {
            let file = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent(name + ".json"))) as? [String: Any])
            let table = try #require(file["strings"] as? [String: String])
            for key in Self.newKeys {
                let value = try #require(table[key], "\(name) lacks \(key)")
                #expect(!value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(name): empty \(key)")
                #expect(FlayerLocalizationTests.specifiers(key) == FlayerLocalizationTests.specifiers(value), "\(name): placeholders of \(key)")
                if !["ja", "ko", "zh-Hant"].contains(name) {
                    #expect(!FlayerLocalizationTests.hasCJK(value), "\(name): Chinese left in \(key)")
                }
            }
        }
    }

    @Test func allTwentyFiveNewSurfacesAreRegisteredAndUnique() {
        let names = FlayerRenderSurfaces.all.map(\.name)
        let uniqueExpected = Set(Self.newSurfaces)
        #expect(uniqueExpected.count == 25)
        for surface in uniqueExpected {
            #expect(names.contains(surface), "missing surface \(surface)")
        }
        #expect(Set(names).count == names.count)
    }

    // MARK: Automated bottom-16-pt band and button-frame render check (spec section 7)

    /// Parses a button frame note written by `FlayerRenderSurfaces+Transcription`:
    /// `"transcription.runBar.primary frame: (x, y, w, h) in window (W x H)"`
    private static func parseFrameNote(_ note: String) -> (id: String, rect: CGRect, window: CGSize)? {
        guard let frameRange = note.range(of: " frame: ("),
              let midRange = note.range(of: ") in window (", range: frameRange.upperBound..<note.endIndex),
              note.hasSuffix(")") else { return nil }
        let id = String(note[..<frameRange.lowerBound])
        let rectParts = note[frameRange.upperBound..<midRange.lowerBound].split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        let sizeParts = note[midRange.upperBound..<note.index(before: note.endIndex)].split(separator: "x").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard rectParts.count == 4, sizeParts.count == 2 else { return nil }
        return (id, CGRect(x: rectParts[0], y: rectParts[1], width: rectParts[2], height: rectParts[3]), CGSize(width: sizeParts[0], height: sizeParts[1]))
    }

    /// Checks that the bottom `FlayerSpace.lg` (16 pt) band of a rendered transcription PNG contains only the window background colour
    /// (excluding rounded window corners and the 1 px outer window border).
    static func bottomBandIsCleanBackground(_ rep: NSBitmapImageRep) -> (ok: Bool, mismatchCount: Int) {
        let scale = Int(FlayerRenderUI.backingScale)
        let bandPx = Int(FlayerSpace.lg) * scale  // 32 px at 2x
        // Sample inside the window's horizontal chrome margins (skipping 20 pt rounded bottom corners) and skip the bottom 2 px window border.
        let marginX = 20 * scale
        let yStart = max(0, rep.pixelsHigh - bandPx)
        let yEnd = max(yStart, rep.pixelsHigh - 3)
        guard yEnd > yStart, rep.pixelsWide > 2 * marginX,
              let ref = rep.colorAt(x: rep.pixelsWide / 2, y: yEnd - 1)?.usingColorSpace(.sRGB) else {
            return (false, -1)
        }
        var mismatches = 0
        for y in yStart..<yEnd {
            for x in marginX..<(rep.pixelsWide - marginX) {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if abs(c.redComponent - ref.redComponent) > 0.025 ||
                   abs(c.greenComponent - ref.greenComponent) > 0.025 ||
                   abs(c.blueComponent - ref.blueComponent) > 0.025 {
                    mismatches += 1
                }
            }
        }
        return (mismatches == 0, mismatches)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_RENDER_UI_TEST"] == "1"))
    func renderedTranscriptionSurfacesKeepBottom16PtCleanAndButtonsInsideWindow() throws {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-render-runbar-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: out) }
        let surfaces = [
            "panel-transcription-short",
            "panel-transcription-drive-over-limit-short",
            "panel-transcription-translate-failed-narrow-short",
            "panel-transcription-error-short",
            "panel-transcription-drive-over-limit-min",
            "panel-transcription-translate-failed-narrow-min",
            "panel-transcription-drive-over-limit-large-text-min",
            "panel-transcription-web-stored-short",
        ]
        var args = ["--render-ui", "--out", out.path, "--appearance", "light", "--language", "zh-Hans"]
        for s in surfaces { args += ["--surface", s] }
        #expect(FlayerRenderUI.run(arguments: args) == 0)

        for surface in surfaces {
            let base = "\(surface)--light--zh-Hans"
            let pngData = try Data(contentsOf: out.appendingPathComponent(base + ".png"))
            let rep = try #require(NSBitmapImageRep(data: pngData))
            let sidecar = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: out.appendingPathComponent(base + ".json"))) as? [String: Any])
            let notes = sidecar["notes"] as? [String] ?? []
            let frames = notes.compactMap(Self.parseFrameNote)

            if surface == "panel-transcription-web-stored-short" {
                #expect(frames.filter { $0.id.hasPrefix("transcription.runBar.primary") || $0.id.hasPrefix("transcription.runBar.secondary") }.isEmpty,
                        "web-stored-short must hide the run bar completely")
            } else {
                let check = Self.bottomBandIsCleanBackground(rep)
                #expect(check.ok, "\(surface): bottom 16 pt band had \(check.mismatchCount) non-background pixels")
                let buttonFrames = frames.filter { $0.id == TranscriptionRunBarModel.primaryIdentifier || $0.id == TranscriptionRunBarModel.secondaryIdentifier }
                #expect(!buttonFrames.isEmpty, "\(surface): missing runBar button frame notes in sidecar")
                for entry in buttonFrames {
                    #expect(entry.rect.minX >= 0 && entry.rect.maxX <= entry.window.width + 0.5 &&
                            entry.rect.minY >= 0 && entry.rect.maxY <= entry.window.height + 0.5,
                            "\(surface): \(entry.id) frame \(entry.rect) outside window \(entry.window)")
                }
                if surface.hasSuffix("-min"),
                   let barEntry = frames.first(where: { $0.id == "transcription.runBar.bar" }),
                   let stepEntry = frames.first(where: { $0.id == "transcription.runBar.runningStep" }) {
                    let statusTop = barEntry.rect.minY + FlayerMetrics.outlineWidth + FlayerSpace.md
                    #expect(stepEntry.rect.minY >= statusTop - 0.5,
                            "\(surface): runningStep top \(stepEntry.rect.minY) clipped above status viewport \(statusTop)")
                }
            }
        }

        // U1: verify the running step's top stays inside the status viewport at 560 x 460 + 1.5x in German and Russian too.
        for lang in ["de", "ru"] {
            let langOut = out.appendingPathComponent(lang, isDirectory: true)
            #expect(FlayerRenderUI.run(arguments: [
                "--render-ui", "--out", langOut.path, "--appearance", "light", "--language", lang,
                "--surface", "panel-transcription-drive-over-limit-large-text-min",
            ]) == 0)
            let base = "panel-transcription-drive-over-limit-large-text-min--light--\(lang)"
            let sidecar = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: langOut.appendingPathComponent(base + ".json"))) as? [String: Any])
            let frames = (sidecar["notes"] as? [String] ?? []).compactMap(Self.parseFrameNote)
            let barEntry = try #require(frames.first(where: { $0.id == "transcription.runBar.bar" }), "\(lang): missing bar frame")
            let stepEntry = try #require(frames.first(where: { $0.id == "transcription.runBar.runningStep" }), "\(lang): missing runningStep frame")
            let statusTop = barEntry.rect.minY + FlayerMetrics.outlineWidth + FlayerSpace.md
            #expect(stepEntry.rect.minY >= statusTop - 0.5,
                    "\(lang) large-text-min: runningStep top \(stepEntry.rect.minY) clipped above status viewport \(statusTop)")
        }
    }
}
