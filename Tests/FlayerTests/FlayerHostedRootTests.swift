import AppKit
import Foundation
import Testing
@testable import Flayer

/// Focus rings in every window the application creates: one shared hosted-root modifier, rings only for keyboard
/// navigation, one indicator per control.
@Suite("Flayer hosted roots and focus rings")
struct FlayerHostedRootTests {
    private static let sources = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer")

    private static func swiftFiles() -> [(path: String, text: String)] {
        guard let walker = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil) else { return [] }
        return walker.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }.compactMap { url in
            (try? String(contentsOf: url, encoding: .utf8)).map { (String(url.path.dropFirst(sources.path.count + 1)), $0) }
        }
    }

    /// The text of the call that opens at `start` (the "(" index), up to its matching parenthesis.
    private static func call(in text: String, openingAt start: String.Index) -> Substring {
        var depth = 0
        var index = start
        while index < text.endIndex {
            if text[index] == "(" { depth += 1 }
            if text[index] == ")" { depth -= 1; if depth == 0 { return text[start...index] } }
            index = text.index(after: index)
        }
        return text[start...]
    }

    private static func calls(of name: String, in text: String) -> [Substring] {
        var result: [Substring] = []
        var from = text.startIndex
        while let range = text.range(of: name + "(", range: from..<text.endIndex) {
            result.append(call(in: text, openingAt: text.index(before: range.upperBound)))
            from = range.upperBound
        }
        return result
    }

    @Test func everyHostedRootGoesThroughTheSharedModifier() {
        var checked = 0
        for file in Self.swiftFiles() where file.path != "Flayer/DesignSystem/FlayerHostedRoot.swift" {
            for name in ["NSHostingView", "NSHostingController", "FlayerChromeHostingView"] {
                for call in Self.calls(of: name, in: file.text) {
                    checked += 1
                    #expect(call.contains("flayerHostedRoot("), "\(file.path): \(name) root without .flayerHostedRoot(): \(call.prefix(80))")
                }
            }
        }
        #expect(checked >= 8, "the scan found the hosting roots of the live browser, settings, panels, dialogs and the main window")
    }

    @Test func everyFlayerButtonStyleSwitchesTheSystemRingOff() {
        var checked = 0
        for file in Self.swiftFiles() where file.path.hasPrefix("Flayer/") {
            #expect(!file.text.contains(".buttonStyle(.plain)"), "\(file.path) uses .buttonStyle(.plain)")
            var from = file.text.startIndex
            while let range = file.text.range(of: ".buttonStyle(Flayer", range: from..<file.text.endIndex) {
                let open = file.text.index(range.lowerBound, offsetBy: ".buttonStyle".count)
                let style = Self.call(in: file.text, openingAt: open)
                let after = file.text[style.endIndex...].prefix(".focusEffectDisabled()".count + 1)
                checked += 1
                #expect(after.hasPrefix(".focusEffectDisabled()"), "\(file.path): \(style) draws the system ring beside the custom one")
                from = range.upperBound
            }
        }
        #expect(checked >= 20)
    }

    @Test func clippingContainersUseTheInsideRing() {
        for file in Self.swiftFiles() where file.path.hasPrefix("Flayer/") && file.path != "Flayer/DesignSystem/FlayerComponents.swift" {
            let bare = file.text.components(separatedBy: "\n").filter {
                $0.contains("ScrollView") && !$0.contains("FlayerScrollView") && !$0.contains("ScrollViewReader") && !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//")
            }
            #expect(bare.isEmpty, "\(file.path): plain ScrollView clips the focus ring: \(bare)")
        }
    }

    @Test(arguments: [
        (NSEvent.EventType.keyDown, UInt16(48), false, true as Bool?),    // Tab and Shift-Tab
        (.keyDown, 123, false, true), (.keyDown, 124, false, true), (.keyDown, 125, false, true), (.keyDown, 126, false, true),
        (.keyDown, 123, true, nil),   // an arrow in a text field moves the caret
        (.keyDown, 48, true, true),   // Tab leaves a text field
        (.keyDown, 49, false, nil),   // Space operates the focused control, it does not move focus
        (.keyDown, 36, false, nil),
        (.leftMouseDown, 0, false, false), (.rightMouseDown, 0, false, false), (.otherMouseDown, 0, false, false),
        (.mouseMoved, 0, false, nil),
    ])
    func eventsSwitchKeyboardNavigation(type: NSEvent.EventType, keyCode: UInt16, textEditing: Bool, expected: Bool?) {
        #expect(FlayerKeyboardNavigation.effect(of: type, keyCode: keyCode, textEditing: textEditing) == expected)
    }

    @Test func navigationStateStartsOffAndScopedTrackersShareTheWindowsState() {
        let window = FlayerKeyboardFocus()
        let scoped = FlayerKeyboardFocus()
        scoped.parent = window
        #expect(!window.isKeyboardNavigating && !scoped.isKeyboardNavigating, "a window opens without rings")
        window.setKeyboardNavigating(true)
        #expect(scoped.isKeyboardNavigating)
        window.setKeyboardNavigating(false)
        #expect(!scoped.isKeyboardNavigating)
        // Reporting focus never turns navigation on: a focused control after a click or at open has no ring.
        let id = UUID()
        scoped.set(id, focused: true)
        #expect(window.isActive && !window.isKeyboardNavigating)
    }

    @Test func snapshotsCanPickOneRingByPosition() {
        let window = FlayerKeyboardFocus()
        let scoped = FlayerKeyboardFocus()
        scoped.parent = window
        let ranks: [Int] = [window.claimRank(), scoped.claimRank(), window.claimRank()]
        #expect(ranks == [0, 1, 2])
        window.simulateFocus(rank: 1)
        #expect(scoped.simulatedFocusRank == 1)
    }
}
