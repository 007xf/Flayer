import AppKit
import SwiftUI

/// The second click of a double-click on a poster among the related works. The first one made the film the page's, so the page went back
/// to its head and other things lie where the poster was: the click must play the film and must not reach them. The same rule as on the
/// wall (`HomeNavigation.openTitleByClick`), for a page that stays.
@MainActor
final class TitleDetailSecondClick: ObservableObject {
    var play: () -> Void = {}
    private var first: (at: NSPoint, window: Int)?
    private var played = false
    /// The press was taken, so its release is too.
    private var takesRelease = false

    /// How far the hand may have moved between the two clicks.
    static let reach: CGFloat = 8

    /// `event`: the one that chose the film. Only a single mouse click can be the first half of a double-click.
    func arm(by event: NSEvent?) {
        played = false
        guard let event, HomePosterClickResolver.clickCount(of: event) == 1 else { return first = nil }
        first = (event.locationInWindow, event.windowNumber)
    }

    /// Whether this press goes on from the click that chose the film: the system, which knows how fast a double-click has to be, counts it
    /// as a second (or third) one, no other click began since, and it is at the same place.
    private func goesOn(_ event: NSEvent) -> Bool {
        guard event.clickCount >= 2 else {
            first = nil
            return false
        }
        guard let first, event.windowNumber == first.window else { return false }
        return hypot(event.locationInWindow.x - first.at.x, event.locationInWindow.y - first.at.y) <= Self.reach
    }

    /// True when the event was the double-click's and the page must not see it. A third click is taken like the second, and does not start
    /// the film again.
    func takes(_ event: NSEvent) -> Bool {
        if event.type == .leftMouseUp {
            defer { takesRelease = false }
            return takesRelease
        }
        takesRelease = goesOn(event)
        guard takesRelease else { return false }
        if !played {
            played = true
            play()
        }
        return true
    }
}

/// Watches the presses of the window the page is in, before the window gives them out: AppKit hands a second click to the view that had
/// the first one without asking again what lies there, so a view over the page would not be found.
struct TitleDetailSecondClickCatcher: NSViewRepresentable {
    let click: TitleDetailSecondClick

    final class Catcher: NSView {
        weak var click: TitleDetailSecondClick?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
                let taken = MainActor.assumeIsolated { self?.window?.windowNumber == event.windowNumber && self?.click?.takes(event) == true }
                return taken ? nil : event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }

    func makeNSView(context: Context) -> Catcher {
        let view = Catcher(frame: .zero)
        view.click = click
        return view
    }

    func updateNSView(_ view: Catcher, context: Context) { view.click = click }

    static func dismantleNSView(_ view: Catcher, coordinator: ()) { view.stop() }
}
