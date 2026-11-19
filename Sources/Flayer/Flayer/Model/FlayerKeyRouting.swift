import AppKit
import Observation
import SwiftUI

/// Where a key press in the player window goes. The window's key monitor runs before the
/// responder chain, so it has to step aside for text editing and for controls that hold
/// keyboard focus (系统设置 › 键盘 › 键盘导航).
enum FlayerKeyRoute: Equatable {
    /// Leave the event to AppKit and SwiftUI: field editor, focused control, Tab navigation.
    case passThrough
    /// Escape dismisses the open overlay.
    case closeOverlay
    /// Escape takes keyboard focus off a control and gives the keys back to the player.
    case resignControlFocus
    /// Player shortcuts: custom bindings first, then the built-in keys.
    case player
}

struct FlayerKeyContext: Equatable {
    var overlayActive = false
    var textEditing = false
    /// An input method is composing text; Escape cancels the composition, not the overlay.
    var markedText = false
    var controlFocused = false
    var fullKeyboardAccess = false
}

enum FlayerKeyRouting {
    static let escape: UInt16 = 53
    static let tab: UInt16 = 48
    /// Space, Return, keypad Enter and the arrows operate a focused control.
    static let controlKeys: Set<UInt16> = [49, 36, 76, 123, 124, 125, 126]

    /// The modifiers that make a key a chord. Arrows carry .numericPad and .function and Caps Lock
    /// is a lock state, so none of them stop a key from counting as bare.
    static func chordModifiers(_ flags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        flags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function, .capsLock])
    }

    static func route(keyCode: UInt16, flags: NSEvent.ModifierFlags, _ context: FlayerKeyContext) -> FlayerKeyRoute {
        if keyCode == escape {
            if context.overlayActive && !context.markedText { return .closeOverlay }
            if context.textEditing { return .passThrough }
            if context.controlFocused { return .resignControlFocus }
            return .player
        }
        if context.textEditing || context.overlayActive { return .passThrough }
        let modifiers = chordModifiers(flags)
        let bare = modifiers.isEmpty || modifiers == .shift
        // Ahead of custom bindings, so keyboard-navigation users keep Tab even with the classic layout.
        if bare, keyCode == tab, context.controlFocused || context.fullKeyboardAccess { return .passThrough }
        if bare, context.controlFocused, controlKeys.contains(keyCode) { return .passThrough }
        return .player
    }
}

/// Controls that currently hold keyboard focus in one window. Focus rings report here so the
/// key monitor and chrome auto-hide can tell that a control, not the player, owns the keys.
/// A scoped tracker (a control group that reacts to focus inside it) forwards to its parent.
///
/// The tracker also knows whether the user is moving focus with the keyboard. A ring is drawn only
/// then: a window that opens with a control focused, or a click that focuses one, shows no ring.
@Observable
final class FlayerKeyboardFocus {
    @ObservationIgnored private(set) var owners = Set<UUID>()
    @ObservationIgnored weak var parent: FlayerKeyboardFocus?
    @ObservationIgnored var onChange: ((Bool) -> Void)?
    private var navigatingOwn = false
    /// Snapshots only: the ring that claimed this position (in the order rings appear) is drawn as if focused.
    private var simulatedRank: Int?
    @ObservationIgnored private var claimedRanks = 0

    var isActive: Bool { !owners.isEmpty }

    /// True from the first Tab, Shift-Tab or arrow key until the next pointer click in the window.
    var isKeyboardNavigating: Bool { parent?.isKeyboardNavigating ?? navigatingOwn }

    var simulatedFocusRank: Int? { parent?.simulatedFocusRank ?? simulatedRank }

    func setKeyboardNavigating(_ value: Bool) {
        if navigatingOwn != value { navigatingOwn = value }
    }

    func simulateFocus(rank: Int?) {
        if simulatedRank != rank { simulatedRank = rank }
    }

    /// Each ring takes the next position when it appears; only snapshots look at it.
    func claimRank() -> Int {
        if let parent { return parent.claimRank() }
        defer { claimedRanks += 1 }
        return claimedRanks
    }

    func set(_ id: UUID, focused: Bool) {
        let wasActive = isActive
        if focused { owners.insert(id) } else { owners.remove(id) }
        parent?.set(id, focused: focused)
        if wasActive != isActive { onChange?(isActive) }
    }

    func clear() {
        let wasActive = isActive
        owners.removeAll()
        if wasActive { onChange?(false) }
    }
}

private struct FlayerKeyboardFocusKey: EnvironmentKey {
    static let defaultValue: FlayerKeyboardFocus? = nil
}

extension EnvironmentValues {
    var flayerKeyboardFocus: FlayerKeyboardFocus? {
        get { self[FlayerKeyboardFocusKey.self] }
        set { self[FlayerKeyboardFocusKey.self] = newValue }
    }
}

extension FlayerKeyChord {
    /// Bare (or Shift-only) Tab, Space, Return and arrows: with 键盘导航 on, a focused control
    /// takes these before any binding, so binding them only works while nothing has focus.
    var overlapsKeyboardNavigation: Bool {
        !command && !option && !control
            && ["tab", "space", "return", "keypadenter", "left", "right", "up", "down"].contains(key)
    }
}
