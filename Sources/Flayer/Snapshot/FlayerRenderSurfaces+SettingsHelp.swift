import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    /// The General pane with the interface-language note open. A popover is a window of its own that the offscreen renderer
    /// cannot capture, so the popover's real content view (`SettingsHelpPopover`) is drawn inline, in a card, under the "i".
    static let settingsHelp: [FlayerRenderSurface] = [
        .init(name: "settings-general-help-open", group: "settings", size: CGSize(width: 860, height: 620)) { env in
            var built = titledWindow(env, title: FL("Flayer 设置"), size: CGSize(width: 860, height: 620)) {
                let state = FlayerSettingsState(session: env.session)
                let _ = { state.selection = .pane(.general) }()
                FlayerSettingsRoot(state: state)
                    .overlay(alignment: .topLeading) {
                        SettingsHelpPopover(texts: [SettingsHelpText.interfaceLanguage])
                            .background(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).fill(FlayerPalette.Surface.background))
                            .overlay(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).strokeBorder(FlayerPalette.textSecondary.opacity(0.3)))
                            .flayerShadow(.popover)
                            .padding(.leading, 236)
                            .padding(.top, 140)
                    }
            }
            built.notes.append("The popover is drawn inline (a real popover is a separate window the offscreen renderer cannot capture); the arrow is not drawn. The \"i\" is shown in its closed state.")
            return built
        },
    ]
}
