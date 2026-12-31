import AppKit
import SwiftUI

/// What the follow preferences popover shows. `lineNames == nil` is the form with a text field for the line.
struct VodFollowPreferencesModel: Equatable {
    struct Source: Equatable, Identifiable {
        let id: UUID
        let name: String
    }

    var current: VodFollowPreferences
    /// `allowsVod(.subscriptionPreferences)`.
    var showsChoices: Bool
    /// `allowsVod(.subscriptionUpgrades)`.
    var showsUpgrade: Bool
    var sources: [Source]
    var lineNames: [String]?
    var failure: String?
    /// The name of the saved preferred source when it is no longer among `sources` (nil: it is not known any more).
    var unavailableSourceName: String? = nil
}

extension FlayerMetrics {
    /// The popover's width: as wide as `SettingsHelpPopover`'s 320, enough for 最低清晰度 in German beside its pop-up.
    static let vodFollowPopoverWidth: CGFloat = 300
}

/// What the line field holds once it is cleaned.
enum VodFollowLineInput: Equatable {
    /// Nothing typed: no preferred line.
    case empty
    case line(String)
    /// Longer than 100 bytes, or with control characters, a web address or a path.
    case invalid
}

enum VodFollowPreferencesRules {
    // These dictionary qualifiers are not displayed. Keep them out of the localized arguments and the visible titles.
    private static let sourceContext = "偏好源"  // l10n-ignore
    private static let lineContext = "偏好线路"  // l10n-ignore
    private static let heightContext = "最低清晰度"  // l10n-ignore

    /// 不限, 720p, 1080p, 4K.
    static let heights = [0, 720, 1080, 2160]

    /// 不限 for 0, `4K` for 2160, otherwise `<n>p`. The resolutions are not interface text.
    static func heightTitle(_ height: Int) -> String {
        if height <= 0 { return FL("不限", context: heightContext) }
        return height == 2160 ? "4K" : "\(height)p"
    }

    /// The four heights, and the saved one when it is none of them (written elsewhere).
    static func heightValues(_ m: VodFollowPreferencesModel) -> [Int] {
        heights.contains(m.current.minimumHeight) ? heights : heights + [m.current.minimumHeight]
    }

    /// 不限 first (nil), the sources, and the saved source as `名字（不可用）` when it is not among them.
    static func sourceItems(_ m: VodFollowPreferencesModel) -> [(id: UUID?, title: String)] {
        var items: [(id: UUID?, title: String)] = [(nil, FL("不限", context: sourceContext))]
        items += m.sources.map { ($0.id, $0.name) }
        if let saved = m.current.preferredSourceID, !m.sources.contains(where: { $0.id == saved }) {
            items.append((saved, FL("\(verbatim: m.unavailableSourceName ?? FL("原来的源"))（不可用）")))
        }
        return items
    }

    /// 不限 first (nil), the lines of the title, and the saved line when the title does not have it. Empty when the form has a field.
    static func lineItems(_ m: VodFollowPreferencesModel) -> [(name: String?, title: String)] {
        guard let names = m.lineNames else { return [] }
        var items: [(name: String?, title: String)] = [(nil, FL("不限", context: lineContext))]
        items += names.map { ($0, $0) }
        if let saved = m.current.preferredLine, !names.contains(saved) { items.append((saved, saved)) }
        return items
    }

    /// 恢复默认: the parts whose switch is on go back to their defaults; the parts whose switch is off keep their value (the store
    /// refuses a change to them).
    static func restored(_ m: VodFollowPreferencesModel) -> VodFollowPreferences {
        var p = m.current
        if m.showsChoices {
            p.preferredSourceID = nil
            p.preferredLine = nil
            p.minimumHeight = 0
        }
        if m.showsUpgrade { p.allowUpgrade = false }
        return p
    }

    /// The text of the line field, trimmed; the store's own rule (`VodFollowState.plain`, at most 100 bytes).
    static func cleanLine(_ text: String) -> VodFollowLineInput {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .empty }
        guard let line = VodFollowState.plain(text, max: 100) else { return .invalid }
        return .line(line)
    }

    /// The caption under 最低清晰度: only while a minimum is set.
    static func showsHeightNote(_ m: VodFollowPreferencesModel) -> Bool { m.showsChoices && m.current.minimumHeight > 0 }

    /// 无法保存追更偏好：…
    static func failureText(_ error: VodFollowError) -> String? {
        VodFollowListRules.message(for: error).map { FL("无法保存追更偏好：\(verbatim: $0)") }
    }

    /// The popover has nothing to show when both parts are off (the menu item that opens it is absent then).
    static func hasContent(_ m: VodFollowPreferencesModel) -> Bool { m.showsChoices || m.showsUpgrade }
}

/// The popover of the follow button and of a row of the follow list. Every change takes effect at once (one `apply` per change); there is
/// no 完成. It reads only the values it is given.
struct VodFollowPreferencesPopover: View {
    private let model: VodFollowPreferencesModel?
    private let apply: (VodFollowPreferences) -> Void
    private let live: (id: UUID, session: FlayerSession)?
    @StateObject private var writeFailure = FlayerLocal<String?>(nil)

    init(model: VodFollowPreferencesModel, apply: @escaping (VodFollowPreferences) -> Void) {
        self.model = model
        self.apply = apply
        live = nil
    }

    /// Follow-list mode. Read the current record in the view rather than keeping the value at menu-open time.
    init(record: VodFollowRecord, session: FlayerSession) {
        live = (record.id, session)
        model = nil
        apply = { _ in }
    }

    var body: some View {
        if let model, VodFollowPreferencesRules.hasContent(model) {
            VodFollowPreferencesForm(model: model, apply: apply)
        } else if let live {
            liveForm(id: live.id, session: live.session)
        }
    }

    @ViewBuilder private func liveForm(id: UUID, session: FlayerSession) -> some View {
        let prefs = session.attachedPreferences ?? FlayerPreferencesStore.shared
        let switches = VodFollowSwitches(prefs.value)
        if (switches.preferences || switches.upgrades), session.hasVodLoaded {
            let store = session.vod
            if let current = (try? store.discovery.list())?.first(where: { $0.id == id }) {
                let saved = current.preferences.preferredSourceID
                let form = VodFollowPreferencesModel(
                    current: current.preferences, showsChoices: switches.preferences, showsUpgrade: switches.upgrades,
                    sources: switches.preferences ? store.enabledSources.map { .init(id: $0.id, name: $0.name) } : [],
                    lineNames: nil, failure: writeFailure.value,
                    unavailableSourceName: saved.flatMap { id in store.sourceRowsForDisplay.first { $0.id == id }?.name })
                VodFollowPreferencesForm(model: form, apply: { value in
                    guard session.hasVodLoaded, prefs.value.allowsVod(.subscriptionPreferences) || prefs.value.allowsVod(.subscriptionUpgrades) else { return }
                    let error = VodFollowOperations.setPreferences(value, id: id, store: store)
                    writeFailure.value = error.flatMap(VodFollowPreferencesRules.failureText)
                })
                .id(id)
            } else if let message = VodFollowPreferencesRules.failureText(.storage) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warning)
                    .padding(FlayerSpace.lg).frame(width: FlayerMetrics.vodFollowPopoverWidth).flayerFamilyRoot(.surface)
            }
        }
    }
}

struct VodFollowPreferencesForm: View {
    let model: VodFollowPreferencesModel
    let apply: (VodFollowPreferences) -> Void
    enum Focus { case source, line, upgrade }
    var focusChanged: ((Focus?) -> Void)? = nil
    enum Row: Hashable { case source, line, height, upgrade }
    enum LayoutPart: Hashable { case title(Row), control(Row) }
    /// Optional geometry callback for offscreen layout regression tests.
    var layoutChanged: ((LayoutPart, CGRect) -> Void)? = nil
    nonisolated private static let layoutSpace = "vod-follow-preferences-form"
    @StateObject private var firstFocus = FlayerLocal(VodFollowInitialResponder())
    @StateObject private var focusRevision = FlayerLocal(0)
    @FocusState private var focused: Focus?
    @Environment(\.dismiss) private var dismiss

    @StateObject private var lineText = FlayerLocal<String?>(nil)

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            Text(FL("追更偏好")).flayerFont(.headline).foregroundStyle(FlayerPalette.textPrimary)
                .lineLimit(nil).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            if model.showsChoices {
                sourceRow
                lineRow
                heightRow
                if VodFollowPreferencesRules.showsHeightNote(model) {
                    Text(FL("低于最低清晰度的线路不会用于追更。")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if model.showsChoices && model.showsUpgrade { Divider() }
            if model.showsUpgrade {
                upgradeRow
            }
            Divider()
            FlayerPillButton(title: FL("恢复默认"), style: .ghost, size: .compact) {
                lineText.value = nil
                apply(VodFollowPreferencesRules.restored(model))
            }
            .padding(.leading, -FlayerMetrics.chipPadding)
            .accessibilityLabel(FL("恢复默认"))
            if let failure = model.failure {
                HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.gap) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.flayerGlyph(13)).foregroundStyle(FlayerPalette.warning).accessibilityHidden(true)
                    Text(failure).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textPrimary).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(FlayerSpace.lg)
        .frame(width: FlayerMetrics.vodFollowPopoverWidth, alignment: .leading)
        .coordinateSpace(name: Self.layoutSpace)
        .flayerFamilyRoot(.surface)
        .onChange(of: focused) { old, current in
            if old == .line && current != .line { commitLine() }
        }
        .onChange(of: model.showsChoices) { _, enabled in
            if !enabled {
                lineText.value = nil
                focusRevision.value &+= 1
            }
        }
        .onChange(of: model.failure) { if model.failure != nil { lineText.value = nil } }
        .onKeyPress(.escape) {
            guard !FlayerInputOwnership.composingForCurrentEvent else { return .ignored }
            dismiss()
            return .handled
        }
        .onDisappear { commitLine() }
    }

    // MARK: Rows

    private var sourceRow: some View {
        let title = FL("偏好源")
        return VodFollowPreferenceRowLayout {
            observed(choiceLabel(title), .title(.source))
            observed(VodFollowSourcePicker(title: title, items: VodFollowPreferencesRules.sourceItems(model),
                                           selection: sourceBinding, initialFocus: firstFocus.value, revision: focusRevision.value,
                                           focusChanged: { focusChanged?(.source) }, cancel: { dismiss() }), .control(.source))
        }
    }

    private var upgradeRow: some View {
        let title = FL("出现更清晰的线路时改用")
        return VodFollowPreferenceRowLayout(fit: .wrapLabel) {
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                observed(Text(title).flayerFont(.body).foregroundStyle(FlayerPalette.textPrimary)
                    .lineLimit(nil).fixedSize(horizontal: false, vertical: true), .title(.upgrade))
                Text(FL("看过一集后才会生效。")).flayerFont(.caption).foregroundStyle(FlayerPalette.textSecondary)
                    .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
            }
            if model.showsChoices {
                observed(Toggle(title, isOn: upgradeBinding).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    .tint(FlayerPalette.accent).accessibilityLabel(title), .control(.upgrade))
            } else {
                observed(VodFollowUpgradeSwitch(title: title, isOn: upgradeBinding, initialFocus: firstFocus.value,
                    revision: focusRevision.value, focusChanged: { focusChanged?(.upgrade) }, cancel: { dismiss() })
                    .controlSize(.small).fixedSize(), .control(.upgrade))
            }
        }
        .padding(.vertical, FlayerSpace.xs)
        .accessibilityElement(children: model.showsChoices ? .combine : .contain)
    }

    @ViewBuilder private var lineRow: some View {
        let title = FL("偏好线路")
        let items = VodFollowPreferencesRules.lineItems(model)
        if model.lineNames != nil {
            VodFollowPreferenceRowLayout {
                observed(choiceLabel(title), .title(.line))
                observed(Picker(title, selection: lineBinding) {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in Text(item.title).tag(item.name) }
                }.labelsHidden().pickerStyle(.menu).roomPopUpValue().accessibilityLabel(title), .control(.line))
            }
        } else {
            VodFollowPreferenceRowLayout(fit: .fillControl) {
                observed(choiceLabel(title), .title(.line))
                observed(FlayerField(placeholder: FL("线路名称"), text: lineFieldBinding, minHeight: FlayerMetrics.compactFieldHeight,
                                    isInvalid: lineIsInvalid, onSubmit: { commitLine() })
                    .focused($focused, equals: .line)
                    .accessibilityLabel(FL("线路名称"))
                    .accessibilityHint(lineIsInvalid ? FL("线路名称最多 100 个字节，不能包含网址。") : ""), .control(.line))
            }
            if lineIsInvalid {
                Text(FL("线路名称最多 100 个字节，不能包含网址。")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var heightRow: some View {
        let title = FL("最低清晰度")
        let values = VodFollowPreferencesRules.heightValues(model)
        let picker = Picker(title, selection: heightBinding) {
            ForEach(values, id: \.self) { height in Text(VodFollowPreferencesRules.heightTitle(height)).tag(height) }
        }.labelsHidden().accessibilityLabel(title)
        return VodFollowPreferenceRowLayout(fit: .compactControl) {
            observed(choiceLabel(title), .title(.height))
            observed(ViewThatFits(in: .horizontal) {
                picker.pickerStyle(.segmented).fixedSize(horizontal: true, vertical: false)
                picker.pickerStyle(.menu).fixedSize(horizontal: true, vertical: false).roomPopUpValue()
            }, .control(.height))
        }
    }

    private func choiceLabel(_ title: String) -> some View {
        Text(title).flayerFont(.body).flayerDisabledLabel().lineLimit(nil).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func observed<Content: View>(_ content: Content, _ part: LayoutPart) -> some View {
        if let layoutChanged {
            content.onGeometryChange(for: CGRect.self) { $0.frame(in: .named(VodFollowPreferencesForm.layoutSpace)) } action: {
                layoutChanged(part, $0)
            }
        } else {
            content
        }
    }

    // MARK: Bindings (each change is one `apply`)

    private var sourceBinding: Binding<UUID?> {
        Binding(get: { model.current.preferredSourceID }, set: { value in
            var p = model.current
            p.preferredSourceID = value
            apply(p)
        })
    }

    private var lineBinding: Binding<String?> {
        Binding(get: { model.current.preferredLine }, set: { value in
            var p = model.current
            p.preferredLine = value
            apply(p)
        })
    }

    private var heightBinding: Binding<Int> {
        Binding(get: { model.current.minimumHeight }, set: { value in
            var p = model.current
            p.minimumHeight = value
            apply(p)
        })
    }

    private var upgradeBinding: Binding<Bool> {
        Binding(get: { model.current.allowUpgrade }, set: { value in
            var p = model.current
            p.allowUpgrade = value
            apply(p)
        })
    }

    // MARK: The line field

    private var lineFieldBinding: Binding<String> {
        Binding(get: { lineText.value ?? model.current.preferredLine ?? "" }, set: { lineText.value = $0 })
    }

    private var lineIsInvalid: Bool {
        guard let typed = lineText.value else { return false }
        return VodFollowPreferencesRules.cleanLine(typed) == .invalid
    }

    /// Return or leaving the popover: a valid text becomes the preferred line, an empty one clears it, an invalid one is kept in the field
    /// with its note.
    private func commitLine() {
        guard model.showsChoices, model.lineNames == nil, let typed = lineText.value else { return }
        var p = model.current
        switch VodFollowPreferencesRules.cleanLine(typed) {
        case .invalid: return
        case .empty: p.preferredLine = nil
        case .line(let line): p.preferredLine = line
        }
        lineText.value = nil
        guard p != model.current else { return }
        apply(p)
    }
}

/// The two live subviews are measured and placed together. There is no different control in a hidden sizing row.
/// Every arrangement shares the same trailing edge, including the stacked fallback and the full-width line field.
private struct VodFollowPreferenceRowLayout: Layout {
    enum Fit: Equatable {
        case natural, compactControl, fillControl, wrapLabel
    }

    var fit: Fit = .natural

    private struct Plan {
        let width: CGFloat
        let labelWidth: CGFloat
        let labelHeight: CGFloat
        let controlWidth: CGFloat
        let controlHeight: CGFloat
        let stacked: Bool

        var height: CGFloat {
            stacked ? labelHeight + FlayerSpace.xs + controlHeight : max(labelHeight, controlHeight)
        }
    }

    private func plan(_ available: CGFloat?, _ subviews: Subviews) -> Plan {
        let label = subviews[0].sizeThatFits(.unspecified)
        let control = subviews[1].sizeThatFits(.unspecified)
        let gap = FlayerSpace.md
        let width = max(0, available.flatMap { $0.isFinite ? $0 : nil } ?? (label.width + gap + control.width))
        let room = width - label.width - gap
        let stacked: Bool
        switch fit {
        case .natural:
            stacked = control.width > room
        case .compactControl:
            stacked = room <= 0 || subviews[1].sizeThatFits(.init(width: room, height: nil)).width > room
        case .fillControl:
            stacked = true
        case .wrapLabel:
            stacked = width <= gap + control.width
        }
        let controlWidth: CGFloat
        if fit == .fillControl { controlWidth = width }
        else if stacked { controlWidth = min(width, control.width) }
        else if fit == .compactControl { controlWidth = min(control.width, room) }
        else { controlWidth = control.width }
        let labelWidth = stacked ? width : max(0, width - controlWidth - gap)
        return .init(width: width, labelWidth: labelWidth, labelHeight: subviews[0].sizeThatFits(.init(width: labelWidth, height: nil)).height,
                     controlWidth: controlWidth, controlHeight: subviews[1].sizeThatFits(.init(width: controlWidth, height: nil)).height,
                     stacked: stacked)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else { return .zero }
        let plan = plan(proposal.width, subviews)
        return CGSize(width: plan.width, height: plan.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let plan = plan(bounds.width, subviews)
        let labelY = plan.stacked ? bounds.minY : bounds.midY - plan.labelHeight / 2
        let controlY = plan.stacked ? labelY + plan.labelHeight + FlayerSpace.xs : bounds.midY - plan.controlHeight / 2
        subviews[0].place(at: CGPoint(x: bounds.minX, y: labelY), anchor: .topLeading, proposal: .init(width: plan.labelWidth, height: nil))
        subviews[1].place(at: CGPoint(x: bounds.maxX, y: controlY), anchor: .topTrailing, proposal: .init(width: plan.controlWidth, height: nil))
    }
}

/// The popover is itself an AppKit-hosted window. Offer the first real control once it has a window.
@MainActor private final class VodFollowInitialResponder {
    private weak var candidate: NSView?
    private var scheduled: Int?
    private var offered: Int?

    func offer(_ control: NSControl, revision: Int) {
        guard control.window != nil, offered != revision else { return }
        candidate = control
        guard scheduled != revision else { return }
        scheduled = revision
        DispatchQueue.main.async { [weak self] in
            guard let self, self.scheduled == revision else { return }
            self.scheduled = nil
            guard let candidate = self.candidate, let window = candidate.window else { return }
            self.offered = revision
            _ = window.makeFirstResponder(candidate)
        }
    }
}

private struct VodFollowSourcePicker: NSViewRepresentable {
    let title: String
    let items: [(id: UUID?, title: String)]
    @Binding var selection: UUID?
    let initialFocus: VodFollowInitialResponder
    let revision: Int
    let focusChanged: () -> Void
    let cancel: () -> Void

    func makeNSView(context: Context) -> Popup {
        let view = Popup(frame: .zero, pullsDown: false)
        view.cell?.lineBreakMode = .byTruncatingTail
        view.target = view
        view.action = #selector(Popup.choose)
        return view
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Popup, context: Context) -> CGSize? {
        let ideal = nsView.intrinsicContentSize
        guard ideal.width >= 0, ideal.height >= 0 else { return nil }
        let width = proposal.width.map { min($0, ideal.width) } ?? ideal.width
        return CGSize(width: max(0, width), height: ideal.height)
    }

    func updateNSView(_ view: Popup, context: Context) {
        let titles = items.map(\.title)
        if view.itemTitles != titles {
            view.removeAllItems()
            view.addItems(withTitles: titles)
            view.invalidateIntrinsicContentSize()
        }
        view.values = items.map(\.id)
        view.selectItem(at: items.firstIndex(where: { $0.id == selection }) ?? 0)
        view.setAccessibilityLabel(title)
        view.apply = { selection = $0 }
        view.didFocus = focusChanged
        view.cancel = cancel
        view.attached = { [weak view] in
            if let view { initialFocus.offer(view, revision: revision) }
        }
        view.attached?()
    }

    final class Popup: NSPopUpButton {
        var values: [UUID?] = []
        var apply: ((UUID?) -> Void)?
        var didFocus: (() -> Void)?
        var cancel: (() -> Void)?
        var attached: (() -> Void)?
        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attached?()
        }

        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            didFocus?()
            return true
        }

        override func cancelOperation(_ sender: Any?) {
            if let cancel { cancel() } else { super.cancelOperation(sender) }
        }

        @objc func choose() {
            let i = indexOfSelectedItem
            if values.indices.contains(i) { apply?(values[i]) }
        }
    }
}

private struct VodFollowUpgradeSwitch: NSViewRepresentable {
    let title: String
    @Binding var isOn: Bool
    let initialFocus: VodFollowInitialResponder
    let revision: Int
    let focusChanged: () -> Void
    let cancel: () -> Void

    func makeNSView(context: Context) -> Toggle {
        let view = Toggle(frame: .zero)
        view.controlSize = .small
        view.target = view
        view.action = #selector(Toggle.choose)
        return view
    }

    func updateNSView(_ view: Toggle, context: Context) {
        // Keep the first-responder switch at the same size as the full form, also after SwiftUI updates its environment.
        if view.controlSize != .small { view.controlSize = .small }
        view.state = isOn ? .on : .off
        view.setAccessibilityLabel(title)
        view.apply = { isOn = $0 }
        view.didFocus = focusChanged
        view.cancel = cancel
        view.attached = { [weak view] in
            if let view { initialFocus.offer(view, revision: revision) }
        }
        view.attached?()
    }

    final class Toggle: NSSwitch {
        var apply: ((Bool) -> Void)?
        var didFocus: (() -> Void)?
        var cancel: (() -> Void)?
        var attached: (() -> Void)?
        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attached?()
        }

        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            didFocus?()
            return true
        }

        override func cancelOperation(_ sender: Any?) {
            if let cancel { cancel() } else { super.cancelOperation(sender) }
        }

        @objc func choose() { apply?(state == .on) }
    }
}
