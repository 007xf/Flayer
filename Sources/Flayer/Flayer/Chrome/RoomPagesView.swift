import SwiftUI
import UniformTypeIdentifiers

/// The pages of the main window with what they need from it: the ground they name their film to, its colour, their layout. The window
/// gives them a host of their own, which has their size, their transparency, and whether they take the pointer. So this body reads neither
/// the camera nor whether something plays: one evaluation of it is an evaluation of the whole page, in the first frames of the way in.
/// A view under test and an offscreen picture have the pages inside `PlayerChromeView`, where there is no such host.
struct RoomPagesView: View {
    let session: FlayerSession
    var isHosted = false
    @Environment(\.flayerTextScale) private var textScale
    @StateObject private var measured = RoomMeasured()

    private var ui: FlayerUIState { session.ui }

    /// The size kept for the pages while the camera is away; in a host of their own the host keeps it.
    private var frozenSize: CGSize? { isHosted ? nil : ui.roomFrozenSize }

    /// The layout of the pages: of the window as it was before the camera left, not of the one that is changing.
    private var roomFrame: RoomLayout.Frame? {
        let size = frozenSize ?? measured.size
        guard size.width > 0, size.height > 0 else { return nil }
        return RoomLayout.frame(windowSize: size, sidebarWidth: HomeSidebar.width(textScale: textScale), sidebarHidden: ui.navigation.sidebarHidden)
    }

    /// Tells the ground how large the room is. Not while the window has the film's size, or is on its way.
    private func measure(resized: Bool = false) {
        // On the way back the host gets the size of the room at once, which may be another than the one it was left with.
        let isBack = resized && isHosted && ui.roomMove == .leaving
        guard isBack || ui.roomMove == nil && !session.hasMedia else { return }
        if measured.size != measured.latest { measured.size = measured.latest }
        guard !isBack, let frame = roomFrame else { return }
        ui.stage.setGeometry(RoomGeometry(size: frame.size, contentX: frame.contentX))
    }

    var body: some View {
        let _ = ui.pagesObserver?("pages")
        // An open overlay keeps keyboard focus and VoiceOver to itself.
        let covered = ui.overlay != .none
        ZStack {
            if ui.pagesMounted || !isHosted {
                HomeView(session: session, isHosted: isHosted)
                    .transition(.identity)
            }
        }
        .environment(\.roomStage, ui.stage)
        .environment(\.roomInk, ui.stage.ink)
        .environment(\.roomFrame, roomFrame)
        .environment(\.roomCover, ui.roomCover)
        .flayerFamilyRoot(.room)
        .tint(Color(nsColor: ui.stage.ink.tint))
        .frame(width: frozenSize?.width, height: frozenSize?.height)
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        .modifier(RoomPagesLight(lights: isHosted ? nil : ui.roomLights))
        // Not `disabled` on the way in: the pages would turn grey under the click that started the film.
        .allowsHitTesting(isHosted || ui.roomMove != .entering)
        .disabled(covered).accessibilityHidden(covered || !isHosted && ui.roomMove == .entering)
        .modifier(RoomDropTarget(session: session, isOn: isHosted))
        .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
            measured.latest = size
            measure(resized: true)
        }
        .background(RoomMeasurer(session: session, frame: roomFrame, measure: { measure() }))
        .focusEffectDisabled()
    }
}

/// What lies over the page or the film, with what it needs from the window: the ground, its colour, the layout of the window as it is
/// now. A view of its own, so that a window that changes its size does not evaluate the player's controls for it.
struct RoomOverlaysView: View {
    let session: FlayerSession
    @Environment(\.flayerTextScale) private var textScale
    @StateObject private var size = FlayerLocal(CGSize.zero)

    private var ui: FlayerUIState { session.ui }

    private var roomFrame: RoomLayout.Frame? {
        guard size.value.width > 0, size.value.height > 0 else { return nil }
        return RoomLayout.frame(windowSize: size.value, sidebarWidth: HomeSidebar.width(textScale: textScale), sidebarHidden: ui.navigation.sidebarHidden)
    }

    var body: some View {
        ZStack {
            Color.clear.allowsHitTesting(false).accessibilityHidden(true)
                .onGeometryChange(for: CGSize.self, of: { $0.size }) { size.value = $0 }
            OverlayHostView(session: session)
        }
        .environment(\.roomStage, ui.stage)
        .environment(\.roomInk, ui.stage.ink)
        .environment(\.roomFrame, roomFrame)
        .environment(\.roomCover, ui.roomCover)
    }
}

/// In a host of its own the pages are faded by the host.
private struct RoomPagesLight: ViewModifier {
    let lights: RoomLights?

    @ViewBuilder func body(content: Content) -> some View {
        if let lights { content.modifier(RoomLit(lights: lights, side: .pages)) } else { content }
    }
}

/// The size of the window. Only `size` makes the pages evaluate again, and it is written only while the window rests in the room.
@MainActor
private final class RoomMeasured: ObservableObject {
    @Published var size = CGSize.zero
    var latest = CGSize.zero
}

/// Has the ground measured again when the layout changes and when the window comes to rest. It draws nothing and is a view of its own, so
/// that the pages are not evaluated for it.
private struct RoomMeasurer: View {
    let session: FlayerSession
    let frame: RoomLayout.Frame?
    let measure: () -> Void

    var body: some View {
        Color.clear.accessibilityHidden(true).allowsHitTesting(false)
            .onChange(of: RoomMeasure(frame: frame, moving: session.ui.roomMove != nil, media: session.hasMedia), initial: true) { measure() }
    }
}

/// Everything that decides whether the ground is measured again.
private struct RoomMeasure: Equatable {
    var frame: RoomLayout.Frame?
    var moving: Bool
    var media: Bool
}

/// The error of an open that failed, above a page's content. A view of its own, so that the steps of an open that goes well do not evaluate
/// the page again. It needs no fade: the whole page comes up with the camera when an open has failed.
struct RoomOpenFailure: View {
    let session: FlayerSession

    var body: some View {
        if let failure = session.openFailure { ErrorCard(error: failure, session: session).frame(maxWidth: RoomMetrics.lineWidth, alignment: .leading) }
    }
}

/// Whether the page says what a drop does: something is dragged over the window and nothing plays (over a film the player says it). Read only
/// by the two small views below, so that neither a film that starts nor a drag evaluates the page.
@MainActor
private func showsDropHint(_ session: FlayerSession, _ snapshot: FlayerSnapshotContext?) -> Bool {
    session.ui.dropTargeted && !session.filmIsHere || snapshot?.dropTargeted == true
}

/// The one line over the page while something is dragged over the window.
struct RoomDropHint: View {
    let session: FlayerSession
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerSnapshot) private var snapshot

    var body: some View {
        let shows = showsDropHint(session, snapshot)
        ZStack { if shows { HomeView.dropOverlay(reduceMotion: reduceMotion) } }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: shows)
    }
}

/// Only the ground is left under that line.
struct RoomDropFade: ViewModifier {
    let session: FlayerSession
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerSnapshot) private var snapshot

    func body(content: Content) -> some View {
        let shows = showsDropHint(session, snapshot)
        content.opacity(shows ? 0 : 1)
            .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: shows)
    }
}

/// Files, addresses and text dropped anywhere on the window.
struct RoomDropTarget: ViewModifier {
    let session: FlayerSession
    var isOn = true

    @ViewBuilder func body(content: Content) -> some View {
        if isOn {
            let targeted = Binding(get: { session.ui.dropTargeted }, set: { session.ui.dropTargeted = $0 })
            content.onDrop(of: [.fileURL, .url, .plainText], isTargeted: targeted) { handleDrop($0) }
        } else {
            content
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        var handled = false
        let files = DroppedFileBatch()
        for (index, provider) in providers.enumerated() {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                handled = true
                files.expect()
                _ = provider.loadObject(ofClass: URL.self) { url, _ in files.add(url, at: index) }
            } else if provider.canLoadObject(ofClass: String.self) {
                handled = true
                _ = provider.loadObject(ofClass: String.self) { text, _ in
                    guard let text else { return }
                    Task { @MainActor in session.openText(text) }
                }
            }
        }
        // One request for the whole drop, so subtitles are attached rather than queued or opened alone.
        files.whenComplete { urls in if !urls.isEmpty { session.openFiles(urls) } }
        return handled
    }
}
