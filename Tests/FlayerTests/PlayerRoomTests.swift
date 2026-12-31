import AppKit
import Observation
import SwiftUI
import Testing
@testable import Flayer

/// The controls of the player without plates: when they show, what an open list does to them, and that a film which starts does not
/// evaluate them before the camera has arrived.
@Suite("The player's controls in the room", .serialized)
@MainActor struct PlayerRoomTests {
    private func makeController() throws -> (FlayerWindowController, PlaybackCoordinator, URL) {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-player-room-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        return (FlayerWindowController(session: FlayerSession(controller: c)), c, folder)
    }

    private func film(_ session: FlayerSession) {
        session.model.phase = .playing
        session.model.duration = 3600
        session.model.position = 600
        session.model.media = .init(title: "时轨之门", isAudioOnly: false, width: 1920, height: 1080, engine: .mpv, renderer: "fixture") // l10n-ignore: fixture title
    }

    private final class KeyableWindow: NSWindow {
        /// Says that it is the active one, for what asks for that before it shows where the keyboard is.
        var actsAsKey = false
        override var canBecomeKey: Bool { true }
        override var isKeyWindow: Bool { actsAsKey || super.isKeyWindow }
    }
    /// The test's window is never the active one, and a view that does not take the first press never hears of the presses after it either.
    private final class PressableHost: NSHostingView<AnyView> { override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true } }

    private final class Stage<V: View> {
        let window: KeyableWindow
        let host: NSHostingView<AnyView>
        var frames: [String: CGRect] = [:]
        private var place: ((CGSize) -> Void)?
        private var pointer: SeenPointer?

        @MainActor init(_ view: V, size: CGSize, textScale: CGFloat = 1) {
            _ = NSApplication.shared
            host = PressableHost(rootView: AnyView(EmptyView()))
            window = KeyableWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            host.sizingOptions = []
            host.safeAreaRegions = []
            // What is read back out of a picture is then what was drawn, not a conversion of it.
            window.colorSpace = .sRGB
            window.contentView = host
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderBack(nil)
            place = { [weak self] size in
                self?.host.rootView = AnyView(view.frame(width: size.width, height: size.height)
                    .coordinateSpace(name: "flayerLayoutProbe")
                    .environment(\.flayerLayoutProbe) { [weak self] id, rect in self?.frames[id] = rect }
                    .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true))
                    .environment(\.flayerTextScale, textScale)
                    .environment(\.flayerAccessibility, .init(reduceMotion: true, reduceTransparency: false, increaseContrast: false))
                    .environment(\.colorScheme, .dark))
            }
            place?(size)
            settle()
        }

        @MainActor func resize(_ size: CGSize) {
            window.setContentSize(size)
            place?(size)
            settle()
        }

        @MainActor func settle() {
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
            }
        }

        /// A tap is answered on the main queue, which only runs while this waits. `monitor`: what sees the press before the window; the result
        /// is whether it let it through.
        @discardableResult
        @MainActor func click(_ point: CGPoint, clickCount: Int = 1, wait: Int = 10, monitor: ((NSEvent) -> NSEvent?)? = nil) async throws -> Bool {
            var passed = true
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: kind, location: NSPoint(x: point.x, y: host.bounds.height - point.y), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clickCount, pressure: kind == .leftMouseDown ? 1 : 0))
                if kind == .leftMouseDown, let monitor, monitor(event) == nil { passed = false; continue }
                try dispatch(event)
            }
            for _ in 0..<wait { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
            return passed
        }

        /// One step of a drag: the button goes down, the pointer moves with it, the button comes up.
        @MainActor func drag(_ kind: NSEvent.EventType, to point: CGPoint) async throws {
            try dispatch(try #require(NSEvent.mouseEvent(with: kind, location: NSPoint(x: point.x, y: host.bounds.height - point.y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: kind == .leftMouseUp ? 0 : 1)))
            try await rest()
        }

        /// Moves the pointer there, as the window tells its views.
        @MainActor func hover(_ point: CGPoint) async throws {
            if pointer == nil { pointer = try SeenPointer() }
            let area = try #require(host.trackingAreas.first { $0.owner === host && $0.options.contains([.mouseEnteredAndExited, .mouseMoved]) })
            for type in [NSEvent.EventType.mouseExited, .mouseEntered] {
                let event = try #require(NSEvent.enterExitEvent(with: type, location: NSPoint(x: point.x, y: host.bounds.height - point.y), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                    trackingNumber: Int(bitPattern: Unmanaged.passUnretained(area).toOpaque()), userData: nil))
                if type == .mouseExited { host.mouseExited(with: event) } else { host.mouseEntered(with: event) }
            }
            try await rest()
        }

        /// Until it is so: a busy Mac answers a press or the pointer later. What is not so after two seconds has failed.
        @MainActor func wait(until isSo: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            for _ in 0..<100 {
                if isSo() { return }
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            Issue.record("not so after two seconds", sourceLocation: sourceLocation)
        }

        @MainActor func rest() async throws { for _ in 0..<6 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) } }

        /// SwiftUI asks the application for the event a tap came with, which has none while a test hands events to the window itself.
        @MainActor private func dispatch(_ event: NSEvent) throws {
            let getter = try #require(class_getInstanceMethod(NSApplication.self, #selector(getter: NSApplication.currentEvent)))
            let answer: @convention(block) (AnyObject) -> NSEvent? = { _ in event }
            let original = method_setImplementation(getter, imp_implementationWithBlock(answer))
            defer { method_setImplementation(getter, original) }
            window.sendEvent(event)
            host.layoutSubtreeIfNeeded()
        }

        /// How light a pixel was drawn, 0 to 1. The value as it is stored: the picture is labelled with an older gamma, and a
        /// conversion from that makes every grey lighter than it is on screen.
        @MainActor static func red(_ rep: NSBitmapImageRep, _ x: Int, _ y: Int) -> Double? { rep.colorAt(x: x, y: y).map { Double($0.redComponent) } }

        @MainActor func bitmap() throws -> NSBitmapImageRep {
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            return rep
        }

        @MainActor func views<T: NSView>(_ type: T.Type) -> [T] {
            func find(_ node: NSView) -> [T] { ((node as? T).map { [$0] } ?? []) + node.subviews.flatMap(find) }
            return find(host)
        }

        @MainActor func close() { pointer?.end(); pointer = nil; window.contentView = nil; window.close() }
    }

    // MARK: When they show

    @Test func oneRuleSaysWhetherTheControlsShow() {
        func shown(_ visible: Bool, _ running: Bool, _ covered: Bool, _ list: Bool) -> Bool {
            FlayerUIState.controlsShown(visible: visible, running: running, covered: covered, listOpen: list)
        }
        #expect(shown(true, true, false, false) && !shown(false, true, false, false))
        #expect(shown(false, false, false, false), "a paused film keeps them")
        #expect(shown(false, true, false, true), "an open list keeps them")
        for (visible, running, list) in [(true, true, false), (false, false, false), (true, false, true)] {
            #expect(!shown(visible, running, true, list), "nothing keeps them under a list screen or a dialog")
        }
    }

    @Test func theControlsDoNotHideWhileAListIsOpen() {
        func hides(listOpen: Bool) -> Bool {
            FlayerUIState.shouldAutoHide(autoHide: true, playing: true, pointerInside: false, overlay: .none, keyboardFocused: false, listOpen: listOpen)
        }
        #expect(hides(listOpen: false) && !hides(listOpen: true))
    }

    @Test func anOverlayTakesTheControlsAndTheWindowsButtonsAndGivesThemBack() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = controller.session, ui = session.ui
        film(session)
        ui.chromeVisible = true
        ui.inspectorVisible = true
        let buttons = try #require(controller.window?.standardWindowButton(.closeButton)?.superview)
        func settle() async { for _ in 0..<80 { await Task.yield() }; _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.6)) }
        await settle()
        #expect(session.controlsShown && session.listShown && buttons.alphaValue > 0.99)
        for overlay in [FlayerOverlay.subtitleBrowser, .translate, .vodDetail] {
            ui.overlay = overlay
            await settle()
            #expect(!session.controlsShown && !session.listShown && buttons.alphaValue < 0.01, "\(overlay): \(buttons.alphaValue)")
            ui.overlay = .none
            await settle()
            #expect(session.controlsShown && session.listShown && buttons.alphaValue > 0.99, "\(overlay): \(buttons.alphaValue)")
        }
        await c.shutdown(); c.library.close()
    }

    /// Overlays stand clear of the controls by their measured edges, which must stay where they are while the controls fade.
    @Test func theMeasuredEdgesOfTheControlsStayUnderAnOverlay() throws {
        final class Box { var top: CGFloat?; var line: CGFloat? }
        let fixture = try PlayerChromeFixture(), session = fixture.session, box = Box()
        film(session)
        let stage = Stage(PlayerChromeView(session: session)
            .onPreferenceChange(FlayerTopChromeMaxYKey.self) { value in MainActor.assumeIsolated { box.top = value } }
            .onPreferenceChange(FlayerTransportMinYKey.self) { value in MainActor.assumeIsolated { box.line = value } }, size: CGSize(width: 1100, height: 700))
        defer { stage.close() }
        let top = try #require(box.top), line = try #require(box.line)
        #expect(abs(top - 42) < 0.5 && abs(line - 584) < 0.5, "\(top) \(line)")
        session.ui.overlay = .translate
        stage.settle()
        #expect(box.top == top && box.line == line)
    }

    // MARK: The open list

    @Test func aClickBesideTheRowsClosesTheListAndNeverReachesTheFilm() async throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        session.ui.inspectorVisible = true
        session.ui.inspectorTab = .chapters
        final class Orders { var resigned = 0 }
        let orders = Orders()
        session.onWindowCommand = { _ in orders.resigned += 1 }
        let stage = Stage(PlayerChromeView(session: session), size: CGSize(width: 1100, height: 700))
        defer { stage.close() }
        let list = try #require(stage.frames["player.inspector"])
        #expect(list.minY > 100, "a short list is only as high as it needs: \(list)")
        try await stage.click(CGPoint(x: list.midX, y: 90))
        #expect(!session.ui.inspectorVisible && orders.resigned == 0, "the film was not told")
        #expect(session.model.phase == .playing)
    }

    @Test func aClickOnTheFilmClosesTheListFirst() throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        final class Orders { var fullscreen = 0 }
        let orders = Orders()
        session.onToggleFullscreen = { orders.fullscreen += 1 }
        for twice in [false, true] {
            session.ui.inspectorVisible = true
            session.pictureClicked(twice: twice)
            #expect(!session.ui.inspectorVisible && orders.fullscreen == 0)
        }
        session.pictureClicked(twice: true)
        #expect(orders.fullscreen == 1)
    }

    @Test func theWheelBesideAnOpenListIsTheLists() {
        #expect(PlayerListLayer.keepsScroll(x: 900, width: 1100, listShown: true, scale: 1))
        #expect(!PlayerListLayer.keepsScroll(x: 600, width: 1100, listShown: true, scale: 1))
        #expect(!PlayerListLayer.keepsScroll(x: 900, width: 1100, listShown: false, scale: 1))
    }

    @Test func escapeClosesTheListBeforeItLeavesFullScreenOrTheFilm() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = controller.session, ui = session.ui
        film(session)
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                                   characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        for (fullscreen, ignores) in [(true, false), (false, false), (true, true)] {
            ui.isFullscreen = fullscreen
            ui.options.ignoreDefaultShortcuts = ignores
            ui.inspectorVisible = true
            #expect(controller.handleKey(escape))
            #expect(!ui.inspectorVisible && ui.isFullscreen == fullscreen && session.hasMedia, "\(fullscreen) \(ignores)")
        }
        ui.isFullscreen = false
        ui.options.ignoreDefaultShortcuts = false
        #expect(controller.handleKey(escape) && !session.hasMedia, "the next one leaves the film")
        await c.shutdown(); c.library.close()
    }

    @Test func inANarrowWindowTheListCarriesTheFourWords() async throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        session.ui.inspectorVisible = true
        session.ui.inspectorTab = .audio
        for (width, folded): (CGFloat, Bool) in [(1100, false), (500, true)] {
            let stage = Stage(PlayerChromeView(session: session), size: CGSize(width: width, height: 500))
            defer { stage.close() }
            let words = ["chapters", "subtitles", "audio", "video"].compactMap { stage.frames["player.inspector.tab." + $0] }
            try #require(words.count == (folded ? 4 : 0), "\(width): \(stage.frames.keys.sorted())")
            #expect(session.ui.wordsFolded == folded)
            if folded {
                try await stage.click(CGPoint(x: words[1].midX, y: words[1].midY))
                #expect(session.ui.inspectorTab == .subtitles && session.ui.inspectorVisible)
                session.ui.inspectorTab = .audio
            }
        }
    }

    // MARK: Contrast

    private func luminance(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }

    /// The darkness behind an open list is wider than a narrow window and the two shades are together higher than a low one: neither
    /// may make the player larger than its window.
    @Test func anOpenListLeavesTheControlsInsideANarrowWindow() throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        let size = CGSize(width: 640, height: 400)
        for tab in [nil, .chapters, .video] as [FlayerInspectorTab?] {
            session.ui.inspectorVisible = tab != nil
            if let tab { session.ui.inspectorTab = tab }
            let stage = Stage(PlayerChromeView(session: session), size: size)
            defer { stage.close() }
            let back = try #require(stage.frames["player.top.back"]), line = try #require(stage.frames["player.transport.line"])
            #expect(back.minX == RoomMetrics.playerBack.x && back.minY == RoomMetrics.playerBack.y, "\(back)")
            #expect(abs(line.minX - RoomMetrics.playerMargin) < 0.5 && abs(line.maxX - (size.width - RoomMetrics.playerMargin)) < 0.5, "\(line)")
            #expect(stage.frames["player.transport.options"] != nil || stage.frames["player.transport.word.picture"] != nil)
            for (id, frame) in stage.frames where id.hasPrefix("player.transport.") {
                #expect(frame.minX >= 0 && frame.maxX <= size.width && frame.maxY <= size.height, "\(id) \(frame)")
            }
        }
    }

    /// The darkness of an open list lies under the controls: the word that is open keeps its full light.
    @Test func theOpenWordKeepsItsLightOverTheDarkness() throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        session.ui.inspectorVisible = true
        session.ui.inspectorTab = .video
        let size = CGSize(width: 1180, height: 664)
        let stage = Stage(PlayerChromeView(session: session).background(Color.white), size: size)
        defer { stage.close() }
        let word = try #require(stage.frames["player.transport.word.picture"]), rep = try stage.bitmap()
        let sx = CGFloat(rep.pixelsWide) / size.width, sy = CGFloat(rep.pixelsHigh) / size.height
        var most = 0.0
        for x in Int(word.minX * sx)..<Int(word.maxX * sx) { for y in Int(word.minY * sy)..<Int(word.maxY * sy) {
            most = max(most, Stage<EmptyView>.red(rep, x, y) ?? 0)
        } }
        #expect(most > 0.9, "\(most)")
    }

    /// Text stands on the picture itself. On a white one the weakest place under each text still has 4.5 to 1.
    @Test func theDarkeningCarriesTheTextOnAWhitePicture() throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        session.model.currentChapterIndex = nil
        defer { session.ui.isFullscreen = false }
        let usual = CGSize(width: 1180, height: 664), least = CGSize(width: 640, height: 400), screen = CGSize(width: 1470, height: 924)
        for (size, tab, textScale): (CGSize, FlayerInspectorTab?, CGFloat) in [(usual, nil, 1), (least, nil, 1), (screen, nil, 1), (usual, nil, 1.5), (least, nil, 1.5), (screen, nil, 1.5),
                                                                               (usual, .chapters, 1), (usual, .playlist, 1), (usual, .video, 1), (usual, .info, 1), (least, .audio, 1), (CGSize(width: 640, height: 600), .chapters, 1)] {
            session.ui.isFullscreen = size == screen
            session.ui.inspectorVisible = tab != nil
            if let tab { session.ui.inspectorTab = tab }
            let full = Stage(PlayerChromeView(session: session).background(Color.white), size: size, textScale: textScale)
            let frames = full.frames
            full.close()
            // The same darkening without the text: what is really behind the letters.
            let ground = Stage(ZStack { Color.white; PlayerShades(); if tab != nil { PlayerListShade(tab: tab ?? .chapters) } }, size: size)
            defer { ground.close() }
            let rep = try ground.bitmap()
            let sx = CGFloat(rep.pixelsWide) / size.width, sy = CGFloat(rep.pixelsHigh) / size.height
            func brightest(_ rect: CGRect) -> Double {
                var most = 0.0
                for fx in [0.0, 0.25, 0.5, 0.75, 1] { for fy in [0.0, 0.5, 1] {
                    let x = min(max(Int((rect.minX + rect.width * fx) * sx), 0), rep.pixelsWide - 1), y = min(max(Int((rect.minY + rect.height * fy) * sy), 0), rep.pixelsHigh - 1)
                    most = max(most, Stage<EmptyView>.red(rep, x, y) ?? 1)
                } }
                return most
            }
            #expect(brightest(CGRect(x: 0, y: size.height / 3, width: 4, height: 4)) > 0.6, "the picture itself is still there")
            // The reading is honest: at the lower edge it is what the last stop leaves of white.
            let edge = brightest(CGRect(x: 1, y: size.height - 1, width: 1, height: 0))
            #expect(abs(edge - 0.16) < 0.03, "\(edge)")
            var texts: [(String, CGRect, Double)] = []
            // Only the open list of a low window has the place of the title and its facts. Both have it over their whole height.
            if tab == nil || !PlayerListLayer.isLow(size.height) {
                for (name, id, opacity) in [("title", "player.top.title", 1), ("facts", "player.top.badges", RoomPalette.playerMeta)] {
                    texts.append((name, try #require(frames[id], "\(size) \(name)"), opacity))
                }
            }
            // The line is no text: what was played is as clear as one, and the part before it still stands out from the picture.
            let line = try #require(frames["player.transport.scrubber"]), under = brightest(CGRect(x: line.minX, y: line.midY, width: line.width, height: 0))
            for (name, opacity, least) in [("played", 1, 4.5), ("unplayed", Double(NSColor(RoomPalette.playerTrack).alphaComponent), 1.9)] {
                let ratio = (luminance(under + (1 - under) * opacity) + 0.05) / (luminance(under) + 0.05)
                print("contrast \(Int(size.width)) \(tab?.rawValue ?? "-") \(name): \(String(format: "%.2f", ratio)) on \(String(format: "%.2f", under))")
                #expect(ratio >= least, "\(size) \(String(describing: tab)) \(textScale) \(name): \(ratio)")
            }
            for id in ["elapsed", "duration"] { if let rect = frames["player.transport." + id] { texts.append((id, rect, RoomPalette.playerTime)) } }
            for word in PlayerWord.allCases {
                if let rect = frames["player.transport.word." + word.rawValue] { texts.append((word.rawValue, rect.insetBy(dx: RoomMetrics.playerWordPadding, dy: 10), tab == nil ? 1 : 0.62)) }
            }
            for (id, rect) in frames where tab != nil && id.hasPrefix("player.inspector.tab.") && !id.hasSuffix("." + (tab?.rawValue ?? "")) {
                texts.append((id, rect.insetBy(dx: RoomMetrics.playerWordPadding, dy: 10), RoomPalette.playerListWord))
            }
            if tab != nil, let list = frames["player.inspector"] {
                texts.append(("list", CGRect(x: list.minX + 12, y: list.minY, width: list.width - 24, height: list.height - 36), FlayerPalette.textOpacity(.secondary)))
            }
            #expect(texts.count >= 3, "\(frames.keys.sorted())")
            for (name, rect, opacity) in texts {
                let behind = brightest(rect), text = behind + (1 - behind) * opacity
                let ratio = (luminance(text) + 0.05) / (luminance(behind) + 0.05)
                print("contrast \(Int(size.width)) \(tab?.rawValue ?? "-") \(name): \(String(format: "%.2f", ratio)) on \(String(format: "%.2f", behind))")
                #expect(ratio >= 4.5, "\(size) \(String(describing: tab)) \(textScale) \(name): \(ratio)")
            }
        }
    }

    // MARK: The mini window and the middle

    @Test func theMiniWindowHasOnlyALineThreeSignsAndTheTwoCorners() async throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        session.ui.isMiniMode = true
        let size = CGSize(width: 400, height: 225)
        let stage = Stage(PlayerChromeView(session: session), size: size)
        defer { stage.close() }
        let mini = stage.frames.filter { $0.key.hasPrefix("player.mini.") }
        #expect(Set(mini.keys) == Set(["seekBack", "play", "seekForward", "close", "exit", "line"].map { "player.mini." + $0 }))
        #expect(stage.frames["player.transport.line"] == nil && stage.frames["player.top.title"] == nil)
        let play = try #require(mini["player.mini.play"]), close = try #require(mini["player.mini.close"]), exit = try #require(mini["player.mini.exit"])
        #expect(abs(play.midX - 200) < 0.5 && abs(play.midY - 112.5) < 0.5)
        #expect(close.minX < 8 && close.minY < 8 && exit.maxX > 392 && exit.minY < 8)
        final class Orders { var leaves = 0 }
        let orders = Orders()
        session.onWindowCommand = { if case .toggleMini = $0 { orders.leaves += 1 } }
        try await stage.click(CGPoint(x: exit.midX, y: exit.midY))
        #expect(orders.leaves == 1)
    }

    @Test func whatIsSaidInTheMiddleDarkensThePictureAndTheTitleStays() throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        for (phase, speaks) in [(FlayerPhase.playing, false), (.paused, false), (.buffering(progress: nil), true), (.ended, true)] {
            session.model.phase = phase
            #expect(CenterIndicatorView.speaks(in: session) == speaks, "\(phase)")
            let stage = Stage(PlayerChromeView(session: session), size: CGSize(width: 1100, height: 700))
            defer { stage.close() }
            #expect((stage.frames["player.center.dim"] != nil) == speaks, "\(phase)")
            #expect(try titleIsSeen(stage, width: 1100), "\(phase)")
        }
    }

    /// What is loaded of the line is seen on it over a white picture, and is drawn in the colour meant for it.
    @Test func whatIsLoadedStandsOutOfTheLine() throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        session.model.bufferedRanges = [0...1800]
        let size = CGSize(width: 1180, height: 664), stage = Stage(PlayerChromeView(session: session).background(Color.white), size: size)
        defer { stage.close() }
        let line = try #require(stage.frames["player.transport.scrubber"]), rep = try stage.bitmap(), scale = CGFloat(rep.pixelsWide) / size.width
        /// The brightest point of the column, which is the line: what is around it is the darkened picture.
        func light(_ part: CGFloat) -> Double {
            let x = Int((line.minX + line.width * part) * scale)
            return (Int(line.minY * scale)..<Int(line.maxY * scale)).compactMap { Stage<EmptyView>.red(rep, x, $0) }.max() ?? 0
        }
        let played = light(0.1), loaded = light(0.4), unplayed = light(0.75)
        #expect(played > 0.98 && loaded < played && unplayed < loaded, "\(played) \(loaded) \(unplayed)")
        #expect((luminance(loaded) + 0.05) / (luminance(unplayed) + 0.05) >= 1.6, "\(loaded) \(unplayed)")
        let alpha = Double(NSColor(RoomPalette.playerLoaded).alphaComponent)
        #expect(abs(loaded - (unplayed + (1 - unplayed) * alpha)) < 0.03, "\(loaded) \(unplayed)")
    }

    /// Whether the letters of the title are drawn.
    private func titleIsSeen<V>(_ stage: Stage<V>, width: CGFloat) throws -> Bool {
        let title = try #require(stage.frames["player.top.title"]), rep = try stage.bitmap(), scale = CGFloat(rep.pixelsWide) / width
        return (Int(title.minX * scale)..<Int(min(title.maxX, title.minX + 200) * scale)).contains { x in
            (Int(title.minY * scale)..<Int(title.maxY * scale)).contains { (Stage<EmptyView>.red(rep, x, $0) ?? 0) > 0.8 }
        }
    }

    // MARK: The way in

    private func evaluations(_ read: () -> Void, _ change: () -> Void) -> Int {
        final class Count { var value = 0 }
        let count = Count()
        withObservationTracking(read) { MainActor.assumeIsolated { count.value += 1 } }
        change()
        return count.value
    }

    @Test func aFilmThatStartsDoesNotEvaluateTheRootOfThePlayer() throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        let root = PlayerChromeView(session: session, embedsPages: false)
        #expect(evaluations({ _ = root.body }) { film(session); session.ui.chromeVisible.toggle(); session.ui.inspectorVisible = true; session.model.position = 700 } == 0)
    }

    @Test func theControlsWaitForTheCameraAndAreThenLaidOutOnce() throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session, ui = session.ui
        let views: [(String, () -> Void)] = [
            ("title", { _ = PlayerTitleBlock(session: session).body }), ("line", { _ = PlayerLine(session: session).body }),
            ("time", { _ = PlayerClock(session: session).body }), ("play", { _ = TransportPlayButton(session: session).body }),
            ("row", { _ = PlayerRow(session: session, playlist: session.controller.playlist, width: 1100).body }),
            ("words", { _ = PlayerWords(session: session, isNarrow: false).body })]
        for (name, read) in views {
            session.model.media = nil; session.model.phase = .idle; session.model.position = 0
            ui.holdControls()
            #expect(evaluations(read) { film(session); session.model.capabilities.canSeek.toggle(); session.model.position = 900 } == 0, "\(name) on the way")
            #expect(evaluations(read) { ui.releaseControls() } == 1, "\(name) on arrival")
            if name == "time" || name == "title" {
                #expect(evaluations(read) { session.model.position = 901; session.model.media = nil } == 1, "\(name) follows the film from then on")
            }
        }
        #expect(!ui.controlsWait())
        #expect(evaluations({ _ = ui.controlsWait() }) { ui.releaseControls() } == 0, "only what was held is released")
    }

    // MARK: Beside the list, and small windows

    private func live(streamer: String = "Fixture Streamer") -> FlayerLiveState {
        .init(platform: .init(id: "fixture", displayName: "Fixture", brandColorHex: 0), roomID: "room", roomTitle: "晴空物语", // l10n-ignore: fixture title
              streamer: streamer, viewerCount: 18_000, startedAt: Date(timeIntervalSinceNow: -11_220), latencySeconds: 2.4)
    }

    /// What is said in the middle stands in the part the list leaves.
    @Test func theMiddleStandsBesideAnOpenList() throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        let error = FlayerError(category: .network, message: "fixture message", detail: "HTTP 404", recoveries: [.retry, .chooseLowerQuality])
        for (width, phase): (CGFloat, FlayerPhase) in [(900, .failed(error)), (1180, .failed(error)), (900, .opening(.startingPlayback)), (900, .buffering(progress: nil)),
                                                       (900, .ended), (900, .paused), (640, .paused)] {
            session.model.phase = phase
            session.ui.inspectorVisible = true
            let stage = Stage(PlayerChromeView(session: session), size: CGSize(width: width, height: 600))
            defer { stage.close() }
            let middle = try #require(stage.frames["player.center"], "\(width) \(phase)"), left = width - PlayerListLayer.column(scale: 1)
            #expect(session.ui.inspectorVisible && middle.minX >= 0 && middle.maxX <= left, "\(width) \(phase): \(middle)")
            #expect(abs(middle.midX - left / 2) < 1, "\(width) \(phase): \(middle)")
        }
    }

    /// Without room beside it: what waits for an answer closes the list, and a list that is opened over it has the picture to itself.
    @Test func inANarrowWindowTheListOrTheMessageGivesWay() throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        let error = FlayerError(category: .network, message: "fixture message", detail: nil, recoveries: [.retry])
        let waiting: [FlayerPhase?] = [.failed(error), .ended, nil]   // nil: a broadcast that broke off
        for phase in waiting {
            film(session)
            session.model.live = phase == nil ? live() : nil
            session.ui.inspectorVisible = true
            let stage = Stage(PlayerChromeView(session: session), size: CGSize(width: 640, height: 600))
            defer { stage.close() }
            #expect(session.ui.inspectorVisible)
            if let phase { session.model.phase = phase } else { session.model.live?.isReconnecting = true }
            stage.settle()
            #expect(!session.ui.inspectorVisible && stage.frames["player.center"] != nil, "\(String(describing: phase))")
        }
        session.model.live = nil
        session.model.phase = .failed(error)
        let stage = Stage(PlayerChromeView(session: session), size: CGSize(width: 640, height: 600))
        defer { stage.close() }
        session.ui.toggleInspector(.live)
        stage.settle()
        #expect(session.ui.inspectorVisible, "opened from the button of the error it stays")
        // What is there reports its place anew when the room changes.
        func middle(height: CGFloat) -> CGRect? {
            stage.frames["player.center"] = nil
            stage.resize(CGSize(width: 640, height: height))
            return stage.frames["player.center"]
        }
        #expect(middle(height: 620) == nil && session.ui.inspectorVisible, "the list has the picture to itself")
        session.ui.toggleInspector()
        stage.settle()
        #expect(!session.ui.inspectorVisible && middle(height: 640) != nil, "and what was said is back")
        session.ui.toggleInspector(.live)
        stage.settle()
        session.model.phase = .buffering(progress: nil)
        stage.settle()
        #expect(session.ui.inspectorVisible, "buffering passes by itself")
    }

    /// The next film is chosen in the open list, and the window has no room beside it: the list stays while that film loads, and what is
    /// said of the load is there once the list closes. An error of that load is still said.
    @Test func inANarrowWindowTheListStaysWhileTheFilmChosenInItLoads() throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        session.ui.inspectorVisible = true
        let stage = Stage(PlayerChromeView(session: session), size: CGSize(width: 640, height: 600))
        defer { stage.close() }
        for phase: FlayerPhase in [.opening(.startingPlayback), .loading] {
            session.model.phase = phase
            stage.settle()
            #expect(session.ui.inspectorVisible && stage.frames["player.inspector"] != nil, "\(phase)")
        }
        session.controller.adoptOpenedItemForTesting(MediaSource(url: URL(fileURLWithPath: "/fixture/a.mkv")))
        session.model.phase = .playing
        stage.settle()
        #expect(session.awaitsFirstPicture && CenterIndicatorView.speaks(in: session) && CenterIndicatorView.demand(in: session) == .opening)
        #expect(session.ui.inspectorVisible, "it plays, and there is no picture yet")
        session.model.phase = .failed(.init(category: .network, message: "fixture message", detail: nil, recoveries: [.retry]))
        stage.settle()
        #expect(!session.ui.inspectorVisible && stage.frames["player.center"] != nil)
    }

    /// A list opens under the line of the title, which stays as it is; only in a low window the list has its place.
    @Test func theTitleStaysAsItIsOverAnOpenList() throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        session.model.media?.title = Array(repeating: "雾港的回声", count: 30).joined(separator: " ") // l10n-ignore: fixture title
        session.ui.inspectorTab = .chapters
        for (width, height): (CGFloat, CGFloat) in [(640, 600), (900, 720), (1180, 720), (640, 400)] {
            session.ui.inspectorVisible = false
            let stage = Stage(PlayerChromeView(session: session).background(Color.black), size: CGSize(width: width, height: height))
            defer { stage.close() }
            let alone = try #require(stage.frames["player.top.title"]), facts = try #require(stage.frames["player.top.badges"])
            #expect(alone.minX == RoomMetrics.playerBack.x + RoomMetrics.playerBackButton + RoomMetrics.playerTitleLead && alone.width > 300, "\(alone)")
            // It takes all the facts leave, in whole letters.
            #expect(abs(facts.minX - alone.maxX - RoomMetrics.playerTitleGap) < 1, "\(alone) \(facts)")
            #expect(facts.maxX <= width - RoomMetrics.playerMargin && facts.maxX > width - RoomMetrics.playerMargin - 24, "\(facts)")
            #expect(try titleIsSeen(stage, width: width))
            session.ui.inspectorVisible = true
            stage.settle()
            let list = try #require(stage.frames["player.inspector"])
            #expect(stage.frames["player.top.title"] == alone, "\(width)")
            #expect(try titleIsSeen(stage, width: width) == !PlayerListLayer.isLow(height), "\(width) \(height)")
            if !PlayerListLayer.isLow(height) { #expect(alone.maxY <= list.minY, "\(alone) \(list)") }
        }
    }

    /// Of a broadcast how many watch goes first, and only then the streamer's name is shortened.
    @Test func howManyWatchGoesBeforeTheNameIsShortened() throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        session.model.live = live(streamer: "A streamer with a very long name of many words")
        func parts(_ width: CGFloat) -> (name: CGFloat?, watching: CGFloat?) {
            let stage = Stage(PlayerTitleBlock(session: session), size: CGSize(width: width, height: 60))
            defer { stage.close() }
            return (stage.frames["player.top.fact.shortens"]?.width, stage.frames["player.top.fact.goes"]?.width)
        }
        let all = parts(1100), whole = try #require(all.name)
        #expect(all.watching != nil && whole > 150)
        var goneWithWholeName = false, goneWithShortName = false
        for width in stride(from: CGFloat(700), through: 200, by: -20) {
            let now = parts(width)
            guard let name = now.name else { #expect(now.watching == nil && goneWithShortName, "\(width)"); continue }
            if now.watching != nil { #expect(abs(name - whole) < 1 && !goneWithWholeName && !goneWithShortName, "\(width): \(now)") }
            else if abs(name - whole) < 1 { goneWithWholeName = true } else { goneWithShortName = true; #expect(name >= RoomMetrics.playerNameLeast - 1, "\(width): \(now)") }
        }
        #expect(goneWithWholeName && goneWithShortName)
    }

    /// Facts for which there is no room are not there at all; they do not lie on the name.
    @Test func factsWithoutRoomAreNotDrawnOverTheName() throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        session.model.media = .init(title: Array(repeating: "晴空物语", count: 30).joined(separator: " "), isAudioOnly: false, width: 3840, height: 2160, // l10n-ignore: fixture title
                                    hdr: .hdr10Plus, engine: .mpv, renderer: "fixture")
        var beside = 0, gone = 0
        for width in stride(from: CGFloat(900), through: 160, by: -20) {
            let stage = Stage(PlayerTitleBlock(session: session), size: CGSize(width: width, height: 60))
            defer { stage.close() }
            let title = try #require(stage.frames["player.top.title"], "\(width)")
            #expect(title.minX >= -0.5 && title.maxX <= width + 0.5, "\(width): \(title)")
            guard let facts = stage.frames["player.top.badges"] else {
                gone += 1
                #expect(title.width > width * 0.9, "\(width): the name has the whole line, \(title)")
                continue
            }
            beside += 1
            #expect(gone == 0 && facts.minX >= title.maxX + RoomMetrics.playerTitleGap - 1 && facts.maxX <= width + 0.5, "\(width): \(title) \(facts)")
        }
        #expect(beside > 5 && gone > 2, "\(beside) \(gone)")
    }

    /// In a low window the open list covers the row, which then has no stop for the keyboard; the focus that was in it goes to the player.
    @Test func theRowUnderTheListOfALowWindowTakesNoKeys() throws {
        struct Enabled: View {
            let told: (Bool) -> Void
            @Environment(\.isEnabled) private var isEnabled
            var body: some View { Color.clear.onChange(of: isEnabled, initial: true) { told(isEnabled) } }
        }
        final class Seen { var enabled: Bool?; var resigned = 0 }
        let fixture = try PlayerChromeFixture(), session = fixture.session, ui = session.ui, seen = Seen(), control = UUID()
        film(session)
        ui.inspectorTab = .chapters
        session.onWindowCommand = { if case .resignControlFocus = $0 { seen.resigned += 1 } }
        for covered in [false, true] {
            let stage = Stage(Enabled { seen.enabled = $0 }.modifier(PlayerRowCover(session: session, covered: covered)), size: CGSize(width: 200, height: 50))
            #expect(seen.enabled == !covered)
            stage.close()
        }
        // The player itself: low and high window, the focus in the row and on the way back above it.
        for (height, inRow, resigns): (CGFloat, Bool, Int) in [(268, true, 1), (268, false, 0), (700, true, 0)] {
            ui.inspectorVisible = false
            let stage = Stage(PlayerChromeView(session: session).environment(\.flayerKeyboardFocus, ui.keyboardFocus), size: CGSize(width: 640, height: height))
            defer { stage.close() }
            (inRow ? ui.rowFocus : ui.keyboardFocus).set(control, focused: true)
            #expect(ui.keyboardFocus.isActive && ui.rowFocus.isActive == inRow)
            seen.resigned = 0
            ui.inspectorVisible = true
            stage.settle()
            #expect(seen.resigned == resigns, "\(height) \(inRow): \(seen.resigned)")
            (inRow ? ui.rowFocus : ui.keyboardFocus).set(control, focused: false)
        }
    }

    /// A film in the widest shape leaves a window 268 high: the list has all of it, and its rows take their clicks.
    @Test func aLowWindowGivesTheListItsWholeHeight() async throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        session.model.chapters = (0..<12).map { .init(id: $0, title: "Chapter \($0)", start: Double($0) * 60) }
        for height: CGFloat in [268, 360] {
            session.ui.inspectorVisible = true
            session.ui.inspectorTab = .chapters
            let stage = Stage(PlayerChromeView(session: session), size: CGSize(width: 640, height: height))
            defer { stage.close() }
            let clip = try #require(stage.frames["player.inspector.clip"])
            #expect(clip.maxY == height && clip.minY < 16, "\(clip)")
            #expect(clip.height - RoomMetrics.playerListFadeTop - RoomMetrics.playerListFadeBottom >= 4 * RoomMetrics.playerListRow, "\(clip)")
            #expect(stage.frames["player.inspector.tab.subtitles"] != nil, "the row with 选项 is covered: the words are in the list")
            let scroll = try #require(stage.views(NSScrollView.self).first { ($0.documentView?.frame.height ?? 0) > $0.contentSize.height + 100 })
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 130)); scroll.reflectScrolledClipView(scroll.contentView)
            stage.settle()
            let rows = (0..<12).compactMap { stage.frames["player.chapter.\($0)"] }
                .filter { $0.minY >= clip.minY + RoomMetrics.playerListFadeTop && $0.maxY <= clip.maxY - 10 }
            #expect(rows.count >= 4, "\(rows)")
            // A click beside the rows would close the list; these are taken by the rows.
            for row in rows.prefix(4) {
                try await stage.click(CGPoint(x: row.midX, y: row.midY), wait: 3)
                #expect(session.ui.inspectorVisible)
            }
        }
    }

    /// The least a film's window can be: what stands in it is inside it and apart, in every language, at the largest text too.
    @Test func everythingStaysInsideTheSmallestWindows() throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        session.model.capabilities.canChangeRate = true
        session.model.capabilities.canPictureInPicture = true
        session.model.rate = 1.5
        session.ui.routePickerRevealed = true
        session.model.translationJobs = [FlayerTranslationJob(sourceName: "fixture.srt", engine: .apple, targetLanguage: "zh-Hans", mode: .translatedOnly,
                                                              completedSegments: 30, totalSegments: 100, state: .running)]
        for language in FlayerL10n.Language.allCases {
            try FlayerL10n.$override.withValue(language) {
                for kind in ["film", "live", "window"] {
                    film(session)
                    session.model.position = 12_345; session.model.duration = kind == "live" ? nil : 36_000
                    session.model.capabilities.canSeek = kind != "live"
                    session.model.live = kind == "film" ? nil : live(streamer: "A streamer with a very long name of many words")
                    for scale: CGFloat in [1, 1.5] {
                        for size in [CGSize(width: 320, height: 140), CGSize(width: 320, height: 180), CGSize(width: 420, height: 236), CGSize(width: 640, height: 268)] {
                            let stage = Stage(PlayerChromeView(session: session), size: size, textScale: scale)
                            defer { stage.close() }
                            let label = "\(language) \(kind) \(scale) \(size)", frames = stage.frames
                            for id in ["player.transport.play", "player.transport.fullscreen", "player.top.back"] { #expect(frames[id] != nil, "\(label) \(id)") }
                            #expect(frames["player.transport.options"] != nil || frames["player.transport.word.subtitles"] != nil, "\(label)")
                            // The time goes last of all, and only from the very narrowest.
                            if kind != "live", size.width > 320 { #expect(frames["player.transport.elapsed"] != nil, "\(label)") }
                            if kind == "live" { #expect((frames["player.transport.live"]?.width ?? 0) >= RoomMetrics.playerLiveShort - 0.5, "\(label)") }
                            let parts = frames.filter { $0.key.hasPrefix("player.transport.") && !["bar", "line", "scrubber", "liveLine"].contains(String($0.key.dropFirst(17))) }
                            for (id, part) in parts { #expect(part.minX >= -0.5 && part.maxX <= size.width + 0.5 && part.maxY <= size.height + 0.5, "\(label) \(id) \(part)") }
                            let row = parts.values.sorted { $0.minX < $1.minX }
                            for (left, right) in zip(row, row.dropFirst()) { #expect(left.maxX <= right.minX + 0.5, "\(label) \(parts)") }
                            let line = try #require(frames["player.transport.line"]), back = try #require(frames["player.top.back"])
                            #expect(line.minY >= back.maxY - 0.5, "\(label) \(line) \(back)")
                            // The title is there in all of them, beside the button and over the line, and what the translation says as well.
                            let title = try #require(frames["player.top.title"]), note = try #require(frames["player.top.translation"])
                            #expect(title.minX >= back.maxX + RoomMetrics.playerTitleLead - 0.5 && title.width > 40 && title.maxX <= note.minX, "\(label) \(title) \(note)")
                            for part in [title, note, frames["player.top.badges"]].compactMap({ $0 }) {
                                #expect(part.maxX <= size.width - RoomMetrics.playerMargin + 0.5 && part.minY >= -0.5 && part.maxY <= line.minY + 0.5, "\(label) \(part) \(line)")
                            }
                        }
                    }
                }
            }
        }
    }

    /// What is said at the upper left begins under the line of the title, in a window and in full screen, at the largest text too.
    @Test func aNoticeNeverLiesOnTheTitle() throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        defer { session.ui.isFullscreen = false }
        for (size, isFullscreen) in [(CGSize(width: 640, height: 268), false), (CGSize(width: 1180, height: 664), false), (CGSize(width: 1470, height: 924), true)] {
            for scale: CGFloat in [1, 1.5] {
                session.ui.isFullscreen = isFullscreen
                let stage = Stage(PlayerChromeView(session: session).background(Color.black), size: size, textScale: scale)
                defer { stage.close() }
                // It comes while the film plays: what was said before a film came up belongs to the one before.
                session.ui.showActionNotice(FlayerActionNoticeItem(symbol: "forward", text: "fixture", actionTitle: "Undo", action: .openLinePanel,
                                                                   deadline: Date(timeIntervalSinceNow: 60), pausesOnHover: false))
                stage.settle()
                let title = try #require(stage.frames["player.top.title"]), back = try #require(stage.frames["player.top.back"])
                let notice = try #require(stage.frames["player.notice"])
                #expect(abs(title.midY - back.midY) < 4, "\(size) \(scale): \(title) \(back)")
                #expect(title.maxY <= notice.minY && title.maxY <= FlayerMetrics.osdTopInset, "\(size) \(scale): \(title) \(notice)")
                #expect(try titleIsSeen(stage, width: size.width), "\(size) \(scale)")
            }
        }
    }

    /// The words lie on the picture: a press on them is one on the picture.
    @Test func aPressOnTheTitleIsOneOnThePicture() async throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        final class Orders { var full = 0 }
        let orders = Orders()
        session.onToggleFullscreen = { orders.full += 1 }
        let stage = Stage(PlayerChromeView(session: session), size: CGSize(width: 1100, height: 700))
        defer { stage.close() }
        // A double tap posts an event to the application; without an event loop of its own that ends the whole test process.
        let post = try #require(class_getInstanceMethod(NSApplication.self, #selector(NSApplication.postEvent(_:atStart:))))
        let nothing: @convention(block) (AnyObject, NSEvent, Bool) -> Void = { _, _, _ in }
        let original = method_setImplementation(post, imp_implementationWithBlock(nothing))
        defer { method_setImplementation(post, original) }
        let title = try #require(stage.frames["player.top.title"])
        for point in [CGPoint(x: title.midX, y: title.midY), CGPoint(x: 700, y: title.midY)] {
            orders.full = 0
            // Nothing between the two presses: a Mac that is busy there would make two single ones of them.
            try await stage.click(point, wait: 0)
            try await stage.click(point, clickCount: 2)
            try await stage.wait { orders.full > 0 }
            #expect(orders.full == 1, "\(point)")
        }
        // On the way into the film and out of it the picture takes no press, and neither do they.
        orders.full = 0
        let wanted = session.controller.userWantsPlayback
        for move in [RoomMove.entering, .leaving] {
            session.ui.roomMove = move
            try await stage.click(CGPoint(x: title.midX, y: title.midY), wait: 1)
            try await stage.click(CGPoint(x: title.midX, y: title.midY), clickCount: 2)
            try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval))
            session.pictureClicked(twice: false)
            session.pictureClicked(twice: true)
            #expect(orders.full == 0 && session.controller.userWantsPlayback == wanted, "\(move)")
        }
        session.ui.roomMove = nil
        session.pictureClicked(twice: true)
        #expect(orders.full == 1)
    }

    /// Hidden controls would take the words from under the pointer: over them it holds them, over the picture it does not.
    @Test func thePointerOverTheTitleKeepsTheControls() async throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        let stage = Stage(PlayerChromeView(session: session), size: CGSize(width: 1100, height: 700))
        defer { stage.close() }
        let title = try #require(stage.frames["player.top.title"])
        for _ in 0..<2 {
            try await stage.hover(CGPoint(x: title.midX, y: title.midY))
            try await stage.wait { session.ui.pointerInsideChrome }
            try await stage.hover(CGPoint(x: 550, y: 300))
            try await stage.wait { !session.ui.pointerInsideChrome }
        }
    }

    // MARK: The row

    @Test func previousAndNextStandOutsideTheSeekButtonsAndTheOneThatLeadsNowhereIsDimmed() async throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session, playlist = session.controller.playlist
        film(session)
        final class Played { var names: [String] = [] }
        let played = Played()
        let stage = Stage(PlayerChromeView(session: session).background(Color.black), size: CGSize(width: 1100, height: 700))
        defer { stage.close() }
        #expect(stage.frames["player.transport.previous"] == nil && stage.frames["player.transport.next"] == nil, "a film on its own has neither")
        playlist.add(contentsOf: ["a", "b", "c"].map { MediaSource(url: URL(fileURLWithPath: "/fixture/\($0).mkv")) })
        playlist.onRequestPlay = { played.names.append($0.url.lastPathComponent) }
        stage.settle()
        let ids = ["previous", "seekBack", "play", "seekForward", "next", "elapsed", "volume"]
        let row = try ids.map { try #require(stage.frames["player.transport." + $0], "\($0)") }
        for (left, right) in zip(row, row.dropFirst()) { #expect(left.maxX <= right.minX + 0.5, "\(ids) \(row)") }
        /// How light the sign is drawn.
        func light(_ frame: CGRect) throws -> Double {
            let rep = try stage.bitmap(), scale = CGFloat(rep.pixelsWide) / 1100
            return (Int(frame.minX * scale)..<Int(frame.maxX * scale)).flatMap { x in
                (Int(frame.minY * scale)..<Int(frame.maxY * scale)).map { Stage<EmptyView>.red(rep, x, $0) ?? 0 } }.max() ?? 0
        }
        // At the first: only forwards. In the middle: both. At the last: only back.
        for (index, back, forth) in [(0, false, true), (1, true, true), (2, true, false)] {
            playlist.play(at: index)
            stage.settle()
            #expect(try (light(row[0]) > 0.8) == back && (light(row[4]) > 0.8) == forth, "\(index)")
            #expect(stage.frames["player.transport.previous"] == row[0] && stage.frames["player.transport.next"] == row[4], "both keep their places")
            played.names = []
            try await stage.click(CGPoint(x: row[0].midX, y: row[0].midY))
            #expect(played.names == (back ? [["a", "b", "c"][index - 1] + ".mkv"] : []), "\(index)")
            playlist.play(at: index)
            played.names = []
            try await stage.click(CGPoint(x: row[4].midX, y: row[4].midY))
            #expect(played.names == (forth ? [["a", "b", "c"][index + 1] + ".mkv"] : []), "\(index)")
        }
    }

    /// A press mutes; the bar comes out to the right, into the empty part of the row, and nothing else moves.
    @Test func theSpeakerMutesAndItsBarComesOutWithoutMovingAnything() async throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        session.controller.setVolume(0.5)
        for width: CGFloat in [1100, 760] {
            let stage = Stage(PlayerChromeView(session: session), size: CGSize(width: width, height: 700))
            defer { stage.close() }
            func others() -> [String: CGRect] { stage.frames.filter { $0.key.hasPrefix("player.transport.") && $0.key != "player.transport.volumeRoom" } }
            let speaker = try #require(stage.frames["player.transport.volume"]), before = others()
            #expect(stage.frames["player.transport.volumeRoom"]?.width == 0)
            /// Whether the wheel there is heard by the player itself, which sets the volume with it (`FlayerChromeHostingView.scrollHandler`).
            func wheelIsThePlayers(_ rect: CGRect) -> Bool { stage.host.hitTest(NSPoint(x: rect.midX, y: 700 - rect.midY)) === stage.host }
            #expect(wheelIsThePlayers(speaker))
            try await stage.hover(CGPoint(x: speaker.midX, y: speaker.midY))
            try await stage.wait { (stage.frames["player.transport.volumeRoom"]?.width ?? 0) > 0 }
            let room = try #require(stage.frames["player.transport.volumeRoom"]), bar = try #require(stage.frames["player.volume.bar"])
            #expect(bar.width == (width == 1100 ? RoomMetrics.playerVolumeBar : bar.width) && bar.width >= RoomMetrics.playerVolumeLeast, "\(bar)")
            #expect(room.minX == speaker.maxX && room.width == bar.width + 2 * RoomMetrics.playerVolumeEnd && others() == before, "\(room) \(bar)")
            #expect(wheelIsThePlayers(bar))
            let after = before.filter { $0.value.minX >= speaker.maxX - 0.5 && !["bar", "line", "scrubber"].contains(String($0.key.dropFirst(17))) }
            #expect(!after.isEmpty && after.allSatisfy { $0.value.minX >= room.maxX - 0.5 }, "it covers nothing: \(room) \(after)")
            // On the bar it stays, and a press sets the volume, a little above or below the track as well.
            for (part, off): (CGFloat, CGFloat) in [(0.5, 0), (0.25, 14), (0.75, -14)] {
                let point = CGPoint(x: bar.minX + bar.width * part, y: bar.midY + off)
                try await stage.hover(point)
                #expect(stage.frames["player.transport.volumeRoom"] == room)
                try await stage.click(point, wait: 0)
                try await stage.wait { abs(session.model.volume - 2 * Double(part)) < 0.05 }
                #expect(abs(session.model.volume - 2 * Double(part)) < 0.05, "\(part): \(session.model.volume)")
            }
            try await stage.click(CGPoint(x: speaker.midX, y: speaker.midY))
            try await stage.wait { session.model.isMuted }
            #expect(session.model.isMuted)
            try await stage.click(CGPoint(x: bar.midX, y: bar.midY), wait: 0)
            try await stage.wait { !session.model.isMuted }
            #expect(!session.model.isMuted && abs(session.model.volume - 1) < 0.05, "a volume that is set is heard")
            try await stage.hover(CGPoint(x: width / 2, y: 300))
            try await stage.wait { stage.frames["player.transport.volumeRoom"]?.width == 0 }
            #expect(stage.frames["player.transport.volumeRoom"]?.width == 0, "it goes with the pointer")
        }
    }

    /// With the bar held the pointer may be anywhere: it follows, and only when it is let go it closes.
    @Test func aHeldVolumeBarStaysWhereverThePointerGoes() async throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        session.controller.setVolume(1)
        let stage = Stage(PlayerChromeView(session: session), size: CGSize(width: 1100, height: 700))
        defer { stage.close() }
        let speaker = try #require(stage.frames["player.transport.volume"])
        try await stage.hover(CGPoint(x: speaker.midX, y: speaker.midY))
        try await stage.wait { (stage.frames["player.transport.volumeRoom"]?.width ?? 0) > 0 }
        let bar = try #require(stage.frames["player.volume.bar"]), room = try #require(stage.frames["player.transport.volumeRoom"])
        #expect(room.width > bar.width)
        try await stage.drag(.leftMouseDown, to: CGPoint(x: bar.midX, y: bar.midY))
        for (point, volume): (CGPoint, Double) in [(CGPoint(x: bar.maxX + 200, y: bar.midY), 2), (CGPoint(x: bar.minX + bar.width / 4, y: 200), 0.5), (CGPoint(x: 5, y: 5), 0)] {
            try await stage.drag(.leftMouseDragged, to: point)
            try await stage.hover(point)
            try await stage.wait { abs(session.model.volume - volume) < 0.05 }
            #expect(abs(session.model.volume - volume) < 0.05 && stage.frames["player.transport.volumeRoom"] == room, "\(point) \(session.model.volume)")
        }
        try await stage.drag(.leftMouseUp, to: CGPoint(x: 5, y: 5))
        try await stage.wait { stage.frames["player.transport.volumeRoom"]?.width == 0 }
        #expect(stage.frames["player.transport.volumeRoom"]?.width == 0)
    }

    /// The window gets narrow while the bar is held, and the row has no room for it: when it is wide again nobody holds it any more.
    @Test func aBarThatWentWhileItWasHeldComesBackClosed() async throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        session.controller.setVolume(1)
        let stage = Stage(PlayerChromeView(session: session), size: CGSize(width: 1100, height: 700))
        defer { stage.close() }
        let speaker = try #require(stage.frames["player.transport.volume"])
        try await stage.hover(CGPoint(x: speaker.midX, y: speaker.midY))
        try await stage.wait { (stage.frames["player.transport.volumeRoom"]?.width ?? 0) > 0 }
        let bar = try #require(stage.frames["player.volume.bar"])
        try await stage.drag(.leftMouseDown, to: CGPoint(x: bar.midX, y: bar.midY))
        try await stage.drag(.leftMouseDragged, to: CGPoint(x: 550, y: 300))
        try await stage.hover(CGPoint(x: 550, y: 300))
        #expect((stage.frames["player.transport.volumeRoom"]?.width ?? 0) > 0, "it is held")
        stage.frames["player.transport.volumeRoom"] = nil
        stage.resize(CGSize(width: 640, height: 700))
        #expect(stage.frames["player.transport.volumeRoom"] == nil && stage.frames["player.transport.volume"] != nil, "no room for it here")
        stage.resize(CGSize(width: 1100, height: 700))
        #expect(stage.frames["player.transport.volumeRoom"]?.width == 0)
        try await stage.drag(.leftMouseUp, to: CGPoint(x: 550, y: 300))
        #expect(stage.frames["player.transport.volumeRoom"]?.width == 0)
    }

    /// A focus the keyboard brought to the speaker or to its bar has the bar out, one the mouse left there has not; the window hears of both.
    /// (Tab itself reaches a button only where the system's keyboard navigation is on, which a test cannot say.)
    @Test func aFocusOfTheKeyboardOnTheSpeakerHasItsBarOut() {
        let voiceOver = FlayerKeyboardFocus.voiceOverEnabled
        FlayerKeyboardFocus.voiceOverEnabled = { false }
        defer { FlayerKeyboardFocus.voiceOverEnabled = voiceOver }
        let window = FlayerKeyboardFocus(), own = FlayerKeyboardFocus(), isOut = FlayerLocal(false), speaker = UUID(), bar = UUID()
        PlayerVolume.listen(to: own, in: window, telling: isOut)
        window.setFocusMovedByKeyboard(false)
        own.set(speaker, focused: true)
        #expect(!isOut.value && window.isActive && !window.holdsKeys)
        own.set(speaker, focused: false)
        #expect(!isOut.value && !window.isActive)
        window.setFocusMovedByKeyboard(true)
        own.set(speaker, focused: true)
        #expect(isOut.value && window.holdsKeys)
        own.set(bar, focused: true)
        own.set(speaker, focused: false)
        #expect(isOut.value && window.holdsKeys, "from the speaker into the bar")
        own.set(bar, focused: false)
        #expect(!isOut.value && !window.isActive)
    }

    @Test func theWavesOfTheSpeakerFollowTheVolume() throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        func children<T>(_ type: T.Type, in value: Any, depth: Int = 0) -> [T] {
            if let value = value as? T { return [value] }
            return depth > 40 ? [] : Mirror(reflecting: value).children.flatMap { children(type, in: $0.value, depth: depth + 1) }
        }
        for (volume, isMuted) in [(0.25, false), (1, false), (2, false), (1, true)] {
            session.model.volume = volume; session.model.isMuted = isMuted
            let sign = try #require(children(PlayerSign.self, in: PlayerVolume(session: session, bar: 80).body).first)
            #expect(sign.symbol == FlayerVolumeGlyph.symbol(volume: volume, isMuted: isMuted) && sign.variableValue == FlayerVolumeGlyph.variableValue(volume: volume, isMuted: isMuted))
            #expect(sign.label == (isMuted ? FL("取消静音") : FL("静音")))
            #expect(children(FlayerSlider.self, in: PlayerVolume(session: session, bar: 80).body).first?.range == 0...2)
            #expect(children(FlayerSlider.self, in: PlayerVolume(session: session, bar: 0).body).isEmpty)
        }
        // And they are drawn so: the louder, the more of them are lit.
        session.model.isMuted = false
        let lit = try [0.25, 0.5, 2].map { volume -> Int in
            session.model.volume = volume
            let stage = Stage(PlayerVolume(session: session, bar: 0).background(Color.black), size: CGSize(width: 60, height: 60))
            defer { stage.close() }
            let rep = try stage.bitmap()
            return (0..<rep.pixelsWide).reduce(0) { sum, x in sum + (0..<rep.pixelsHigh).filter { (Stage<EmptyView>.red(rep, x, $0) ?? 0) > 0.8 }.count }
        }
        #expect(lit[0] > 0 && lit[0] < lit[1] && lit[1] < lit[2], "\(lit)")
    }

    // MARK: Leaving, hiding, coming back

    @Test func theMiniWindowHidesTheSystemsButtonsAndGivesThemBack() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = controller.session, window = try #require(controller.window)
        film(session)
        session.ui.releaseControls()
        let container = try #require(window.standardWindowButton(.closeButton)?.superview)
        func settle() async { for _ in 0..<80 { await Task.yield() }; _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.6)) }
        await settle()
        #expect(!container.isHidden && container.alphaValue > 0.99)
        session.onWindowCommand?(.toggleMini)
        await settle()
        #expect(session.ui.isMiniMode && container.isHidden)
        // The next film is being opened: there is none for a moment, and the cross of the mini window is still in that corner.
        session.model.media = nil
        session.model.phase = .opening(.startingPlayback)
        await settle()
        #expect(session.hasMedia && container.isHidden)
        film(session)
        await settle()
        #expect(container.isHidden)
        session.ui.inspectorVisible = true   // a command that opens a list there
        session.onWindowCommand?(.toggleMini)
        await settle()
        #expect(!session.ui.isMiniMode && !container.isHidden && container.alphaValue > 0.99 && !session.ui.inspectorVisible)
        session.onWindowCommand?(.toggleMini)
        await settle()
        final class Closed { var count = 0 }
        let closed = Closed()
        let token = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: nil) { _ in MainActor.assumeIsolated { closed.count += 1 } }
        window.performClose(nil)   // what the cross of the mini window asks for
        #expect(closed.count == 1, "it closes without the system's own button")
        NotificationCenter.default.removeObserver(token)
        await c.shutdown(); c.library.close()
    }

    /// The first picture comes late and the camera still holds the controls: the system's buttons do not come before them.
    @Test func theSystemsButtonsWaitForTheControls() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = controller.session, ui = session.ui
        let container = try #require(controller.window?.standardWindowButton(.closeButton)?.superview)
        func settle() async { for _ in 0..<80 { await Task.yield() }; _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.6)) }
        film(session)
        await settle()
        #expect(!ui.controlsHeld && session.controlsShown && container.alphaValue > 0.99)
        ui.holdControls()
        session.model.media?.title = "星环战记" // l10n-ignore: fixture title
        await settle()
        #expect(ui.controlsHeld && session.controlsShown && container.alphaValue < 0.01, "\(container.alphaValue)")
        ui.releaseControls()
        session.model.media?.title = "时轨之门" // l10n-ignore: fixture title
        await settle()
        #expect(container.alphaValue > 0.99, "\(container.alphaValue)")
        await c.shutdown(); c.library.close()
    }

    @Test func leavingTheFilmClosesTheListAndTheNextItemDoesNot() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = controller.session, ui = session.ui
        film(session)
        ui.inspectorVisible = true
        session.model.media = .init(title: "星环战记", isAudioOnly: false, engine: .mpv, renderer: "fixture") // l10n-ignore: fixture title
        for _ in 0..<50 { await Task.yield() }
        #expect(ui.inspectorVisible && session.listShown, "one item after the other")
        session.leavePlayback()
        #expect(!ui.inspectorVisible)
        // Something opened it with nothing playing: it is not on screen, and Esc is not for it.
        ui.inspectorVisible = true
        #expect(!session.hasMedia && !session.listShown)
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                                   characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        _ = controller.handleKey(escape)
        #expect(ui.inspectorVisible, "the key was not spent on a list nobody sees")
        await c.shutdown(); c.library.close()
    }

    /// With the real clock: an open list keeps the controls, a list the mini window does not show does not.
    @Test func theRealTimerKeepsTheControlsOnlyWhileAListIsSeen() async throws {
        for (list, mini, stays) in [(false, false, false), (true, false, true), (true, true, false)] {
            let ui = FlayerUIState(options: FlayerUIOptions())
            ui.isPlaying = { true }
            ui.isMiniMode = mini
            ui.inspectorVisible = list
            ui.noteActivity()
            try await Task.sleep(for: .seconds(FlayerMotion.chromeIdleDelay + 0.5))
            #expect(ui.chromeVisible == stays, "list \(list), mini \(mini)")
            if stays {
                ui.inspectorVisible = false
                try await Task.sleep(for: .seconds(FlayerMotion.chromeIdleDelay + 0.5))
                #expect(!ui.chromeVisible, "closed, they get their time and go")
            }
        }
    }

    /// The line or the volume is held with the pointer outside the controls: they stay until it is let go, and then get their time.
    @Test func theControlsStayWhileTheButtonOfTheMouseIsDown() async throws {
        let ui = FlayerUIState(options: FlayerUIOptions())
        final class Mouse { var isDown = true }
        let mouse = Mouse()
        ui.isPlaying = { true }
        ui.isPressed = { mouse.isDown }
        ui.noteActivity()
        try await Task.sleep(for: .seconds(FlayerMotion.chromeIdleDelay + 0.5))
        #expect(ui.chromeVisible)
        mouse.isDown = false
        try await Task.sleep(for: .seconds(FlayerMotion.chromeIdleDelay + 0.5))
        #expect(!ui.chromeVisible)
    }

    /// The player asks the system for the left button, and only for that one.
    @Test func theLeftButtonOfTheMouseIsTheOneThatHolds() throws {
        let fixture = try PlayerChromeFixture()
        final class Mouse { var buttons = 0 }
        let mouse = Mouse()
        let getter = try #require(class_getClassMethod(NSEvent.self, #selector(getter: NSEvent.pressedMouseButtons)))
        let answer: @convention(block) (AnyObject) -> Int = { _ in mouse.buttons }
        let original = method_setImplementation(getter, imp_implementationWithBlock(answer))
        defer { method_setImplementation(getter, original) }
        for (buttons, holds) in [(0, false), (1, true), (2, false), (3, true), (4, false)] {
            mouse.buttons = buttons
            #expect(fixture.session.ui.isPressed() == holds, "\(buttons)")
        }
    }

    /// Nothing that lay under the pointer when a dialog came up may hold the controls for ever.
    @Test func whatWasUnderThePointerDoesNotHoldTheControlsAfterADialog() async throws {
        let ui = FlayerUIState(options: FlayerUIOptions())
        ui.isPlaying = { true }
        ui.pointerInsideChrome = true
        ui.overlay = .palette
        ui.overlay = .none
        #expect(!ui.pointerInsideChrome)
        try await Task.sleep(for: .seconds(FlayerMotion.chromeIdleDelay + 0.5))
        #expect(!ui.chromeVisible)
        ui.pointerInsideChrome = true; ui.inspectorVisible = true
        ui.filmWasLeft()
        #expect(!ui.pointerInsideChrome && !ui.inspectorVisible)
    }

    /// The first click of a double click closes the list; the second lies over the film and is not for it. With the window's own monitor
    /// and presses as the system counts them, however late either is answered.
    @Test func aDoubleClickBesideTheRowsDoesNotReachTheFilm() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = controller.session, window = try #require(controller.window)
        film(session)
        session.ui.releaseControls()
        session.ui.inspectorTab = .chapters
        session.ui.inspectorVisible = true
        // The window notices the film: until then the light is on the room.
        for _ in 0..<80 { await Task.yield() }
        _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.6))
        try #require(session.ui.roomMove == nil && session.ui.roomLights.current.player == 1 && session.listShown)
        let stage = Stage(PlayerChromeView(session: session, embedsPages: false), size: CGSize(width: 1100, height: 700))
        defer { stage.close() }
        let list = try #require(stage.frames["player.inspector"]), place = CGPoint(x: list.midX, y: 90)
        /// Whether the press went on into the window.
        func click(_ count: Int) async throws -> Bool {
            try await stage.click(place, clickCount: count) { controller.handleMonitored($0, in: window) }
        }
        func press(_ count: Int) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: place.x, y: 700 - place.y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1))
        }
        for pause in [0, NSEvent.doubleClickInterval + 0.2] {
            session.ui.inspectorVisible = true
            stage.settle()
            #expect(try await click(1), "the first is the list's")
            try #require(!session.ui.inspectorVisible && session.hasMedia, "it closed the list")
            try await Task.sleep(for: .seconds(pause))   // a main thread that was busy
            #expect(try await !click(2), "the second is taken, after \(pause)")
            #expect(try await !click(3))
            // Later clicks are the film's again: one on its own, and a real double click.
            for count in [1, 1, 2] { #expect(controller.handleMonitored(try press(count), in: window) != nil, "\(count)") }
        }
        // Opened again in between, a press belongs to the list.
        session.ui.closeListByClick()
        session.ui.inspectorVisible = true
        #expect(controller.handleMonitored(try press(2), in: window) != nil)
        await c.shutdown(); c.library.close()
    }

    /// Under a dialog the list is only out of sight: the same field, with what was typed in it.
    @Test func aDialogDoesNotThrowAwayWhatTheListHeld() throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        session.ui.inspectorVisible = true
        session.ui.inspectorTab = .playlist
        let stage = Stage(PlayerChromeView(session: session), size: CGSize(width: 1100, height: 700))
        defer { stage.close() }
        let field = try #require(stage.views(NSTextField.self).first { $0.isEditable })
        for overlay in [FlayerOverlay.subtitleBrowser, .translate] {
            session.ui.overlay = overlay
            stage.settle()
            #expect(!session.listShown && session.listIsOpen)
            #expect(stage.views(NSTextField.self).contains { $0 === field }, "still built")
            session.ui.overlay = .none
            stage.settle()
            #expect(stage.views(NSTextField.self).contains { $0 === field } && session.listShown)
        }
    }

    @Test func escapeInTheSearchFieldEmptiesItAndThenClosesTheList() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = controller.session, window = try #require(controller.window)
        film(session)
        session.ui.releaseControls()
        session.ui.inspectorVisible = true
        session.ui.inspectorTab = .playlist
        func settle() { for _ in 0..<6 { window.contentView?.layoutSubtreeIfNeeded(); _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.03)) } }
        for _ in 0..<50 { await Task.yield() }
        settle()
        func find(_ node: NSView) -> NSTextField? { (node as? NSTextField).flatMap { $0.isEditable ? $0 : nil } ?? node.subviews.lazy.compactMap(find).first }
        let field = try #require(window.contentView.flatMap(find))
        #expect(window.makeFirstResponder(field))
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.insertText("abc", replacementRange: NSRange(location: 0, length: 0))
        settle()
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                   characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        editor.setMarkedText("x", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 3, length: 0))
        #expect(controller.handleMonitored(escape, in: window) != nil && session.ui.inspectorVisible, "the input method's own")
        editor.unmarkText()
        #expect(controller.handleMonitored(escape, in: window) == nil)
        #expect(session.ui.inspectorVisible && editor.string.isEmpty, "\(editor.string)")
        #expect(controller.handleMonitored(escape, in: window) == nil)
        #expect(!session.ui.inspectorVisible && session.hasMedia)
        await c.shutdown(); c.library.close()
    }

    /// Hidden controls do not follow the film: it reports its position some twenty times a second.
    @Test func hiddenControlsDoNotFollowThePosition() throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session, ui = session.ui
        film(session)
        session.model.abLoop.start = 10
        session.model.chapters = [.init(id: 0, title: "a", start: 0)]
        let views: [(String, () -> Void)] = [
            ("line", { _ = ScrubberView(session: session).body }), ("clock", { _ = PlayerClock(session: session).body }),
            ("title", { _ = PlayerTitleBlock(session: session).body }), ("play", { _ = TransportPlayButton(session: session).body }),
            ("row", { _ = PlayerRow(session: session, playlist: session.controller.playlist, width: 1100).body }), ("volume", { _ = PlayerVolume(session: session, bar: 80).body }),
            ("loop", { _ = ChaptersTab(session: session).body }), ("huds", { _ = PlayerHUDs(session: session).body })]
        let follow: Set<String> = ["line", "clock", "loop"]
        for (name, read) in views {
            ui.chromeVisible = true
            #expect(evaluations(read) { session.model.position += 1 } == (follow.contains(name) ? 1 : 0), "\(name) while seen")
            ui.chromeVisible = false
            #expect(evaluations(read) { session.model.position += 1; session.model.bufferedRanges = [0...session.model.position] } == 0, "\(name) while hidden")
        }
        // The evaluation that shows them has the newest state at once.
        session.model.position = 777
        #expect(session.playhead().position != 777)
        #expect(evaluations({ _ = PlayerClock(session: session).body }) { ui.chromeVisible = true } == 1)
        #expect(session.playhead().position == 777 && session.playhead().buffered == [0...session.model.bufferedRanges[0].upperBound])
        // A broadcast: at its newest picture, behind it, and one without a length.
        let liveViews: [(String, () -> Void)] = [
            ("line", { _ = PlayerLine(session: session).body }), ("row", { _ = PlayerRow(session: session, playlist: session.controller.playlist, width: 1100).body }),
            ("state", { _ = LiveTimelineView(session: session).body }), ("back", { _ = PlayerBackToLive(session: session).body })]
        session.model.live = live()
        session.model.seekableRange = 0...1000
        for (name, position, duration): (String, Double, Double?) in [("newest", 999.5, 1000), ("behind", 300, 1000), ("no length", 300, nil), ("no length, newest", 999.5, nil)] {
            session.model.duration = duration
            for (part, read) in liveViews where duration == nil || part != "line" {
                ui.chromeVisible = true
                session.model.position = position
                #expect(evaluations(read) { session.model.position += 0.1 } == 1, "\(name): \(part) while seen")
                ui.chromeVisible = false
                #expect(evaluations(read) { session.model.position += 0.1; session.model.seekableRange = 0...1000 } == 0, "\(name): \(part) while hidden")
            }
        }
        #expect(!session.liveIsBehindAsSeen())
        session.model.position = 300
        #expect(!session.liveIsBehindAsSeen() && session.liveIsBehind)
        ui.chromeVisible = true
        #expect(session.liveIsBehindAsSeen(), "the newest state when they show")
        // Behind a dialog they are hidden as well.
        ui.overlay = .palette
        #expect(evaluations({ _ = PlayerClock(session: session).body }) { session.model.position = 778 } == 0)
    }

    // MARK: What the lists hold

    /// Everything that left the bar is in a list, and at the place the page plan gives it.
    @Test func theListsHoldWhatLeftTheBar() throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        session.model.capabilities.canPictureInPicture = true
        session.model.capabilities.canChangeRate = true
        session.ui.inspectorVisible = true
        func frames(_ tab: FlayerInspectorTab) -> [String: CGRect] {
            session.ui.inspectorTab = tab
            let stage = Stage(PlayerChromeView(session: session), size: CGSize(width: 1100, height: 700))
            defer { stage.close() }
            return stage.frames
        }
        for (tab, ids): (FlayerInspectorTab, [String]) in [(.playlist, ["player.playlist.previous", "player.playlist.next"]),
                                                          (.audio, ["player.audio.volume", "player.audio.airPlay"]),
                                                          (.video, ["player.video.snapshot", "player.video.pip"])] {
            let found = frames(tab)
            for id in ids { #expect((found[id]?.height ?? 0) > 20, "\(id)") }
        }
        let video = frames(.video)
        let order = try ["speed.1.0", "look", "shape", "shaders", "snapshot", "engine", "info"].map { try #require(video["player.video." + $0], "\($0)").minY }
        #expect(order == order.sorted(), "\(order)")
        session.model.live = live()
        #expect((frames(.live)["player.live.back"]?.height ?? 0) > 20)
    }

    @Test func theVolumeRowMutesAndSets() throws {
        let source = VolumeControl(session: try PlayerChromeFixture().session)
        func children<T>(_ type: T.Type, in value: Any, depth: Int = 0) -> [T] {
            if let value = value as? T { return [value] }
            return depth > 40 ? [] : Mirror(reflecting: value).children.flatMap { children(type, in: $0.value, depth: depth + 1) }
        }
        let body = source.body
        #expect(children(FlayerIconButton.self, in: body).count == 1 && children(FlayerSlider.self, in: body).first?.range == 0...2)
    }

    /// Five speeds one press away, the others and the series' own behind the sign at the end: none is missing.
    @Test func theSpeedsAreALineOfWordsAndNoneIsMissing() async throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        #expect(SpeedWords.rates == [0.75, 1, 1.25, 1.5, 2])
        #expect((SpeedWords.rates + SpeedMenu(session: session, isRest: true).offered).sorted() == SpeedMenu.rates)
        film(session)
        session.model.capabilities.canChangeRate = true
        session.ui.inspectorVisible = true
        session.ui.inspectorTab = .video
        for scale: CGFloat in [1, 1.5] {
            let stage = Stage(PlayerChromeView(session: session), size: CGSize(width: 1100, height: 700), textScale: scale)
            defer { stage.close() }
            let words = try SpeedWords.rates.map { try #require(stage.frames["player.video.speed.\($0)"]) }, more = try #require(stage.frames["player.video.speed.more"])
            let list = try #require(stage.frames["player.inspector"])
            #expect(Set(words.map(\.midY)).count == 1 && (words.last?.maxX ?? .infinity) <= more.minX && more.maxX <= list.maxX, "\(words) \(more) \(list)")
        }
    }

    /// The same where it is used: the volume in the list of the player.
    @Test func theSlidersOfTheListHaveTheColourOfTheFilm() throws {
        let fixture = try PlayerChromeFixture(), session = fixture.session
        film(session)
        session.model.volume = 1.5; session.model.isMuted = false
        session.ui.stage.takeInk(RoomInk(hue: 0.33, saturation: 0.62, dark: true))
        session.ui.inspectorVisible = true
        session.ui.inspectorTab = .audio
        let stage = Stage(PlayerChromeView(session: session).background(Color(nsColor: session.ui.stage.ink.color)), size: CGSize(width: 1100, height: 700))
        defer { stage.close() }
        let row = try #require(stage.frames["player.audio.volume"]), rep = try stage.bitmap(), scale = CGFloat(rep.pixelsWide) / 1100
        let from = row.minX + RoomMetrics.rowButton + FlayerSpace.sm, to = row.maxX - RoomMetrics.playerListValue - FlayerSpace.sm
        for part in [0.15, 0.3, 0.6] {   // of three quarters
            let fill = try #require(rep.colorAt(x: Int((from + (to - from) * part) * scale), y: Int(row.midY * scale)))
            #expect(fill.greenComponent > 0.6 && fill.greenComponent > fill.redComponent + 0.2 && fill.greenComponent > fill.blueComponent + 0.2, "\(part): \(fill)")
        }
        let rest = try #require(rep.colorAt(x: Int((from + (to - from) * 0.95) * scale), y: Int(row.midY * scale)))
        #expect(rest.greenComponent < 0.6, "\(rest)")
    }

    /// The knob is there without the pointer, and the set part has the colour of the film.
    @Test func aSliderShowsItsKnobAndTheColourOfTheFilm() throws {
        let ink = RoomInk(hue: 0, saturation: 0.4, dark: true), size = CGSize(width: 200, height: 40)
        let stage = Stage(FlayerSlider(value: .constant(0.5), range: 0...1).environment(\.roomInk, ink).background(Color.black), size: size)
        defer { stage.close() }
        let rep = try stage.bitmap(), sx = Double(rep.pixelsWide) / 200, sy = Double(rep.pixelsHigh) / 40
        func color(_ x: Double) throws -> NSColor { try #require(rep.colorAt(x: Int(x * sx), y: Int(20 * sy))) }
        let knob = try color(100), fill = try color(40), rest = try color(170)
        #expect(knob.redComponent > 0.9 && knob.blueComponent > 0.9, "\(knob)")
        #expect(fill.redComponent > fill.blueComponent + 0.2 && fill.redComponent > 0.6, "\(fill)")
        #expect(abs(rest.blueComponent - rest.redComponent) < 0.1, "\(rest)")
    }
}
