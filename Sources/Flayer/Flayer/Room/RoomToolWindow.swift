import AppKit
import SwiftUI

// The small windows of the tools are of the same family as the main window: the ground is the current film out of focus, the text is
// white in both appearances, and there are no cards. `RoomToolWindow` is the frame (ground, colour of the film, hosting roots);
// `RoomToolFormStyle` turns the system form of a tool into titles, rows and hairlines.

extension RoomMetrics {
    /// The side margin of a tool window.
    static let toolInset: CGFloat = 28
    /// Above the title, below the title bar's band.
    static let toolTitleTop: CGFloat = 20
    static let toolSubtitleTop: CGFloat = 6
    static let toolSectionTop: CGFloat = 22
    static let toolSectionBottom: CGFloat = 2
    /// Between two groups of rows of which the second has no heading.
    static let toolGroupGap: CGFloat = 14
    static let toolRowHeight: CGFloat = 42
    static let toolRowPadding: CGFloat = 8
    static let toolRowGap: CGFloat = 16
    static let toolRowLineGap: CGFloat = 3
    static let toolFooterGap: CGFloat = 16
    static let toolScrollFade: CGFloat = 28
    static let toolFooterBottom: CGFloat = 24
    /// The ground of a room without a film is made for a window of this size and stretched.
    static let toolEmptyGround = CGSize(width: 1180, height: 760)
}

extension RoomPalette {
    /// Laid over the ground of a tool window under Increase Contrast.
    static let toolContrastShade = 0.92
}

/// The ground of the last film shown, or of an empty room, stretched over a window of its own size.
struct RoomToolGround: View {
    let stage: RoomStage?

    @StateObject private var held = FlayerLocal<RoomGround?>(nil)
    /// A window starts as visible: an offscreen picture is never told otherwise.
    @StateObject private var visible = FlayerLocal(true)
    /// The tool window itself is always dark, so nothing else redraws an empty room when the system changes appearance.
    @StateObject private var systemDark = FlayerLocal(RoomToolGround.isDark(NSApplication.shared.effectiveAppearance))
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerReduceTransparency) private var reduceTransparency
    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    @MainActor private static var emptyGrounds: [Bool: RoomGround] = [:]

    /// The room without a film: dark grey with a little warm light.
    @MainActor static func empty(dark: Bool) -> RoomGround? {
        if let made = emptyGrounds[dark] { return made }
        let made = RoomGroundMaker.make(picture: nil, kind: .none,
                                        geometry: RoomGeometry(size: RoomMetrics.toolEmptyGround, contentX: 0, dark: dark))
        emptyGrounds[dark] = made
        return made
    }

    private static func isDark(_ appearance: NSAppearance) -> Bool { appearance.bestMatch(from: [.aqua, .darkAqua]) != .aqua }

    var body: some View {
        let current = stage?.ground ?? stage?.lastGround
        // Read in every case: a change of it draws the ground again.
        let systemIsDark = systemDark.value
        let dark = stage?.isDark ?? systemIsDark
        // A window that cannot be seen keeps the ground it had.
        let ground = (visible.value ? current : held.value) ?? Self.empty(dark: dark)
        let ink = Color(nsColor: (ground?.ink ?? .empty(dark: dark)).color)
        ZStack {
            ink
            if let ground, !reduceTransparency {
                GeometryReader { proxy in
                    Image(decorative: ground.soft, scale: 1).resizable().interpolation(.high)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                }
                .id(ObjectIdentifier(ground.soft))
                .transition(.opacity)
            }
            if increaseContrast { ink.opacity(RoomPalette.toolContrastShade) }
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.ground, reduceMotion: reduceMotion), value: ground.map { ObjectIdentifier($0.soft) })
        .onChange(of: current.map { ObjectIdentifier($0.soft) }, initial: true) { if visible.value { held.value = current } }
        // What the window shows on its return is what it keeps the next time it is covered.
        .onChange(of: visible.value) { if visible.value { held.value = current } }
        .onReceive(NSApplication.shared.publisher(for: \.effectiveAppearance)) { next in
            let now = Self.isDark(next)
            if systemDark.value != now { systemDark.value = now }
        }
        .background(RoomWindowVisibility { seen in if visible.value != seen { visible.value = seen } })
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Tells whether the window can be seen, each time that changes.
private struct RoomWindowVisibility: NSViewRepresentable {
    let changed: (Bool) -> Void

    func makeNSView(context: Context) -> Watcher { Watcher() }
    func updateNSView(_ view: Watcher, context: Context) { view.changed = changed }

    final class Watcher: NSView {
        var changed: ((Bool) -> Void)?

        // Registered by selector: the registration ends by itself with the view, however the window goes away.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
            guard let window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(occlusionChanged),
                                                   name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }

        @objc private func occlusionChanged() {
            guard let window else { return }
            changed?(window.occlusionState.contains(.visible))
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// The content of a window of its own in the room: the ground of the current film behind it, the film's colour on switches and glass,
/// and the colour family of the room. `stage` is nil where there is no main window, which gives the empty room.
struct RoomToolWindow<Content: View>: View {
    let stage: RoomStage?
    /// False for a part of a window whose ground is drawn behind all of it (the bar of the live browser).
    var drawsGround = true
    @ViewBuilder let content: () -> Content

    @StateObject private var size = FlayerLocal(CGSize.zero)

    var body: some View {
        let ink = stage?.ink ?? .empty(dark: true)
        content()
            .environment(\.roomStage, stage)
            .environment(\.roomInk, ink)
            .environment(\.roomFrame, size.value == .zero ? nil : RoomLayout.frame(windowSize: size.value, sidebarHidden: true))
            .tint(Color(nsColor: ink.tint))
            .flayerFamilyRoot(.room)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { next in
                if size.value != next { size.value = next }
            }
            .background { if drawsGround { RoomToolGround(stage: stage).ignoresSafeArea() } }
    }
}

extension RoomToolWindow {
    /// What the window itself needs: always the dark appearance, the content under a transparent title bar, and the film's ink as the
    /// colour that shows before the first frame.
    @MainActor static func configure(_ window: NSWindow, stage: RoomStage?) {
        window.appearance = NSAppearance(named: .darkAqua)
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
        window.backgroundColor = (stage?.ink ?? .empty(dark: true)).color
    }
}

extension NSView {
    /// Keeps this view (a web page) in the system's appearance although its window is the room's dark one. The observation ends when
    /// the result is released.
    @MainActor func followSystemAppearance() -> NSKeyValueObservation {
        NSApplication.shared.observe(\.effectiveAppearance, options: [.initial]) { [weak self] app, _ in
            MainActor.assumeIsolated { self?.appearance = app.effectiveAppearance }
        }
    }
}

extension NSWindow {
    /// For the system's alerts and file panels, which follow the system's appearance and not the room's dark one. `begin` attaches this
    /// window as a sheet with `beginSheetModal`, and the source is set after it on purpose: attaching hands a sheet its parent's
    /// appearance and so undoes a source set before, while one set a turn later shows the sheet dark first.
    @MainActor func attachInSystemAppearance(_ begin: () -> Void) {
        begin()
        appearanceSource = NSApplication.shared
    }
}

// MARK: - The form of a tool

/// A system form drawn as the room draws settings: headings, one thing per row, hairlines between the rows of a group, no cards. Closer
/// together than the page of the settings (`RoomFormStyle`), for a window or a dialog of its own size.
struct RoomToolFormStyle: FormStyle {
    func makeBody(configuration: Configuration) -> some View {
        FlayerScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(sections: configuration.content) { section in
                    if !section.header.isEmpty {
                        VStack(alignment: .leading, spacing: 0) { section.header }
                            .flayerFont(.roomCaption, emphasized: true)
                            .foregroundStyle(FlayerPalette.textSecondary)
                            .padding(.top, RoomMetrics.toolSectionTop)
                            .padding(.bottom, RoomMetrics.toolSectionBottom)
                            .accessibilityAddTraits(.isHeader)
                    } else if !section.content.isEmpty {
                        Color.clear.frame(height: RoomMetrics.toolGroupGap).accessibilityHidden(true)
                    }
                    ForEach(subviews: section.content) { row in
                        row
                            .padding(.vertical, RoomMetrics.toolRowPadding)
                            .frame(maxWidth: .infinity, minHeight: RoomMetrics.toolRowHeight, alignment: .leading)
                            .overlay(alignment: .bottom) {
                                if row.id != section.content.last?.id { RoomHairline() }
                            }
                    }
                    if !section.footer.isEmpty {
                        VStack(alignment: .leading, spacing: FlayerSpace.sm) { section.footer }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, RoomMetrics.toolGroupGap)
                    }
                }
            }
            .flayerFont(.roomMeta)
            .labeledContentStyle(RoomRowContentStyle())
            .toggleStyle(RoomSwitchToggleStyle())
            .padding(.horizontal, RoomMetrics.toolInset)
            .padding(.bottom, RoomMetrics.toolScrollFade)
        }
        // What goes under the foot of the window dissolves before it gets there, so no line is ever cut through the middle.
        // Scrolled to the end, the space below the last row is what fades.
        .mask {
            VStack(spacing: 0) {
                Rectangle()
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: RoomMetrics.toolScrollFade)
            }
        }
    }
}

/// The line between two rows.
struct RoomHairline: View {
    var body: some View {
        Rectangle().fill(FlayerPalette.hairline).frame(height: FlayerMetrics.hairlineWidth)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// The progress bar of a tool window: white, like the primary button.
struct RoomRunProgressBar: View {
    let fraction: Double

    var body: some View {
        let shown = fraction.isFinite ? min(max(fraction, 0), 1) : 0
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(FlayerPalette.trackBackground)
                Capsule().fill(FlayerPalette.textPrimary).frame(width: proxy.size.width * shown)
            }
        }
        .frame(height: FlayerProgressBar.height)
        .accessibilityElement()
        .accessibilityValue(FlayerL10n.percent(shown))
    }
}

/// A row with its words at the left and its value or control at the right. Pop-ups and steppers of the form are drawn by this too:
/// borderless, their value in white.
private struct RoomRowContentStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .center, spacing: RoomMetrics.toolRowGap) {
            VStack(alignment: .leading, spacing: RoomMetrics.toolRowLineGap) { configuration.label }
            Spacer(minLength: 0)
            configuration.content
                .buttonStyle(.borderless)
                .tint(FlayerPalette.textPrimary)
        }
    }
}

/// The switch of a tool window: the native small switch in the film's colour at the right end of its row.
struct RoomSwitchToggleStyle: ToggleStyle {
    @Environment(\.roomInk) private var ink

    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .center, spacing: RoomMetrics.toolRowGap) {
            VStack(alignment: .leading, spacing: RoomMetrics.toolRowLineGap) { configuration.label }
                .flayerDisabledLabel()
                // The switch carries the same words.
                .accessibilityHidden(true)
            Spacer(minLength: 0)
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(Color(nsColor: ink.tint))
        }
    }
}
