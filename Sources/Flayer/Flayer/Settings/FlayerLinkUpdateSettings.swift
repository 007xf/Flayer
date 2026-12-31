import AppKit
import SwiftUI

// MARK: - 设置 › 通用 › 外部链接

/// The sources whose links open without asking, read-only, and the button that forgets them. The rows of one settings section; the
/// pane puts them under the section title 外部链接.
@MainActor
struct ExternalLinkSourcesRows: View {
    @Bindable private var store: FlayerPreferencesStore

    init(store: FlayerPreferencesStore? = nil) { self.store = store ?? .shared }

    /// The sentence that stands where the list will be while it is empty.
    static var emptyText: String { FL("还没有记住的来源。选择“打开并记住此来源”后，来源会列在这里。") }
    static var explanation: String { FL("这些来源的链接会直接打开，不再询问。") }

    /// What the section shows for the stored hosts: the list and a clear button that is enabled, or the one-line explanation and a
    /// disabled button.
    enum Content: Equatable {
        case empty(text: String)
        case hosts([String])

        var canClear: Bool { if case .hosts = self { return true } else { return false } }
    }

    static func content(for hosts: [String]) -> Content { hosts.isEmpty ? .empty(text: emptyText) : .hosts(hosts) }

    /// The clear button works only while there is something to forget.
    static func isClearEnabled(for hosts: [String]) -> Bool { content(for: hosts).canClear }

    var body: some View {
        let content = Self.content(for: store.value.rememberedLinkHosts)
        FlayerSettingsActionRow(title: FlayerExternalOpenService.Labels.rememberedSources) {
            SettingsButton(FlayerExternalOpenService.Labels.clearRemembered) { store.clearRememberedLinkHosts() }
                .disabled(!Self.isClearEnabled(for: store.value.rememberedLinkHosts))
        }
        switch content {
        case .empty(let text):
            Text(text).settingsCaption().fixedSize(horizontal: false, vertical: true)
        case .hosts(let hosts):
            ForEach(hosts, id: \.self) { host in
                Text(verbatim: host)
                    .monospacedDigit()
                    .foregroundStyle(FlayerPalette.textSecondary)
                    .lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(host)
            }
            Text(Self.explanation).settingsCaption().fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - 设置 › 通用 › Flayer 更新

/// The tone's colour for the symbol of a result line.
private extension FlayerUpdateLine.Tone {
    var color: AnyShapeStyle {
        switch self {
        case .neutral, .quiet: return AnyShapeStyle(FlayerPalette.textSecondary)
        case .success: return AnyShapeStyle(FlayerPalette.success)
        case .newer: return AnyShapeStyle(FlayerPalette.mark)
        case .failure: return AnyShapeStyle(FlayerPalette.warning)
        }
    }
}

/// The rows of the update section: the check button with its progress, the result, the switch for the weekly check and the date of
/// the last check. Nothing here is a request: the button asks the checker, the checker decides.
@MainActor
struct FlayerUpdateSettingsRows: View {
    let model: FlayerUpdateStatusModel
    @Bindable private var store: FlayerPreferencesStore

    init(model: FlayerUpdateStatusModel? = nil, store: FlayerPreferencesStore? = nil) {
        self.model = model ?? .shared
        self.store = store ?? .shared
    }

    var body: some View {
        let line = model.line
        // One row like its neighbours: what is known leads, the buttons trail.
        FlayerSettingsActionRow(title: FlayerUpdateChecker.Labels.check, customLabel: AnyView(status(line))) {
            HStack(spacing: FlayerSpace.sm) {
                if let release = line?.release {
                    SettingsButton(FlayerUpdateChecker.Labels.releasePage) { model.openReleasePage(release) }
                }
                SettingsButton(FlayerUpdateChecker.Labels.check) { Task { @MainActor in await model.check() } }
                    .disabled(model.isChecking)
            }
        }
        if let line, !line.notes.isEmpty { notes(line.notes) }
        Toggle(FlayerUpdateChecker.Labels.automaticCheck, isOn: $store.value.appUpdateWeeklyCheck)
        Text(FlayerUpdateLine.lastCheckText(store.value.appUpdateLastCheck)).settingsCaption().fixedSize(horizontal: false, vertical: true)
    }

    /// The leading side of the row: the running version before any check, the progress while checking, the result afterwards. The
    /// symbol and text read as one VoiceOver element; the buttons stay their own.
    @ViewBuilder
    private func status(_ line: FlayerUpdateLine?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
            if let line {
                if line.showsProgress {
                    ProgressView().controlSize(.small)
                } else if let symbol = line.symbol {
                    Image(systemName: symbol).foregroundStyle(line.tone.color)
                }
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    Text(line.text)
                        .foregroundStyle(line.tone == .quiet ? FlayerPalette.textSecondary : FlayerPalette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let caption = line.caption { Text(caption).settingsCaption() }
                }
            } else {
                Text(verbatim: "Flayer \(model.runningVersion)")
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func notes(_ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
            Text(FlayerUpdateChecker.Labels.releaseNotes).settingsCaption().fontWeight(.semibold)
            ForEach(Array(lines.enumerated()), id: \.offset) { _, text in
                Text(text).settingsCaption().fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The About window's update row: the check button, and under it the result as one centred line with, for a newer release, the
/// button for its page.
@MainActor
struct FlayerUpdateAboutRow: View {
    let model: FlayerUpdateStatusModel

    var body: some View {
        let line = model.line
        VStack(spacing: FlayerSpace.sm) {
            FlayerPillButton(title: FlayerUpdateChecker.Labels.check, style: .secondary, isEnabled: !model.isChecking) {
                Task { @MainActor in await model.check() }
            }
            .fixedSize()
            if let line {
                let text = HStack(spacing: FlayerSpace.xs) {
                    if line.showsProgress { ProgressView().controlSize(.small) }
                    else if let symbol = line.symbol { Image(systemName: symbol).foregroundStyle(line.tone.color).accessibilityHidden(true) }
                    Text(line.text).fixedSize(horizontal: false, vertical: true)
                }
                .flayerFont(.cardCaption)
                .foregroundStyle(FlayerPalette.textSecondary)
                .multilineTextAlignment(.center)
                .accessibilityElement(children: .combine)
                if let release = line.release {
                    // The result and the button on one row when they fit, one under the other otherwise.
                    let page = FlayerPillButton(title: FlayerUpdateChecker.Labels.releasePage, style: .secondary) { model.openReleasePage(release) }
                        .fixedSize()
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: FlayerSpace.sm) { text; page }
                        VStack(spacing: FlayerSpace.sm) { text; page }
                    }
                } else {
                    text
                }
            }
        }
    }
}
