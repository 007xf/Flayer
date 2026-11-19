import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    private static func inspector(_ tab: FlayerInspectorTab, state: FlayerRenderFixture.State = .playing, effects: PictureEffectMode? = nil,
                                  tall: Bool = false, name: String) -> FlayerRenderSurface {
        .init(name: name, group: "inspector", size: CGSize(width: 1180, height: tall ? 1500 : 720), usesWindowSize: !tall, overVideo: true) { env in
            mainStage(env, state, recents: true) { session in
                session.ui.inspectorVisible = true
                session.ui.inspectorTab = tab
                if let effects { FlayerPreferencesStore.shared.value.pictureEffects.mode = effects }
            }
        }
    }

    static let inspector: [FlayerRenderSurface] = [
        inspector(.playlist, name: "inspector-playlist"),
        inspector(.chapters, name: "inspector-chapters"),
        inspector(.subtitles, name: "inspector-subtitles"),
        inspector(.video, name: "inspector-video"),
        inspector(.live, state: .live, name: "inspector-live"),
        inspector(.info, name: "inspector-info"),
    ] + PictureEffectMode.allCases.map { mode in
        inspector(.video, effects: mode, tall: true, name: "inspector-video-effects-" + mode.rawValue)
    }
}
