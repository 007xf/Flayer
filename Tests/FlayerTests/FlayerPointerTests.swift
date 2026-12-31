import AppKit
import Testing
@testable import Flayer

@Suite("The pointer over a film", .serialized)
@MainActor
struct FlayerPointerTests {
    private func moved(_ window: NSWindow, to point: NSPoint) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
    }

    /// While the pointer is hidden SwiftUI gives nobody a hover, so the controls would not come back. AppKit ends it only for the mouse itself.
    @Test func theFirstMovementShowsThePointerThatWentWithTheControls() async throws {
        _ = NSApplication.shared
        let before = FlayerPointer.setHidden
        var asked: [Bool] = []
        FlayerPointer.setHidden = { asked.append($0) }
        defer { FlayerPointer.setHidden = before }
        let window = FlayerWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        window.sendEvent(try moved(window, to: NSPoint(x: 10, y: 10)))
        #expect(asked.isEmpty, "a pointer that is there is left alone")

        let ui = FlayerUIState()
        ui.isPlaying = { true }
        ui.options.hideCursorWhilePlaying = true
        ui.noteActivity()
        let end = Date(timeIntervalSinceNow: FlayerMotion.chromeIdleDelay + 3)
        while ui.chromeVisible, Date() < end { try await Task.sleep(for: .milliseconds(50)) }
        #expect(!ui.chromeVisible && asked == [true] && FlayerPointer.isHidden, "\(asked)")

        window.sendEvent(try moved(window, to: NSPoint(x: 20, y: 10)))
        #expect(asked == [true, false] && !FlayerPointer.isHidden, "\(asked)")
        window.sendEvent(try moved(window, to: NSPoint(x: 30, y: 10)))
        #expect(asked == [true, false], "once is enough: \(asked)")
    }
}
