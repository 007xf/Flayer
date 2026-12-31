import AppKit
import WebKit

/// Ownership is tested at event delivery time: a separate window (including a candidate panel)
/// never borrows the player key map just because the player's key-window notification is stale.
@MainActor
enum FlayerInputOwnership {
    static func hasMarkedText(in window: NSWindow?) -> Bool {
        (window?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
    }

    private static weak var markedKey: NSEvent?

    /// Remember the identity, not the characters, of this one event. Committing a candidate can
    /// clear markedRange before SwiftUI subsequently evaluates another action for the *same* Return.
    static func observe(_ event: NSEvent, keyWindow: NSWindow?) {
        guard event.type == .keyDown else { return }
        markedKey = hasMarkedText(in: event.window) || hasMarkedText(in: keyWindow) ? event : nil
    }

    /// Whether `window` is `host`, one of its sheets or one of its child windows (a popover, an input-method candidate panel).
    static func belongs(_ window: NSWindow?, to host: NSWindow) -> Bool {
        guard let window else { return false }
        return window === host || window.sheetParent === host || window.parent === host
    }

    /// Whether the passive monitor of the hosted root in `host` latches the composition state for this key press: when the event or
    /// the key window is the host itself, one of its sheets or one of its child windows. The monitor never consumes anything; it
    /// only calls `observe`, so a field in any window (and its sheet) can ask `composingForCurrentEvent` without a process-wide monitor.
    static func shouldObserve(_ event: NSEvent, keyWindow: NSWindow?, forHost host: NSWindow) -> Bool {
        event.type == .keyDown && (belongs(event.window, to: host) || belongs(keyWindow, to: host))
    }

    static func isComposing(event: NSEvent?, keyWindow: NSWindow?) -> Bool {
        if let event, event === markedKey { return true }
        return hasMarkedText(in: event?.window) || hasMarkedText(in: keyWindow)
    }

    static var composingForCurrentEvent: Bool {
        guard let event = NSApp?.currentEvent, event.type == .keyDown else { return false }
        return isComposing(event: event, keyWindow: NSApp?.keyWindow)
    }

    /// An Escape that arrives as a key equivalent comes before the input method sees it. While something is being composed it takes back
    /// the composition and nothing else: true then, and true when this same key press has already ended one.
    static func cancelComposition(in window: NSWindow?) -> Bool {
        guard let editor = window?.firstResponder as? NSTextView, editor.hasMarkedText() else { return composingForCurrentEvent }
        editor.inputContext?.discardMarkedText()
        editor.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.unmarkText()
        return true
    }

    static func isEditing(in window: NSWindow) -> Bool {
        let responder = window.firstResponder
        if responder is NSTextView || responder is NSTextField || hasMarkedText(in: window) { return true }
        // The editor for an HTML form may be the web view or a private child, not an NSTextView.
        var view = responder as? NSView
        while let current = view {
            if current is WKWebView { return true }
            view = current.superview
        }
        return false
    }

    static func playerMayHandle(_ event: NSEvent, keyWindow: NSWindow?) -> Bool {
        guard let window = event.window, window === keyWindow,
              window.sheetParent == nil, window.attachedSheet == nil,
              window is PlayerWindow || window is FlayerWindow || window.windowController is MiniPlayerWindowController,
              !isEditing(in: window) else { return false }
        if let owner = window.windowController as? FlayerWindowController {
            return FlayerKeyRouting.route(keyCode: event.keyCode, flags: event.modifierFlags, owner.keyContext(in: window)) == .player
        }
        return true
    }
}
