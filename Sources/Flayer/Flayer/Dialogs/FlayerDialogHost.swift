import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Resumes the awaiting task of a dialog exactly once, however the dialog ends: a button, the parent window closing under a sheet,
/// or the dialog's own window closing. Later calls (a second close, a late button press) do nothing.
@MainActor
final class FlayerDialogGate<Value> {
    private var continuation: CheckedContinuation<Value?, Never>?
    private var observers: [NSObjectProtocol] = []
    private(set) var resumeCount = 0
    private let end: () -> Void

    /// `end` takes the dialog off the screen (end the sheet or order the panel out); it runs once, before the task resumes.
    init(end: @escaping () -> Void) { self.end = end }

    func start(_ continuation: CheckedContinuation<Value?, Never>) { self.continuation = continuation }

    /// Finishes with nil when any of these windows closes.
    func finishWhenClosing(_ windows: [NSWindow]) {
        for window in windows {
            observers.append(NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.finish(nil) }
            })
        }
    }

    func finish(_ value: Value?) {
        guard let continuation else { return }
        self.continuation = nil
        resumeCount += 1
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        end()
        continuation.resume(returning: value)
    }
}

/// Presents a SwiftUI dialog as a sheet (following the system appearance) on the player window (or a centered panel when
/// there is no window) and returns the value it finishes with; nil means cancelled.
@MainActor
enum FlayerDialog {
    /// `presented` receives the panel once it is on screen (tests close its windows to prove the task still returns).
    static func run<Value, Content: View>(window: NSWindow?, width: CGFloat = FlayerMetrics.dialogWidth,
                                          presented: ((NSPanel) -> Void)? = nil,
                                          @ViewBuilder content: (_ finish: @escaping (Value?) -> Void) -> Content) async -> Value? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Value?, Never>) in
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: 200),
                                styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
            configure(panel)
            // A sheet inherits the dark appearance of a player window that is showing media; dialogs follow the system.
            panel.appearance = NSApp.effectiveAppearance
            register(panel)
            let gate = FlayerDialogGate<Value> { [weak panel] in
                guard let panel else { return }
                unregister(panel)
                if let parent = panel.sheetParent { parent.endSheet(panel) } else { panel.orderOut(nil) }
            }
            gate.start(continuation)
            let hosting = hostingView(width: width, content: content { gate.finish($0) })
            panel.contentView = hosting
            panel.setContentSize(hosting.fittingSize)
            if let window, window.isVisible, window.attachedSheet == nil {
                gate.finishWhenClosing([window, panel])
                window.beginSheet(panel)
            } else {
                // No window to hang from: a titled panel still draws its three buttons, and they would sit over the icon square.
                hideWindowButtons(panel)
                gate.finishWhenClosing([panel])
                panel.center()
                panel.level = .modalPanel
                panel.makeKeyAndOrderFront(nil)
            }
            presented?(panel)
        }
    }

    /// The panels of the dialogs that are on screen, oldest first: the window a save or open panel hangs from when the view that
    /// started it cannot name its own window. Never the key window, which is nothing while the application is in the background.
    private static var openPanels: [WeakWindow] = []

    private struct WeakWindow { weak var window: NSWindow? }

    private static func register(_ panel: NSPanel) {
        openPanels.removeAll { $0.window == nil }
        openPanels.append(WeakWindow(window: panel))
    }

    private static func unregister(_ panel: NSPanel) { openPanels.removeAll { $0.window == nil || $0.window === panel } }

    /// The newest dialog window that is visible, or nil when no dialog is on screen.
    static var frontDialogWindow: NSWindow? { openPanels.reversed().compactMap(\.window).first(where: \.isVisible) }

    static func hideWindowButtons(_ window: NSWindow) {
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { window.standardWindowButton(button)?.isHidden = true }
    }
}

extension FlayerDialog {
    /// Window furniture shared by the dialog panel and the offscreen snapshot of a dialog.
    static func configure(_ panel: NSWindow) {
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = FlayerPalette.Surface.nsBackground
    }

    /// The hosting view a dialog's content sits in. Sized once when it opens; larger interface text widens it a little. A dialog whose
    /// choice rows would fall back to a pop-up menu at `width` is first widened, up to the wide dialog width, when that lets the
    /// segmented controls stand in one line (D3); only a dialog that still does not fit keeps the full-width pop-up.
    static func hostingView<Content: View>(width: CGFloat, content: Content) -> NSHostingView<some View> {
        let scale = FlayerTextSize.effectiveScale(FlayerPreferencesStore.shared.value.interfaceTextSize)
        let shown = FlayerMetrics.widened(width, scale: scale)
        let request = FlayerDialogWidthRequest()
        let first = makeHostingView(width: shown, content: content, request: request)
        // The first layout pass lets the rows say what they need (a bar registers the natural width of its segments).
        _ = first.fittingSize
        let cap = max(shown, FlayerMetrics.widened(FlayerMetrics.dialogWideWidth, scale: scale))
        let wanted = FlayerDialogWidth.widened(from: shown, wanted: request.wanted(scale: scale), cap: cap)
        guard wanted > shown else { return first }
        return makeHostingView(width: wanted, content: content, request: FlayerDialogWidthRequest())
    }

    private static func makeHostingView<Content: View>(width shown: CGFloat, content: Content, request: FlayerDialogWidthRequest) -> NSHostingView<some View> {
        let hosting = NSHostingView(rootView: content
            .environment(\.flayerDialogTextWidth, shown - FlayerSpace.xl * 2 - FlayerMetrics.actionIconTile - FlayerSpace.md)
            .environment(\.flayerDialogWidthRequest, request)
            .frame(width: shown)
            .fixedSize(horizontal: false, vertical: true)
            .modifier(FlayerDialogEdge())
            .flayerFamilyRoot(.surface)
            .flayerTextScaleRoot()
            .flayerHostedRoot())
        hosting.sizingOptions = [.minSize, .intrinsicContentSize, .maxSize]
        // The sheet's transparent title bar is not a band above the header, and the window is as tall as the content: with no
        // safe-area regions the hosting view's fitting size is exactly the content, with no inset for the title bar added to it.
        hosting.safeAreaRegions = []
        return hosting
    }
}

/// What the choice rows of a dialog ask of the dialog's width, collected during the first layout pass (see `hostingView`).
final class FlayerDialogWidthRequest {
    /// The natural width of the widest segmented bar that spans the whole form, and of the widest one beside a label.
    private(set) var fullBar: CGFloat = 0
    private(set) var labelledBar: CGFloat = 0
    /// The widest label of the form's rows.
    private(set) var labelWidest: CGFloat = 0

    func askFullBar(_ width: CGFloat) { fullBar = max(fullBar, width) }
    func askLabelledBar(_ width: CGFloat) { labelledBar = max(labelledBar, width) }
    func noteLabel(_ width: CGFloat) { labelWidest = max(labelWidest, width) }

    /// The dialog width this needs, 0 when nothing was asked.
    func wanted(scale: CGFloat) -> CGFloat {
        FlayerDialogWidth.wanted(fullBar: fullBar, labelledBar: labelledBar, labelWidest: labelWidest, scale: scale)
    }
}

private struct FlayerDialogWidthRequestKey: EnvironmentKey {
    static let defaultValue: FlayerDialogWidthRequest? = nil
}

extension EnvironmentValues {
    /// Set by the dialog host while it measures; nil elsewhere.
    var flayerDialogWidthRequest: FlayerDialogWidthRequest? {
        get { self[FlayerDialogWidthRequestKey.self] }
        set { self[FlayerDialogWidthRequestKey.self] = newValue }
    }
}

/// The width rule of a dialog whose segmented controls need more than the dialog has (D3). Pure.
enum FlayerDialogWidth {
    /// The dialog width the bars and labels need: the form's width is the dialog less the padding of both sides; a bar beside a label
    /// also needs the label column (never narrower than the design's, at most 40 % of the form as `FlayerFormLayout` caps it).
    static func wanted(fullBar: CGFloat, labelledBar: CGFloat, labelWidest: CGFloat, scale: CGFloat) -> CGFloat {
        let padding = FlayerSpace.xl * 2
        var wanted = fullBar > 0 ? fullBar + padding : 0
        if labelledBar > 0 {
            let minimum = FlayerMetrics.formLabelColumn * max(scale, 1)
            // The column is the widest label up to 40 % of the form: solve form = column + gap + bar for both cases.
            let uncapped = max(minimum, labelWidest) + FlayerSpace.md + labelledBar
            let capped = (FlayerSpace.md + labelledBar) / (1 - labelShare)
            wanted = max(wanted, min(uncapped, max(capped, minimum + FlayerSpace.md + labelledBar)) + padding)
        }
        return ceil(wanted)
    }

    /// The width to open at: `current`, or the wanted one when that is wider, never beyond `cap`.
    static func widened(from current: CGFloat, wanted: CGFloat, cap: CGFloat) -> CGFloat {
        guard wanted > current else { return current }
        return min(wanted, cap)
    }

    /// The share of the form a label column may take (`FlayerFormLayout.maxLabelShare`).
    static let labelShare: CGFloat = 0.4
}

/// Under Increase Contrast a dialog has an edge of its own: the sheet's system edge is a soft shadow, and the dialog is the same
/// surface colour as the window under it.
private struct FlayerDialogEdge: ViewModifier {
    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    func body(content: Content) -> some View {
        content.overlay {
            if increaseContrast { Rectangle().strokeBorder(FlayerPalette.hairlineStrong, lineWidth: 1).allowsHitTesting(false) }
        }
    }
}

/// Shared dialog frame: badge, title and message, the form, and one button row (cancel beside one prominent
/// action at the trailing end) with Esc / Return bindings.
struct FlayerDialogFrame<Content: View>: View {
    let title: String
    var symbol: String = "slider.horizontal.3"
    var message: String? = nil
    var confirmTitle = FL("确定")
    var canConfirm = true
    /// A dialog that deletes something for good: the confirming button is the red one and not the default; the visible 取消 answers
    /// Return, and Escape cancels too.
    var isDestructive = false
    let onCancel: () -> Void
    let onConfirm: () -> Void
    @ViewBuilder let content: Content
    @Environment(\.flayerTextScale) private var textScale

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.lg) {
            HStack(alignment: message == nil ? .center : .top, spacing: FlayerSpace.md) {
                Image(systemName: symbol)
                    .font(.flayerGlyph(FlayerMetrics.dialogIconGlyph, weight: .semibold))
                    .foregroundStyle(isDestructive ? FlayerPalette.warning : FlayerPalette.accent)
                    .frame(width: FlayerMetrics.actionIconTile, height: FlayerMetrics.actionIconTile)
                    .background(RoundedRectangle(cornerRadius: FlayerRadius.iconTile, style: .continuous).fill(FlayerPalette.selectedFill))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    FlayerShortText(text: title, style: .sectionTitle)
                        .foregroundStyle(FlayerPalette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    if let message {
                        FlayerDialogMessage(text: message)
                    }
                }
                Spacer(minLength: 0)
            }
            // The rows share one label column, as wide as the widest label of the language in use (G1).
            FlayerForm(minimumColumn: FlayerMetrics.formLabelColumn * max(textScale, 1)) { content }
            HStack(spacing: FlayerSpace.sm) {
                Spacer()
                FlayerPillButton(title: FL("取消"), style: .secondary, isDefault: isDestructive, isCancel: !isDestructive, action: onCancel)
                FlayerPillButton(title: confirmTitle, style: isDestructive ? .destructiveConfirm : .prominent, isEnabled: canConfirm,
                                 isDefault: !isDestructive, action: onConfirm)
            }
        }
        .padding(FlayerSpace.xl)
        .background {
            if isDestructive {
                // Return answers with the visible 取消 (the safe button); Escape is this one, which is not drawn.
                Button(FL("取消"), action: onCancel).keyboardShortcut(.cancelAction).opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
            }
        }
    }
}

/// A validation warning by default; neutral status messages have no warning glyph or colour.
struct FlayerFormMessage: View {
    enum Tone { case warning, info }
    let text: String
    var tone: Tone = .warning

    var symbol: String { tone == .info ? "info.circle" : "exclamationmark.triangle.fill" }

    var body: some View {
        Label {
            Text(text)
                .foregroundStyle(tone == .info ? AnyShapeStyle(FlayerPalette.textSecondary) : AnyShapeStyle(FlayerPalette.warningText))
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol)
                .foregroundStyle(tone == .info ? AnyShapeStyle(FlayerPalette.textSecondary) : AnyShapeStyle(FlayerPalette.warning))
                .accessibilityHidden(true)
        }
        .flayerFont(.cardCaption)
    }
}

/// Text field that edits seconds as h:mm:ss(.fff) or plain seconds.
struct FlayerTimeField: View {
    let title: String
    @Binding var seconds: Double
    var allowsEmpty = false
    @StateObject private var text = FlayerLocal("")
    @StateObject private var invalid = FlayerLocal(false)

    var body: some View {
        FlayerField(placeholder: title, text: Binding(get: { text.value }, set: { newValue in
            text.value = newValue
            if let parsed = FlayerTimeField.parse(newValue) { seconds = parsed; invalid.value = false } else { invalid.value = !newValue.isEmpty }
        }), minHeight: FlayerMetrics.compactFieldHeight, monospacedDigits: true, isInvalid: invalid.value)
        .onAppear { text.value = FlayerTimeField.format(seconds) }
        .onChange(of: seconds) { if FlayerTimeField.parse(text.value) != seconds { text.value = FlayerTimeField.format(seconds) } }
        .help(FL("时:分:秒，或直接输入秒数"))
    }

    static func parse(_ raw: String) -> Double? {
        let text = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "：", with: ":").replacingOccurrences(of: ",", with: ".")  // l10n-ignore
        guard !text.isEmpty else { return nil }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map { Double($0) }
        guard parts.count <= 3, parts.allSatisfy({ $0 != nil && $0! >= 0 }) else { return nil }
        let value = parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 }
        return value.isFinite ? value : nil
    }

    static func format(_ seconds: Double) -> String {
        let total = max(seconds, 0)
        let whole = Int(total)
        let fraction = total - Double(whole)
        let base = String(format: "%d:%02d:%02d", whole / 3600, whole / 60 % 60, whole % 60)
        return fraction >= 0.0005 ? base + String(format: ".%03d", Int((fraction * 1000).rounded()) % 1000) : base
    }
}


/// Form row of a dialog: the label in the form's one label column (as wide as the widest label of the language in use, G1) and
/// the control(s) beside it.
struct FlayerDialogRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content

    var body: some View {
        FlayerFormLabelRow(label: label, style: .callout) { content }
    }
}

/// A switch row of a dialog: the label in the same style as the other rows' labels.
struct FlayerDialogToggleRow: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        FlayerFormRow(title, layout: .switchRow) {
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(FlayerPalette.accent)
        }
    }
}

/// Destination chooser row (save panel) used by capture dialogs.
struct FlayerDestinationRow: View {
    let label: String
    @Binding var url: URL
    var isFolder = false
    var allowedExtension: String? = nil

    @StateObject private var host = FlayerDialogWindowHolder()

    var body: some View {
        FlayerDialogRow(label: label) {
            // A folder path or a file name: at most two lines, cut in the middle where it does not fit (the end, the name that
            // matters, is kept), the whole path as the tooltip (D14). The row keeps the height of a field.
            FlayerPathLabel(path: isFolder ? url.path : url.lastPathComponent, maxLines: FlayerMetrics.destinationNameLines)
                .frame(minHeight: FlayerMetrics.popupHeight, alignment: .leading)
                .help(url.path)
            FlayerPillButton(title: FL("更改…"), style: .secondary, size: .compact) { choose() }
                .fixedSize()
                .background(FlayerDialogWindowReader(holder: host))
        }
    }

    private func choose() {
        if isFolder {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
            panel.directoryURL = url
            FlayerDialog.present(panel, from: host.window) { if $0 == .OK, let picked = panel.url { url = picked } }
        } else {
            let panel = NSSavePanel()
            panel.directoryURL = url.deletingLastPathComponent()
            panel.nameFieldStringValue = url.lastPathComponent
            panel.canCreateDirectories = true
            if let allowedExtension, let type = UTType(filenameExtension: allowedExtension) { panel.allowedContentTypes = [type] }
            FlayerDialog.present(panel, from: host.window) { if $0 == .OK, let picked = panel.url { url = picked } }
        }
    }
}

/// Remembers the window a dialog view sits in (the sheet window or the stand-alone panel), so that a save or open panel started
/// from the dialog can hang from it. Not observable: nothing is redrawn when it is set.
@MainActor
final class FlayerDialogWindowHolder: ObservableObject {
    weak var window: NSWindow?
}

/// A zero-size background view that reports the window its view is in.
struct FlayerDialogWindowReader: NSViewRepresentable {
    let holder: FlayerDialogWindowHolder

    final class Probe: NSView {
        weak var holder: FlayerDialogWindowHolder?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let found = window
            MainActor.assumeIsolated { holder?.window = found }
        }
    }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.holder = holder
        return probe
    }

    func updateNSView(_ view: Probe, context: Context) { view.holder = holder }
}

extension FlayerDialog {
    /// The window a save or open panel started from a dialog hangs from: the dialog's own window (the sheet, or the centred panel),
    /// whenever it is visible, key or not and the application active or not. nil without a visible dialog window.
    static func panelHost(dialogWindow: NSWindow?) -> NSWindow? {
        guard let dialogWindow, dialogWindow.isVisible else { return nil }
        return dialogWindow
    }

    /// The same decision for a window that was found by being key (kept for callers and tests that name it so).
    static func panelHost(keyWindow: NSWindow?) -> NSWindow? { panelHost(dialogWindow: keyWindow) }

    /// Shows a save or open panel as a sheet on the dialog's own window and calls `completion` with its answer. `dialogWindow` is the
    /// window of the view that started the panel; when the view could not name it, the newest dialog window on screen is used.
    /// Only without any visible dialog window does it fall back to the application-modal panel.
    static func present(_ panel: NSSavePanel, from dialogWindow: NSWindow? = nil,
                        completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        if let host = panelHost(dialogWindow: dialogWindow) ?? panelHost(dialogWindow: frontDialogWindow) {
            panel.beginSheetModal(for: host) { response in MainActor.assumeIsolated { completion(response) } }
        } else {
            completion(panel.runModal())
        }
    }
}
