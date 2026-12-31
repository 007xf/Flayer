import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    /// The window the dialogs are photographed in.
    static let dialogWindow = CGSize(width: 1180, height: 760)

    /// A dialog the way FlayerDialog presents it in the main window: in the content column, on the ground out of focus.
    static func dialog<Content: View>(_ env: FlayerRenderEnv, width: CGFloat = FlayerMetrics.dialogWidth, @ViewBuilder _ content: () -> Content) -> FlayerRenderBuilt {
        env.fixture.apply(.playing)
        prepareGround(env.session, env)
        let stage = env.session.ui.stage
        let frame = RoomLayout.frame(windowSize: dialogWindow)
        stage.setGeometry(RoomGeometry(size: frame.size, contentX: frame.contentX))
        let surroundings = RoomSurroundings(stage: stage, cover: env.session.ui.roomCover)
        surroundings.frame = frame
        let view = FlayerDialogOver(width: width, surroundings: surroundings, content: content())
            .background { RoomSoftGround(stage: stage) }
            .flayerFamilyRoot(.room)
            .flayerTextScaleRoot()
        var built = FlayerRenderBuilt(view: env.host(view))
        built.size = dialogWindow
        built.notes.append("The dialog as it lies over the main window; the sidebar and the page under it are not drawn.")
        return built
    }

    private static func shaderChain(_ env: FlayerRenderEnv, initial: (inout [MPVShaderChoice]) -> [String]) -> FlayerRenderBuilt {
        var choices = MPVShaderLibrary.choices(userRoot: env.fixture.work.appendingPathComponent("shaders", isDirectory: true))
        let ids = initial(&choices)
        return dialog(env, width: FlayerMetrics.dialogWideWidth) {
            FlayerShaderChainDialog(title: FL("缩放前着色器"), initial: ids, levels: [:], presets: MPVShaderLibrary.presets, choices: choices, finish: { _ in })
        }
    }

    private static func aiName(_ kind: AIResultRecord.Kind) -> String {
        let when = Date(timeIntervalSinceReferenceDate: 784_000_000)
        let spoken = AIResultRecord.transcript(language: "ja", engine: .whisper, modelName: "small-q5_1", identity: nil, now: when)
        let record = kind == .transcript ? spoken : AIResultRecord.translation(language: "zh-Hans", engine: .openAICompatible, transcript: spoken, now: when)
        return AISubtitleTrackResult(record: record, fileName: "ai.srt", fromCache: false, canDelete: true).displayName
    }

    static let dialogs: [FlayerRenderSurface] = [
        .init(name: "dialog-text", group: "dialog") { env in
            dialog(env) {
                FlayerTextDialog(title: FL("跳转到时间"), message: FL("格式：时:分:秒，或直接输入秒数"), symbol: "clock", initial: "0:18:42", finish: { _ in })
            }
        },
        .init(name: "dialog-text-rename", group: "dialog") { env in
            dialog(env) {
                FlayerTextDialog(title: FL("重命名文件"), message: FL("修改磁盘上的文件名（扩展名请保留）"), symbol: "pencil", initial: "Alpine Trail 4K.mkv", finish: { _ in })
            }
        },
        .init(name: "dialog-choice", group: "dialog") { env in
            dialog(env) {
                FlayerChoiceDialog(title: FL("应用 A-B 区间"), message: nil, symbol: "repeat",
                                   options: ["Intro  0:00:12–0:01:05", "Chorus  0:10:30–0:11:10", "Outro  0:41:00–0:43:55"], finish: { _ in })
            }
        },
        .init(name: "dialog-delete-ai-subtitle-translations", group: "dialog") { env in
            dialog(env) {
                FlayerDeleteAISubtitleDialog(name: aiName(.transcript), offersTranslations: true, finish: { _ in })
            }
        },
        .init(name: "dialog-delete-ai-subtitle", group: "dialog") { env in
            dialog(env) {
                FlayerDeleteAISubtitleDialog(name: aiName(.translation), offersTranslations: false, finish: { _ in })
            }
        },
        .init(name: "dialog-recording-video", group: "dialog") { env in
            dialog(env, width: FlayerMetrics.dialogWidth) { FlayerRecordingDialog(purpose: .recordVideo, baseName: "Alpine Trail 4K", folder: FlayerRenderPath.media, finish: { _ in }) }
        },
        .init(name: "dialog-recording-audio", group: "dialog") { env in
            dialog(env, width: FlayerMetrics.dialogWidth) { FlayerRecordingDialog(purpose: .recordAudio, baseName: "Alpine Trail 4K", folder: FlayerRenderPath.media, finish: { _ in }) }
        },
        .init(name: "dialog-snapshot", group: "dialog") { env in
            dialog(env, width: FlayerMetrics.dialogWidth) {
                FlayerSnapshotDialog(renderedDisplay: false, fileName: "Alpine Trail 4K 0-18-42.png", folder: FlayerRenderPath.media, includeSubtitles: true, finish: { _ in })
            }
        },
        .init(name: "dialog-snapshot-display", group: "dialog") { env in
            dialog(env, width: FlayerMetrics.dialogWidth) {
                FlayerSnapshotDialog(renderedDisplay: true, fileName: "Alpine Trail 4K 0-18-42.png", folder: FlayerRenderPath.media, includeSubtitles: true, finish: { _ in })
            }
        },
        .init(name: "dialog-frame-export", group: "dialog") { env in
            dialog(env, width: FlayerMetrics.dialogWideWidth) { FlayerFrameExportDialog(duration: 2650, position: 1122, folder: FlayerRenderPath.media, finish: { _ in }) }
        },
        .init(name: "dialog-timeline", group: "dialog") { env in
            let clips = FlayerRenderFixture.recentTitles.prefix(3).map { FlayerRenderPath.media.appendingPathComponent($0.file, isDirectory: false) }
            return dialog(env, width: FlayerMetrics.dialogWideWidth) { FlayerTimelineDialog(initial: clips, finish: { _ in }) }
        },
        .init(name: "dialog-subtitle-timing", group: "dialog") { env in
            dialog(env, width: FlayerMetrics.dialogWideWidth) {
                FlayerSubtitleTimingDialog(destination: FlayerRenderPath.media.appendingPathComponent("Alpine Trail 4K.retimed.srt"), finish: { _ in })
            }
        },
        .init(name: "dialog-skip-ranges", group: "dialog") { env in
            dialog(env, width: FlayerMetrics.dialogWidth) {
                FlayerSkipRangesDialog(initial: PlaybackRangeSettings(enabled: true, introSeconds: 85, outroSeconds: 120), position: 1122, finish: { _ in })
            }
        },
        .init(name: "dialog-ab-presets", group: "dialog") { env in
            dialog(env, width: FlayerMetrics.dialogWideWidth) {
                FlayerABPresetsDialog(initial: [PlaybackABPreset(title: "Intro", start: 12, end: 65), PlaybackABPreset(title: "Chorus", start: 630, end: 670)], finish: { _ in })
            }
        },
        .init(name: "dialog-named-preset", group: "dialog") { env in
            dialog(env, width: FlayerMetrics.dialogWidth) {
                FlayerNamedPresetDialog(title: FL("帧位预置"), message: FL("点按已保存的预置立即应用，或输入新名称保存当前帧位（缩放与偏移）。"),
                                        names: ["Fit width", "Zoom 1.2x"], finish: { _ in })
            }
        },
        .init(name: "dialog-shutdown-task", group: "dialog") { env in
            dialog(env, width: FlayerMetrics.dialogWidth) { FlayerShutdownTaskDialog(minutes: 60, finish: { _ in }) }
        },
        .init(name: "dialog-shader-chain-levels", group: "dialog") { env in
            shaderChain(env) { choices in
                let withLevels = choices.first { $0.hasLevels && $0.unavailableReason == nil }
                let others = choices.filter { !$0.hasLevels && $0.unavailableReason == nil }.prefix(2).map(\.id)
                return [withLevels?.id].compactMap { $0 } + others
            }
        },
        .init(name: "dialog-shader-chain-empty", group: "dialog") { env in shaderChain(env) { _ in [] } },
    ]
}
