import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    private static func inspector(_ tab: FlayerInspectorTab, state: FlayerRenderFixture.State = .playing, effects: PictureEffectMode? = nil,
                                  tall: Bool = false, name: String, note: String? = nil, configure: @escaping (FlayerSession) -> Void = { _ in }) -> FlayerRenderSurface {
        .init(name: name, group: "inspector", size: CGSize(width: 1180, height: tall ? 1500 : 720), usesWindowSize: !tall, overVideo: true) { env in
            var built = mainStage(env, state, recents: true) { session in
                session.ui.inspectorVisible = true
                session.ui.inspectorTab = tab
                // The item behind the playing fixture: a local file that has loaded (the subtitle chips follow its availability).
                session.controller.item.begin(generation: 1)
                session.controller.item.known(title: "Alpine Trail 4K.mkv", kind: .localFile)
                session.controller.item.setStage(.ready)
                // The info tab prints the path verbatim; the library keeps its own private backing file.
                if tab == .info { session.model.media?.sourceURL = FlayerRenderPath.video }
                configure(session)
                if let effects { FlayerPreferencesStore.shared.value.pictureEffects.mode = effects }
            }
            if let note { built.notes.append(note) }
            return built
        }
    }

    /// The subtitle list with an embedded track, a recognised transcript (Japanese) and a translation of it (from the stored copy).
    private static func aiSubtitles(_ session: FlayerSession, notice: String? = nil, secondary: Bool = false) {
        let embedded = FlayerTrack(id: .init(kind: .subtitle, raw: "1"), title: FlayerRenderSampleText.pick("简体中文", latin: "Full Dialogue"), language: FlayerRenderSampleText.pick("zh", latin: "en"), codec: "ass", isDefault: true)  // l10n-ignore
        let transcript = FlayerTrack(id: .init(kind: .subtitle, raw: "2"), title: "ai.ja.srt", language: "ja", codec: "subrip", isExternal: true)
        let translation = FlayerTrack(id: .init(kind: .subtitle, raw: "3"), title: "ai.zh_SG.srt", language: "zh_SG", codec: "subrip", isExternal: true)
        let when = Date(timeIntervalSinceReferenceDate: 784_000_000)
        let spoken = AIResultRecord.transcript(language: "ja", engine: .whisper, modelName: "small-q5_1", identity: nil, now: when)
        let written = AIResultRecord.translation(language: "zh-Hans", engine: .openAICompatible, transcript: spoken, now: when)
        let audio = session.model.tracks.filter { $0.id.kind != .subtitle }
        session.model.tracks = audio + [embedded, transcript, translation]
        session.model.selectedTracks[.subtitle] = embedded.id
        session.model.secondarySubtitle = secondary ? translation.id : nil
        session.ui.snapshotAIResults = [
            transcript.id: AISubtitleTrackResult(record: spoken, fileName: "ai.ja.srt", fromCache: false, canDelete: true),
            translation.id: AISubtitleTrackResult(record: written, fileName: "ai.zh_SG.srt", fromCache: true, canDelete: true),
        ]
        session.ui.snapshotSubtitleNotice = notice
    }

    static let inspector: [FlayerRenderSurface] = [
        inspector(.subtitles, name: "inspector-subtitles-ai", configure: { aiSubtitles($0) }),
        inspector(.subtitles, name: "inspector-subtitles-ai-secondary", configure: { aiSubtitles($0, secondary: true) }),
        inspector(.subtitles, name: "inspector-subtitles-ai-delete-failed", configure: {
            aiSubtitles($0, notice: AISubtitleDeletionError.couldNotDelete.errorDescription)
        }),
        inspector(.playlist, name: "inspector-playlist"),
        inspector(.chapters, name: "inspector-chapters"),
        inspector(.subtitles, name: "inspector-subtitles"),
        inspector(.subtitles, name: "inspector-subtitles-loading",
                  note: "Item still resolving: Translate Subtitles, AI Recognition and Browse are disabled; each has the loading tooltip and VoiceOver hint (SubtitleActionAvailability). The picture shows no tooltip.",
                  configure: { session in
            // Clear state that earlier inspector-subtitles-ai* surfaces leave on the shared snapshot session.
            session.ui.snapshotAIResults = nil
            session.ui.snapshotSubtitleNotice = nil
            session.controller.item.begin(generation: 2)
        }),
        inspector(.video, name: "inspector-video"),
        inspector(.live, state: .live, name: "inspector-live"),
        inspector(.info, name: "inspector-info"),
        inspector(.info, name: "inspector-info-no-audio", configure: { session in
            // A video without an audio track: the 音频 heading is not drawn.
            session.model.media?.audioCodec = nil; session.model.media?.audioChannels = nil; session.model.media?.audioSampleRate = nil
        }),
    ] + PictureEffectMode.allCases.map { mode in
        inspector(.video, effects: mode, tall: true, name: "inspector-video-effects-" + mode.rawValue)
    }
}
