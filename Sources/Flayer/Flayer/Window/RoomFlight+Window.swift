import AppKit

/// What the main window has to do with a way that is being played (`RoomFlight`): which of its views fade, and who may interrupt it.
extension FlayerWindowController {
    var roomHosts: RoomHosts {
        let ui = session.ui, layers = (window?.contentView as? FlayerCanvasView)?.layers
        return RoomHosts(pages: layers?.pages, player: layers?.film.last,
                         playerIsAlone: ui.osd == nil && ui.holdIndicator == nil && ui.actionNotice == nil && ui.overlay == .none && !ui.dropTargeted,
                         hasOverlay: ui.overlay != .none,
                         showsButtons: session.controlsShown && !ui.controlsHeld && !ui.isDesktopMode && !ui.isMiniMode)
    }

    /// Only the engine's layer is drawn by a thread of this program; the system's player draws in another one. That thread ends each of its
    /// pictures with `CATransaction.flush()`, which sends off whatever the main thread has changed in the layers so far, half done or not:
    /// the film would jump for one picture while the window gets another frame. Core Animation's own lock is no way out: held over the commit
    /// it can lock up for good, and let go before it, it does not help.
    func whileFilmRests(_ work: @escaping @MainActor (_ done: @escaping () -> Void) -> Void) {
        guard let film = session.controller.videoView.subviews.lazy.compactMap({ $0 as? MPVVideoView }).first else { return work({}) }
        film.whileDrawingRests(work)
    }

    /// The camera goes to the end of its way, so that whoever takes the window finds it as it will be.
    func settleWindow() {
        (window as? FlayerWindow)?.putBack()
        guard let flight = camera?.flight, flight.isShaped, !flight.isChanging else { return }
        camera?.finish()
    }

    @objc func windowWillMove(_ notification: Notification) { settleWindow() }
    @objc func windowWillStartLiveResize(_ notification: Notification) { settleWindow() }
    @objc func windowWillMiniaturize(_ notification: Notification) { settleWindow() }
}

/// On the way the window server shows the window's content somewhere else than where its views are. What is seen under the pointer is what
/// a press is for.
extension RoomCamera {
    /// A page or a control gets the press at its own place, and the way goes on: a film can be started on the way back, and the camera
    /// turns round for it. Whatever is in one of the two hosts counts as that: SwiftUI's views say of themselves that the window can be
    /// dragged by them, a button like an empty place. So on the way the window is not dragged by its pages (`RoomFlight.shape`). A window
    /// button and what lies outside the hosts are about the window, which is made an ordinary one first.
    func route(_ event: NSEvent, in window: NSWindow) -> FlayerWindow.Press {
        guard let offset = shownOffset else { return .send(event) }
        let seen = event.locationInWindow, place = NSPoint(x: seen.x - offset.width, y: seen.y - offset.height)
        guard event.type == .leftMouseDown else { return .send(event.moved(to: place)) }
        let hosts = hosts
        func hit(_ point: NSPoint) -> (view: NSView?, isContent: Bool, isButton: Bool) {
            guard let view = window.contentView?.superview?.hitTest(point), let content = window.contentView else { return (nil, false, false) }
            return (view, [hosts.pages, hosts.player].contains { $0.map(view.isDescendant) ?? false }, !view.isDescendant(of: content) && view is NSControl)
        }
        let wanted = hit(place)
        if wanted.isContent {
            // The pages are not even hit before they are half lit (`FlayerChromeHostingView.isUnlit`).
            let isDark = !hosts.hasOverlay && (flight.playerLight(at: clock()) ?? 1) <= 0.5
            return isDark && hosts.player.map { wanted.view?.isDescendant(of: $0) == true } == true ? .nothing : .send(event.moved(to: place))
        }
        let onScreen = window.convertPoint(toScreen: seen), corner = NSPoint(x: window.frame.minX + offset.width, y: window.frame.maxY + offset.height)
        finish()
        // The button follows the pointer until it is let go: it has to be under it, so the window's corner stays where it is seen.
        let home = window.frame
        if wanted.isButton { standAside(true); window.setFrameTopLeftPoint(corner) }
        window.layoutIfNeeded()
        let next = event.moved(to: window.convertPoint(fromScreen: onScreen)), now = hit(next.locationInWindow)
        // Something else may have come under the pointer. The press was not for that.
        guard wanted.isButton else { return now.view != nil && !now.isContent && !now.isButton ? .send(next) : .drag(next) }
        let aside = window.frame
        return .button(next) { [weak self, weak window] in
            // Unless something else has given it a frame meanwhile.
            if let window, window.frame == aside { window.setFrame(home, display: true) }
            self?.standAside(false)
        }
    }
}

extension NSEvent {
    /// The same press at another place of its window.
    func moved(to place: NSPoint) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: place, modifierFlags: modifierFlags, timestamp: timestamp, windowNumber: windowNumber, context: nil,
                           eventNumber: eventNumber, clickCount: clickCount, pressure: pressure) ?? self
    }
}
