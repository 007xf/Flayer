import AppKit
import SwiftUI

/// What every SwiftUI root hosted in a window of its own needs, installed in one place.
///
/// - a keyboard-focus tracker in the environment (the window's own when the caller passes it, otherwise a new one);
/// - a monitor that tells the tracker whether the user is moving focus with the keyboard, so that focus rings
///   appear for Tab / Shift-Tab / arrow navigation only and never when a window opens or a control is clicked.
///
/// Controls draw the one custom ring themselves (their styles switch the system effect off), so the roots do not.
/// Every `NSHostingView` / `NSHostingController` root must go through `flayerHostedRoot()`; a source test checks it.
extension View {
    func flayerHostedRoot(focus: FlayerKeyboardFocus? = nil) -> some View {
        modifier(FlayerHostedRoot(window: focus))
    }
}

private struct FlayerHostedRoot: ViewModifier {
    let window: FlayerKeyboardFocus?
    @StateObject private var own = FlayerLocal(FlayerKeyboardFocus())

    func body(content: Content) -> some View {
        let tracker = window ?? own.value
        content
            .environment(\.flayerKeyboardFocus, tracker)
            .background(FlayerKeyboardNavigationMonitor(tracker: tracker).frame(width: 0, height: 0))
    }
}

/// Which events switch keyboard navigation on and off.
enum FlayerKeyboardNavigation {
    static let arrows: Set<UInt16> = [123, 124, 125, 126]

    /// nil: the event does not change it.
    static func effect(of type: NSEvent.EventType, keyCode: UInt16, textEditing: Bool) -> Bool? {
        switch type {
        case .keyDown:
            if keyCode == FlayerKeyRouting.tab { return true }
            // Arrows inside a text field move the caret, not focus.
            if arrows.contains(keyCode) && !textEditing { return true }
            return nil
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: return false
        default: return nil
        }
    }
}

private struct FlayerKeyboardNavigationMonitor: NSViewRepresentable {
    let tracker: FlayerKeyboardFocus

    func makeNSView(context: Context) -> MonitorView { MonitorView(tracker: tracker) }
    func updateNSView(_ view: MonitorView, context: Context) { view.tracker = tracker }

    final class MonitorView: NSView {
        var tracker: FlayerKeyboardFocus
        private var monitor: Any?

        init(tracker: FlayerKeyboardFocus) {
            self.tracker = tracker
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil else { return }
            // A window starts without keyboard navigation, whatever the previous one did.
            tracker.setKeyboardNavigating(false)
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                guard let self, let window = self.window else { return event }
                // The one place that latches input-method composition for every hosted window, its sheets and its popovers.
                let keyWindow = NSApp?.keyWindow
                if FlayerInputOwnership.shouldObserve(event, keyWindow: keyWindow, forHost: window) {
                    FlayerInputOwnership.observe(event, keyWindow: keyWindow)
                }
                guard event.window === window else { return event }
                let editing = FlayerInputOwnership.isEditing(in: window)
                if let value = FlayerKeyboardNavigation.effect(of: event.type, keyCode: event.type == .keyDown ? event.keyCode : 0, textEditing: editing) {
                    self.tracker.setKeyboardNavigating(value)
                }
                return event
            }
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }
}
