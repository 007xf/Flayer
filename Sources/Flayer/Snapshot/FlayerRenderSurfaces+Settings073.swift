import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    /// 0.8.0 ui-settings: states that no other surface shows.
    static let settings073: [FlayerRenderSurface] = [
        .init(name: "overlay-palette-shortcuts", group: "overlay", size: settings073PaletteSize) { env in
            var built = FlayerRenderBuilt(view: settings073Lists(env, CommandPaletteView(session: env.session, bindings: settings073Bindings(env.session))))
            built.notes.append("The command palette with two synthetic key bindings, one of them long; the shared bindings are not touched.")
            return built
        },
        .init(name: "overlay-media-search-commands", group: "overlay", size: settings073PaletteSize) { env in
            var built = FlayerRenderBuilt(view: settings073Lists(env, MediaSearchView(session: env.session, initialQuery: ">", bindings: settings073Bindings(env.session))))
            built.notes.append("The unified search in its > command mode, with the same synthetic key bindings.")
            return built
        },
        .init(name: "match-dialog-error-no-picture", group: "home") { env in
            dialog(env, width: HomeMatchDialog.width) { HomeMatchDialog(model: HomeMatchFixture.model(.failed), autoSearch: false) { _ in } }
        },
        .init(name: "match-dialog-no-services-no-picture", group: "home") { env in
            dialog(env, width: HomeMatchDialog.width) { HomeMatchDialog(model: HomeMatchFixture.model(.noServices), autoSearch: false) { _ in } }
        },
    ]

    private static let settings073PaletteSize = CGSize(width: 720, height: 540)

    /// A list screen on the ground, in a window without a sidebar.
    private static func settings073Lists(_ env: FlayerRenderEnv, _ view: some View) -> NSView {
        prepareGround(env.session, env)
        let stage = env.session.ui.stage
        return env.host(view.environment(\.roomStage, stage).background { RoomSoftGround(stage: stage) }.flayerTextScaleRoot())
    }

    private static func settings073Bindings(_ session: FlayerSession) -> FlayerKeyBindings {
        let bindings = FlayerKeyBindings(defaults: FlayerInMemoryDefaults())
        let listed = CommandPaletteIndex.search("", in: CommandPaletteIndex.items(for: session.commandEntries, actionKey: session.commandActionKey), recent: [])
        if listed.count > 2 {
            bindings.bind(FlayerKeyChord(key: "b", command: true), to: listed[0].id)
            bindings.bind(FlayerKeyChord(key: "keypadenter", command: true, option: true, control: true, shift: true), to: listed[2].id)
        }
        return bindings
    }
}
