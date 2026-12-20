import AppKit
import SwiftUI

// MARK: - 键盘与鼠标

/// The height of the pane's fixed form (the two groups above the command list) in the language in use: the old 300 pt, plus a
/// line for every row text that no longer fits on one line at the pane's width (P12: the grey hint under the trackpad toggle wraps
/// instead of running under the toolbar). Pure, so a test can check it.
enum InputPaneLayout {
    /// The form's inset on both sides plus the row's own padding, and what a switch takes from a toggle's text.
    static let noteInset: CGFloat = 60
    static let toggleInset: CGFloat = 112
    /// One single-line note row of the form, divider included (measured on the 860 pt render).
    static let noteRowPitch: CGFloat = 37
    /// One switch row with a caption line under its title (the boss key's), divider included (measured on the 860 pt render).
    static let captionToggleRowPitch: CGFloat = 54
    /// One row that holds a 26 pt capsule button (the shortcut row, a "重试" line), divider included (measured on the 860 pt render).
    static let controlRowPitch: CGFloat = 47

    static func lineHeight(_ font: NSFont) -> CGFloat { ceil(font.ascender - font.descender + font.leading) }

    static func extraLines(_ texts: [String], font: NSFont, width: CGFloat) -> Int {
        texts.reduce(0) { $0 + max(FlayerFit.lineCount($1, font: font, width: max(width, 1)) - 1, 0) }
    }

    /// `addedRows` counts the note rows the base height does not include (the persistent line); each takes one note row's pitch.
    /// `extraHeight` is the height of rows that bring their own measure (the boss key's, see `BossKeyRules.formHeightAddition`).
    static func formHeight(paneWidth: CGFloat, toggles: [String], notes: [String], addedRows: Int = 0, extraHeight: CGFloat = 0) -> CGFloat {
        guard paneWidth > 0 else { return FlayerMetrics.settingsKeyListHeight }
        let toggleFont = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let noteFont = FlayerFit.nsFont(.cardCaption)
        let extra = CGFloat(extraLines(toggles, font: toggleFont, width: paneWidth - toggleInset)) * lineHeight(toggleFont)
            + CGFloat(extraLines(notes, font: noteFont, width: paneWidth - noteInset)) * lineHeight(noteFont)
        return FlayerMetrics.settingsKeyListHeight + extra + CGFloat(addedRows) * noteRowPitch + extraHeight
    }
}

struct InputSettingsPane: View {
    let session: FlayerSession
    @Bindable private var ui: FlayerUIState
    @Bindable private var store = FlayerPreferencesStore.shared
    @Bindable private var bindings: FlayerKeyBindings
    @StateObject private var query = FlayerLocal("")
    @StateObject private var onlyBound = FlayerLocal(false)
    @StateObject private var host = FlayerDialogWindowHolder()
    @StateObject private var paneWidth = FlayerLocal<CGFloat>(0)
    @StateObject private var confirmReset = FlayerLocal(false)
    /// The boss key's one-off result, its switch's save failure, and a counter that makes the pane read the registry again (the
    /// registration state cannot be observed): bumped after every action, when a recording ends and when the window becomes key.
    @StateObject private var bossAttempt = FlayerLocal<BossKeyAttempt?>(nil)
    @StateObject private var bossSaveFailed = FlayerLocal(false)
    @StateObject private var bossRevision = FlayerLocal(0)
    /// The main menu's key equivalents, read when the pane appears and when a binding changes.
    @StateObject private var menuItems = FlayerLocal<[BossKeyMenuItem]>([])
    private let bossKeyFixture: BossKeySettingsFixture?
    /// The one recorder of the pane (and so the one recording monitor), scoped to the settings window.
    @StateObject private var recorderBox: FlayerLocal<FlayerKeyRecorder>
    private var recorder: FlayerKeyRecorder { recorderBox.value }

    init(session: FlayerSession, bossKeyFixture: BossKeySettingsFixture? = nil) {
        self.session = session
        self.bossKeyFixture = bossKeyFixture
        let ui = session.ui
        self.ui = ui
        let bindings = bossKeyFixture?.commandOverlap?.bindings ?? FlayerKeyBindings.shared
        self.bindings = bindings
        _recorderBox = StateObject(wrappedValue: FlayerLocal(FlayerKeyRecorder(
            bindings: bindings, builtInKeysOff: { ui.options.ignoreDefaultShortcuts },
            globalHotKeys: BossKeyLive.hotKeys(store: FlayerPreferencesStore.shared))))
    }

    /// The boss-key rows' values: a snapshot's own, or the live preferences, registry and recorder.
    private var bossData: BossKeySettingsData {
        if let bossKeyFixture { return bossKeyFixture.data }
        return BossKeyLive.data(store: store, recorder: recorder, attempt: bossAttempt.value, saveFailed: bossSaveFailed.value,
                                commands: { BossKeyLive.commands(session: session, bindings: bindings) }, revision: bossRevision.value,
                                menuItems: { menuItems.value })
    }

    private var bossActions: BossKeySettingsActions {
        guard bossKeyFixture == nil else { return BossKeySettingsActions() }
        return BossKeyLive.actions(store: store, recorder: recorder, window: { [host] in host.window },
                                   attempt: bossAttempt, saveFailed: bossSaveFailed, revision: bossRevision)
    }

    /// A picture of the command warning uses the same matching path as the live pane, but never consults the registry.
    private func activeChord(for data: BossKeySettingsData) -> BossKeyChord? {
        guard data.masterOn, data.optedIn, !data.recording, data.status == .active else { return nil }
        if let bossKeyFixture { return bossKeyFixture.commandOverlap?.chord }
        return BossKeyLive.bossChord(store: store)
    }

    var body: some View {
        let rows = filteredEntries
        let boss = bossData
        let bossChord = activeChord(for: boss)
        VStack(spacing: 0) {
            Form {
                Section(FL("键位")) {
                    Toggle(FL("使用经典默认键位（Ctrl → ⌘，Alt → ⌥）"), isOn: $bindings.useClassicLayout)
                    Toggle(FL("停用 Flayer 内置单键快捷键（空格、方向键、F、M 等）"), isOn: $ui.options.ignoreDefaultShortcuts)
                    if let line = Self.builtInKeysOffLine(for: ui.options) { Self.builtInKeysOffNote(line) }
                    Toggle(FL("长按 → / ← 变速播放"), isOn: $store.value.holdArrowScrub)
                    SettingsNote(text: FL("按住 → 以 2× 快进，按住 ← 以约 2× 倒放，松开即恢复；轻按仍按步长跳转。"))
                    SettingsNote(text: FL("优先级：菜单栏快捷键 › 自定义快捷键 › 经典键位 › Flayer 内置键位。"))
                    BossKeySettingsRows(data: boss, actions: bossActions)
                }
                Section(FL("鼠标与触控板")) {
                    Toggle(FL("触控板左右轻扫快进快退、捏合缩放画面"), isOn: $ui.options.trackpadGestures)
                    SettingsNote(text: FL("滚轮调节音量；双击画面切换全屏；单击暂停或播放。"))
                }
            }
            .formStyle(.grouped)
            .toggleStyle(SettingsSwitchToggleStyle())
            .scrollDisabled(true)
            .frame(height: formHeight(boss))

            toolbar
                .padding(.horizontal, FlayerMetrics.settingsCardInset).padding(.vertical, FlayerSpace.sm)

            List(rows, id: \.id) { entry in
                KeyBindingRow(session: session, entry: entry, bindings: bindings, recorder: recorder, host: host, bossChord: bossChord,
                              menuItems: menuItems.value)
                    .padding(.leading, FlayerMetrics.settingsKeyRowLeading)
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            // E6: the list takes the content column of the cards above it. The inset list draws its stripes and rows this far
            // inside its own edge, so the padding puts the stripes on the cards' edges and the chord buttons on their content edge.
            .padding(.horizontal, FlayerMetrics.settingsKeyListSideInset)
        }
        .background(FlayerDialogWindowReader(holder: host))
        .onAppear {
            bindings.load(entries: session.commandEntries)
            if bossKeyFixture == nil { menuItems.value = BossKeyLive.menuItems() }
        }
        .onDisappear {
            recorder.stop()
            bossAttempt.value = nil
        }
        .onChange(of: bindings.revision) { if bossKeyFixture == nil { menuItems.value = BossKeyLive.menuItems() } }
        .onChange(of: menuGateFingerprint) { if bossKeyFixture == nil { menuItems.value = BossKeyLive.menuItems() } }
        // The boss key's switch or the master switch going off ends a boss-key recording; the paused key comes back with it.
        .onChange(of: store.value.allowsVod(.bossKey)) { _, allowed in if !allowed, recorder.isRecordingBossKey { recorder.stop() } }
        .onChange(of: recorder.isRecordingBossKey) { bossRevision.value += 1 }
        // Another app may have let go of a chord while the settings window was in the background.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if let window = note.object as? NSWindow, window === host.window { bossRevision.value += 1 }
        }
        .confirmationDialog(FL("重置键盘设置？"), isPresented: $confirmReset.value) {
            Button(FL("重置"), role: .destructive) { restoreDefaultKeys() }
            Button(FL("取消"), role: .cancel) {}
        } message: {
            Text(FL("清除所有自定义键位和已移除的键位，关闭经典默认键位，并重新启用内置单键快捷键。"))
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { paneWidth.value = $0 }
    }

    private var menuGateFingerprint: [Bool] {
        let p = store.value
        return [p.vodEnabled, p.allowsLocal(.cinema), p.allowsLocal(.smartPlaylists), p.allowsLocal(.subtitleSync),
                p.allowsVod(.skipPoints), p.allowsVod(.midrollSkips)]
    }

    /// The persistent line of the pane: present exactly while the built-in single-key shortcuts are switched off.
    static func builtInKeysOffLine(for options: FlayerUIOptions) -> String? {
        options.ignoreDefaultShortcuts ? FL("内置单键快捷键已停用：空格、方向键、F、M 等不再起作用；菜单快捷键和自定义键位不受影响。") : nil
    }

    /// The persistent line under the switch it explains, in the warning colour (a `SettingsNote` fixes its own colour).
    static func builtInKeysOffNote(_ line: String) -> some View {
        FlayerShortText(text: line, style: .cardCaption)
            .foregroundStyle(FlayerPalette.warning)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// 重置键盘设置: the key settings back to what a new install has (the model does the work, the pane only stops a running recording first).
    private func restoreDefaultKeys() {
        recorder.stop()
        bindings.resetKeyboardSettings(ui: ui)
    }

    private func formHeight(_ boss: BossKeySettingsData) -> CGFloat {
        InputPaneLayout.formHeight(paneWidth: paneWidth.value,
                                   toggles: [FL("使用经典默认键位（Ctrl → ⌘，Alt → ⌥）"), FL("停用 Flayer 内置单键快捷键（空格、方向键、F、M 等）"),
                                             FL("长按 → / ← 变速播放"), FL("触控板左右轻扫快进快退、捏合缩放画面")],
                                   notes: (Self.builtInKeysOffLine(for: ui.options).map { [$0] } ?? []) + [FL("按住 → 以 2× 快进，按住 ← 以约 2× 倒放，松开即恢复；轻按仍按步长跳转。"), FL("优先级：菜单栏快捷键 › 自定义快捷键 › 经典键位 › Flayer 内置键位。"), FL("滚轮调节音量；双击画面切换全屏；单击暂停或播放。")],
                                   addedRows: Self.builtInKeysOffLine(for: ui.options) == nil ? 0 : 1,
                                   extraHeight: BossKeyRules.formHeightAddition(data: boss, paneWidth: paneWidth.value))
    }

    private var toolbar: some View {
        InputPaneToolbar(query: $query.value, onlyBound: $onlyBound.value, customCount: bindings.customCount,
                         restoreKeysEnabled: bindings.differsFromDefaults(builtInKeysOff: ui.options.ignoreDefaultShortcuts),
                         onRestoreAll: { bindings.restoreAll() }, onRestoreKeys: { confirmReset.value = true })
    }

    private var filteredEntries: [FlayerCommandEntry] {
        let q = FlayerL10n.searchKey(query.value.trimmingCharacters(in: .whitespaces))
        return session.commandEntries.filter { entry in
            guard FlayerCommandListing.isListed(entry.availability) else { return false }
            if onlyBound.value && bindings.chord(for: entry.id) == nil { return false }
            guard !q.isEmpty else { return true }
            // What the list shows (title and path in the language in use) as well as the Chinese source and the English.
            let shown = FlayerCommandText.title(entry) + " " + FlayerCommandText.path(entry).joined(separator: " ")
            let text = FlayerL10n.searchKey(shown + " " + FlayerCommandText.title(entry.titleZH) + " " + entry.titleEN + " " + entry.path.joined(separator: " "))
            return text.contains(q) || (bindings.chord(for: entry.id).map { FlayerL10n.searchKey($0.display).contains(q) } ?? false)
        }
    }
}

/// The search field, the filter, the count and the reset buttons: one row when they fit, else the buttons (with the count) move to
/// rows under the search field, and the count to a row of its own when it does not fit beside its button, so that nothing is cut or
/// pushes the pane wider than the window (G2c).
struct InputPaneToolbar: View {
    let query: Binding<String>
    let onlyBound: Binding<Bool>
    let customCount: Int
    let restoreKeysEnabled: Bool
    let onRestoreAll: () -> Void
    let onRestoreKeys: () -> Void

    var body: some View {
        let search = FlayerField(placeholder: FL("搜索命令"), text: query, style: .search, minHeight: FlayerMetrics.compactFieldHeight)
        let filter = Toggle(FL("只看已设置"), isOn: onlyBound).toggleStyle(.checkbox).fixedSize()
        let count = Text(FL("自定义 \(customCount) 个")).settingsCaption().fixedSize()
        let reset = SettingsButton(FL("全部恢复默认")) { onRestoreAll() }.disabled(customCount == 0).fixedSize()
        let restoreKeysButton = SettingsButton(FL("重置键盘设置…")) { onRestoreKeys() }.disabled(!restoreKeysEnabled).fixedSize()
        return ViewThatFits(in: .horizontal) {
            HStack {
                search
                filter
                Spacer()
                count
                reset
                restoreKeysButton
            }
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                HStack { search; filter }
                HStack { Spacer(); count; reset }
                HStack { Spacer(); restoreKeysButton }
            }
            // Where the count and the long "reset all" button of a language do not fit side by side (Spanish at the least window width).
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                HStack { search; filter }
                HStack { Spacer(); count }
                HStack { Spacer(); reset }
                HStack { Spacer(); restoreKeysButton }
            }
        }
    }
}

private struct KeyBindingRow: View {
    let session: FlayerSession
    let entry: FlayerCommandEntry
    let bindings: FlayerKeyBindings
    let recorder: FlayerKeyRecorder
    let host: FlayerDialogWindowHolder
    /// The boss key's chord while it is in force, so that a command that shares it can say so.
    let bossChord: BossKeyChord?
    let menuItems: [BossKeyMenuItem]

    private func names(_ ids: [FlayerCommandID]) -> String {
        ids.compactMap { id in session.commandEntries.first { $0.id == id }.map { FlayerCommandText.title($0) } }.joined(separator: FL("、"))
    }

    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    private func overlapLine(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.xs) {
            Image(systemName: "exclamationmark.triangle.fill").flayerFont(.cardCaption).accessibilityHidden(true)
            Text(text).flayerFont(.cardCaption)
        }
        .foregroundStyle(increaseContrast ? FlayerPalette.warningText : FlayerPalette.warning)
        .accessibilityElement(children: .combine)
    }

    var body: some View {
        let chord = bindings.chord(for: entry.id)
        let isRecording = recorder.recording == entry.id
        let result = recorder.result?.command == entry.id ? recorder.result : nil
        let confirmation = recorder.confirmation?.command == entry.id ? recorder.confirmation : nil
        HStack(spacing: FlayerSpace.control) {
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                Text(FlayerCommandText.title(entry)).lineLimit(1)
                // A command at the top level has no path; an empty caption line would push the title off-centre.
                let path = FlayerCommandText.path(entry)
                if !path.isEmpty { Text(path.joined(separator: " › ")).settingsCaption().lineLimit(1) }
                if let result, !result.removedFrom.isEmpty {
                    Text(FL("已从“\(names(result.removedFrom))”移除 \(result.chord.display)")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warning)
                }
                if let result, let builtIn = result.replacedBuiltIn {
                    Text(FL("\(result.chord.display) 不再是内置的“\(builtIn.title)”")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warning)
                }
                if let confirmation {
                    Text(FL("\(confirmation.chord.display) 是内置的“\(confirmation.builtIn.title)”。再按一次以改用，Esc 取消。"))
                        .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warning)
                }
                if result?.overlapsKeyboardNavigation == true {
                    Text(FL("会与键盘导航（Tab/空格/方向键操作焦点控件）冲突，开启“键盘导航”时焦点控件优先")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warning)
                }
                if let chord, let bossChord, BossKeyRules.matches(chord: chord, shortcut: bossChord.shortcut, letter: bossChord.letter) {
                    overlapLine(FL("这个组合也是全局老板键，按下时只会隐藏 Flayer，不会执行这条命令。"))
                }
                if let chord, let menu = FlayerKeyMenuConflicts.title(for: chord, in: menuItems) {
                    overlapLine(FL("\(verbatim: chord.display) 也是菜单“\(verbatim: menu)”的快捷键。菜单优先，这条命令按它不会执行。"))
                }
            }
            Spacer()
            FlayerPillButton(title: isRecording ? FL("按下新快捷键…（Esc 取消）") : (chord?.display ?? FL("未设置")),
                             style: isRecording ? .prominent : .secondary, size: .compact) { isRecording ? recorder.stop() : recorder.start(entry.id, in: host.window) }
                .frame(minWidth: FlayerMetrics.settingsKeyChordMinWidth)
            Menu {
                Button(FL("清除")) { bindings.clear(entry.id) }.disabled(chord == nil)
                if let original = bindings.classicDefault(for: entry.id) {
                    Button(FL("恢复经典默认（\(original.display)）")) { bindings.restoreDefault(entry.id) }
                }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help(FL("更多"))
            .accessibilityLabel(FL("\(FlayerCommandText.title(entry)) 的更多操作"))
        }
        // The row can leave the list while the pane stays on screen (a command disappears); a recording of this row ends with it.
        .onDisappear { if recorder.recording == entry.id { recorder.stop() } }
    }
}
