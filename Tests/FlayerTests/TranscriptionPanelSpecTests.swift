import Foundation
import Testing
@testable import Flayer

/// The transcription panel's quality, step detail, run summary and loading states, the grouped model list of the download dialog
/// (front-end spec sections 3 and 4). Pure values and a scripted backend: no recognition, no network, no window.
@MainActor
@Suite("Transcription panel: quality, step detail, summary, loading, grouped models")
struct TranscriptionPanelSpecTests {

    @MainActor private final class StageBackend: TranscriptionBackend {
        var stage: PlaybackItemState.Stage = .ready
        var input: Result<TranscriptionInput, Error> = .success(TranscriptionInput(kind: .driveFile, displayName: "Episode 04.mkv", playbackGeneration: 1))
        var transcriptionItemStage: PlaybackItemState.Stage { stage }
        func transcriptionInput() throws -> TranscriptionInput { try input.get() }
        func cachedTranscript(for input: TranscriptionInput, variant: TranscriptVariant) async -> CachedTranscript? { nil }
        func useCachedTranscript(_ entry: CachedTranscript, for input: TranscriptionInput) async throws -> Bool { true }
        func storedTranscriptFacts(_ entry: CachedTranscript) -> (name: String, inUse: Bool) { ("x", false) }
    }

    private func zh<T>(_ body: () -> T) -> T { FlayerL10n.$override.withValue(.zhHans) { body() } }

    // MARK: Step detail (3.2)

    @Test func theRunningStepShowsItsPhaseAndADetailLineAndNoFakeBar() {
        zh {
            let preparing = TranscriptionStepStatus.running(nil, detail: .init(phase: .preparing))
            #expect(TranscriptionStepList.statusText(preparing) == "准备")
            #expect(TranscriptionStepList.detailLine(preparing, remote: true) == "正在确认文件…")
            let connecting = TranscriptionStepStatus.running(nil, detail: .init(phase: .connecting))
            #expect(TranscriptionStepList.statusText(connecting) == "连接")
            #expect(TranscriptionStepList.detailLine(connecting, remote: true) == "正在连接服务器…")
            let analysing = TranscriptionStepStatus.running(nil, detail: .init(phase: .analysing, bytesReceived: 6_200_000, bytesPerSecond: 1_100_000))
            #expect(TranscriptionStepList.detailLine(analysing, remote: true) == "分析文件 · 已读取 \(FlayerFileFacts.size(6_200_000)) · \(FlayerFileFacts.size(1_100_000))/秒")
            // A local file shows the analysing line without bytes, and no line for the other phases.
            #expect(TranscriptionStepList.detailLine(analysing, remote: false) == "分析文件 · \(FlayerFileFacts.size(1_100_000))/秒")
            #expect(TranscriptionStepList.detailLine(preparing, remote: false) == nil)
            let downloading = TranscriptionStepStatus.running(0.37, detail: .init(phase: .downloading, bytesReceived: 412_000_000, totalBytes: 1_100_000_000,
                                                                                   bytesPerSecond: 900_000, estimatedSecondsRemaining: 780))
            #expect(TranscriptionStepList.statusText(downloading) == FlayerL10n.percent(0.37))
            #expect(TranscriptionStepList.detailLine(downloading, remote: true)
                    == "下载 · \(FlayerFileFacts.size(412_000_000)) / \(FlayerFileFacts.size(1_100_000_000)) · \(FlayerFileFacts.size(900_000))/秒 · 剩余约 13分钟")
            // Without a total and without a speed: only what is known.
            let open = TranscriptionStepStatus.running(nil, detail: .init(phase: .downloading, bytesReceived: 1_000_000))
            #expect(TranscriptionStepList.detailLine(open, remote: true) == "下载 · 已读取 \(FlayerFileFacts.size(1_000_000))")
            #expect(TranscriptionStepList.spokenValue(downloading, remote: true).hasPrefix(FlayerL10n.percent(0.37) + "，下载，"))
            // The visible time left and the spoken one are the back end's sentence, "剩余约 ...".
            let remaining = TranscriptionProgressDetail(phase: .downloading, estimatedSecondsRemaining: 780).remainingText ?? ""
            #expect(remaining.hasPrefix("剩余约 "))
            #expect(TranscriptionStepList.spokenValue(downloading, remote: true).hasSuffix("，" + remaining))
        }
        var state = TranscriptionPipelineState(translates: true, separatesAudioExtraction: true)
        state.begin()
        #expect(TranscriptionStepList.runningFraction(state) == nil, "no bar while no fraction is known")
    }

    @Test func theOverLimitWarningAppearsAboveThreeHoursOnlyAndTheVoiceOverValueIsThrottled() {
        let slow = TranscriptionProgressDetail(phase: .downloading, bytesReceived: 1, totalBytes: 1_100_000_000, bytesPerSecond: 83_334)
        let fast = TranscriptionProgressDetail(phase: .downloading, bytesReceived: 1, totalBytes: 1_100_000_000, bytesPerSecond: 900_000)
        zh { #expect(TranscriptionStepList.overLimitText(slow) == "按当前速度约需 3小时40分钟，超过 3小时上限，到时识别会停止。") }
        #expect(TranscriptionStepList.overLimitText(fast) == nil)
        #expect(TranscriptionStepList.overLimitText(nil) == nil)
        let now = Date(timeIntervalSinceReferenceDate: 1_000)
        #expect(TranscriptionThrottledValue.delay(since: now.addingTimeInterval(-6), now: now) == 0)
        #expect(TranscriptionThrottledValue.delay(since: now.addingTimeInterval(-2), now: now) == 3)
    }

    // MARK: Quality and summary (3.1, 3.3)

    @Test func eachQualityHasItsNoteAndTheSummaryLeavesOutZeroParts() {
        zh {
            #expect(TranscriptionPanelText.qualityNote(.balanced).hasPrefix("推荐。"))
            #expect(Set(TranscriptionQuality.allCases.map(TranscriptionPanelText.qualityNote)).count == 3)
            let full = WhisperRunSummary(vadRequested: true, vadRan: true, speechSegments: 214, coarseTimingCues: 12, removedCues: 7, dtwRequested: false, dtwRan: false)
            #expect(TranscriptionPanelText.summary(full)?.text == "人声检测已启用 · 检出 214 段 · 12 句时间较粗 · 已去掉 7 句重复")
            #expect(TranscriptionPanelText.summary(full)?.warning == false)
            let off = WhisperRunSummary(vadRequested: true, vadRan: false, speechSegments: nil, coarseTimingCues: 0, removedCues: 0, dtwRequested: false, dtwRan: false)
            #expect(TranscriptionPanelText.summary(off)?.text == "人声检测未生效")
            #expect(TranscriptionPanelText.summary(off)?.warning == true)
            let none = WhisperRunSummary(vadRequested: false, vadRan: false, speechSegments: 0, coarseTimingCues: 0, removedCues: 0, dtwRequested: false, dtwRan: false)
            #expect(TranscriptionPanelText.summary(none) == nil)
        }
    }

    @Test func theSnapshotCarriesQualityAndPromptAndAppleSpeechHasNoAutomaticNote() {
        let state = TranscriptionState(snapshot: FlayerTranscriptionSnapshot(language: "auto", quality: .precise, prompt: String(repeating: "名", count: 230)))
        #expect(state.quality == .precise)
        #expect(state.initialPrompt.count == TranscriptionPrompt.maximumCharacters)
        #expect(state.automaticLanguageNote != nil)
        let apple = TranscriptionState(snapshot: FlayerTranscriptionSnapshot(usesAppleSpeech: true))
        #expect(apple.automaticLanguageNote == nil)
    }

    // MARK: Loading (3.4)

    @Test func aLoadingItemLetsTheRunStartButKeepsTheStoredResultAndAFailedOneSaysSo() {
        let backend = StageBackend()
        backend.stage = .loading
        #expect(TranscriptionSourceStatus.resolve(backend) == .loading(name: "Episode 04.mkv", kind: .driveFile))
        backend.stage = .resolving
        backend.input = .failure(TranscriptionInputError.loading)
        #expect(TranscriptionSourceStatus.resolve(backend) == .loading(name: nil, kind: nil))
        backend.stage = .failed
        backend.input = .failure(TranscriptionInputError.failed)
        #expect(TranscriptionSourceStatus.resolve(backend) == .failed(TranscriptionInputError.failed.errorDescription ?? ""))

        let loading = TranscriptionState(snapshot: FlayerTranscriptionSnapshot(source: .loading(name: "Episode 04.mkv", kind: .driveFile),
                                                                               stored: StoredTranscriptInfo(name: "s", date: nil, lineCount: 1, inUse: false, entry: nil)))
        #expect(loading.startBlock == nil, "a run can start while the video loads")
        #expect(loading.showsStartButton, "the stored result cannot be used yet, so the start button stays")
        let resolving = TranscriptionState(snapshot: FlayerTranscriptionSnapshot(source: .loading(name: nil, kind: nil)))
        #expect(resolving.startBlock == TranscriptionInputError.loading.errorDescription)
        let failed = TranscriptionState(snapshot: FlayerTranscriptionSnapshot(source: .failed("x")))
        #expect(failed.startBlock == "x")
    }

    @Test func anotherItemGenerationClearsTheStoredResultAndTheMessage() {
        let state = TranscriptionState(snapshot: FlayerTranscriptionSnapshot(message: "old",
                                                                             stored: StoredTranscriptInfo(name: "s", date: nil, lineCount: 1, inUse: false, entry: nil)))
        let backend = StageBackend()
        state.itemChanged(backend, generation: 1)
        #expect(state.stored != nil && state.message == "old", "the first report of an item keeps what is there")
        backend.stage = .loading
        state.itemChanged(backend, generation: 1)
        #expect(state.stored != nil && state.source.isLoading, "a stage change of the same item refreshes the source only")
        state.itemChanged(backend, generation: 2)
        #expect(state.stored == nil && state.message == nil)
    }

    // MARK: Grouped model list (3.5)

    @Test func theGroupedListListsFilesOnDiskWithoutOfferingThemAndTheArrowsSkipThem() {
        let present: Set<String> = ["ggml-small-q5_1", "ggml-kotoba-whisper-v2.0-q5_0"]
        let missing = WhisperModelCatalog.entries.filter { !present.contains($0.id) }
        let requirement = WhisperDownloadRequirement(folder: URL(fileURLWithPath: "/Fixture/Models"), readyModel: nil, choices: missing,
                                                     preselected: missing.first, needsVAD: false, existingVAD: nil)
        let model = WhisperModelDownloadModel(requirement: requirement, downloader: NoDownloader(),
                                              onDisk: ["ggml-small-q5_1": .verified, "ggml-kotoba-whisper-v2.0-q5_0": .verified],
                                              bundledVADVersion: "v5.1.2", isManual: true, finish: { _ in })
        let groups = model.listGroups
        #expect(groups.map(\.group) == [.recommended, .general, .japanese, .english, .addOn])
        let all = groups.flatMap(\.entries)
        #expect(all.contains { $0.id == "ggml-small-q5_1" } && all.contains { $0.id == "ggml-kotoba-whisper-v2.0-q5_0" })
        #expect(!model.isSelectable(WhisperModelCatalog.entry(forFileName: "ggml-small-q5_1.bin")!))
        #expect(groups.last?.entries == [WhisperModelCatalog.vadEntries.last!])
        #expect(!model.selectableIDs.contains("ggml-small-q5_1") && !model.selectableIDs.contains(WhisperModelCatalog.vadEntries.last!.id))
        model.selectedID = model.selectableIDs[0]
        model.moveSelection(by: -1)
        #expect(model.selectedID == model.selectableIDs[0], "Up stays at the top")
        model.moveSelection(by: 1)
        #expect(model.selectedID == model.selectableIDs[1])
        #expect(WhisperModelDownloadModel.spdx("apache-2.0") == "Apache-2.0" && WhisperModelDownloadModel.spdx("mit") == "MIT")
        zh {
            #expect(WhisperModelGroupedList.title(.addOn) == "附加组件")
            let kotoba = WhisperModelCatalog.entry(forFileName: "ggml-kotoba-whisper-bilingual-v1.0-q5_0.bin")!
            #expect(WhisperModelDownloadModel.captionText(kotoba) == "Kotoba Technologies · Apache-2.0 · 日语、英语")
        }
    }

    private final class NoDownloader: WhisperModelDownloading {
        func download(_ entry: WhisperModelEntry, progress: @escaping @Sendable (WhisperDownloadProgress) -> Void) async throws -> URL {
            throw WhisperDownloadError.cancelled
        }
        func cancel() {}
    }

    // MARK: Strings and surfaces

    static let newKeys = [
        "准备", "连接|phase", "分析文件", "下载|phase", "正在确认文件…", "正在连接服务器…", "%@，%@", "按当前速度约需 %@，超过 3小时上限，到时识别会停止。",
        "最快，适合先看个大概；不去掉重复和幻听句子。", "推荐。跳过没有人声的片段，去掉重复和常见的幻听句子。", "更慢、更占内存，减少整段跑偏；建议配 large-v3 或日语专用模型。",
        "人声检测已启用", "人声检测未生效", "检出 %@ 段", "%@ 句时间较粗", "已去掉 %@ 句重复", "已有识别结果：正在载入，载入后可用",
        "可以现在开始；字幕会在视频载入后自动加载。", "状态", "提示词", "例如：人名、作品名、专有名词", "写下人名、作品名等专有名词，帮助识别。不会写进字幕。", "高级",
        "多语言", "跳过没有人声的片段", "%@，%@，%@，%@ 许可，%@", "许可", "附加组件", "已在这台 Mac 上", "已内置 %@", "下载 Whisper 模型",
        "转写在这台 Mac 上离线进行。选择一个模型：",
    ]

    @Test func everyNewStringHasARealTranslationInAllNineTables() throws {
        let folder = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Resources/Localization")
        for name in ["en", "de", "es", "fr", "ja", "ko", "pt-BR", "ru", "zh-Hant"] {
            let file = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent(name + ".json"))) as? [String: Any])
            let table = try #require(file["strings"] as? [String: String])
            for key in Self.newKeys {
                let value = try #require(table[key], "\(name) lacks \(key)")
                #expect(!value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(name): empty \(key)")
                #expect(FlayerLocalizationTests.specifiers(key) == FlayerLocalizationTests.specifiers(value), "\(name): placeholders of \(key)")
                if !["ja", "ko", "zh-Hant"].contains(name) { #expect(!FlayerLocalizationTests.hasCJK(value), "\(name): Chinese left in \(key)") }
            }
            #expect(table["转写在这台 Mac 上离线进行，第一次使用要先下载模型。"] == nil, "\(name) keeps the removed sentence")
        }
    }

    @Test func everySpecSurfaceIsRegistered() {
        let names = FlayerRenderSurfaces.all.map(\.name)
        for name in ["panel-transcription-quality", "panel-transcription-auto-language", "panel-transcription-drive-preparing", "panel-transcription-drive-connecting",
                     "panel-transcription-drive-analysing", "panel-transcription-drive-running", "panel-transcription-drive-over-limit",
                     "panel-transcription-finished-summary", "panel-transcription-finished-vad-off", "panel-transcription-loading",
                     "panel-transcription-loading-stored", "panel-transcription-load-failed", "dialog-whisper-model-consent",
                     "dialog-whisper-model-consent-scrolled", "inspector-subtitles-loading"] {
            #expect(names.contains(name), "missing surface \(name)")
        }
        #expect(Set(names).count == names.count)
    }
}
