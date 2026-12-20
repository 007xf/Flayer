import AppKit
import Carbon
import SwiftUI

// MARK: - Values

/// The rows the global boss key adds at the end of the 键位 group of the keyboard pane, top to bottom.
enum BossKeyRow: Hashable { case toggle, saveFailed, storedClear, recorder, inAppConflict, attempt, status, recordingGuide, rejection }

/// What the registered boss key is doing. Only meaningful while the switches are on and no recording is running.
enum BossKeyStatus: Equatable { case notSet, active, inUse, unavailable }

/// Why a key press in the recorder is refused.
enum BossKeyHint: Error, Equatable { case letterOnly, needsModifiers }

/// The refusal shown while recording; `pressed` is how the key reads (nil when it cannot be shown).
struct BossKeyRejection: Equatable {
    var hint: BossKeyHint
    var pressed: String?
}

/// The one-off result of a save or a clear that did not go through; the String is how the refused chord reads.
enum BossKeyAttempt: Equatable { case inUse(String), unavailable(String), invalid(String), storage, disabled }

/// A Flayer menu item or command that already uses the boss key's chord.
struct BossKeyConflict: Equatable {
    var title: String
    var chord: String
}

/// Everything one drawing of the boss-key rows needs.
struct BossKeySettingsData: Equatable {
    /// The VOD master switch: without it the rows do not exist.
    var masterOn = false
    /// The boss-key switch itself.
    var optedIn = false
    /// The saved chord as it reads ("⌃⌥⌘B"); nil when none is saved.
    var shortcutText: String?
    /// nil while recording and when there is no registry to ask (UI tests, snapshots).
    var status: BossKeyStatus?
    var recording = false
    var rejection: BossKeyRejection?
    var attempt: BossKeyAttempt?
    var inAppConflict: BossKeyConflict?
    var saveFailed = false
}

/// What the rows do; every closure is a no-op until the live pane gives it one.
struct BossKeySettingsActions {
    var setEnabled: (Bool) -> Void = { _ in }
    var toggleRecording: () -> Void = {}
    var clear: () -> Void = {}
    var retry: () -> Void = {}
}

/// A menu item with a key equivalent, reduced to what the overlap check compares.
struct BossKeyMenuItem: Equatable {
    var title: String
    var key: String
    var modifiers: NSEvent.ModifierFlags
}

/// The saved boss key and the letter its key cap shows.
struct BossKeyChord: Equatable {
    var shortcut: VodBossShortcut
    var letter: String
}

/// What the render fixtures give the keyboard pane's boss-key rows.
struct BossKeySettingsFixture {
    var data = BossKeySettingsData()
    /// An optional in-memory command assignment for the K4 picture, never written to the user's bindings.
    var commandOverlap: (bindings: FlayerKeyBindings, chord: BossKeyChord)?
}

// MARK: - Rules

/// The rules of the global boss key's rows in the keyboard pane: pure, so the tests need no window.
enum BossKeyRules {
    /// The notes behind the info button of the shortcut row; the settings search indexes the same texts.
    static var helpTexts: [String] {
        [FL("老板键由一个字母键加至少两个修饰键组成，其中要有 ⌥ 或 ⌃，例如 ⌃⌥⌘B。它在所有应用里都起作用，比菜单和其他快捷键都优先。"),
         FL("开着 VoiceOver 时，同时含 ⌃ 和 ⌥ 的组合会先交给 VoiceOver，建议选用 ⌥⌘ 或 ⌃⌘ 加字母。")]
    }

    // MARK: Keys

    /// The virtual key codes of the 26 ANSI letter keys; the back end's `VodBossShortcut` accepts the same set (a test compares them).
    static let letterKeyCodes: Set<UInt16> = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 11, 12, 13, 14, 15, 16, 17, 31, 32, 34, 35, 37, 38, 40, 45, 46]

    private static let ansiLetters: [UInt16: String] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R",
        16: "Y", 17: "T", 31: "O", 32: "U", 34: "I", 35: "P", 37: "L", 38: "J", 40: "K", 45: "N", 46: "M",
    ]

    /// The letter the key sits under on an ANSI keyboard.
    static func ansiLetter(_ keyCode: UInt16) -> String { ansiLetters[keyCode] ?? "?" }

    /// The back end's modifier bits of an event's flags: Caps Lock, Fn and the keypad flag are not modifiers of a chord.
    static func mask(_ flags: NSEvent.ModifierFlags) -> UInt8 {
        let chord = FlayerKeyRouting.chordModifiers(flags)
        var bits: UInt8 = 0
        if chord.contains(.command) { bits |= VodBossShortcut.command }
        if chord.contains(.option) { bits |= VodBossShortcut.option }
        if chord.contains(.control) { bits |= VodBossShortcut.control }
        if chord.contains(.shift) { bits |= VodBossShortcut.shift }
        return bits
    }

    /// The flags of the back end's modifier bits.
    static func flags(_ modifiers: UInt8) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiers & VodBossShortcut.command != 0 { flags.insert(.command) }
        if modifiers & VodBossShortcut.option != 0 { flags.insert(.option) }
        if modifiers & VodBossShortcut.control != 0 { flags.insert(.control) }
        if modifiers & VodBossShortcut.shift != 0 { flags.insert(.shift) }
        return flags
    }

    /// The chord of a key press, or why it cannot be a boss key. Only the virtual key code counts, never the character: on a
    /// non-ANSI layout the character and the key position do not agree.
    static func shortcut(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Result<VodBossShortcut, BossKeyHint> {
        if let shortcut = try? VodBossShortcut(keyCode: UInt32(keyCode), modifiers: mask(flags)) { return .success(shortcut) }
        return .failure(letterKeyCodes.contains(keyCode) ? .needsModifiers : .letterOnly)
    }

    /// The modifier symbols in the order macOS writes them: ⌃⌥⇧⌘.
    static func modifierSymbols(_ modifiers: UInt8) -> String {
        var text = ""
        if modifiers & VodBossShortcut.control != 0 { text += "⌃" }
        if modifiers & VodBossShortcut.option != 0 { text += "⌥" }
        if modifiers & VodBossShortcut.shift != 0 { text += "⇧" }
        if modifiers & VodBossShortcut.command != 0 { text += "⌘" }
        return text
    }

    /// How a chord reads, for example "⌃⌥⌘B". `letter` gives the character the key cap shows on the keyboard in use; when it gives
    /// nothing or something that is not a single Latin letter, the ANSI letter of the key stands in. Never put the result in a table.
    static func display(_ shortcut: VodBossShortcut?, letter: (UInt16) -> String?) -> String? {
        guard let shortcut else { return nil }
        let code = UInt16(truncatingIfNeeded: shortcut.keyCode)
        var cap = ansiLetter(code)
        if let shown = letter(code), shown.count == 1, let scalar = shown.unicodeScalars.first, scalar.isASCII, shown.first?.isLetter == true {
            cap = shown.uppercased()
        }
        return modifierSymbols(shortcut.modifiers) + cap
    }

    /// The same chord reading for a menu item or a command's chord, to compare with the boss key's.
    static func matches(chord: FlayerKeyChord, shortcut: VodBossShortcut, letter: String) -> Bool {
        chord.key == letter.lowercased()
            && chord.command == (shortcut.modifiers & VodBossShortcut.command != 0)
            && chord.option == (shortcut.modifiers & VodBossShortcut.option != 0)
            && chord.control == (shortcut.modifiers & VodBossShortcut.control != 0)
            && chord.shift == (shortcut.modifiers & VodBossShortcut.shift != 0)
    }

    /// The first menu item (menus win) or else the first command that uses the boss key's chord; nil when none does.
    static func inAppConflict(shortcut: VodBossShortcut, letter: String, menuItems: [BossKeyMenuItem],
                              commands: [(title: String, chord: FlayerKeyChord)]) -> BossKeyConflict? {
        let wanted = flags(shortcut.modifiers)
        let four: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        let text = modifierSymbols(shortcut.modifiers) + letter.uppercased()
        if let item = menuItems.first(where: { $0.key.lowercased() == letter.lowercased() && $0.modifiers.intersection(four) == wanted }) {
            return BossKeyConflict(title: item.title, chord: text)
        }
        if let command = commands.first(where: { matches(chord: $0.chord, shortcut: shortcut, letter: letter) }) {
            return BossKeyConflict(title: command.title, chord: text)
        }
        return nil
    }

    // MARK: State

    /// What the registered chord is doing. Call it only while the switches are on and nothing is being recorded: the recorder
    /// pauses the boss key, so "not registered" then is not a fact about the system.
    static func status(shortcut: VodBossShortcut?, registered: VodBossShortcut?, lastError: VodBossError?, hasCommand: Bool) -> BossKeyStatus? {
        guard let shortcut else { return .notSet }
        guard hasCommand else { return nil }
        if registered == shortcut { return .active }
        return lastError == .shortcutInUse ? .inUse : .unavailable
    }

    /// The rows of the group for one state, top to bottom. Nothing at all without the master switch.
    static func rows(for data: BossKeySettingsData) -> [BossKeyRow] {
        guard data.masterOn else { return [] }
        var rows: [BossKeyRow] = [.toggle]
        if data.saveFailed { rows.append(.saveFailed) }
        guard data.optedIn else {
            if data.shortcutText != nil { rows.append(.storedClear) }
            return rows
        }
        rows.append(.recorder)
        if data.recording {
            rows.append(data.rejection != nil ? .rejection : .recordingGuide)
            return rows
        }
        if data.inAppConflict != nil { rows.append(.inAppConflict) }
        if data.attempt != nil { rows.append(.attempt) }
        if data.status != nil { rows.append(.status) }
        return rows
    }

    /// The back end's error as the one-off result row; `shortcutText` is the refused chord.
    static func attempt(for error: Error, shortcutText: String) -> BossKeyAttempt {
        switch error as? VodBossError {
        case .shortcutInUse: return .inUse(shortcutText)
        case .registrationUnavailable: return .unavailable(shortcutText)
        case .invalidShortcut: return .invalid(shortcutText)
        case .disabled: return .disabled
        case .storage, .none: return .storage
        }
    }

    // MARK: Texts

    static var toggleCaption: String { FL("在任何应用里按下快捷键都会立即隐藏 Flayer。只隐藏 Flayer，播放不会暂停。") }

    static func statusText(_ status: BossKeyStatus, shortcut: String) -> String {
        switch status {
        case .notSet: return FL("还没有设置快捷键。")
        case .active: return FL("已生效：在任何应用里按 \(verbatim: shortcut) 都会隐藏 Flayer。")
        case .inUse: return FL("被其他应用占用：\(verbatim: shortcut) 现在不起作用。请换一个组合，或退出占用它的应用后点“重试”。")
        case .unavailable: return FL("当前无法注册：\(verbatim: shortcut) 现在不起作用。可以点“重试”，或换一个组合。")
        }
    }

    static func rejectionText(_ rejection: BossKeyRejection) -> String {
        let pressed = rejection.pressed ?? FL("这个键")
        switch rejection.hint {
        case .letterOnly: return FL("\(verbatim: pressed) 不能用：只能用字母键，个别键盘布局下有些字母键也不行。")
        case .needsModifiers: return modifiersText(pressed)
        }
    }

    private static func modifiersText(_ chord: String) -> String { FL("\(verbatim: chord) 不能用：至少要按住两个修饰键，其中要有 ⌥ 或 ⌃。") }

    static func attemptText(_ attempt: BossKeyAttempt) -> String {
        switch attempt {
        case .inUse(let chord): return FL("\(verbatim: chord) 已被其他应用或系统占用，快捷键没有更改。")
        case .unavailable(let chord): return FL("当前无法注册 \(verbatim: chord)，快捷键没有更改。")
        case .invalid(let chord): return modifiersText(chord)
        case .storage: return FL("无法保存设置，请重试。")
        case .disabled: return FL("请先打开“全局老板键”。")
        }
    }

    /// The sentence of a row; nil for the rows that are controls.
    static func text(for row: BossKeyRow, data: BossKeySettingsData) -> String? {
        switch row {
        case .toggle: return toggleCaption
        case .saveFailed: return FL("无法保存设置，请重试。")
        case .storedClear: return data.shortcutText.map { FL("已保存的快捷键 \(verbatim: $0) 现在不起作用。") }
        case .recorder: return nil
        case .inAppConflict:
            return data.inAppConflict.map { FL("Flayer 的“\(verbatim: $0.title)”也用 \(verbatim: $0.chord)；老板键生效时，按它只会隐藏 Flayer。") }
        case .attempt: return data.attempt.map(attemptText)
        case .status: return data.status.map { statusText($0, shortcut: data.shortcutText ?? "") }
        case .recordingGuide: return FL("请按下字母键，并同时按住至少两个修饰键，其中要有 ⌥ 或 ⌃。")
        case .rejection: return data.rejection.map(rejectionText)
        }
    }

    /// How a note row is drawn.
    enum Tone: Equatable { case neutral, success, warning }

    static func tone(of row: BossKeyRow, data: BossKeySettingsData) -> Tone {
        switch row {
        case .saveFailed, .inAppConflict, .attempt, .rejection: return .warning
        case .status:
            switch data.status {
            case .active: return .success
            case .inUse, .unavailable: return .warning
            case .notSet, .none: return .neutral
            }
        case .toggle, .storedClear, .recorder, .recordingGuide: return .neutral
        }
    }

    /// The status row carries the "重试" button exactly while the chord is saved but not registered.
    static func hasRetry(_ data: BossKeySettingsData) -> Bool { data.status == .inUse || data.status == .unavailable }

    /// The text on the recording capsule.
    static func capsuleTitle(_ data: BossKeySettingsData) -> String {
        data.recording ? FL("按下新快捷键…（Esc 取消）") : (data.shortcutText ?? FL("未设置"))
    }

    // MARK: Height

    /// How the shortcut row is drawn at a pane width. The row takes the first of these that fits the card's content width: label,
    /// capsule and clear button on one line; the label above capsule and clear button; the label, the capsule alone and the clear
    /// button, one under the other (a capsule whose text still does not fit one line wraps it; the text is never cut).
    enum RecorderForm: Equatable { case oneLine, stacked, capsuleAlone }

    /// The width of the card's content at a pane width: what a row has to lay itself out in.
    static func contentWidth(paneWidth: CGFloat) -> CGFloat { paneWidth - InputPaneLayout.noteInset }

    /// The widths of the shortcut row's parts, each on one line, measured as the row draws them.
    private static func recorderParts(data: BossKeySettingsData) -> (label: CGFloat, capsule: CGFloat, clear: CGFloat) {
        let label = FlayerFit.textWidth(FL("快捷键"), font: NSFont.systemFont(ofSize: NSFont.systemFontSize)) + FlayerSpace.xs + SettingsHelp.buttonSize
        let pillFont = FlayerFit.nsFont(.cardCaption, emphasized: true)
        let capsule = max(FlayerFit.textWidth(capsuleTitle(data), font: pillFont) + 2 * FlayerMetrics.chipPadding, FlayerMetrics.settingsKeyChordMinWidth)
        let clear = FlayerFit.textWidth(FL("清除"), font: pillFont) + 2 * FlayerMetrics.chipPadding
        return (label, capsule, clear)
    }

    /// `label, Spacer(minLength: sm), controls` has two stack gaps in addition to the spacer itself.
    /// The capsule and clear button inside the controls keep their own, independent sm gap.
    private static func recorderInlineWidth(_ part: (label: CGFloat, capsule: CGFloat, clear: CGFloat)) -> CGFloat {
        part.label + 3 * FlayerSpace.sm + part.capsule + FlayerSpace.sm + part.clear
    }

    /// The form the shortcut row takes at this pane width: the same measure the row's `ViewThatFits` makes with each of its forms.
    static func recorderForm(data: BossKeySettingsData, paneWidth: CGFloat) -> RecorderForm {
        let part = recorderParts(data: data)
        let content = contentWidth(paneWidth: paneWidth)
        if recorderInlineWidth(part) <= content { return .oneLine }
        if max(part.label, part.capsule + FlayerSpace.sm + part.clear) <= content { return .stacked }
        return .capsuleAlone
    }

    /// The width a form needs at least. The capsule of the third form may wrap, so it needs no more than its longest unbreakable word.
    static func recorderWidthNeeded(_ form: RecorderForm, data: BossKeySettingsData) -> CGFloat {
        let part = recorderParts(data: data)
        switch form {
        case .oneLine: return recorderInlineWidth(part)
        case .stacked: return max(part.label, part.capsule + FlayerSpace.sm + part.clear)
        case .capsuleAlone:
            let word = FlayerFit.widestUnbreakable(in: capsuleTitle(data), font: FlayerFit.nsFont(.cardCaption, emphasized: true)) + 2 * FlayerMetrics.chipPadding
            return max(part.label, part.clear, min(part.capsule, max(word, FlayerMetrics.settingsKeyChordMinWidth)))
        }
    }

    /// The lines the capsule's text takes beyond the first when the capsule is alone on its line and as wide as the card's content.
    static func capsuleExtraLines(data: BossKeySettingsData, paneWidth: CGFloat) -> Int {
        let text = capsuleTitle(data)
        let font = FlayerFit.nsFont(.cardCaption, emphasized: true)
        return max(FlayerFit.lineCount(text, font: font, width: max(contentWidth(paneWidth: paneWidth) - 2 * FlayerMetrics.chipPadding, 1)) - 1, 0)
    }

    /// What the shortcut row adds when it puts its label on a line of its own: the info button's height and the gap under it. Measured
    /// on the 800 pt German picture (settings-input-boss-recording-de-800): the stacked row is 25 pt higher than the one-line row.
    static var stackedLabelExtra: CGFloat { SettingsHelp.buttonSize + FlayerSpace.sm }

    /// What the retry button adds when it falls under the status line: the gap and the button's height. Measured on the 720 pt German
    /// picture (settings-input-boss-unavailable-720).
    static var stackedRetryExtra: CGFloat { FlayerSpace.xs + FlayerMetrics.chipHeight }

    /// What a form adds to the pane's fixed form height beyond the one-line row (the row's own pitch is counted separately): the label's
    /// line for the stacked form; for the third form also the clear button's line and every line the capsule's text wraps onto.
    static func recorderExtraHeight(_ form: RecorderForm, extraCapsuleLines: Int = 0) -> CGFloat {
        switch form {
        case .oneLine: return 0
        case .stacked: return stackedLabelExtra
        case .capsuleAlone:
            return stackedLabelExtra + FlayerSpace.sm + FlayerMetrics.chipHeight
                + CGFloat(extraCapsuleLines) * InputPaneLayout.lineHeight(FlayerFit.nsFont(.cardCaption, emphasized: true))
        }
    }

    /// Whether the shortcut row falls back to more than one line at this pane width.
    static func recorderStacks(data: BossKeySettingsData, paneWidth: CGFloat) -> Bool {
        recorderForm(data: data, paneWidth: paneWidth) != .oneLine
    }

    /// The width the saved-chord line has beside its clear button: the card's content less the button and the gap.
    static func storedClearTextWidth(paneWidth: CGFloat) -> CGFloat {
        let pillFont = FlayerFit.nsFont(.cardCaption, emphasized: true)
        let button = FlayerFit.textWidth(FL("清除"), font: pillFont) + 2 * FlayerMetrics.chipPadding
        return contentWidth(paneWidth: paneWidth) - FlayerSpace.sm - button
    }

    /// Whether the status row's "重试" button falls to a line of its own at this pane width.
    static func retryStacks(text: String, paneWidth: CGFloat) -> Bool {
        let pillFont = FlayerFit.nsFont(.cardCaption, emphasized: true)
        let button = FlayerFit.textWidth(FL("重试"), font: pillFont) + 2 * FlayerMetrics.chipPadding
        let symbol = FlayerSpace.xs + 14
        // HStack has two gaps, and the spacer between the note and the button has its own minimum.
        return FlayerFit.textWidth(text, font: FlayerFit.nsFont(.cardCaption)) + symbol + 3 * FlayerSpace.sm + button > contentWidth(paneWidth: paneWidth)
    }

    /// What the rows add to the pane's fixed form height: a row's own pitch plus a line for every line its text wraps onto.
    /// `recorderExtra` is what the shortcut row's form adds (see `recorderExtraHeight`). A text measurement by itself does
    /// not know about accessories: the state supplies the row whose text sits beside a 26 pt clear or retry button.
    static func formHeightAddition(rows: [BossKeyRow], texts: [BossKeyRow: String], paneWidth: CGFloat,
                                   recorderExtra: CGFloat = 0, retryStacked: Bool = false, inlineButton: BossKeyRow? = nil) -> CGFloat {
        guard paneWidth > 0, !rows.isEmpty else { return 0 }
        let font = FlayerFit.nsFont(.cardCaption)
        let line = InputPaneLayout.lineHeight(font)
        var total: CGFloat = 0
        for row in rows {
            let text = texts[row].map { [$0] } ?? []
            switch row {
            case .toggle:
                total += InputPaneLayout.captionToggleRowPitch
                    + CGFloat(InputPaneLayout.extraLines(text, font: font, width: paneWidth - InputPaneLayout.toggleInset)) * line
            case .recorder:
                total += InputPaneLayout.controlRowPitch + recorderExtra
            case .status, .storedClear, .saveFailed, .inAppConflict, .attempt, .recordingGuide, .rejection:
                let width: CGFloat
                switch row {
                case .storedClear: width = storedClearTextWidth(paneWidth: paneWidth)
                case .recordingGuide: width = contentWidth(paneWidth: paneWidth)
                default: width = contentWidth(paneWidth: paneWidth) - FlayerSpace.xs - 14
                }
                let caption = InputPaneLayout.noteRowPitch + CGFloat(InputPaneLayout.extraLines(text, font: font, width: width)) * line
                // In the 860 pt pictures, a one-line saved chord or retry is 47 pt, not the plain note's 37.
                // The two items share a line: take the larger pitch; never add the button to a wrapping caption.
                total += row == inlineButton ? max(InputPaneLayout.controlRowPitch, caption) : caption
                if row == .status && retryStacked { total += stackedRetryExtra }
            }
        }
        return total
    }

    /// The addition for one state at one pane width.
    static func formHeightAddition(data: BossKeySettingsData, paneWidth: CGFloat) -> CGFloat {
        let rows = rows(for: data)
        var texts: [BossKeyRow: String] = [:]
        for row in rows { if let text = text(for: row, data: data) { texts[row] = text } }
        let retry = rows.contains(.status) && hasRetry(data) && retryStacks(text: texts[.status] ?? "", paneWidth: paneWidth)
        var recorderExtra: CGFloat = 0
        if rows.contains(.recorder), paneWidth > 0 {
            let form = recorderForm(data: data, paneWidth: paneWidth)
            recorderExtra = recorderExtraHeight(form, extraCapsuleLines: form == .capsuleAlone ? capsuleExtraLines(data: data, paneWidth: paneWidth) : 0)
        }
        let inlineButton: BossKeyRow? = rows.contains(.storedClear) ? .storedClear : (hasRetry(data) && !retry ? .status : nil)
        return formHeightAddition(rows: rows, texts: texts, paneWidth: paneWidth, recorderExtra: recorderExtra, retryStacked: retry, inlineButton: inlineButton)
    }
}

/// Which menu item takes a command's chord before the command can run (the menu bar is served first).
enum FlayerKeyMenuConflicts {
    /// The title (without a trailing ellipsis) of the first menu item that has the chord; nil when none has.
    static func title(for chord: FlayerKeyChord, in items: [BossKeyMenuItem]) -> String? {
        items.first { FlayerKeyChord.display(menuKey: $0.key, modifiers: $0.modifiers) == chord.display }?.title
    }

    static func title(for chord: FlayerKeyChord, in menu: NSMenu?) -> String? {
        title(for: chord, in: items(in: menu))
    }

    /// Every visible menu item with a key equivalent, submenus included. An upper-case key equivalent means Shift, as AppKit reads it.
    static func items(in menu: NSMenu?) -> [BossKeyMenuItem] {
        guard let menu else { return [] }
        var found: [BossKeyMenuItem] = []
        for item in menu.items where !item.isSeparatorItem {
            if let submenu = item.submenu { found += items(in: submenu) }
            guard !item.isHidden, !item.keyEquivalent.isEmpty else { continue }
            var modifiers = item.keyEquivalentModifierMask.intersection([.command, .option, .control, .shift])
            if item.keyEquivalent != item.keyEquivalent.lowercased() { modifiers.insert(.shift) }
            var title = item.title
            while title.hasSuffix("…") || title.hasSuffix("...") { title = String(title.dropLast(title.hasSuffix("…") ? 1 : 3)) }
            found.append(BossKeyMenuItem(title: title, key: item.keyEquivalent, modifiers: modifiers))
        }
        return found
    }
}

// MARK: - Rows

/// The rows themselves, for the end of the 键位 group: only a `Form` row per entry, no section of their own.
struct BossKeySettingsRows: View {
    let data: BossKeySettingsData
    var actions = BossKeySettingsActions()
    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    var body: some View {
        ForEach(BossKeyRules.rows(for: data), id: \.self) { row in rowView(row) }
    }

    @ViewBuilder private func rowView(_ row: BossKeyRow) -> some View {
        let text = BossKeyRules.text(for: row, data: data) ?? ""
        switch row {
        case .toggle:
            Toggle(isOn: Binding(get: { data.optedIn }, set: { actions.setEnabled($0) })) {
                Text(FL("全局老板键"))
                Text(text).settingsCaption()
            }
        case .storedClear:
            HStack(spacing: FlayerSpace.sm) {
                note(text, tone: .neutral).frame(maxWidth: .infinity, alignment: .leading)
                SettingsButton(FL("清除")) { actions.clear() }.wholeUnlessSource().accessibilityLabel(FL("清除老板键"))
            }
        case .recorder:
            BossKeyRecorderRow(data: data, actions: actions)
        case .status where BossKeyRules.hasRetry(data):
            ViewThatFits(in: .horizontal) {
                HStack(spacing: FlayerSpace.sm) {
                    note(text, tone: BossKeyRules.tone(of: row, data: data))
                    Spacer(minLength: FlayerSpace.sm)
                    retryButton
                }
                VStack(alignment: .trailing, spacing: FlayerSpace.xs) {
                    note(text, tone: BossKeyRules.tone(of: row, data: data)).frame(maxWidth: .infinity, alignment: .leading)
                    retryButton
                }
            }
        case .saveFailed, .inAppConflict, .attempt, .status, .recordingGuide, .rejection:
            note(text, tone: BossKeyRules.tone(of: row, data: data))
        }
    }

    private var retryButton: some View { SettingsButton(FL("重试")) { actions.retry() }.wholeUnlessSource() }

    /// A sentence under a control: a symbol and the text for a result or a warning, the plain caption for a hint. Colour is never the
    /// only carrier of the state.
    @ViewBuilder private func note(_ text: String, tone: BossKeyRules.Tone) -> some View {
        switch tone {
        case .neutral:
            SettingsNote(text: text)
        case .success, .warning:
            let symbolColor = tone == .success ? FlayerPalette.success : FlayerPalette.warning
            let textColor = tone == .success ? AnyShapeStyle(FlayerPalette.textSecondary) : AnyShapeStyle(increaseContrast ? FlayerPalette.warningText : FlayerPalette.warning)
            HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.xs) {
                Image(systemName: tone == .success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .flayerFont(.cardCaption)
                    .foregroundStyle(symbolColor)
                    .accessibilityHidden(true)
                FlayerShortText(text: text, style: .cardCaption)
                    .foregroundStyle(textColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
        }
    }
}

/// The shortcut row: the label with its info button, the recording capsule and the clear button. Its form follows the card's content
/// width (`BossKeyRules.recorderForm` measures the same forms): everything on one line; the label above capsule and clear button; the
/// label, the capsule alone and the clear button, one under the other, where the capsule wraps its text rather than being cut or
/// widening the pane. Only the Simplified Chinese picture keeps the buttons flexible: no modifier here changes it.
struct BossKeyRecorderRow: View {
    let data: BossKeySettingsData
    var actions = BossKeySettingsActions()

    private var capsule: some View {
        FlayerPillButton(title: BossKeyRules.capsuleTitle(data), style: data.recording ? .prominent : .secondary, size: .compact,
                         minWidth: FlayerMetrics.settingsKeyChordMinWidth) { actions.toggleRecording() }
            .accessibilityLabel(FL("全局老板键的快捷键"))
            .accessibilityValue(accessibleValue)
            .accessibilityHint(FL("录制新的组合键"))
    }

    private var wrappingCapsule: some View {
        BossKeyWrappingCapsule(title: BossKeyRules.capsuleTitle(data), prominent: data.recording) { actions.toggleRecording() }
            .accessibilityLabel(FL("全局老板键的快捷键"))
            .accessibilityValue(accessibleValue)
            .accessibilityHint(FL("录制新的组合键"))
    }

    private var accessibleValue: String { data.recording ? FL("正在录制") : (data.shortcutText ?? FL("未设置")) }

    private var clear: some View {
        SettingsButton(FL("清除")) { actions.clear() }
            .disabled(data.shortcutText == nil)
            .accessibilityLabel(FL("清除老板键"))
    }

    var body: some View {
        let label = SettingsHelpLabel(FL("快捷键"), help: BossKeyRules.helpTexts[0], BossKeyRules.helpTexts[1])
        let controls = HStack(spacing: FlayerSpace.sm) {
            capsule
            clear
        }
        // Whole buttons, so that a language whose texts do not fit makes `ViewThatFits` choose another form instead of squeezing them
        // (not in the source language, whose picture must not change).
        .wholeUnlessSource()
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: FlayerSpace.sm) {
                label
                Spacer(minLength: FlayerSpace.sm)
                controls
            }
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                label
                controls
            }
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                label
                capsule.wholeUnlessSource()
                clear.wholeUnlessSource()
            }
            // The last form can always shrink: the capsule takes the card's width and wraps its text.
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                label
                wrappingCapsule
                clear.wholeUnlessSource()
            }
        }
    }
}

/// The shortcut capsule for a card too narrow for its text on one line: the look of the compact pill button, as wide as the card, with
/// the text wrapped onto as many lines as it needs (`FlayerPillButton` keeps one line and cuts its tail).
private struct BossKeyWrappingCapsule: View {
    let title: String
    let prominent: Bool
    let action: () -> Void
    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var isHovering: Bool { hoverOverride ?? hovering.value }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: FlayerMetrics.chipHeight / 2, style: .continuous) }

    private var fill: AnyShapeStyle {
        if prominent { return AnyShapeStyle(FlayerToken(role: .prominentFill).opacity(isHovering ? FlayerMetrics.capsuleHoverOpacity : 1)) }
        return AnyShapeStyle(FlayerToken(role: isHovering ? .controlHover : .selectedFill))
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .flayerFont(.cardCaption, emphasized: true)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, FlayerMetrics.chipPadding)
                .padding(.vertical, FlayerMetrics.chipVerticalPadding)
                .frame(maxWidth: .infinity, minHeight: FlayerMetrics.chipHeight)
                .foregroundStyle(FlayerToken(role: prominent ? .onProminent : .text))
                .background(shape.fill(fill))
                .contentShape(shape)
        }
        .buttonStyle(FlayerPressStyle(focusShape: .rounded(FlayerMetrics.chipHeight / 2))).focusEffectDisabled()
        .onHover { hovering.value = $0 }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: isHovering)
    }
}

private extension View {
    /// The view at its own size in every language but the source one (where the layout is already right and must not move).
    @ViewBuilder func wholeUnlessSource() -> some View {
        if FlayerL10n.current == .zhHans { self } else { fixedSize() }
    }
}

// MARK: - Live

/// The one place that reads and writes the preferences, the main menu and the keyboard layout for the boss-key rows.
@MainActor
enum BossKeyLive {
    /// Pauses the registered boss key while a chord is being recorded (the system hands a registered key to its owner before any
    /// window sees it), and brings it back afterwards. Only the registry's own `refresh` is used; the stored chord never changes.
    static func hotKeys(store: FlayerPreferencesStore) -> FlayerKeyRecorder.GlobalHotKeys {
        .init(suspend: { [weak store] in
            guard let store, let command = store.vodBossCommand else { return }
            var paused = store.value
            paused.vodBossShortcut = nil
            try? command.refresh(paused)
        }, resume: { [weak store] in
            guard let store else { return }
            try? store.vodBossCommand?.refresh(store.value)
        })
    }

    /// The character a key cap shows with no modifier on the ASCII-capable layout in use, or nil when it is not one Latin letter. The
    /// ASCII layout (not the current input source) keeps the reading stable while an input method is selected.
    static func letter(keyCode: UInt16) -> String? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        var dead: UInt32 = 0
        var length = 0
        var characters = [UniChar](repeating: 0, count: 4)
        let status: OSStatus = data.withUnsafeBytes { buffer in
            guard let layout = buffer.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return OSStatus(paramErr) }
            return UCKeyTranslate(layout, keyCode, UInt16(kUCKeyActionDisplay), 0, CGEventSource(stateID: .combinedSessionState)?.keyboardType ?? 0,
                                  OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, characters.count, &length, &characters)
        }
        guard status == noErr, length == 1 else { return nil }
        let text = String(utf16CodeUnits: characters, count: length)
        guard text.unicodeScalars.allSatisfy({ $0.isASCII }), text.first?.isLetter == true else { return nil }
        return text
    }

    static func announce(_ text: String) { AccessibilityNotification.Announcement(text).post() }

    /// The menu items of the main menu that carry a key equivalent (refreshed against current feature gates first).
    static func menuItems() -> [BossKeyMenuItem] {
        FlayerMenuBuilder.refreshSubmenus(in: NSApp?.mainMenu)
        return FlayerKeyMenuConflicts.items(in: NSApp?.mainMenu)
    }

    /// The boss key's chord while it is the one in force (K4 marks the commands that share it).
    static func bossChord(store: FlayerPreferencesStore, letter: @MainActor (UInt16) -> String? = BossKeyLive.letter(keyCode:)) -> BossKeyChord? {
        guard store.value.allowsVod(.bossKey), let shortcut = store.value.vodBossShortcut,
              let command = store.vodBossCommand, command.registered == shortcut else { return nil }
        let code = UInt16(truncatingIfNeeded: shortcut.keyCode)
        let cap = letter(code).flatMap { $0.count == 1 ? $0 : nil } ?? BossKeyRules.ansiLetter(code)
        return BossKeyChord(shortcut: shortcut, letter: cap)
    }

    /// The commands that have a chord, with their titles in the language in use.
    static func commands(session: FlayerSession, bindings: FlayerKeyBindings) -> [(title: String, chord: FlayerKeyChord)] {
        session.commandEntries.compactMap { entry in bindings.chord(for: entry.id).map { (title: FlayerCommandText.title(entry), chord: $0) } }
    }

    /// The values of one drawing. `revision` is read only so that the view depends on it: the registry's state cannot be observed.
    static func data(store: FlayerPreferencesStore, recorder: FlayerKeyRecorder, attempt: BossKeyAttempt?, saveFailed: Bool,
                     commands: @MainActor () -> [(title: String, chord: FlayerKeyChord)], revision: Int = 0,
                     letter: @MainActor (UInt16) -> String? = BossKeyLive.letter(keyCode:),
                     menuItems: @MainActor () -> [BossKeyMenuItem] = BossKeyLive.menuItems) -> BossKeySettingsData {
        _ = revision
        let preferences = store.value
        var data = BossKeySettingsData()
        data.masterOn = preferences.vodEnabled
        guard data.masterOn else { return data }
        data.optedIn = preferences.featureOptedIn(.bossKey)
        data.saveFailed = saveFailed
        let shortcut = preferences.vodBossShortcut
        data.shortcutText = BossKeyRules.display(shortcut, letter: letter)
        guard data.optedIn else { return data }
        data.recording = recorder.isRecordingBossKey
        data.rejection = recorder.bossKeyRejection
        data.attempt = attempt
        guard !data.recording else { return data }
        let command = store.vodBossCommand
        data.status = BossKeyRules.status(shortcut: shortcut, registered: command?.registered, lastError: command?.lastError, hasCommand: command != nil)
        if let shortcut, data.status == .active || data.status == .inUse || data.status == .unavailable {
            let code = UInt16(truncatingIfNeeded: shortcut.keyCode)
            let cap = letter(code).flatMap { $0.count == 1 ? $0 : nil } ?? BossKeyRules.ansiLetter(code)
            data.inAppConflict = BossKeyRules.inAppConflict(shortcut: shortcut, letter: cap, menuItems: menuItems(), commands: commands())
        }
        return data
    }

    /// Saves a recorded chord (the recorder calls it after its monitor has gone and the paused boss key is back).
    static func commit(_ shortcut: VodBossShortcut, store: FlayerPreferencesStore, attempt: FlayerLocal<BossKeyAttempt?>, revision: FlayerLocal<Int>,
                       letter: @MainActor (UInt16) -> String? = BossKeyLive.letter(keyCode:), announce: @MainActor (String) -> Void = BossKeyLive.announce) {
        let text = BossKeyRules.display(shortcut, letter: letter) ?? ""
        do {
            try store.setVodBossShortcut(shortcut)
            attempt.value = nil
            announce(FL("老板键已设为 \(verbatim: text)"))
        } catch {
            let failed = BossKeyRules.attempt(for: error, shortcutText: text)
            attempt.value = failed
            announce(BossKeyRules.attemptText(failed))
        }
        revision.value += 1
    }

    static func actions(store: FlayerPreferencesStore, recorder: FlayerKeyRecorder, window: @escaping @MainActor () -> NSWindow?,
                        attempt: FlayerLocal<BossKeyAttempt?>, saveFailed: FlayerLocal<Bool>, revision: FlayerLocal<Int>,
                        letter: @escaping @MainActor (UInt16) -> String? = BossKeyLive.letter(keyCode:),
                        announce: @escaping @MainActor (String) -> Void = BossKeyLive.announce) -> BossKeySettingsActions {
        var actions = BossKeySettingsActions()
        actions.setEnabled = { on in
            do {
                try store.setVodFeature(.bossKey, enabled: on)
                saveFailed.value = false
            } catch {
                saveFailed.value = true
                announce(FL("无法保存设置，请重试。"))
            }
            if !on, recorder.isRecordingBossKey { recorder.stop() }
            attempt.value = nil
            revision.value += 1
        }
        actions.toggleRecording = {
            if recorder.isRecordingBossKey {
                recorder.stop()
            } else {
                attempt.value = nil
                recorder.startBossKey(in: window(), commit: { shortcut in
                    commit(shortcut, store: store, attempt: attempt, revision: revision, letter: letter, announce: announce)
                }, reject: { announce(BossKeyRules.rejectionText($0)) })
            }
            revision.value += 1
        }
        actions.clear = {
            if recorder.isRecordingBossKey { recorder.stop() }
            do {
                try store.setVodBossShortcut(nil)
                attempt.value = nil
                announce(FL("已清除老板键"))
            } catch {
                attempt.value = .storage
                announce(BossKeyRules.attemptText(.storage))
            }
            revision.value += 1
        }
        actions.retry = {
            try? store.vodBossCommand?.refresh(store.value)
            revision.value += 1
        }
        return actions
    }
}
