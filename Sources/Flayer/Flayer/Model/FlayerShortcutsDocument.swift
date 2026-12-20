import AppKit

/// docs/KEYBOARD_SHORTCUTS.md, generated from the shortcuts the app really ships: the menu bar's key equivalents,
/// the player's built-in keys (`FlayerBuiltInKey`) and the classic default key bindings in the command catalog.
/// A test regenerates the text and fails when the committed file differs; regenerate it with
/// `Flayer --write-shortcuts-doc docs/KEYBOARD_SHORTCUTS.md`.
enum FlayerShortcutsDocument {
    /// The document in the public repository: what 帮助 › 键盘快捷键 opens.
    static let url = URL(string: "https://github.com/007xf/Flayer/blob/main/docs/KEYBOARD_SHORTCUTS.md")!
    static let repositoryPath = "docs/KEYBOARD_SHORTCUTS.md"

    /// The document text for `catalog`. Independent of the interface language and of the user's own bindings.
    @MainActor
    static func render(catalog: CommandCatalog) -> String {
        var out: [String] = []
        let bar = menuBarShortcuts()
        let builtIn = builtInRows()
        let classic = classicSections(catalog)

        out.append("# Keyboard shortcuts")
        out.append("")
        out.append("This file is generated from the app's default key bindings. Do not edit it by hand: run")
        out.append("`Flayer --write-shortcuts-doc docs/KEYBOARD_SHORTCUTS.md` and commit the result. A test fails when the file is out of date.")
        out.append("")
        out.append("Commands are named in English with the Chinese title alongside. Only commands that work on macOS are listed.")
        out.append("")
        out.append("## Changing the bindings")
        out.append("")
        out.append("Open Settings (⌘,) and choose **Keyboard & Mouse** (键盘与鼠标). Click a command's shortcut field and press the new key;")  // l10n-ignore: document text, not interface
        out.append("a key that is already in use is taken from the other command. The same pane has three switches: the classic layout")
        out.append("(section 3 below), which is off by default; \"Disable Flayer's built-in single-key shortcuts\" (section 2); and \"Hold → / ← to change speed\"")
        out.append("(on by default), which turns the two hold rows of section 2 off so that the arrows only seek.")
        out.append("")
        out.append(english(FL("优先级：菜单栏快捷键 › 自定义快捷键 › 经典键位 › Flayer 内置键位。")))
        out.append("⌘1, ⌘2 and ⌘R belong to the drive browser while it is on screen; with the classic layout on, these menu items take precedence over the classic ascending, descending and sharpen bindings.")
        out.append("On the 影视 page (when that section is switched on), ⌘F puts the focus in the page's search field instead of opening Quick Search; Return searches and Esc clears the field.")  // l10n-ignore: document text, not interface
        out.append("⌘1 and ⌘2 belong to the 影院 page while it is on screen (shelves and poster wall), as they do for the drive browser.")  // l10n-ignore: document text, not interface
        out.append("On the 影院 page the arrow keys move between posters and Esc leaves the detail layer or full-screen browsing; ⌘[ also goes back.")  // l10n-ignore: document text, not interface
        out.append("While a skip can be undone, ⌘Z undoes it (Edit › 撤销跳过片头, 撤销跳过片尾 or 撤销跳过片中段).")  // l10n-ignore: document text, not interface
        out.append("Menu items that belong to features that are switched off are not in the menus; this table lists them all.")
        out.append("")

        out.append("## 1. Menu bar")
        out.append("")
        out.append("These key equivalents always work (the system gives them priority) and cannot be changed in Settings.")
        out.append("")
        for menu in bar {
            out.append(menu.english == menu.chinese ? "**\(menu.english)**" : "**\(menu.english)** (\(menu.chinese))")
            out.append("")
            out.append("| Shortcut | Command | 命令 |")  // l10n-ignore: document text, not interface
            out.append("| --- | --- | --- |")
            for row in menu.rows { out.append("| \(cell(row.shortcut)) | \(cell(row.english)) | \(cell(row.chinese)) |") }
            out.append("")
        }

        out.append("## 2. Player keys")
        out.append("")
        out.append("Built-in keys that work in the player window while no dialog, text field or focused control has the keyboard.")
        out.append("")
        out.append("| Key | Action | 动作 |")  // l10n-ignore: document text, not interface
        out.append("| --- | --- | --- |")
        for row in builtIn { out.append("| \(cell(row.shortcut)) | \(cell(row.english)) | \(cell(row.chinese)) |") }
        out.append("")

        out.append("### Mouse and trackpad")
        out.append("")
        out.append("- \(english(FL("滚轮调节音量；双击画面切换全屏；单击暂停或播放。")))")
        out.append("- \(english(FL("触控板左右轻扫快进快退、捏合缩放画面")))")
        out.append("")
        out.append("(鼠标与触控板：\(chinese(FL("滚轮调节音量；双击画面切换全屏；单击暂停或播放。")))\(chinese(FL("触控板左右轻扫快进快退、捏合缩放画面"))))")  // l10n-ignore: document text, not interface
        out.append("")

        out.append("## 3. Classic layout")
        out.append("")
        out.append("Off by default. Switch it on in Settings › Keyboard & Mouse (\(english(FL("使用经典默认键位（Ctrl → ⌘，Alt → ⌥）")))).")
        out.append("Ctrl in the classic notation becomes ⌘ and Alt becomes ⌥. Where the catalog gives one key to several commands, the first")
        out.append("command in the catalog order of its id answers to it and only that one is listed here. These keys can overlap the player keys above.")
        out.append("")
        for section in classic {
            out.append("### \(section.english) (\(section.chinese))")
            out.append("")
            out.append("| Shortcut | Command | 命令 |")  // l10n-ignore: document text, not interface
            out.append("| --- | --- | --- |")
            for row in section.rows { out.append("| \(cell(row.shortcut)) | \(cell(row.english)) | \(cell(row.chinese)) |") }
            out.append("")
        }
        return out.joined(separator: "\n")
    }

    // MARK: - Rows

    struct Row { var shortcut: String; var english: String; var chinese: String }
    struct Section { var english: String; var chinese: String; var rows: [Row] }

    private static func english(_ text: @autoclosure () -> String) -> String { FlayerL10n.$override.withValue(.en) { text() } }
    private static func chinese(_ text: @autoclosure () -> String) -> String { FlayerL10n.$override.withValue(.zhHans) { text() } }

    private static func cell(_ text: String) -> String { text.replacingOccurrences(of: "|", with: "\\|") }

    private static func builtInRows() -> [Row] {
        keyRows() + FlayerBuiltInHoldKey.allCases.map { key in
            Row(shortcut: english(key.shortcutLabel), english: english(key.title), chinese: chinese(key.title))
        }
    }

    private static func keyRows() -> [Row] {
        FlayerBuiltInKey.allCases.map { key in
            func shortcut() -> String {
                let keys = key.chordKeys.map { FlayerKeyChord(key: $0).display }
                let shifted = key.hasShiftVariant ? key.chordKeys.map { "⇧" + FlayerKeyChord(key: $0).display } : []
                return (keys + shifted).joined(separator: " / ")
            }
            let titleEN = english(key.title)
            let titleZH = chinese(key.title)
            let shortcutEN = english(shortcut())
            if key.hasShiftVariant {
                return Row(shortcut: shortcutEN, english: titleEN + " (⇧: long step)", chinese: titleZH + "（⇧：长步长）")  // l10n-ignore: document text, not interface
            }
            return Row(shortcut: shortcutEN, english: titleEN, chinese: titleZH)
        }
    }

    /// Every menu with at least one key equivalent, built twice (English, Chinese) and paired by position.
    @MainActor
    private static func menuBarShortcuts() -> [Section] {
        func build(_ language: FlayerL10n.Language) -> NSMenu {
            FlayerL10n.$override.withValue(language) { FlayerMenuBuilder(session: nil).mainMenu(registeringIn: nil) }
        }
        let en = build(.en), zh = build(.zhHans)
        var sections: [Section] = []
        for (enTop, zhTop) in zip(en.items, zh.items) {
            guard let enMenu = enTop.submenu, let zhMenu = zhTop.submenu else { continue }
            var rows: [Row] = []
            for (enItem, zhItem) in zip(enMenu.items, zhMenu.items) where !enItem.isSeparatorItem && !enItem.keyEquivalent.isEmpty {
                let shortcut = english(FlayerKeyChord.display(menuKey: enItem.keyEquivalent, modifiers: enItem.keyEquivalentModifierMask))
                rows.append(Row(shortcut: shortcut, english: enItem.title, chinese: zhItem.title))
            }
            if !rows.isEmpty { sections.append(Section(english: enMenu.title, chinese: zhMenu.title, rows: rows)) }
        }
        return sections
    }

    @MainActor
    private static func classicSections(_ catalog: CommandCatalog) -> [Section] {
        let listed = catalog.records.filter { $0.entry.availability.isUsable }
        let defaults = FlayerKeyBindings.classicDefaults(for: listed.map(\.entry))
        let winners = FlayerKeyBindings.classicWinners(defaults)
        var order: [String] = []
        var sections: [String: Section] = [:]
        for record in listed {
            guard let chord = winners[record.id] else { continue }
            let zhPath = FlayerCommandText.path(record.path)
            let enPath = FlayerCommandText.path(catalog.englishPath(of: record))
            let zhArea = zhPath.first ?? record.titleZH
            let enArea = enPath.first ?? record.titleEN
            let row = Row(shortcut: english(chord.display),
                          english: FlayerCommandText.title(record.titleEN), chinese: FlayerCommandText.title(record.titleZH))
            if sections[zhArea] == nil { order.append(zhArea); sections[zhArea] = Section(english: enArea, chinese: zhArea, rows: []) }
            sections[zhArea]!.rows.append(row)
        }
        return order.compactMap { sections[$0] }
    }

    // MARK: - Command line

    /// `Flayer --write-shortcuts-doc <path>` writes the document and returns the exit status.
    @MainActor
    static func runCommandLine(arguments: [String]) -> Int32 {
        guard let flag = arguments.firstIndex(of: "--write-shortcuts-doc"), arguments.indices.contains(flag + 1) else {
            FileHandle.standardError.write(Data("usage: Flayer --write-shortcuts-doc <path>\n".utf8)); return 2
        }
        do {
            let text = render(catalog: try CommandCatalog()) + "\n"
            try text.write(toFile: arguments[flag + 1], atomically: true, encoding: .utf8)
            print("wrote \(arguments[flag + 1]) (\(text.utf8.count) bytes)")
            return 0
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8)); return 1
        }
    }
}
