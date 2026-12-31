import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// The window frame of the tools: how a window is set up, what stands behind its content, and that a click reaches a row's control.
@Suite("Room tool window", .serialized)
@MainActor struct RoomToolWindowTests {
    @Test("A tool window is dark, with its content under a transparent title bar")
    func configuration() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled, .closable],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        RoomToolWindow<EmptyView>.configure(window, stage: nil)
        #expect(window.appearance?.name == .darkAqua)
        #expect(window.titlebarAppearsTransparent)
        #expect(window.styleMask.contains(.fullSizeContentView))
        #expect(window.backgroundColor == RoomInk.empty(dark: true).color)
    }

    @Test("Without a main window the ground is the empty room, made once")
    func emptyGround() throws {
        let first = try #require(RoomToolGround.empty(dark: true))
        let second = try #require(RoomToolGround.empty(dark: true))
        #expect(first.soft === second.soft)
        #expect(first.ink == RoomInk.empty(dark: true))
    }

    @Test("A click on a row's switch changes it; a click between the words and the switch changes nothing")
    func switchRowClicks() async throws {
        _ = NSApplication.shared
        let isOn = FlayerLocal(false)
        let root = RoomToolWindow(stage: nil) {
            Form {
                Section("Heading") {
                    Toggle("Switch", isOn: Binding(get: { isOn.value }, set: { isOn.value = $0 }))
                }
            }
            .formStyle(RoomToolFormStyle())
        }
        .frame(width: 400, height: 160)
        .flayerHostedRoot()
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        host.safeAreaRegions = []
        let window = KeyableWindow(contentRect: NSRect(x: -3000, y: -3000, width: 400, height: 160), styleMask: [.borderless],
                                   backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()

        let control = try #require(Self.switches(in: host).first, "the row has a native switch")
        let frame = control.convert(control.bounds, to: nil)
        #expect(frame.maxX > 400 - RoomMetrics.toolInset - 4, "the switch stands at the right end of its row: \(frame)")
        // Real presses, in window coordinates, so that whatever lies over the row is asked first.
        try await click(NSPoint(x: 200, y: frame.midY), in: window)
        #expect(!isOn.value, "a click between the words and the switch changed it")
        try await click(NSPoint(x: frame.midX, y: frame.midY), in: window)
        #expect(isOn.value, "a click on the switch did not reach it")
    }

    private static func mouse(_ type: NSEvent.EventType, at point: NSPoint, window: Int) -> NSEvent? {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
    }

    private func click(_ point: NSPoint, in window: NSWindow) async throws {
        let number = window.windowNumber
        let down = try #require(Self.mouse(.leftMouseDown, at: point, window: number))
        let up = try #require(Self.mouse(.leftMouseUp, at: point, window: number))
        // A native switch follows the mouse in a loop of its own until the release. The release is posted from inside that loop only:
        // an event posted while no such loop runs stops the main run loop, which ends the test process as if it had finished.
        let release = Timer(timeInterval: 0.1, repeats: false) { _ in
            MainActor.assumeIsolated {
                if let event = Self.mouse(.leftMouseUp, at: point, window: number) { NSApp.postEvent(event, atStart: false) }
            }
        }
        RunLoop.main.add(release, forMode: .eventTracking)
        window.sendEvent(down)
        if release.isValid {
            release.invalidate()
            window.sendEvent(up)
        }
        try await Task.sleep(for: .milliseconds(150))
    }

    private final class KeyableWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var isKeyWindow: Bool { true }
    }

    private static func switches(in view: NSView) -> [NSSwitch] {
        ((view as? NSSwitch).map { [$0] } ?? []) + view.subviews.flatMap { switches(in: $0) }
    }
}
