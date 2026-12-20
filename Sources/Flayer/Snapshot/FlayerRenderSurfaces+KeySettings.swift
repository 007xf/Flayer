import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    /// The key settings pane at the settings window's least width with "built-in keys off" switched on: the persistent line under the
    /// switch and the toolbar's second form (the reset buttons) in the languages with the longest labels.
    private static func keySettingsBuiltInOff(_ name: String, language: FlayerL10n.Language? = nil, note: String) -> FlayerRenderSurface {
        let size = CGSize(width: 720, height: 880)
        return .init(name: name, group: "settings", size: size, language: language) { env in
            var built = titledWindow(env, title: FL("Flayer 设置"), size: size) {
                let state = FlayerSettingsState(session: env.session)
                let _ = {
                    state.selection = .pane(.input)
                    env.session.ui.options.ignoreDefaultShortcuts = true
                }()
                FlayerSettingsRoot(state: state)
            }
            built.notes.append("The key settings pane with the built-in single-key shortcuts switched off: the warning line under the switch and both reset buttons.")
            built.notes.append(note)
            return built
        }
    }

    /// The keyboard pane at one width with the boss-key rows in one state. The rows come from a fixture (the shared preferences, the
    /// registry, the main menu and the keyboard layout are not read), so the picture does not depend on this machine.
    private static func keySettingsBoss(_ name: String, width: CGFloat, height: CGFloat = 880, language: FlayerL10n.Language? = nil,
                                        data: @autoclosure @escaping @MainActor () -> BossKeySettingsData, commandOverlap: Bool = false, note: String) -> FlayerRenderSurface {
        let size = CGSize(width: width, height: height)
        return .init(name: name, group: "settings", size: size, language: language) { env in
            // Resolve translated sample values at build time, inside the render's language override, not at registry creation.
            let sample = try bossKeySample(data(), session: env.session, commandOverlap: commandOverlap)
            var built = titledWindow(env, title: FL("Flayer 设置"), size: size) {
                let state = FlayerSettingsState(session: env.session)
                let _ = {
                    state.selection = .pane(.input)
                    state.bossKeyFixture = sample
                }()
                FlayerSettingsRoot(state: state)
            }
            built.notes.append("The key settings pane with the global boss key's rows at the end of its key-bindings group, from a fixture.")
            built.notes.append(note)
            built.notes.append("The recorder, the registry and the menu bar are not drawn here; they are covered by unit tests.")
            return built
        }
    }

    /// Use a real listed command so the K4 caption, pill, count and conflict title are produced by the ordinary controls.
    /// The synthetic binding belongs to just this picture. No global key is registered and no shared assignment is changed.
    static func bossKeySample(_ data: BossKeySettingsData, session: FlayerSession, commandOverlap: Bool) throws -> BossKeySettingsFixture {
        var sample = BossKeySettingsFixture(data: data)
        guard commandOverlap else { return sample }
        guard let entry = session.commandEntries.first(where: { FlayerCommandListing.isListed($0.availability) }) else {
            throw CocoaError(.coderValueNotFound)
        }
        let bindings = FlayerKeyBindings(defaults: FlayerInMemoryDefaults())
        let chord = FlayerKeyChord(key: "b", command: true, option: true, control: true)
        bindings.bind(chord, to: entry.id)
        let shortcut = try VodBossShortcut(keyCode: 11, modifiers: VodBossShortcut.control | VodBossShortcut.option | VodBossShortcut.command)
        sample.commandOverlap = (bindings, BossKeyChord(shortcut: shortcut, letter: "B"))
        sample.data.inAppConflict = BossKeyConflict(title: FlayerCommandText.title(entry), chord: chord.display)
        return sample
    }

    private nonisolated static let bossChordText = "⌃⌥⌘B"

    private static func bossData(optedIn: Bool = true, shortcut: String? = bossChordText, status: BossKeyStatus? = nil, recording: Bool = false,
                                 rejection: BossKeyRejection? = nil, attempt: BossKeyAttempt? = nil, conflict: BossKeyConflict? = nil,
                                 saveFailed: Bool = false) -> BossKeySettingsData {
        BossKeySettingsData(masterOn: true, optedIn: optedIn, shortcutText: shortcut, status: status, recording: recording, rejection: rejection,
                            attempt: attempt, inAppConflict: conflict, saveFailed: saveFailed)
    }

    static let keySettings: [FlayerRenderSurface] = [
        keySettingsBoss("settings-input-boss-off-860", width: 860, data: bossData(optedIn: false, shortcut: nil),
                        note: "K-a: master switch on, boss key off: only the switch row with its permanent caption. Window 860 pt wide."),
        keySettingsBoss("settings-input-boss-off-stored-860", width: 860, data: bossData(optedIn: false),
                        note: "Boss key off with a saved chord: the line that says it does nothing now, and its clear button. Window 860 pt wide."),
        keySettingsBoss("settings-input-boss-unset-860", width: 860, data: bossData(shortcut: nil, status: .notSet),
                        note: "K-b: switch on, no chord yet: the capsule reads \"not set\", the clear button is disabled. Window 860 pt wide."),
        keySettingsBoss("settings-input-boss-active-860", width: 860, data: bossData(status: .active),
                        note: "K-c: switch on, chord registered: the success line. Window 860 pt wide."),
        keySettingsBoss("settings-input-boss-recording-720", width: 720, height: 1000,
                        data: bossData(recording: true, rejection: BossKeyRejection(hint: .needsModifiers, pressed: "⌘B")),
                        note: "K-e: recording, the last press refused for too few modifiers; the capsule is the prominent one. Window 720 pt wide; taller than the others so that the long languages, whose shortcut row takes three lines, fit above the toolbar."),
        keySettingsBoss("settings-input-boss-in-use-720", width: 720, height: 1000, data: bossData(status: .active, attempt: .inUse("⌥⌘K")),
                        note: "K-f: a new chord was taken by another app; the old one is still in force. Window 720 pt wide."),
        keySettingsBoss("settings-input-boss-unavailable-860", width: 860, data: bossData(status: .unavailable),
                        note: "K-g: saved but not registered, with the retry button. Window 860 pt wide."),
        keySettingsBoss("settings-input-boss-conflict-860", width: 860,
                        data: bossData(shortcut: "⌃⌘F", status: .active, conflict: BossKeyConflict(title: FL("全屏"), chord: "⌃⌘F")),
                        note: "K-h: the chord is also a Flayer menu item's; the boss key wins. Window 860 pt wide."),
        keySettingsBoss("settings-input-boss-save-error-860", width: 860, data: bossData(optedIn: false, shortcut: nil, saveFailed: true),
                        note: "K-i: the switch could not be saved. Window 860 pt wide."),
        keySettingsBoss("settings-input-boss-active-de-720", width: 720, language: .de, data: bossData(status: .active),
                        note: "K-j: the registered state in German at the least window width, rendered in German whatever the run's language."),
        keySettingsBoss("settings-input-boss-in-use-ru-720", width: 720, height: 960, language: .ru, data: bossData(status: .active, attempt: .inUse("⌥⌘K")),
                        note: "The in-use result in Russian at the least window width, rendered in Russian whatever the run's language. The window is taller than the others so that the long text and both extra rows fit above the toolbar."),
        keySettingsBoss("settings-input-boss-recording-de-800", width: 800, language: .de, data: bossData(recording: true),
                        note: "The recording state in German at a window width where the capsule and the clear button fit side by side under the label but not beside it: the second form of the shortcut row, rendered in German whatever the run's language."),
        keySettingsBoss("settings-input-boss-off-stored-720", width: 720, height: 960, data: bossData(optedIn: false),
                        note: "Boss key off with a saved chord at the least window width: the saved-chord line wraps beside its clear button in the long languages. Use --language to see them."),
        keySettingsBoss("settings-input-boss-unavailable-720", width: 720, height: 960, data: bossData(status: .unavailable),
                        note: "K-g at the least window width: the retry button falls under the status line in the long languages. Use --language to see them."),
        keySettingsBoss("settings-input-boss-occupied-860", width: 860, data: bossData(status: .inUse),
                        note: "The saved shortcut is occupied by another app and has not registered. The status offers Retry, not a refused new assignment."),
        keySettingsBoss("settings-input-boss-occupied-720", width: 720, height: 1040, data: bossData(status: .inUse),
                        note: "The saved shortcut is occupied; the full warning and Retry at minimum window width."),
        keySettingsBoss("settings-input-boss-registration-refused-860", width: 860, data: bossData(status: .active, attempt: .unavailable("⌥⌘K")),
                        note: "Registration of a new combination was refused. The old shortcut is unchanged and active."),
        keySettingsBoss("settings-input-boss-nonletter-720", width: 720, height: 1040,
                        data: bossData(recording: true, rejection: BossKeyRejection(hint: .letterOnly, pressed: "⌃⌥1")),
                        note: "Still recording after a number key was refused, with the letter-only explanation."),
        keySettingsBoss("settings-input-boss-command-overlap-860", width: 860, height: 1040, data: bossData(status: .active), commandOverlap: true,
                        note: "K4: the first command in the list shares the active hide key. Its warning and the matching title above use an isolated binding."),
        keySettingsBuiltInOff("settings-input-builtin-off-720", note: "Settings window at its least width (720 pt), source language."),
        keySettingsBuiltInOff("settings-input-builtin-off-de-720", language: .de, note: "The same in German, rendered in German whatever the run's language."),
        keySettingsBuiltInOff("settings-input-builtin-off-ru-720", language: .ru, note: "The same in Russian, rendered in Russian whatever the run's language."),
    ]

    static func resetKeySettings(_ session: FlayerSession) {}
}
