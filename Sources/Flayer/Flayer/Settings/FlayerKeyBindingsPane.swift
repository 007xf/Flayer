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

    static func lineHeight(_ font: NSFont) -> CGFloat { ceil(font.ascender - font.descender + font.leading) }

    static func extraLines(_ texts: [String], font: NSFont, width: CGFloat) -> Int {
        texts.reduce(0) { $0 + max(FlayerFit.lineCount($1, font: font, width: max(width, 1)) - 1, 0) }
    }

    static func formHeight(paneWidth: CGFloat, toggles: [String], notes: [String]) -> CGFloat {
        guard paneWidth > 0 else { return FlayerMetrics.settingsKeyListHeight }
        let toggleFont = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let noteFont = FlayerFit.nsFont(.cardCaption)
        let extra = CGFloat(extraLines(toggles, font: toggleFont, width: paneWidth - toggleInset)) * lineHeight(toggleFont)
            + CGFloat(extraLines(notes, font: noteFont, width: paneWidth - noteInset)) * lineHeight(noteFont)
        return FlayerMetrics.settingsKeyListHeight + extra
    }
}

struct InputSettingsPane: View {
    let session: FlayerSession
    @Bindable private var ui: FlayerUIState
    @Bindable private var store = FlayerPreferencesStore.shared
    @Bindable private var bindings = FlayerKeyBindings.shared
    @StateObject private var query = FlayerLocal("")
    @StateObject private var onlyBound = FlayerLocal(false)
    @StateObject private var recording = FlayerLocal<FlayerCommandID?>(nil)
    @StateObject private var paneWidth = FlayerLocal<CGFloat>(0)

    init(session: FlayerSession) { self.session = session; ui = session.ui }

    var body: some View {
        let rows = filteredEntries
        VStack(spacing: 0) {
            Form {
                Section(FL("键位")) {
                    Toggle(FL("使用经典默认键位（Ctrl → ⌘，Alt → ⌥）"), isOn: $bindings.useClassicLayout)
                    Toggle(FL("停用 Flayer 内置单键快捷键（空格、方向键、F、M 等）"), isOn: $ui.options.ignoreDefaultShortcuts)
                    Toggle(FL("长按 → / ← 变速播放"), isOn: $store.value.holdArrowScrub)
                    SettingsNote(text: FL("按住 → 以 2× 快进，按住 ← 以约 2× 倒放，松开即恢复；轻按仍按步长跳转。"))
                    SettingsNote(text: FL("优先级：菜单栏快捷键 › 自定义快捷键 › 经典键位 › Flayer 内置键位。"))
                }
                Section(FL("鼠标与触控板")) {
                    Toggle(FL("触控板左右轻扫快进快退、捏合缩放画面"), isOn: $ui.options.trackpadGestures)
                    SettingsNote(text: FL("滚轮调节音量；双击画面切换全屏；单击暂停或播放。"))
                }
            }
            .formStyle(.grouped)
            .toggleStyle(SettingsSwitchToggleStyle())
            .scrollDisabled(true)
            .frame(height: formHeight)

            toolbar
                .padding(.horizontal, FlayerMetrics.settingsCardInset).padding(.vertical, FlayerSpace.sm)

            List(rows, id: \.id) { entry in
                KeyBindingRow(session: session, entry: entry, bindings: bindings, recording: recording)
                    .padding(.leading, FlayerMetrics.settingsKeyRowLeading)
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            // E6: the list takes the content column of the cards above it. The inset list draws its stripes and rows this far
            // inside its own edge, so the padding puts the stripes on the cards' edges and the chord buttons on their content edge.
            .padding(.horizontal, FlayerMetrics.settingsKeyListSideInset)
        }
        .onAppear { bindings.load(entries: session.commandEntries) }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { paneWidth.value = $0 }
    }

    private var formHeight: CGFloat {
        InputPaneLayout.formHeight(paneWidth: paneWidth.value,
                                   toggles: [FL("使用经典默认键位（Ctrl → ⌘，Alt → ⌥）"), FL("停用 Flayer 内置单键快捷键（空格、方向键、F、M 等）"),
                                             FL("长按 → / ← 变速播放"), FL("触控板左右轻扫快进快退、捏合缩放画面")],
                                   notes: [FL("按住 → 以 2× 快进，按住 ← 以约 2× 倒放，松开即恢复；轻按仍按步长跳转。"), FL("优先级：菜单栏快捷键 › 自定义快捷键 › 经典键位 › Flayer 内置键位。"), FL("滚轮调节音量；双击画面切换全屏；单击暂停或播放。")])
    }

    /// The search field, the filter, the count and the reset button: one row when they fit, else the reset button (with the count)
    /// moves to a second row, so nothing is cut or pushed out of the pane (G2c).
    private var toolbar: some View {
        let search = FlayerField(placeholder: FL("搜索命令"), text: $query.value, style: .search, minHeight: FlayerMetrics.compactFieldHeight)
        let filter = Toggle(FL("只看已设置"), isOn: $onlyBound.value).toggleStyle(.checkbox).fixedSize()
        let count = Text(FL("自定义 \(bindings.customCount) 个")).settingsCaption().fixedSize()
        let reset = SettingsButton(FL("全部恢复默认")) { bindings.restoreAll() }.disabled(bindings.customCount == 0).fixedSize()
        return ViewThatFits(in: .horizontal) {
            HStack {
                search
                filter
                Spacer()
                count
                reset
            }
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                HStack { search; filter }
                HStack { Spacer(); count; reset }
            }
        }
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

private struct KeyBindingRow: View {
    let session: FlayerSession
    let entry: FlayerCommandEntry
    let bindings: FlayerKeyBindings
    @ObservedObject var recording: FlayerLocal<FlayerCommandID?>
    @StateObject private var monitor = FlayerLocal<Any?>(nil)
    @StateObject private var conflict = FlayerLocal<String?>(nil)
    @StateObject private var navigationNote = FlayerLocal(false)

    var body: some View {
        let chord = bindings.chord(for: entry.id)
        let isRecording = recording.value == entry.id
        HStack(spacing: FlayerSpace.control) {
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                Text(FlayerCommandText.title(entry)).lineLimit(1)
                // A command at the top level has no path; an empty caption line would push the title off-centre.
                let path = FlayerCommandText.path(entry)
                if !path.isEmpty { Text(path.joined(separator: " › ")).settingsCaption().lineLimit(1) }
                if let conflict = conflict.value { Text(conflict).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warning) }
                if navigationNote.value {
                    Text(FL("会与键盘导航（Tab/空格/方向键操作焦点控件）冲突，开启「键盘导航」时焦点控件优先")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warning)
                }
            }
            Spacer()
            FlayerPillButton(title: isRecording ? FL("按下新快捷键…（Esc 取消）") : (chord?.display ?? FL("未设置")),
                             style: isRecording ? .prominent : .secondary, size: .compact) { isRecording ? stop() : start() }
                .frame(minWidth: FlayerMetrics.settingsKeyChordMinWidth)
            Menu {
                Button(FL("清除")) { bindings.clear(entry.id) }.disabled(chord == nil)
                if let original = bindings.classicDefault(for: entry.id) {
                    Button(FL("恢复经典默认（\(original.display)）")) { bindings.restoreDefault(entry.id) }
                }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
        .onDisappear { stop() }
    }

    private func start() {
        recording.value = entry.id
        conflict.value = nil
        navigationNote.value = false
        removeMonitor()
        monitor.value = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard recording.value == entry.id else { return event }
            if event.keyCode == 53 { stop(); return nil }
            guard let chord = FlayerKeyChord(event: event) else { return nil }
            let others = bindings.conflicts(for: chord, excluding: entry.id)
            bindings.bind(chord, to: entry.id)
            navigationNote.value = chord.overlapsKeyboardNavigation
            if !others.isEmpty {
                let names = others.compactMap { id in session.commandEntries.first { $0.id == id }.map { FlayerCommandText.title($0) } }
                conflict.value = FL("已从「\(names.joined(separator: FL("、")))」移除 \(chord.display)")
            }
            stop()
            return nil
        }
    }

    private func stop() {
        if recording.value == entry.id { recording.value = nil }
        removeMonitor()
    }

    private func removeMonitor() {
        if let token = monitor.value { NSEvent.removeMonitor(token) }
        monitor.value = nil
    }
}
