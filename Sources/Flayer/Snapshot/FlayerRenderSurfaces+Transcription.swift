import AppKit
import SwiftUI

/// Snapshot surfaces of the AI transcription panel: the plain states and the ones of the one-click "transcribe, then translate" job.
/// Every state is injected; nothing is read from the disk, the Keychain or the network and no job runs. The window height follows the
/// rule of the real window: the designed size, taller when the content needs it (the step list, a status), never above 92 % of the
/// screen's visible height.
extension FlayerRenderSurfaces {
    private static let transcriptionFolder = FlayerRenderPath.home.appendingPathComponent("Models", isDirectory: true)
    private static let transcriptionSmall = transcriptionFolder.appendingPathComponent("ggml-small-q5_1.bin", isDirectory: false)
    private static let transcriptionModels = [transcriptionFolder.appendingPathComponent("ggml-base-q5_1.bin", isDirectory: false), transcriptionSmall]
    private static let transcriptFile = URL(fileURLWithPath: "/Movies/Alpine Trail.ai.auto.srt")
    private static var translatedFile: URL {
        URL(fileURLWithPath: FlayerRenderSampleText.pick("/Movies/Alpine Trail.ai.auto.zh-Hans.双语.srt", latin: "/Movies/Alpine Trail.ai.auto.zh-Hans.bilingual.srt"))  // l10n-ignore
    }

    // MARK: Fixtures of the model list, the sources and the stored result (invented titles; nothing is read)

    private static func fixtureHome(_ path: String) -> URL {
        FlayerRenderPath.home.appendingPathComponent(path, isDirectory: true)
    }

    /// A model of the search result: `folder` nil is Flayer's own folder.
    private static func foundModel(_ file: String, bytes: Int64, folder: URL? = nil, catalogue: Bool) -> WhisperAvailableModel {
        let root = folder ?? transcriptionFolder
        return WhisperAvailableModel(url: root.appendingPathComponent(file), bytes: bytes, source: folder.map { .discovered(folder: $0) } ?? .flayer,
                                     entry: catalogue ? WhisperModelCatalog.entry(forFileName: file) : nil, vadURL: nil)
    }

    private static var severalModels: [WhisperAvailableModel] {
        [foundModel("ggml-small-q5_1.bin", bytes: 190_085_487, catalogue: true),
         foundModel("ggml-large-v3-turbo.bin", bytes: 1_624_555_275, folder: fixtureHome(".watch-cli/models"), catalogue: false),
         foundModel("ggml-base-q5_1.bin", bytes: 59_707_625, folder: fixtureHome("whisper.cpp/models"), catalogue: true)]
    }

    /// The readable name of the stored result, as the subtitle list words it.
    private static var storedName: String {
        AISubtitleTrackResult(record: .transcript(language: "ja", engine: .whisper, modelName: "small-q5_1", identity: nil, now: fixtureDate),
                              fileName: "ai.ja.srt", fromCache: true, canDelete: true).displayName
    }

    private static let fixtureDate = Date(timeIntervalSinceReferenceDate: 784_000_000)

    private static let localSource = TranscriptionSourceStatus.ready(name: "Alpine Trail 4K.mkv", kind: .localFile)

    /// A state of the pure pipeline reached by the events a real run produces.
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

    /// `visibleHeight` is the visible height of the screen the window grows on (the real window stops at 92 % of it and scrolls); a
    /// state that is taller than that is drawn on a taller imaginary screen so that the picture shows all of it.
    /// When `windowHeight` is set, the window is drawn at that exact height (no growth), as on a shorter screen or after resizing.
    private static func transcriptionPanel(_ name: String, width: CGFloat? = nil, windowHeight: CGFloat? = nil,
                                           visibleHeight: CGFloat = 1000, textSize: FlayerTextSize? = nil,
                                           scrollFormTo: CGFloat? = nil, note: String,
                                           _ snapshot: @escaping () -> FlayerTranscriptionSnapshot) -> FlayerRenderSurface {
        var designed = FlayerMetrics.utilityTranscriptionSize
        if let width { designed.width = width }
        if let windowHeight { designed.height = windowHeight }
        return .init(name: name, group: "panel", size: designed) { env in
            OpenAICompatiblePreferences.snapshotSummary = "DeepSeek · deepseek-chat"
            let recorder = TranscriptionRunBarGeometryRecorder()
            @MainActor func content(_ session: FlayerSession) -> some View {
                FlayerTranscriptionPanel(session: session, snapshot: snapshot())
                    .environment(\.transcriptionRunBarGeometry, recorder)
            }
            let effectiveTextSize = env.options.textSize ?? textSize
            let height: CGFloat
            if let windowHeight {
                height = windowHeight
            } else {
                if let effectiveTextSize { FlayerPreferencesStore.shared.value.interfaceTextSize = effectiveTextSize }
                // The rule of FlayerUtilityWindows.growToFit, for a state that is the window's content from the start.
                let needed = FlayerUtilityWindows.fittingHeight(of: content(env.session).tint(FlayerPalette.accent), width: designed.width)
                height = FlayerUtilityWindows.grownHeight(current: designed.height, needed: needed, visibleHeight: visibleHeight)
            }
            let size = CGSize(width: designed.width, height: height)
            var built = titledWindow(env, title: FL("AI 字幕识别"), size: size, hidesTitle: true) {
                content(env.session).tint(FlayerPalette.accent).flayerTextScaleRoot()
            }
            // Re-apply after `titledWindow` (whose `fixture.apply(.playing)` resets shared preferences and snapshot hooks).
            OpenAICompatiblePreferences.snapshotSummary = "DeepSeek · deepseek-chat"
            if let effectiveTextSize { FlayerPreferencesStore.shared.value.interfaceTextSize = effectiveTextSize }
            if let scrollFormTo {
                built.prepareCapture = { window in
                    guard let scrollView = Self.formScrollView(in: window.contentView),
                          let doc = scrollView.documentView else { return }
                    let maxY = max(doc.frame.height - scrollView.contentView.bounds.height, 0)
                    let y = doc.isFlipped ? min(scrollFormTo, maxY) : max(maxY - scrollFormTo, 0)
                    scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                }
            }
            built.collectNotes = { window in
                let bounds = window.contentView?.bounds ?? .zero
                var out: [String] = []
                for id in [TranscriptionRunBarModel.primaryIdentifier, TranscriptionRunBarModel.secondaryIdentifier] {
                    if let rect = recorder.buttonFrames[id] {
                        out.append(String(format: "%@ frame: (%.1f, %.1f, %.1f, %.1f) in window (%.0f x %.0f)",
                                          id, rect.minX, rect.minY, rect.width, rect.height, bounds.width, bounds.height))
                    }
                }
                if let barRect = recorder.barFrame {
                    out.append(String(format: "transcription.runBar.bar frame: (%.1f, %.1f, %.1f, %.1f) in window (%.0f x %.0f)",
                                      barRect.minX, barRect.minY, barRect.width, barRect.height, bounds.width, bounds.height))
                }
                if let stepRect = recorder.runningStepFrame {
                    out.append(String(format: "transcription.runBar.runningStep frame: (%.1f, %.1f, %.1f, %.1f) in window (%.0f x %.0f)",
                                      stepRect.minX, stepRect.minY, stepRect.width, stepRect.height, bounds.width, bounds.height))
                }
                if recorder.statusScrolls {
                    out.append("transcription.runBar.statusScrolls: active")
                }
                return out
            }
            built.notes.append("State injected through the panel's snapshot initialiser; no key, network, keychain or model folder was used.")
            if windowHeight != nil {
                built.notes.append("Drawn at fixed window size \(Int(size.width)) x \(Int(size.height)) pt (no growth).")
            } else if height > designed.height {
                built.notes.append("Drawn at the height the window has after it grew for this content (never above 92 % of a \(Int(visibleHeight)) pt visible screen height); the real window grows by the same rule when the step list or a status appears.")
            }
            if let textSize {
                built.notes.append("Rendered at interfaceTextSize = \(textSize.rawValue) (scale \(textSize.scale)x).")
            }
            built.notes.append(note)
            return built
        }
    }

    /// Finds the grouped Form's scroll view (the topmost scroll view inside the content view, above any pinned footer scroll view).
    private static func formScrollView(in root: NSView?) -> NSScrollView? {
        guard let root else { return nil }
        var found: [NSScrollView] = []
        func walk(_ view: NSView) {
            if let scroll = view as? NSScrollView { found.append(scroll) }
            for child in view.subviews { walk(child) }
        }
        walk(root)
        return found.max { a, b in
            a.convert(a.bounds, to: root).maxY < b.convert(b.bounds, to: root).maxY
        }
    }

    private static let driveSource = TranscriptionSourceStatus.ready(name: "Season 1/Episode 04.mkv", kind: .driveFile)

    /// The download of step 1: 412 MB of 1.1 GB at `bytesPerSecond`, `remaining` seconds left.
    private static func downloading(bytesPerSecond: Double, remaining: TimeInterval) -> TranscriptionProgressDetail {
        .init(phase: .downloading, bytesReceived: 412_000_000, totalBytes: 1_100_000_000, bytesPerSecond: bytesPerSecond, estimatedSecondsRemaining: remaining)
    }

    /// A finished Whisper run with a translation; `summary` is what the run reported.
    private static func finishedRun(_ summary: WhisperRunSummary) -> TranscriptionPipelineState {
        var state = pipelineState {
            $0.transcribed(TranscriptionOutput(cues: Array(repeating: SubtitleCue(start: 0, end: 1, text: "x"), count: 412), detectedLanguage: "en", note: nil,
                                               whisperSummary: summary))
            $0.transcriptSaved(transcriptFile); $0.transcriptLoaded(transcriptFile)
            $0.beginTranslation()
            $0.translated(TranscriptionTranslationOutput(output: translatedFile, translatedLines: 412, warnings: []))
        }
        state.lineCount = 412
        return state
    }

    /// An invented prompt of 23 characters (names and titles that do not exist); the latin mode's English prompt has 23 characters too.
    static var fixturePrompt: String { FlayerRenderSampleText.pick("雾港旅人、安娜·维特、北原灯塔、零号档案馆、7", latin: "Misty Quay, Ada Vale, 7") }  // l10n-ignore

    static let transcription: [FlayerRenderSurface] = [
        transcriptionPanel("panel-transcription-quality", visibleHeight: 1500, note: "Idle, Whisper: Recognition Quality on Balanced with its note, language Japanese (the last explicit choice), Advanced closed.") {
            let models = severalModels
            return .init(models: models.map(\.url), model: models[0].url, available: models, canDownload: true, language: "ja", source: localSource)
        },
        transcriptionPanel("panel-transcription-auto-language", visibleHeight: 1500, note: "Precise with its note, language Auto-detect with the 30-second note, Advanced open with a 23-character prompt and its counter (render in de and ru as well).") {
            let models = severalModels
            return .init(models: models.map(\.url), model: models[0].url, available: models, canDownload: true, language: "auto", source: localSource,
                         quality: .precise, prompt: fixturePrompt, advancedExpanded: true)
        },
        transcriptionPanel("panel-transcription-finished-summary", visibleHeight: 1500, note: "Finished with a translation: under the file names the run summary with all four parts (voice detection on, 214 segments, 12 coarse cues, 7 repeated lines removed).") {
            let models = severalModels
            let state = finishedRun(WhisperRunSummary(vadRequested: true, vadRan: true, speechSegments: 214, coarseTimingCues: 12, removedCues: 7,
                                                      dtwRequested: false, dtwRan: false))
            return .init(models: models.map(\.url), model: models[0].url, message: TranscriptionPipelineMessages.finished(state: state),
                         translates: true, run: state, available: models, canDownload: true, source: localSource)
        },
        transcriptionPanel("panel-transcription-finished-vad-off", visibleHeight: 1500, note: "Finished, voice detection was asked for but did not run: the summary line in the warning colour (VAD inactive).") {
            let models = severalModels
            let state = finishedRun(WhisperRunSummary(vadRequested: true, vadRan: false, speechSegments: nil, coarseTimingCues: 0, removedCues: 3,
                                                      dtwRequested: false, dtwRan: false))
            return .init(models: models.map(\.url), model: models[0].url, message: TranscriptionPipelineMessages.finished(state: state),
                         translates: true, run: state, available: models, canDownload: true, source: localSource)
        },
        transcriptionPanel("panel-transcription-loading", visibleHeight: 1500, note: "A network-drive video that is still loading: file and source rows, the status row with a spinner, the start button enabled with the caption that the subtitle is loaded after the video.") {
            let models = severalModels
            return .init(models: models.map(\.url), model: models[0].url, available: models, canDownload: true,
                         source: .loading(name: "Season 1/Episode 04.mkv", kind: .driveFile))
        },
        transcriptionPanel("panel-transcription-loading-stored", visibleHeight: 1500, note: "Still loading and a stored result exists: the card is replaced by one caption (usable once loaded); the start button stays.") {
            let models = severalModels
            return .init(models: models.map(\.url), model: models[0].url, available: models, canDownload: true, language: "ja",
                         source: .loading(name: "Season 1/Episode 04.mkv", kind: .driveFile),
                         stored: StoredTranscriptInfo(name: storedName, date: fixtureDate, lineCount: 412, inUse: false, entry: nil))
        },
        transcriptionPanel("panel-transcription-load-failed", visibleHeight: 1500, note: "The item failed to load: the back end's message where the file would be; the start button disabled.") {
            let models = severalModels
            return .init(models: models.map(\.url), model: models[0].url, available: models, canDownload: true,
                         source: .failed(TranscriptionInputError.failed.errorDescription ?? ""))
        },
        transcriptionPanel("panel-transcription", note: "The panel as it opens: two model files, the translation switch off, a file playing; the window opens as tall as its content needs.") {
            .init(models: transcriptionModels, model: transcriptionSmall)
        },
        transcriptionPanel("panel-transcription-running", note: "Two model files, a running job at 42 %, the translation switch off.") {
            .init(models: transcriptionModels, model: transcriptionSmall, progress: 0.42)
        },
        transcriptionPanel("panel-transcription-error", note: "The damaged-installation warning (missing bundled whisper-cli or FFmpeg) is shown in a card aligned with the pane and disables the start button.") {
            .init(installationProblem: TranscriptionState.damagedInstallationMessage)
        },
        transcriptionPanel("panel-transcription-translate-idle", note: "The switch is on: target language, output and the read-only engine row with its Change button; nothing is running.") {
            .init(models: transcriptionModels, model: transcriptionSmall, translates: true)
        },
        transcriptionPanel("panel-transcription-translate-running", note: "Running at the translation step: audio and transcription are done, the translation is at 35 %.") {
            var state = pipelineState { transcribed(&$0); $0.beginTranslation(); $0.translationProgress(0.35) }
            state.steps[.translate] = .running(0.35)
            return .init(models: transcriptionModels, model: transcriptionSmall, translates: true, run: state)
        },
        transcriptionPanel("panel-transcription-translate-finished", note: "Finished: all three steps done, the closing line names the translated file.") {
            var state = pipelineState { transcribed(&$0); $0.beginTranslation()
                $0.translated(TranscriptionTranslationOutput(output: translatedFile, translatedLines: 412, warnings: [])) }
            state.lineCount = 412
            return .init(models: transcriptionModels, model: transcriptionSmall, message: TranscriptionPipelineMessages.finished(state: state), translates: true, run: state)
        },
        transcriptionPanel("panel-transcription-translate-failed", note: "The translation step failed (wrong API key): the message names the step and says what was kept; the Retry Translation button stands beside the start button.") {
            var state = pipelineState { transcribed(&$0); $0.beginTranslation() }
            let reason = OpenAICompatibleFailure.authentication.humanMessage
            state.fail(.translate, reason: reason)
            return .init(models: transcriptionModels, model: transcriptionSmall,
                         message: TranscriptionPipelineMessages.failure(step: .translate, reason: reason, state: state), translates: true, run: state)
        },
        transcriptionPanel("panel-transcription-translate-failed-stored", visibleHeight: 1500,
                           note: "Translation failed while a stored result card is also shown: Use Existing Result is secondary and non-default while Retry Translation is the sole prominent default button.") {
            let models = severalModels
            var state = pipelineState { transcribed(&$0); $0.beginTranslation() }
            let reason = OpenAICompatibleFailure.authentication.humanMessage
            state.fail(.translate, reason: reason)
            return .init(models: models.map(\.url), model: models[0].url,
                         message: TranscriptionPipelineMessages.failure(step: .translate, reason: reason, state: state),
                         translates: true, run: state, available: models, canDownload: true, source: localSource,
                         stored: StoredTranscriptInfo(name: storedName, date: fixtureDate, lineCount: 412, inUse: false, entry: nil))
        },
        transcriptionPanel("panel-transcription-translate-failed-narrow", width: FlayerMetrics.utilityTranscriptionMinimum.width, visibleHeight: 1500,
                           note: "The failed state at the window's minimum width: every row has to fall back to its stacked form, nothing is cut.") {
            var state = pipelineState { transcribed(&$0); $0.beginTranslation() }
            let reason = OpenAICompatibleFailure.authentication.humanMessage
            state.fail(.translate, reason: reason)
            return .init(models: transcriptionModels, model: transcriptionSmall,
                         message: TranscriptionPipelineMessages.failure(step: .translate, reason: reason, state: state), translates: true, run: state)
        },
        transcriptionPanel("panel-transcription-models", visibleHeight: 1500, note: "Three models found on this Mac: one verified in Flayer's folder (selected), one unverified in /Fixture/.watch-cli/models, one verified in a whisper.cpp checkout; the download and file buttons under the list.") {
            let models = severalModels
            return .init(models: models.map(\.url), model: models[0].url, available: models, canDownload: true, source: localSource)
        },
        transcriptionPanel("panel-transcription-models-narrow", width: FlayerMetrics.utilityTranscriptionMinimum.width, visibleHeight: 1500,
                           note: "The model list at the window's minimum width: names truncate in the middle, the verified badges and sizes stay.") {
            let models = severalModels
            return .init(models: models.map(\.url), model: models[1].url, available: models, canDownload: true, source: localSource)
        },
        transcriptionPanel("panel-transcription-searching", visibleHeight: 1500, note: "The folders are being searched and nothing is known yet: a spinner and the back end's searching sentence in place of the list.") {
            .init(searchingModels: true, source: localSource)
        },
        transcriptionPanel("panel-transcription-no-model", visibleHeight: 1500, note: "No model anywhere on this Mac: one line, the download as the primary button, a file chosen elsewhere as the other; no instruction to copy a file into a folder.") {
            .init(canDownload: true, source: localSource)
        },
        transcriptionPanel("panel-transcription-apple-no-language", visibleHeight: 1500, note: "Apple speech and no language chosen: the model list is gone (with a one-line reason), the automatic entry is not offered, the picker says nothing is chosen, the sentence under it explains why, and the start button is disabled.") {
            .init(usesAppleSpeech: true, source: localSource)
        },
        transcriptionPanel("panel-transcription-same-language", visibleHeight: 1500, note: "Spoken language Japanese and target language Japanese: the back end's same-language sentence stands under the target before anything starts; the start button is disabled.") {
            let models = severalModels
            return .init(models: models.map(\.url), model: models[0].url, translates: true, targetLanguage: "ja",
                         available: models, canDownload: true, language: "ja", source: localSource)
        },
        transcriptionPanel("panel-transcription-drive-running", visibleHeight: 1500, note: "A video on a network drive, translation on: fetching the audio is downloading at 37 % (412 MB of 1.1 GB, 0.9 MB/s, about 13 minutes left) with the detail line under the step, then recognising and translating; the cancel button.") {
            let models = severalModels
            let state = pipelineState { $0.audioExtractionProgress(0.37, detail: downloading(bytesPerSecond: 900_000, remaining: 780)) }
            return .init(models: models.map(\.url), model: models[0].url, progress: 0.037, translates: true, run: state,
                         available: models, canDownload: true, source: driveSource)
        },
        transcriptionPanel("panel-transcription-drive-preparing", visibleHeight: 1500, note: "Step 1 just started: the phase word instead of a percentage, the preparing detail line, no progress bar (no fraction is known).") {
            let models = severalModels
            return .init(models: models.map(\.url), model: models[0].url, progress: 0, translates: true, run: pipelineState { _ in },
                         available: models, canDownload: true, source: driveSource)
        },
        transcriptionPanel("panel-transcription-drive-connecting", visibleHeight: 1500, note: "Step 1 connecting to the server: the phase word, the connecting detail line, no progress bar.") {
            let models = severalModels
            let state = pipelineState { $0.audioExtractionProgress(nil, detail: .init(phase: .connecting)) }
            return .init(models: models.map(\.url), model: models[0].url, progress: 0, translates: true, run: state,
                         available: models, canDownload: true, source: driveSource)
        },
        transcriptionPanel("panel-transcription-drive-analysing", visibleHeight: 1500, note: "Step 1 analysing the file: 6.2 MB read at 1.1 MB/s, no fraction yet, so no progress bar.") {
            let models = severalModels
            let state = pipelineState { $0.audioExtractionProgress(nil, detail: .init(phase: .analysing, bytesReceived: 6_200_000, bytesPerSecond: 1_100_000)) }
            return .init(models: models.map(\.url), model: models[0].url, progress: 0, translates: true, run: state,
                         available: models, canDownload: true, source: driveSource)
        },
        transcriptionPanel("panel-transcription-drive-over-limit", visibleHeight: 1500, note: "Downloading at 37 % at a speed that would need about 3 h 40 min for the whole file: the over-limit warning under the bar.") {
            let models = severalModels
            let state = pipelineState { $0.audioExtractionProgress(0.37, detail: downloading(bytesPerSecond: 83_334, remaining: 8_256)) }
            return .init(models: models.map(\.url), model: models[0].url, progress: 0.037, translates: true, run: state,
                         available: models, canDownload: true, source: driveSource)
        },
        transcriptionPanel("panel-transcription-drive-cancelling", visibleHeight: 1500, note: "The same run after Cancel was pressed and before the job has stopped: the button is disabled and says so.") {
            let models = severalModels
            let state = pipelineState { $0.audioExtractionProgress(0.40, detail: downloading(bytesPerSecond: 900_000, remaining: 780)) }
            return .init(models: models.map(\.url), model: models[0].url, progress: 0.04, translates: true, run: state,
                         available: models, canDownload: true, source: .ready(name: "Season 1/Episode 04.mkv", kind: .driveFile), cancelling: true)
        },
        transcriptionPanel("panel-transcription-web-stored", visibleHeight: 1500, note: "A web video that was recognised before: the stored result with its readable name and date at the top, Use Existing Result and Recognize Again.") {
            let models = severalModels
            return .init(models: models.map(\.url), model: models[0].url, available: models, canDownload: true, language: "ja",
                         source: .ready(name: "Rainy Night Walk · Tokyo (4K)", kind: .webVideo),
                         stored: StoredTranscriptInfo(name: storedName, date: fixtureDate, lineCount: 412, inUse: false, entry: nil))
        },
        transcriptionPanel("panel-transcription-web-stored-in-use", visibleHeight: 1500, note: "The same video after automatic reuse attached the stored result: it says the result is in use and only Recognize Again remains.") {
            let models = severalModels
            return .init(models: models.map(\.url), model: models[0].url, available: models, canDownload: true, language: "ja",
                         source: .ready(name: "Rainy Night Walk · Tokyo (4K)", kind: .webVideo),
                         stored: StoredTranscriptInfo(name: storedName, date: fixtureDate, lineCount: 412, inUse: true, entry: nil))
        },
        transcriptionPanel("panel-transcription-long-names", width: FlayerMetrics.utilityTranscriptionMinimum.width, visibleHeight: 1700,
                           note: "Very long names at the minimum width (render it in de and ru too): a model file, a video title and a stored result's name are cut in the middle or wrap, never run out of the window.") {
            let long = [foundModel("ggml-large-v3-turbo-q5_0-finetuned-for-japanese-anime-dialogue-2026-edition.bin", bytes: 574_041_195, catalogue: false),
                        foundModel("ggml-small-q5_1.bin", bytes: 190_085_487, catalogue: true)]
            return .init(models: long.map(\.url), model: long[0].url, translates: true, targetLanguage: "ja", available: long, canDownload: true, language: "ja",
                         source: .ready(name: "Rainy Night Walk · Tokyo at Midnight · Complete Uncut Director's Edition (2160p HDR) [Remastered].webm", kind: .webVideo),
                         stored: StoredTranscriptInfo(name: storedName + " · Complete Uncut Director's Edition", date: fixtureDate, lineCount: 412, inUse: false, entry: nil))
        },
        transcriptionPanel("panel-transcription-live-refused", visibleHeight: 1500, note: "A live stream: nothing can be recognised; the back end's reason stands where the file name would be and the start button is disabled.") {
            let models = severalModels
            return .init(models: models.map(\.url), model: models[0].url, available: models, canDownload: true,
                         source: .refused(AudioExtractionError.live.errorDescription ?? ""))
        },
        transcriptionPanel("panel-transcription-finished-warning", visibleHeight: 1500, note: "Finished with a translation: the closing line and, under it, the note that identical lines were written once.") {
            let models = severalModels
            var state = pipelineState { transcribed(&$0); $0.beginTranslation()
                $0.translated(TranscriptionTranslationOutput(output: translatedFile, translatedLines: 412,
                                                             warnings: [FL("有 \(12) 句的译文与原文相同，未重复写出。")])) }
            state.lineCount = 412
            return .init(models: models.map(\.url), model: models[0].url, message: TranscriptionPipelineMessages.finished(state: state),
                         translates: true, run: state, available: models, canDownload: true, source: localSource)
        },

        // MARK: Pinned run-bar fixed-height surfaces (trial 4 spec section 7)

        transcriptionPanel("panel-transcription-short", windowHeight: 700, note: "Idle at 560 x 700: scrolling settings above, pinned bar with only Start button at the bottom.") {
            let models = severalModels
            return .init(models: models.map(\.url), model: models[0].url, available: models, canDownload: true, source: localSource)
        },
        transcriptionPanel("panel-transcription-running-short", windowHeight: 700, note: "Local run at 42 % at 560 x 700: run summary above, non-stepped progress and Cancel in the pinned bar.") {
            .init(models: transcriptionModels, model: transcriptionSmall, progress: 0.42)
        },
        transcriptionPanel("panel-transcription-drive-preparing-short", windowHeight: 700, note: "Drive run step 1 preparing at 560 x 700: phase word, detail line, no progress bar, Cancel pinned.") {
            let models = severalModels
            return .init(models: models.map(\.url), model: models[0].url, progress: 0, translates: true, run: pipelineState { _ in },
                         available: models, canDownload: true, source: driveSource)
        },
        transcriptionPanel("panel-transcription-drive-connecting-short", windowHeight: 700, note: "Drive run step 1 connecting at 560 x 700.") {
            let models = severalModels
            let state = pipelineState { $0.audioExtractionProgress(nil, detail: .init(phase: .connecting)) }
            return .init(models: models.map(\.url), model: models[0].url, progress: 0, translates: true, run: state,
                         available: models, canDownload: true, source: driveSource)
        },
        transcriptionPanel("panel-transcription-drive-analysing-short", windowHeight: 700, note: "Drive run step 1 analysing at 560 x 700: bytes and speed, no progress bar.") {
            let models = severalModels
            let state = pipelineState { $0.audioExtractionProgress(nil, detail: .init(phase: .analysing, bytesReceived: 6_200_000, bytesPerSecond: 1_100_000)) }
            return .init(models: models.map(\.url), model: models[0].url, progress: 0, translates: true, run: state,
                         available: models, canDownload: true, source: driveSource)
        },
        transcriptionPanel("panel-transcription-drive-running-short", windowHeight: 700, note: "Drive run downloading at 37 % at 560 x 700: run summary above, detail and progress bar under step 1 in the pinned bar.") {
            let models = severalModels
            let state = pipelineState { $0.audioExtractionProgress(0.37, detail: downloading(bytesPerSecond: 900_000, remaining: 780)) }
            return .init(models: models.map(\.url), model: models[0].url, progress: 0.037, translates: true, run: state,
                         available: models, canDownload: true, source: driveSource)
        },
        transcriptionPanel("panel-transcription-drive-over-limit-short", windowHeight: 700, note: "Drive run over 3-hour limit at 560 x 700: warning indented directly under the progress bar of step 1.") {
            let models = severalModels
            let state = pipelineState { $0.audioExtractionProgress(0.37, detail: downloading(bytesPerSecond: 83_334, remaining: 8_256)) }
            return .init(models: models.map(\.url), model: models[0].url, progress: 0.037, translates: true, run: state,
                         available: models, canDownload: true, source: driveSource)
        },
        transcriptionPanel("panel-transcription-drive-cancelling-short", windowHeight: 700, note: "Cancelling at 560 x 700: disabled cancelling button in the pinned bar.") {
            let models = severalModels
            let state = pipelineState { $0.audioExtractionProgress(0.40, detail: downloading(bytesPerSecond: 900_000, remaining: 780)) }
            return .init(models: models.map(\.url), model: models[0].url, progress: 0.04, translates: true, run: state,
                         available: models, canDownload: true, source: driveSource, cancelling: true)
        },
        transcriptionPanel("panel-transcription-translate-running-short", windowHeight: 700, note: "Translation step at 35 % at 560 x 700: progress bar under step 3.") {
            var state = pipelineState { transcribed(&$0); $0.beginTranslation(); $0.translationProgress(0.35) }
            state.steps[.translate] = .running(0.35)
            return .init(models: transcriptionModels, model: transcriptionSmall, translates: true, run: state)
        },
        transcriptionPanel("panel-transcription-translate-finished-short", windowHeight: 700, note: "Finished with translation at 560 x 700: three done steps, notice, secondary (non-default) Start button.") {
            var state = pipelineState { transcribed(&$0); $0.beginTranslation()
                $0.translated(TranscriptionTranslationOutput(output: translatedFile, translatedLines: 412, warnings: [])) }
            state.lineCount = 412
            return .init(models: transcriptionModels, model: transcriptionSmall, message: TranscriptionPipelineMessages.finished(state: state),
                         translates: true, run: state)
        },
        transcriptionPanel("panel-transcription-translate-failed-short", windowHeight: 700, note: "Translation failed at 560 x 700: failed step, warning notice, prominent default Retry Translation beside secondary Start.") {
            var state = pipelineState { transcribed(&$0); $0.beginTranslation() }
            let reason = OpenAICompatibleFailure.authentication.humanMessage
            state.fail(.translate, reason: reason)
            return .init(models: transcriptionModels, model: transcriptionSmall,
                         message: TranscriptionPipelineMessages.failure(step: .translate, reason: reason, state: state), translates: true, run: state)
        },
        transcriptionPanel("panel-transcription-translate-failed-stored-short", windowHeight: 700,
                           note: "Translation failed with a stored result card at 560 x 700: Use Existing Result is secondary above while Retry Translation is the sole prominent default button in the pinned bar.") {
            let models = severalModels
            var state = pipelineState { transcribed(&$0); $0.beginTranslation() }
            let reason = OpenAICompatibleFailure.authentication.humanMessage
            state.fail(.translate, reason: reason)
            return .init(models: models.map(\.url), model: models[0].url,
                         message: TranscriptionPipelineMessages.failure(step: .translate, reason: reason, state: state),
                         translates: true, run: state, available: models, canDownload: true, source: localSource,
                         stored: StoredTranscriptInfo(name: storedName, date: fixtureDate, lineCount: 412, inUse: false, entry: nil))
        },
        transcriptionPanel("panel-transcription-translate-failed-narrow-short", width: FlayerMetrics.utilityTranscriptionMinimum.width, windowHeight: 700,
                           note: "Translation failed at minimum width 480 x 700: stacked narrow form above, pinned failure notice and buttons below.") {
            var state = pipelineState { transcribed(&$0); $0.beginTranslation() }
            let reason = OpenAICompatibleFailure.authentication.humanMessage
            state.fail(.translate, reason: reason)
            return .init(models: transcriptionModels, model: transcriptionSmall,
                         message: TranscriptionPipelineMessages.failure(step: .translate, reason: reason, state: state), translates: true, run: state)
        },
        transcriptionPanel("panel-transcription-finished-summary-short", windowHeight: 700, note: "Finished with full 4-part Whisper summary at 560 x 700.") {
            let models = severalModels
            let state = finishedRun(WhisperRunSummary(vadRequested: true, vadRan: true, speechSegments: 214, coarseTimingCues: 12, removedCues: 7,
                                                      dtwRequested: false, dtwRan: false))
            return .init(models: models.map(\.url), model: models[0].url, message: TranscriptionPipelineMessages.finished(state: state),
                         translates: true, run: state, available: models, canDownload: true, source: localSource)
        },
        transcriptionPanel("panel-transcription-finished-vad-off-short", windowHeight: 700, note: "Finished with VAD-inactive warning summary at 560 x 700.") {
            let models = severalModels
            let state = finishedRun(WhisperRunSummary(vadRequested: true, vadRan: false, speechSegments: nil, coarseTimingCues: 0, removedCues: 3,
                                                      dtwRequested: false, dtwRan: false))
            return .init(models: models.map(\.url), model: models[0].url, message: TranscriptionPipelineMessages.finished(state: state),
                         translates: true, run: state, available: models, canDownload: true, source: localSource)
        },
        transcriptionPanel("panel-transcription-finished-warning-short", windowHeight: 700, note: "Finished with identical-lines warning note at 560 x 700.") {
            let models = severalModels
            var state = pipelineState { transcribed(&$0); $0.beginTranslation()
                $0.translated(TranscriptionTranslationOutput(output: translatedFile, translatedLines: 412,
                                                             warnings: [FL("有 \(12) 句的译文与原文相同，未重复写出。")])) }
            state.lineCount = 412
            return .init(models: models.map(\.url), model: models[0].url, message: TranscriptionPipelineMessages.finished(state: state),
                         translates: true, run: state, available: models, canDownload: true, source: localSource)
        },
        transcriptionPanel("panel-transcription-error-short", windowHeight: 700, note: "Damaged-installation notice in the pinned bar at 560 x 700, Start button disabled.") {
            .init(installationProblem: TranscriptionState.damagedInstallationMessage)
        },
        transcriptionPanel("panel-transcription-loading-short", windowHeight: 700, note: "Loading drive item at 560 x 700: caption beside Start button in the pinned bar.") {
            let models = severalModels
            return .init(models: models.map(\.url), model: models[0].url, available: models, canDownload: true,
                         source: .loading(name: "Season 1/Episode 04.mkv", kind: .driveFile))
        },
        transcriptionPanel("panel-transcription-live-refused-short", windowHeight: 700, note: "Live stream refused at 560 x 700: disabled Start button with reason caption in the pinned bar.") {
            let models = severalModels
            return .init(models: models.map(\.url), model: models[0].url, available: models, canDownload: true,
                         source: .refused(AudioExtractionError.live.errorDescription ?? ""))
        },
        transcriptionPanel("panel-transcription-same-language-short", windowHeight: 700, note: "Same spoken and target language at 560 x 700: disabled Start button with same-language caption in the pinned bar.") {
            let models = severalModels
            return .init(models: models.map(\.url), model: models[0].url, translates: true, targetLanguage: "ja",
                         available: models, canDownload: true, language: "ja", source: localSource)
        },
        transcriptionPanel("panel-transcription-web-stored-short", windowHeight: 700, note: "Stored result offered at 560 x 700: pinned bar is hidden completely (no hairline).") {
            let models = severalModels
            return .init(models: models.map(\.url), model: models[0].url, available: models, canDownload: true, language: "ja",
                         source: .ready(name: "Rainy Night Walk · Tokyo (4K)", kind: .webVideo),
                         stored: StoredTranscriptInfo(name: storedName, date: fixtureDate, lineCount: 412, inUse: false, entry: nil))
        },
        transcriptionPanel("panel-transcription-running-settings-expanded", windowHeight: 700, scrollFormTo: 220,
                           note: "Drive running at 560 x 700 with Show All Settings pressed and form scrolled to show disabled settings sections; pinned bar unchanged.") {
            let models = severalModels
            let state = pipelineState { $0.audioExtractionProgress(0.37, detail: downloading(bytesPerSecond: 900_000, remaining: 780)) }
            return .init(models: models.map(\.url), model: models[0].url, progress: 0.037, translates: true, run: state,
                         available: models, canDownload: true, source: driveSource, runSettingsExpanded: true)
        },
        transcriptionPanel("panel-transcription-drive-over-limit-min", windowHeight: FlayerMetrics.utilityTranscriptionMinimum.height,
                           note: "Minimum height 560 x 460: summary partly scrolled, full pinned bar visible.") {
            let models = severalModels
            let state = pipelineState { $0.audioExtractionProgress(0.37, detail: downloading(bytesPerSecond: 83_334, remaining: 8_256)) }
            return .init(models: models.map(\.url), model: models[0].url, progress: 0.037, translates: true, run: state,
                         available: models, canDownload: true, source: driveSource)
        },
        transcriptionPanel("panel-transcription-translate-failed-narrow-min", width: FlayerMetrics.utilityTranscriptionMinimum.width,
                           windowHeight: FlayerMetrics.utilityTranscriptionMinimum.height,
                           note: "Minimum size 480 x 460, translation failure: status block capped with inner scroll, action buttons fully inside.") {
            var state = pipelineState { transcribed(&$0); $0.beginTranslation() }
            let reason = OpenAICompatibleFailure.authentication.humanMessage
            state.fail(.translate, reason: reason)
            return .init(models: transcriptionModels, model: transcriptionSmall,
                         message: TranscriptionPipelineMessages.failure(step: .translate, reason: reason, state: state), translates: true, run: state)
        },
        transcriptionPanel("panel-transcription-finished-summary-large-text-short", windowHeight: 700, textSize: .largest,
                           note: "Finished summary at 560 x 700 with largest interface text scale (1.5x).") {
            let models = severalModels
            let state = finishedRun(WhisperRunSummary(vadRequested: true, vadRan: true, speechSegments: 214, coarseTimingCues: 12, removedCues: 7,
                                                      dtwRequested: false, dtwRan: false))
            return .init(models: models.map(\.url), model: models[0].url, message: TranscriptionPipelineMessages.finished(state: state),
                         translates: true, run: state, available: models, canDownload: true, source: localSource)
        },
        transcriptionPanel("panel-transcription-drive-over-limit-large-text-min", windowHeight: FlayerMetrics.utilityTranscriptionMinimum.height,
                           textSize: .largest,
                           note: "Drive over-limit at minimum height 560 x 460 with largest interface text scale (1.5x): inner scroll active, action row whole.") {
            let models = severalModels
            let state = pipelineState { $0.audioExtractionProgress(0.37, detail: downloading(bytesPerSecond: 83_334, remaining: 8_256)) }
            return .init(models: models.map(\.url), model: models[0].url, progress: 0.037, translates: true, run: state,
                         available: models, canDownload: true, source: driveSource)
        },
    ]
}
