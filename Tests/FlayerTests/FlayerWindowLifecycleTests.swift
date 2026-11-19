import AppKit
import Foundation
import Testing
@testable import Flayer

/// Closing the player window must not lose it: the Dock, 窗口 › 播放器窗口 and
/// external opens bring the same window back. Text fields need the edit
/// menu's key equivalents for ⌘Z / ⇧⌘Z / ⌘X.
@Suite("Player window survives closing", .serialized)
@MainActor struct FlayerWindowLifecycleTests {
    private func makeController() throws -> (FlayerWindowController, PlaybackCoordinator, URL) {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-window-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        return (FlayerWindowController(session: FlayerSession(controller: c)), c, folder)
    }

    @Test func closedPlayerWindowCanBeShownAgainFromTheWindowMenu() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        #expect(!window.isReleasedWhenClosed)
        controller.showWindow(nil)
        #expect(window.isVisible)
        window.close()
        #expect(!window.isVisible)
        let windowMenu = try #require(NSApp.mainMenu?.items.first { $0.title == "窗口" }?.submenu)
        let reopen = try #require(windowMenu.items.first { $0.title == "播放器窗口" })
        _ = (reopen.target as? NSObject)?.perform(reopen.action, with: reopen)
        #expect(window.isVisible, "窗口 › 播放器窗口 brings the closed player back")
        window.close()
        await c.shutdown(); c.library.close()
    }

    @Test func editMenuCarriesTheTextEditingKeyEquivalents() throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder); c.library.close() }
        _ = controller
        let edit = try #require(NSApp.mainMenu?.items.first { $0.title == "编辑" }?.submenu)
        func item(_ title: String) -> NSMenuItem? { edit.items.first { $0.title == title } }
        #expect(item("撤销")?.action == Selector(("undo:")) && item("撤销")?.keyEquivalent == "z")
        #expect(item("重做")?.action == Selector(("redo:")) && item("重做")?.keyEquivalentModifierMask == [.command, .shift])
        #expect(item("剪切")?.action == #selector(NSText.cut(_:)) && item("剪切")?.keyEquivalent == "x")
        #expect(item("拷贝") != nil && item("粘贴") != nil && item("全选") != nil)
    }

    @Test func forwardedOpensUseTheInstalledHandler() async throws {
        let coordinator = InstanceCoordinator.shared
        let previous = coordinator.openHandler
        defer { coordinator.openHandler = previous }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-forward-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let c = folder.appendingPathComponent("c.mkv"), a = folder.appendingPathComponent("a.mkv")
        for file in [c, a] { try Data().write(to: file) }
        // What forwardToRunningInstance posts for `Flayer /sort c.mkv a.mkv` typed in `folder`.
        let userInfo: [AnyHashable: Any] = ["arguments": ["/sort", "c.mkv", "a.mkv"], "directory": folder.path,
                                            "urls": [c.absoluteString, a.absoluteString]]
        var received: [LaunchOptions] = [], classic: [LaunchOptions] = []
        coordinator.openHandler = { received.append($0) }
        coordinator.receive(userInfo) { classic.append($0) }
        #expect(received.count == 1 && classic.isEmpty, "One forwarded launch, to the Flayer frontend")
        #expect(received.first?.files.map(\.url.lastPathComponent) == ["a.mkv", "c.mkv"],
                "Relative paths resolve in the sender's directory and /sort applies, as in a local launch")
        coordinator.openHandler = nil
        coordinator.receive(["urls": [c.absoluteString]]) { classic.append($0) }
        #expect(classic.first?.files.map(\.url) == [c], "Older senders' URL lists still open (classic player here)")
        coordinator.receive(["other": 1]) { classic.append($0) }
        #expect(classic.count == 1, "Malformed requests are ignored")
    }
}
