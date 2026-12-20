import AppKit
import Foundation

/// The hold variants of ← and →: past a short delay they play at 2× (→) or rewind (←) while the key is down, and the
/// document lists them next to the taps. They share the arrows' key codes with `FlayerBuiltInKey.seekBack/.seekForward`
/// (the tap), so they are a separate table and never answer to a key on their own.
enum FlayerBuiltInHoldKey: CaseIterable {
    case forward, backward

    var chordKey: String { self == .forward ? "right" : "left" }

    /// The shortcut as the document and the settings pane name it, in the current interface language.
    var shortcutLabel: String { self == .forward ? FL("长按 →") : FL("长按 ←") }

    var title: String {
        self == .forward ? FL("长按快进（2×，松开恢复）") : FL("长按倒放（约 2×，松开恢复）")
    }
}

/// The player's built-in keys: bare keys (and Shift for the long seek step) that act while no overlay, text field
/// or focused control has the keyboard. The window's key handler and the shortcut document both read this one
/// table, so what the document lists is what the player answers to.
enum FlayerBuiltInKey: CaseIterable {
    case playPause, seekBack, seekForward, volumeUp, volumeDown, fullscreen, escape, mute, slower, faster, normalSpeed
    case abLoop, bookmark, frameForward, frameBack, inspector, playlist, snapshot, subtitleBrowser

    /// Virtual key codes that trigger the key.
    var keyCodes: [UInt16] {
        switch self {
        case .playPause: return [49]
        case .seekBack: return [123]
        case .seekForward: return [124]
        case .volumeUp: return [126]
        case .volumeDown: return [125]
        case .fullscreen: return [36, 3]
        case .escape: return [53]
        case .mute: return [46]
        case .slower: return [33]
        case .faster: return [30]
        case .normalSpeed: return [29]
        case .abLoop: return [0]
        case .bookmark: return [11]
        case .frameForward: return [47]
        case .frameBack: return [43]
        case .inspector: return [34]
        case .playlist: return [35]
        case .snapshot: return [1]
        case .subtitleBrowser: return [2]
        }
    }

    /// The key names as `FlayerKeyChord` spells them, for display.
    var chordKeys: [String] {
        switch self {
        case .playPause: return ["space"]
        case .seekBack: return ["left"]
        case .seekForward: return ["right"]
        case .volumeUp: return ["up"]
        case .volumeDown: return ["down"]
        case .fullscreen: return ["return", "f"]
        case .escape: return ["escape"]
        case .mute: return ["m"]
        case .slower: return ["["]
        case .faster: return ["]"]
        case .normalSpeed: return ["0"]
        case .abLoop: return ["a"]
        case .bookmark: return ["b"]
        case .frameForward: return ["."]
        case .frameBack: return [","]
        case .inspector: return ["i"]
        case .playlist: return ["p"]
        case .snapshot: return ["s"]
        case .subtitleBrowser: return ["d"]
        }
    }

    /// Whether Shift selects the long seek step (the arrows) instead of the short one.
    var hasShiftVariant: Bool { self == .seekBack || self == .seekForward }

    init?(keyCode: UInt16) {
        guard let match = Self.allCases.first(where: { $0.keyCodes.contains(keyCode) }) else { return nil }
        self = match
    }

    /// The action, in the current interface language.
    var title: String {
        switch self {
        case .playPause: return FL("播放/暂停")
        case .seekBack: return FL("快退")
        case .seekForward: return FL("快进")
        case .volumeUp: return FL("音量增大")
        case .volumeDown: return FL("音量减小")
        case .fullscreen: return FL("全屏")
        case .escape: return FL("退出全屏或迷你模式")
        case .mute: return FL("静音")
        case .slower: return FL("减速")
        case .faster: return FL("加速")
        case .normalSpeed: return FL("正常速度")
        case .abLoop: return FL("A-B 循环")
        case .bookmark: return FL("添加书签")
        case .frameForward: return FL("下一帧")
        case .frameBack: return FL("上一帧")
        case .inspector: return FL("检查器")
        case .playlist: return FL("播放列表")
        case .snapshot: return FL("截图")
        case .subtitleBrowser: return FL("字幕浏览器")
        }
    }
}

/// The built-in playback keys whose silence is announced when 停用 Flayer 内置单键快捷键 is on: Space, the arrows, F and M.
enum FlayerBuiltInKeyNotice {
    static let keyCodes: Set<UInt16> = Set([FlayerBuiltInKey.playPause, .seekBack, .seekForward, .volumeUp, .volumeDown, .mute].flatMap(\.keyCodes) + [3])
}

/// Keys the classic `HotkeyManager` used to carry out in the new UI before it stopped being installed there. It ran them on the idle
/// classic player, so the only ones with an effect the user could see were F7 (the settings window) and Return (full screen of the
/// key window, also with the built-in keys off). F5 (snapshot) and F6 (playlist window) did nothing visible in the new UI and still do
/// not; a custom binding on them works as on any key. All are bare keys, as the classic table matched them.
enum FlayerLegacyKey: CaseIterable {
    case settings

    var keyCode: UInt16 {
        switch self {
        case .settings: return 98
        }
    }

    /// `modifiers` are the chord modifiers of the event (`FlayerKeyRouting.chordModifiers`).
    init?(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
        guard modifiers.isEmpty, let match = Self.allCases.first(where: { $0.keyCode == keyCode }) else { return nil }
        self = match
    }

    /// Return toggled full screen through the classic table whatever the switch for the built-in keys said, so it still does.
    static func keepsFullscreenWithBuiltInKeysOff(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        keyCode == 36 && modifiers.isEmpty
    }

    /// F5 and F6: no action, but consumed silently in the player route as the classic table did, so an unbound press neither does
    /// anything nor beeps. A custom binding on them still runs (it is looked up first).
    static let silentBareKeys: Set<UInt16> = [96, 97]

    /// Bare keys the classic table swallowed whatever the switch said: Space, the arrows, M and ".". With the built-in keys off they stay
    /// consumed in the player route (after the notice), so that nothing reaches the responder chain and beeps.
    static let swallowedWithBuiltInKeysOff: Set<UInt16> = [49, 123, 124, 125, 126, 46, 47]
}
