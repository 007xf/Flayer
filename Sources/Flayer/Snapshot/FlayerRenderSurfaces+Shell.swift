import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    private static let shellNarrow700 = CGSize(width: 700, height: 720)
    private static let shellNarrow520 = CGSize(width: 520, height: 720)

    /// The home screen with the 影视 master switch and the cinema on: the sidebar lists 影院, a narrow top row has its third segment.
    private static func shellStage(_ env: FlayerRenderEnv, hidesSidebar: Bool = false, textSize: FlayerTextSize? = nil) -> FlayerRenderBuilt {
        var built = homeStage(env, .many) { session in
            FlayerPreferencesStore.shared.value.vodEnabled = true
            FlayerPreferencesStore.shared.value.cinemaEnabled = true
            session.ui.navigation.setSidebarHidden(hidesSidebar)
            if let textSize { FlayerPreferencesStore.shared.value.interfaceTextSize = textSize }
        }
        built.notes.append("Menus are NSMenu and cannot be drawn: the new items of the menu bar are covered by FlayerMenusGateTests.")
        return built
    }

    static let shell: [FlayerRenderSurface] = [
        .init(name: "shell-sidebar-cinema", group: "shell", usesWindowSize: true) { env in
            var built = shellStage(env)
            built.notes.append("The sidebar lists 影院 in its page group, under 首页 and 最近播放 (both switches on); the home page is selected.")   // l10n-ignore: a render note, never shown
            return built
        },
        .init(name: "shell-narrow-700-cinema", group: "shell", size: shellNarrow700) { env in
            var built = shellStage(env)
            built.notes.append("A window with no sidebar: the top row's page switch has three segments.")
            return built
        },
        .init(name: "shell-narrow-520-cinema", group: "shell", size: shellNarrow520) { env in
            var built = shellStage(env)
            built.notes.append("The narrowest window at the standard text size: the three segments (首页 / 最近播放 / 影院) still fit, so the top row shows the search icon and the segmented switch; the pop-up menu form is shown by shell-narrow-520-cinema-large-text.")   // l10n-ignore: a render note, never shown
            return built
        },
        .init(name: "shell-narrow-520-cinema-large-text", group: "shell", size: shellNarrow520) { env in
            var built = shellStage(env, textSize: .largest)
            built.notes.append("The narrowest window at the largest interface text size (1.5x), set by the fixture: the three segments no longer fit, so the top row's page switch is the pop-up menu (首页 / 最近播放 / 影院).")   // l10n-ignore: a render note, never shown
            return built
        },
        .init(name: "shell-sidebar-hidden", group: "shell", usesWindowSize: true) { env in
            var built = shellStage(env, hidesSidebar: true)
            built.notes.append("The sidebar is hidden (Ctrl-Cmd-S) in a window wide enough for it: the top row carries the page switch and, first after the window-button clearance, the button that shows the sidebar again (sidebar icon, before the mark); the content takes the full width.")   // l10n-ignore: a render note, never shown
            return built
        },
    ]

    static func resetShell(_ session: FlayerSession) {
        session.ui.navigation.setSidebarHidden(false)
    }
}
