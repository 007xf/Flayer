import AppKit
import Testing
@testable import Flayer

@MainActor
struct CommandPaletteKeyBinding073Tests {
    private func entry(_ id: String, _ title: String, key: String? = nil) -> FlayerCommandEntry {
        .init(id: .init(rawValue: id), titleZH: title, titleEN: title, path: [], defaultShortcut: key, availability: .implemented)
    }

    @Test func onlyTheDispatchedClassicWinnerIsShownAndFound() throws {
        let a = entry("fixture.a", "Alpha", key: "Alt+F8"), b = entry("fixture.b", "Beta", key: "Alt+F8")
        let c = entry("fixture.c", "Gamma")
        let entries = [b, a, c]
        let bindings = FlayerKeyBindings(defaults: FlayerInMemoryDefaults())
        bindings.load(entries: entries)
        let chord = FlayerKeyChord(key: "f8", option: true)
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.option], timestamp: 0,
                                                  windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                                  isARepeat: false, keyCode: 100))
        func shown(_ id: FlayerCommandID) -> [String] {
            PaletteRow.shortcuts(of: [id], bindings: bindings)
        }
        func hits(_ query: String) -> [FlayerCommandID] {
            let rows = CommandPaletteIndex.items(for: entries, bindings: bindings)
            return CommandPaletteIndex.search(query, in: rows, recent: []).map(\.id)
        }
        #expect(bindings.command(for: event) == nil)
        #expect(shown(a.id).isEmpty && shown(b.id).isEmpty)
        #expect(hits("Alt+F8").isEmpty && hits(chord.display).isEmpty)

        bindings.useClassicLayout = true
        #expect(bindings.command(for: event) == a.id)
        #expect(shown(a.id) == [chord.display] && shown(b.id).isEmpty)
        #expect(hits(chord.display) == [a.id])
        #expect(bindings.chord(for: b.id) == chord) // Settings retain their configured, shadowed default.
        bindings.clear(a.id)
        #expect(shown(a.id).isEmpty && shown(b.id) == [chord.display])
        #expect(bindings.command(for: event) == b.id)

        bindings.restoreDefault(a.id)
        // Bind while the classic layout is off: neither default is explicitly unbound.
        bindings.useClassicLayout = false
        bindings.bind(chord, to: c.id)
        bindings.useClassicLayout = true
        #expect(bindings.command(for: event) == c.id)
        #expect(shown(a.id).isEmpty && shown(b.id).isEmpty && shown(c.id) == [chord.display])
        #expect(hits(chord.display) == [c.id])
    }

    @Test func mergedBindingsAreSearchableAndRemovedBindingsAreNot() {
        let a = entry("fixture.kept", "Group"), b = entry("fixture.merged", "Group")
        let bindings = FlayerKeyBindings(defaults: FlayerInMemoryDefaults())
        let own = FlayerKeyChord(key: "u", command: true, option: true)
        let alias = FlayerKeyChord(key: "y", command: true, option: true)
        bindings.bind(own, to: a.id)
        bindings.bind(alias, to: b.id)
        func rows() -> [CommandPaletteIndex.Item] {
            CommandPaletteIndex.items(for: [a, b], bindings: bindings) { _ in "same" }
        }
        func shown() -> [String] {
            PaletteRow.shortcuts(of: [a.id, b.id], bindings: bindings)
        }
        func hits(_ chord: FlayerKeyChord) -> [FlayerCommandID] {
            CommandPaletteIndex.search(chord.display, in: rows(), recent: []).map(\.id)
        }
        #expect(rows().map(\.id) == [a.id] && rows().first?.mergedIDs == [b.id])
        #expect(shown() == [own.display, alias.display])
        #expect(hits(own) == [a.id] && hits(alias) == [a.id])
        bindings.clear(a.id)
        #expect(shown() == [alias.display])
        #expect(hits(own).isEmpty && hits(alias) == [a.id])
        bindings.clear(b.id)
        #expect(shown().isEmpty && hits(alias).isEmpty)
    }

    @Test func bothEffectiveBindingsRemainVisibleAndSearchableWithMainMenuConflicts() throws {
        _ = NSApplication.shared
        let previousMenu = NSApp.mainMenu
        let main = NSMenu(title: "Main")
        let submenu = NSMenu(title: "Fixture")
        let root = NSMenuItem(title: "Fixture", action: nil, keyEquivalent: "")
        root.submenu = submenu
        main.addItem(root)

        let classic = entry("fixture.a", "Alpha", key: "Ctrl+O")
        let duplicate = entry("fixture.b", "Beta", key: "Ctrl+O")
        let custom = entry("fixture.c", "Gamma")
        let entries = [classic, duplicate, custom]
        let bindings = FlayerKeyBindings(defaults: FlayerInMemoryDefaults())
        bindings.load(entries: entries)
        bindings.useClassicLayout = true
        let classicChord = FlayerKeyChord(key: "o", command: true)
        let customChord = FlayerKeyChord(key: "y", command: true, option: true)
        bindings.bind(customChord, to: custom.id)

        let classicMenu = NSMenuItem(title: "Classic", action: nil, keyEquivalent: "o")
        classicMenu.keyEquivalentModifierMask = [.command]
        submenu.addItem(classicMenu)
        let customMenu = NSMenuItem(title: "Custom", action: nil, keyEquivalent: "y")
        customMenu.keyEquivalentModifierMask = [.command, .option]
        submenu.addItem(customMenu)
        NSApp.mainMenu = main
        defer { NSApp.mainMenu = previousMenu }

        // Make sure the test actually exercises chords that the former menu filter would exclude.
        try #require(FlayerKeyMenuConflicts.title(for: classicChord, in: NSApp.mainMenu) != nil)
        try #require(FlayerKeyMenuConflicts.title(for: customChord, in: NSApp.mainMenu) != nil)
        let items = CommandPaletteIndex.items(for: entries, bindings: bindings)
        for (entry, chord) in [(classic, classicChord), (custom, customChord)] {
            let row = PaletteRow(item: entry, state: FlayerCommandState(), bindings: bindings, action: {})
            #expect(bindings.effectiveChord(for: entry.id) == chord)
            #expect(row.shortcut == chord.display)
            #expect(CommandPaletteIndex.search(chord.display, in: items, recent: []).map(\.id) == [entry.id])
        }
        let loserRow = PaletteRow(item: duplicate, state: FlayerCommandState(), bindings: bindings, action: {})
        #expect(loserRow.shortcut == nil)
    }
}
