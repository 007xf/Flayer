import AppKit
import SwiftUI

// The two places of the settings in the main window. The page itself is `FlayerSettingsRoot`; how it is opened and left is in
// `FlayerSettingsPresentation`.

/// The settings as a page of the main window, under its top row.
struct FlayerSettingsPageView: View {
    let session: FlayerSession
    let layout: HomeLayout.Frame
    let selectPage: (HomePage) -> Void

    var body: some View {
        let state = FlayerSettingsWindowController.state(for: session)
        let field = AnyView(FlayerSettingsSearchField(state: state))
        FlayerSettingsRoot(state: state)
            .roomBar(RoomBarItems(page: .settings, field: field)) {
                HomeTopRow(compact: layout.compactTopRow, scrolled: false, page: .settings, selectPage: selectPage,
                           openSearch: { session.ui.overlay = .mediaSearch }, openPalette: { session.ui.overlay = .palette },
                           openAction: { $0.run(session: session) }, field: field)
            }
    }
}

/// A page of the home column that was left is there until it has faded out, and things still happen on it: it is evaluated again, a wheel goes on
/// gliding, a picture arrives. From the moment another page is shown it has no say in what the ground shows. Opened again before it has gone it
/// comes back as it was, and tells the ground anew.
struct PageOfRoute: ViewModifier {
    /// The route the page is made for.
    let route: HomeRoute
    let ui: FlayerUIState
    @Environment(\.roomStage) private var stage

    func body(content: Content) -> some View {
        content.environment(\.roomStage, ui.navigation.routeBehindSettings == route ? stage : nil)
    }
}

/// The page the settings were opened from. It stays built, so that nothing on it is lost (a chosen season, search results, a sign-in in
/// progress), but it is not there for anyone: not seen, not clicked, without the keyboard and VoiceOver, standing still, and without a say in
/// what the ground shows. Only values change here; a branch would build the page again.
struct PageBehindSettings: ViewModifier {
    let isBehind: Bool
    @Environment(\.roomStage) private var stage
    @Environment(\.flayerAccessibility) private var accessibility
    @Environment(\.flayerLayoutProbe) private var probe
    @Environment(\.flayerReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        var still = accessibility
        if isBehind { still.reduceMotion = true }
        return content
            .environment(\.roomStage, isBehind ? nil : stage)
            .environment(\.flayerAccessibility, still)
            .environment(\.flayerLayoutProbe, isBehind && probe != nil ? { _, _ in } : probe)
            .opacity(isBehind ? 0 : 1)
            // It sinks before the settings come, and comes back once they have sunk.
            .animation(FlayerMotion.adaptive(isBehind ? FlayerMotion.pageOut : FlayerMotion.page, reduceMotion: reduceMotion), value: isBehind)
            .allowsHitTesting(!isBehind)
            .disabled(isBehind)
            .accessibilityHidden(isBehind)
    }
}

/// The same page over a film: the picture goes out of focus and darker and plays on.
struct FlayerSettingsOverlay: View {
    let session: FlayerSession

    /// The film may end under this layer, which stays as it is; then the way back leads to the page.
    static func backTitle(_ session: FlayerSession) -> String {
        session.filmIsHere || session.ui.roomMove == .entering ? FL("返回播放") : FL("返回")
    }

    var body: some View {
        let state = FlayerSettingsWindowController.state(for: session)
        let ink = session.ui.stage.ink
        let back = Self.backTitle(session)
        GeometryReader { proxy in
            let frame = RoomLayout.frame(windowSize: proxy.size, sidebarHidden: true)
            ZStack(alignment: .top) {
                FlayerSettingsBackdrop()
                FlayerSettingsRoot(state: state)
                RoomTopBar(lead: session.ui.isFullscreen ? frame.lead : max(frame.lead, FlayerMetrics.trafficLightClearance), margin: frame.margin) {
                    FlayerIconButton(symbol: "chevron.left", label: back, size: RoomMetrics.topButton, monochrome: true) { session.leaveSettings() }
                        .help(back)
                        .flayerLayoutProbe("settings.back")
                } search: {
                    FlayerSettingsSearchField(state: state)
                } trailing: {
                    EmptyView()
                }
            }
            .environment(\.roomFrame, frame)
        }
        .environment(\.roomInk, ink)
        // The room behind the film keeps its ground as it is.
        .environment(\.roomStage, nil)
        .flayerFamilyRoot(.room)
        .tint(Color(nsColor: ink.tint))
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { session.leaveSettings() }
        .onChange(of: session.hasMedia) { _, playing in if !playing { session.settingsLostTheFilm() } }
    }
}

/// The film out of focus: a material over the window's own content, and enough black for small white text on a bright picture.
private struct FlayerSettingsBackdrop: View {
    @Environment(\.roomInk) private var ink
    @Environment(\.flayerReduceTransparency) private var reduceTransparency
    @Environment(\.flayerIncreaseContrast) private var increaseContrast
    @Environment(\.flayerSnapshot) private var snapshot

    var body: some View {
        Group {
            if reduceTransparency {
                Rectangle().fill(Color(nsColor: ink.color))
            } else if snapshot?.standInGlass == true {
                Rectangle().fill(FlayerSnapshotContext.standIn(.chrome, family: .room).base)
            } else {
                Rectangle().fill(.ultraThinMaterial)
            }
        }
        .overlay(RoomPalette.overlayDim(increasedContrast: increaseContrast))
        .contentShape(Rectangle())
        // Swallows the clicks beside the rows: the film under them must not pause.
        .onTapGesture {}
        .accessibilityHidden(true)
    }
}
