import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    /// The General pane with the interface-language note open. A popover is a window of its own that the offscreen renderer
    /// cannot capture, so the popover's real content view (`SettingsHelpPopover`) is drawn inline, in a card, under the "i".
    static let settingsHelp: [FlayerRenderSurface] = [
        .init(name: "settings-general-help-open", group: "settings", size: settingsWindowSize) { env in
            var built = settingsWindow(env, size: settingsWindowSize) { $0.selection = .pane(.general) }
            pin(env.host(Color.clear
                .overlay(alignment: .topLeading) {
                    SettingsHelpPopover(texts: [SettingsHelpText.interfaceLanguage])
                        .background(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).fill(FlayerPalette.Surface.background))
                        .overlay(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).strokeBorder(FlayerPalette.textSecondary.opacity(0.3)))
                        .flayerShadow(.popover)
                        .padding(.leading, 470)
                        .padding(.top, 214)
                }
                .flayerFamilyRoot(.room)), in: built.view)
            built.notes.append("The popover is drawn inline (a real popover is a separate window the offscreen renderer cannot capture); the arrow is not drawn. The \"i\" is shown in its closed state.")
            return built
        },
    ]
}
