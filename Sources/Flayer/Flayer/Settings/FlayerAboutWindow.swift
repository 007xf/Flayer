import AppKit
import SwiftUI

/// The About window's content: the mark, the large wordmark, the version, the copyright and licence line, the no-warranty
/// notice with the address of the source code, and capsules that open the acknowledgements, the open-source licences and the
/// licence text. Everything the GPL notice asks for is visible without scrolling or a click.
struct FlayerAboutView: View {
    /// The update row's model: the one the Settings pane and the application menu share.
    var updates: FlayerUpdateStatusModel = .shared

    /// The version line: "版本 0.3.0 (2)" in the bundle's own numbers (the package's constants when run unbundled).
    static func versionLine(info: [String: Any]? = Bundle.main.infoDictionary) -> String {
        let version = info?["CFBundleShortVersionString"] as? String ?? AppInfo.version
        let build = info?["CFBundleVersion"] as? String ?? AppInfo.build
        return FL("版本") + " " + version + " (" + build + ")"
    }

    /// The texts a user must be able to read here (a test checks them): copyright with the licence name, no warranty, the source address.
    static func requiredTexts() -> [String] {
        [AppInfo.copyright, String(FlayerAboutPanel.noticeText().characters)]
    }

    /// The copyright sentence and the licence sentence of `AppInfo.copyright`, one line each, the words unchanged.
    static func copyrightLines(_ text: String = AppInfo.copyright) -> [String] {
        guard let split = text.range(of: ". ") else { return [text] }
        return [String(text[..<split.lowerBound]) + ".", String(text[split.upperBound...])]
    }

    /// The three capsules, as `FlayerPillButton`s in a row, or as capsules of one width in a column (the widest one's).
    @ViewBuilder private func capsules(equalWidth: Bool) -> some View {
        if equalWidth {
            FlayerWrappingPillButton(title: FL("致谢"), style: .secondary, fillsWidth: true) { FlayerLegalDocuments.open(.acknowledgements) }
            FlayerWrappingPillButton(title: FL("开源许可"), style: .secondary, fillsWidth: true) { FlayerLegalDocuments.open(.thirdPartyNotices) }
            FlayerWrappingPillButton(title: FL("许可证"), style: .secondary, fillsWidth: true) { FlayerLegalDocuments.openLicense() }
        } else {
            FlayerPillButton(title: FL("致谢"), style: .secondary) { FlayerLegalDocuments.open(.acknowledgements) }
            FlayerPillButton(title: FL("开源许可"), style: .secondary) { FlayerLegalDocuments.open(.thirdPartyNotices) }
            FlayerPillButton(title: FL("许可证"), style: .secondary) { FlayerLegalDocuments.openLicense() }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            FlayerBrandImage(size: FlayerMetrics.aboutMark)
            FlayerWordmark(cut: .large, capHeight: FlayerWordmark.capHeight(typeSize: FlayerMetrics.aboutWordmarkType, cut: .large))
                .padding(.top, FlayerSpace.md)
            Text(Self.versionLine())
                .flayerFont(.cardCaption)
                .foregroundStyle(FlayerPalette.textSecondary)
                .padding(.top, FlayerSpace.sm)
            VStack(spacing: FlayerSpace.xs) {
                ForEach(Array(Self.copyrightLines().enumerated()), id: \.offset) { Text($0.element) }
                ForEach(Array(FlayerAboutPanel.noticeLines().enumerated()), id: \.offset) { Text($0.element) }
            }
            .foregroundStyle(FlayerPalette.textSecondary)
            .tint(FlayerPalette.linkTint)
            .flayerFont(.cardCaption)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: FlayerMetrics.aboutTextMaxWidth)
            .padding(.top, FlayerSpace.xl)
            // The three capsules sit in one row when they fit in the window's width, otherwise one under the other, all as wide as
            // the widest (P4): the window grows in height, never in width.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: FlayerSpace.sm) { capsules(equalWidth: false) }
                    .fixedSize(horizontal: true, vertical: false)
                VStack(spacing: FlayerSpace.sm) { capsules(equalWidth: true) }
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.top, FlayerSpace.xl)
            FlayerUpdateAboutRow(model: updates)
                .padding(.top, FlayerSpace.lg)
        }
        .padding(.top, FlayerMetrics.aboutTop)
        .padding(.bottom, FlayerMetrics.aboutBottom)
        .padding(.horizontal, FlayerSpace.xl)
        .frame(width: FlayerMetrics.aboutWidth)
        .flayerFamilyRoot(.room)
    }
}

/// The small window that replaces the standard About panel. One window; a second request brings it forward.
@MainActor
final class FlayerAboutWindowController: NSWindowController {
    private static var shared: FlayerAboutWindowController?

    static func show() {
        let controller = shared ?? FlayerAboutWindowController()
        shared = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: FlayerMetrics.aboutWidth, height: FlayerMetrics.aboutWidth),
                              styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = FL("关于 Flayer")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        // The About window is opened from places without a session: it takes the ground of the main window there is.
        let stage = NSApp.windows.lazy.compactMap { $0.windowController as? FlayerWindowController }.first?.session.ui.stage
        RoomToolWindow<FlayerAboutView>.configure(window, stage: stage)
        let host = NSHostingView(rootView: RoomToolWindow(stage: stage) { FlayerAboutView() }.flayerTextScaleRoot().flayerHostedRoot())
        window.contentView = host
        window.setContentSize(host.fittingSize)
        window.center()
        super.init(window: window)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
