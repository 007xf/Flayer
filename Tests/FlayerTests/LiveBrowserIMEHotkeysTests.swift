import AppKit
import Foundation
import Testing
import WebKit
@testable import Flayer

/// Keyboard input for a site search belongs to WebKit, even when it uses a view rather
/// than AppKit's shared field editor. No network, real account, live search or OS input source.
@Suite("Live browser: search and input-method keys", .serialized)
@MainActor
struct LiveBrowserIMEHotkeysTests {
    private func key(_ code: UInt16, _ chars: String, in window: NSWindow?, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                      windowNumber: window?.windowNumber ?? 0, context: nil,
                                      characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code))
    }

    private func browser(_ root: URL) throws -> (LiveBrowserWindowController, MediaLibrary) {
        _ = NSApplication.shared
        let db = MediaLibrary(databaseURL: root.appendingPathComponent("local.sqlite"))
        let coordinator = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                              playlist: PlaylistStore(fileURL: root.appendingPathComponent("list.json")), library: db)
        return (LiveBrowserWindowController.makeForSnapshot(session: FlayerSession(controller: coordinator)), db)
    }

    @Test func webSearchAndCandidateKeysBypassPlayerEvenWithCustomBindings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let (browser, db) = try self.browser(root)
        defer { db.close(); try? FileManager.default.removeItem(at: root); withExtendedLifetime(browser) {} }
        let window = try #require(browser.window)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 280, height: 80), configuration: config)
        window.contentView?.addSubview(web)
        web.loadHTMLString("""
            <meta charset=utf-8><input type=search hidden><input type=search disabled>
            <form onsubmit="event.preventDefault();window.wasSubmitted=true"><input id=q type=search></form>
            """, baseURL: nil)
        var focused = false
        for _ in 0..<100 {
            focused = await LiveBrowserSiteSearch.focus(in: web)
            if focused { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(focused, "the real offline WebKit search element received DOM focus")
        #expect(try await web.evaluateJavaScript("document.activeElement.id") as? String == "q")
        #expect(window.makeFirstResponder(web))
        #expect(!(window.firstResponder is NSTextView), "WebKit is not the normal AppKit field editor")
        var commands: [CommandID] = []
        var settings = HotkeySettings()
        settings.mappings[CommandID.snapshot.rawValue] = "1"
        settings.mappings[CommandID.stop.rawValue] = "esc"
        let shortcuts = HotkeyManager(hotkeys: settings) { commands.append($0) }
        for (code, chars): (UInt16,String) in [(46,"m"),(49," "),(36,"\r"),(123,"\u{f702}"),(124,"\u{f703}"),(125,"\u{f701}"),(126,"\u{f700}"),(18,"1"),(53,"\u{1b}")] {
            let event = try key(code, chars, in: window)
            #expect(!shortcuts.handle(event, keyWindow: window), "web search must receive keycode \(code)")
        }
        // Events can arrive without a window, or with a separate input-method panel.
        let candidate = NSPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        #expect(!shortcuts.handle(try key(46, "m", in: nil), keyWindow: window))
        #expect(!shortcuts.handle(try key(49, " ", in: candidate), keyWindow: window))
        #expect(!shortcuts.handle(try key(36, "\r", in: window), keyWindow: nil))
        #expect(commands.isEmpty, "not a single background-player action should run")
        let textInput = try #require(window.firstResponder as? NSTextInputClient)
        let noRange = NSRange(location: NSNotFound, length: 0)
        textInput.setMarkedText("ming", selectedRange: NSRange(location: 4, length: 0), replacementRange: noRange)
        textInput.insertText("明", replacementRange: noRange)
        var inputValue: String?
        for _ in 0..<100 {
            inputValue = (try? await web.evaluateJavaScript("document.querySelector('#q').value")) as? String
            if inputValue == "明" { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(inputValue == "明", "the committed character reaches the real WebKit search field")
        #expect(try await web.evaluateJavaScript("window.wasSubmitted === true") as? Bool == false)
        _ = try await web.evaluateJavaScript("""
            document.body.innerHTML='<form role=search><input id=p type=password><input type=text autocomplete=username><input type=search readonly><input type=search hidden><input id=a type=text></form>';
            """)
        #expect(await LiveBrowserSiteSearch.focus(in: web), "a text field in a declared search landmark also works")
        #expect(try await web.evaluateJavaScript("document.activeElement.id") as? String == "a")
        _ = try await web.evaluateJavaScript("document.getElementById('a').remove()")
        #expect(await LiveBrowserSiteSearch.focus(in: web) == false, "never focus an unrelated or hidden form as a fallback")
    }

    @Test func platformTermsOnlySearchLocallyAndURLsRemainAddresses() {
        for query in ["斗鱼", "ＮＥＫＯ", "playing live"] {
            #expect(LiveBrowserAddress.resolve(query, detect: { _ in Issue.record("a search word reached the URL detector"); return nil }) == .platformSearch(query))
        }
        #expect(LiveBrowserAddress.resolve("https://127.0.0.1/private", detect: { _ in nil }) == .invalid)
        #expect(LiveBrowserAddress.resolve("example.org/live", detect: { _ in nil }) == .load(URL(string: "https://example.org/live")!))
        #expect(LiveBrowserAddress.resolve(String(repeating: "a", count: 513), detect: { _ in nil }) == .invalid)
        let platforms = [FlayerLivePlatformInfo(id: "douyu", displayName: "斗鱼直播", brandColorHex: 0),
                         FlayerLivePlatformInfo(id: "other", displayName: "Other", brandColorHex: 0)]
        #expect(LiveBrowserStartPage.matches(platforms, query: "ＤＯＵ 鱼").map(\.id) == ["douyu"])
        #expect(LiveBrowserStartPage.matches(platforms, query: "missing").isEmpty)
        #expect(LiveBrowserStartPage.matches(platforms, query: "") == platforms)
    }

    @Test func ordinaryPlayerShortcutStillRunsAndNativeFieldEditsWin() throws {
        _ = NSApplication.shared
        let window = PlayerWindow(contentRect: NSRect(x: 0, y: 0, width: 180, height: 60),
                              styleMask: [.titled], backing: .buffered, defer: false)
        var commands: [CommandID] = []
        let shortcuts = HotkeyManager(hotkeys: .init()) { commands.append($0) }
        #expect(shortcuts.handle(try key(46, "m", in: window), keyWindow: window))
        #expect(!shortcuts.handle(try key(46, "m", in: window, flags: .command), keyWindow: window))
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 160, height: 40))
        window.contentView?.addSubview(editor)
        try #require(window.makeFirstResponder(editor))
        editor.setMarkedText("ming", selectedRange: NSRange(location: 4, length: 0), replacementRange: NSRange(location: NSNotFound,length: 0))
        #expect(editor.hasMarkedText())
        #expect(!shortcuts.handle(try key(49, " ", in: window), keyWindow: window))
        editor.insertText("明", replacementRange: editor.markedRange())
        #expect(!editor.hasMarkedText() && editor.string == "明")
        #expect(commands == [.mute])
    }
}
