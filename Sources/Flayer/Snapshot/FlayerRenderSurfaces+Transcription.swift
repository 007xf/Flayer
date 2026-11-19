import AppKit
import SwiftUI

/// Snapshot surfaces of the AI transcription panel: the plain states and the ones of the one-click "transcribe, then translate" job.
/// Every state is injected; nothing is read from the disk, the Keychain or the network and no job runs. The window height follows the
/// rule of the real window: the designed size, taller when the content needs it (the step list, a status), never above 92 % of the
/// screen's visible height.
extension FlayerRenderSurfaces {
    private static let transcriptionModels = [URL(fileURLWithPath: "ggml-base-q5_1.bin"), URL(fileURLWithPath: "ggml-small-q5_1.bin")]
    private static let transcriptionSmall = URL(fileURLWithPath: "ggml-small-q5_1.bin")
    private static let transcriptFile = URL(fileURLWithPath: "/Movies/Alpine Trail.ai.auto.srt")
    private static let translatedFile = URL(fileURLWithPath: "/Movies/Alpine Trail.ai.auto.zh-Hans.双语.srt")  // l10n-ignore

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
    private static func transcriptionPanel(_ name: String, width: CGFloat? = nil, visibleHeight: CGFloat = 1000, note: String,
                                           _ snapshot: @escaping () -> FlayerTranscriptionSnapshot) -> FlayerRenderSurface {
        var designed = FlayerMetrics.utilityTranscriptionSize
        if let width { designed.width = width }
        return .init(name: name, group: "panel", size: designed) { env in
            OpenAICompatiblePreferences.snapshotSummary = "DeepSeek · deepseek-chat"
            @MainActor func content(_ session: FlayerSession) -> some View { FlayerTranscriptionPanel(session: session, snapshot: snapshot()) }
            // The rule of FlayerUtilityWindows.growToFit, for a state that is the window's content from the start.
            let needed = FlayerUtilityWindows.fittingHeight(of: content(env.session).tint(FlayerPalette.accent), width: designed.width)
            let height = FlayerUtilityWindows.grownHeight(current: designed.height, needed: needed, visibleHeight: visibleHeight)
            let size = CGSize(width: designed.width, height: height)
            var built = titledWindow(env, title: FL("AI 字幕识别"), size: size, hidesTitle: true) { content(env.session).tint(FlayerPalette.accent).flayerTextScaleRoot() }
            built.notes.append("State injected through the panel's snapshot initialiser; no key, network, keychain or model folder was used.")
            if height > designed.height {
                built.notes.append("Drawn at the height the window has after it grew for this content (never above 92 % of a \(Int(visibleHeight)) pt visible screen height); the real window grows by the same rule when the step list or a status appears.")
            }
            built.notes.append(note)
            return built
        }
    }

    static let transcription: [FlayerRenderSurface] = [
        transcriptionPanel("panel-transcription", note: "The panel as it opens: two model files, the translation switch off, a file playing; the window opens as tall as its content needs.") {
            .init(models: transcriptionModels, model: transcriptionSmall)
        },
        transcriptionPanel("panel-transcription-running", note: "Two model files, a running job at 42 %, the translation switch off.") {
            .init(models: transcriptionModels, model: transcriptionSmall, progress: 0.42)
        },
        transcriptionPanel("panel-transcription-error", note: "The status line shows the damaged-installation message (the bundled whisper-cli is missing).") {
            .init(message: FL("Flayer 的安装已损坏：缺少 whisper-cli 或 FFmpeg。请重新安装 Flayer。"))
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
        transcriptionPanel("panel-transcription-translate-failed-narrow", width: FlayerMetrics.utilityTranscriptionMinimum.width, visibleHeight: 1500,
                           note: "The failed state at the window's minimum width: every row has to fall back to its stacked form, nothing is cut.") {
            var state = pipelineState { transcribed(&$0); $0.beginTranslation() }
            let reason = OpenAICompatibleFailure.authentication.humanMessage
            state.fail(.translate, reason: reason)
            return .init(models: transcriptionModels, model: transcriptionSmall,
                         message: TranscriptionPipelineMessages.failure(step: .translate, reason: reason, state: state), translates: true, run: state)
        },
    ]
}
