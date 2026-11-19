import Foundation
import Testing
@testable import Flayer

@Suite("Keyboard shortcut document")
@MainActor
struct FlayerShortcutsDocumentTests {
    private var committed: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(FlayerShortcutsDocument.repositoryPath)
    }

    @Test func committedDocumentMatchesTheDefaultBindings() throws {
        let generated = FlayerShortcutsDocument.render(catalog: try CommandCatalog()) + "\n"
        let onDisk = try String(contentsOf: committed, encoding: .utf8)
        #expect(onDisk == generated,
                "docs/KEYBOARD_SHORTCUTS.md is out of date: run `Flayer --write-shortcuts-doc docs/KEYBOARD_SHORTCUTS.md`")
    }

    @Test func documentCoversMenuBarPlayerKeysAndClassicLayout() throws {
        let text = FlayerShortcutsDocument.render(catalog: try CommandCatalog())
        #expect(text.contains("## 1. Menu bar") && text.contains("## 2. Player keys") && text.contains("## 3. Classic layout"))
        #expect(text.contains("| ⌘K | Command Palette"))
        #expect(text.contains("| Space | Play/Pause | 播放/暂停 |"))
        #expect(text.contains("Keyboard & Mouse"))
        // Only commands that work on macOS appear in the classic table.
        let catalog = try CommandCatalog()
        let hidden = catalog.records.first { $0.availability == "notApplicable" && $0.defaultShortcut != nil }
        if let hidden { #expect(!text.contains("| " + FlayerCommandText.title(hidden.titleEN) + " |")) }
    }

    @Test func builtInKeysAreUniqueAndTheDocumentLinkIsOneConstant() {
        let codes = FlayerBuiltInKey.allCases.flatMap(\.keyCodes)
        #expect(Set(codes).count == codes.count)
        for key in FlayerBuiltInKey.allCases { #expect(FlayerBuiltInKey(keyCode: key.keyCodes[0]) == key) }
        #expect(FlayerShortcutsDocument.url.absoluteString == "https://github.com/007xf/Flayer/blob/main/docs/KEYBOARD_SHORTCUTS.md")
    }

    @Test func helpMenuOpensTheDocument() {
        let menu = FlayerMenuBuilder(session: nil).mainMenu(registeringIn: nil)
        let help = menu.items.last?.submenu
        #expect(help?.items.contains { $0.title == FL("键盘快捷键") } == true)
    }
}
