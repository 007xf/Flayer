import SwiftUI

extension FlayerRenderSurfaces {
    /// Fixed widths exercise both live transport layouts even when the whole batch passes a window size.
    static let player073Controls: [FlayerRenderSurface] = [
        .init(name: "player-live-no-speed-wide", group: "player", size: CGSize(width: 1100, height: 620), overVideo: true) {
            liveWithoutRewindWindow($0, rate: 1)
        },
        .init(name: "player-live-no-speed-compact", group: "player", size: CGSize(width: 480, height: 360), overVideo: true) {
            liveWithoutRewindWindow($0, rate: 1)
        },
        .init(name: "player-live-speed-changed-wide", group: "player", size: CGSize(width: 1100, height: 620), overVideo: true) {
            liveWithoutRewindWindow($0, rate: 1.5)
        },
        .init(name: "player-audio-only-long-title", group: "player", size: CGSize(width: 640, height: 430)) { env in
            mainStage(env, .audioOnly) { session in
                let title = FlayerRenderSampleText.pick("雾港的回声", latin: "Echoes of Fog Harbor") // l10n-ignore: fixture title
                session.model.media?.title = Array(repeating: title, count: 8).joined(separator: " · ")
                session.model.currentChapterIndex = nil
                session.ui.options.keepVideoInterfaceForAudio = false
            }
        },
    ]

    private static func liveWithoutRewindWindow(_ env: FlayerRenderEnv, rate: Double) -> FlayerRenderBuilt {
        mainStage(env, .live) { session in
            // Live engines can change rate even without a rewind window; a changed rate remains reachable.
            session.model.capabilities.canChangeRate = true
            session.model.capabilities.canSeek = false
            session.model.duration = nil
            session.model.position = 0
            session.model.seekableRange = nil
            session.model.rate = rate
        }
    }
}
