import AppKit
import os
import SwiftUI
import Testing
@testable import Flayer

/// What the main window takes from the player: an engine made ahead, the size the picture is shown at, and the first picture. The real
/// window controller; real films made with ffmpeg and real libmpv where a size or an engine is the question.
@Suite("The window and what the player says of a film", .serialized, .timeLimit(.minutes(2)))
@MainActor struct RoomEngineWiringTests {
    private func withWindow(software: Bool = false, _ run: @MainActor (FlayerWindowController, PlaybackCoordinator, URL) async throws -> Void) async throws {
        _ = NSApplication.shared
        let folder = try ArtworkTestSupport.scratchFolder("room-engine")
        defer { try? FileManager.default.removeItem(at: folder) }
        var configuration = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: software, audioEnabled: false,
                                                             hardwareDecoding: false, persistHistory: false)
        configuration.similarFiles = .selected
        let c = PlaybackCoordinator(configuration: configuration,
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json"), persistHistory: false),
                                    library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let controller = FlayerWindowController(session: FlayerSession(controller: c), frames: .init(save: { _, _ in }, recall: { _, _ in }, follow: { _, _ in }))
        do { try await run(controller, c, folder) } catch { controller.window?.orderOut(nil); await c.shutdown(); c.library.close(); throw error }
        controller.window?.orderOut(nil)
        await c.shutdown(); c.library.close()
    }

    /// Looks after every turn of the main actor, so that nothing the window believed for a moment is missed. The limit only ends a test
    /// that has failed.
    private func until(_ seconds: Double = 10, _ look: @MainActor () -> Bool) async -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        while !look() {
            guard ProcessInfo.processInfo.systemUptime < end else { return false }
            for _ in 0..<20 { await Task.yield(); if look() { return true } }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return true
    }

    private func film(_ name: String, in folder: URL, _ size: String = "320x240", sar: String? = nil, turned: Bool = false) async throws -> URL {
        let tool = try #require(ArtworkTestSupport.ffmpeg), file = folder.appendingPathComponent(name)
        func make(_ arguments: [String], _ to: URL) async throws {
            let result = try await BackendProcess.run(executable: tool, arguments: ["-hide_banner", "-loglevel", "error", "-nostdin", "-y"] + arguments + [to.path], timeout: 60)
            try #require(result.status == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        }
        let plain = turned ? folder.appendingPathComponent("plain-" + name) : file
        try await make(["-f", "lavfi", "-i", "color=c=red:s=\(size):r=25:d=2" + (sar.map { ",setsar=" + $0 } ?? ""),
                        "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p"], plain)
        if turned { try await make(["-display_rotation", "90", "-i", plain.path, "-c", "copy"], file) }
        return file
    }

    // MARK: The engine made ahead

    /// Closing gives up an engine no film has used, so it is made again once the window is idle; one that a film has used stays.
    @Test func theEngineIsReadyAgainAfterAFilmThatDidNotUseIt() async throws {
        try await withWindow { controller, c, folder in
            let made = OSAllocatedUnfairLock(initialState: 0), session = controller.session
            c.enginePreparation.makeBackend = { configuration in
                made.withLock { $0 += 1 }
                return try MPVBackend(configuration: configuration)
            }
            controller.isSeen = { true }; controller.isActive = { true }
            controller.preparation.consider()
            #expect(await until { c.enginePreparation.step == .ready }, "a second after the window came into use")
            #expect(made.withLock { $0 } == 1 && c.mpv == nil && !session.hasMedia)

            // Nothing plays, so there is nothing to close: ⌘W in the room does not cost the engine.
            session.leavePlayback()
            #expect(c.enginePreparation.step == .ready)

            @MainActor func playAndLeave(_ url: URL) async throws {
                try await c.open(.init(source: .url(url), autoplay: false, enginePreference: .mpv))
                #expect(await until { session.hasMedia && session.ui.playerMounted })
                for _ in 0..<50 { await Task.yield() }
                session.leavePlayback()
                #expect(await until { !session.ui.playerMounted }, "the window rests in the room")
            }
            let picture = folder.appendingPathComponent("picture.png")
            try ArtworkTestSupport.png(width: 64, height: 48).write(to: picture)
            try await playAndLeave(picture)
            #expect(await until { made.withLock { $0 } == 2 && c.enginePreparation.step == .ready }, "made \(made.withLock { $0 }), \(c.enginePreparation.step)")

            try await playAndLeave(try await film("时轨之门.mp4", in: folder))
            #expect(c.mpv != nil, "the engine of a film outlives it")
            #expect(await until { session.ui.playerMounted }, "asked again")
            for _ in 0..<50 { await Task.yield() }
            #expect(made.withLock { $0 } == 2 && c.enginePreparation.step == .empty)
        }
    }

    // MARK: The size

    /// A phone clip with a quarter-turn and a film with wide pixels, one after the other without a pause: the window has the shape that is
    /// seen, and at no moment does a film count as having the shape of the one before.
    @Test(arguments: [FlayerEngineKind.mpv, .avfoundation])
    func theWindowHasTheShapeThatIsSeen(_ engine: FlayerEngineKind) async throws {
        try await withWindow { controller, c, folder in
            let window = try #require(controller.window), session = controller.session
            window.setFrame(NSRect(x: 100, y: 120, width: 480, height: 420), display: false)
            let films: [(URL, Double, CGFloat)] = [
                (try await film("时轨之门.mp4", in: folder), 4.0 / 3, 360),
                (try await film("晴空物语.mp4", in: folder, turned: true), 3.0 / 4, 640),
                (try await film("星环战记.mp4", in: folder, sar: "3/2"), 2, 240),
                (try await film("雾港的回声.mp4", in: folder, "320x180"), 16.0 / 9, 270)]
            for (url, aspect, height) in films {
                var believed: [Double] = []
                @MainActor func look() { if let now = session.knownAspects[url], believed.last != now { believed.append(now) } }
                let opening = Task { try await c.open(.init(source: .url(url), autoplay: true, enginePreference: engine)) }
                #expect(await until { look(); return window.frame.height == height }, "\(url.lastPathComponent): \(window.frame.size), \(String(describing: c.displaySize))")
                try await opening.value
                for _ in 0..<50 { await Task.yield(); look() }
                #expect(believed == [aspect], "\(url.lastPathComponent)")
                #expect(window.frame.size == NSSize(width: 480, height: height))
                if engine == .mpv { #expect(c.model.media?.width == 320, "the information panel keeps the decoded size") }
            }
        }
    }

    /// Another line or another quality: for a moment the player has no size. The decoded one is not used instead.
    @Test func theWindowStaysWhileAStreamIsReplaced() async throws {
        try await withWindow(software: true) { controller, c, folder in
            let window = try #require(controller.window), session = controller.session
            window.setFrame(NSRect(x: 100, y: 120, width: 1000, height: 700), display: false)
            @MainActor func says(_ size: CGSize?) async { c.firstFrame.setDisplaySize(size); for _ in 0..<50 { await Task.yield() } }
            session.model.phase = .playing
            session.model.media = FlayerMediaInfo(title: "Sky Tale", sourceURL: folder.appendingPathComponent("a.mkv"), width: 800, height: 800, engine: .mpv, renderer: "gpu")
            await says(CGSize(width: 1000, height: 500))
            let film = window.frame
            #expect(film.size == NSSize(width: 1000, height: 500) && controller.camera?.lockedAspect == 2)
            await says(nil)
            #expect(window.frame == film && controller.camera?.holdsWindow == true && controller.camera?.lockedAspect == 2)
            await says(CGSize(width: 1000, height: 400))
            #expect(window.frame.size == NSSize(width: 1000, height: 400) && controller.camera?.lockedAspect == 2.5)
            await says(nil)
            controller.perform(.videoScale(1))
            #expect(window.frame.size == NSSize(width: 1000, height: 400), "no size is known, so none is given")
        }
    }

    // MARK: The first picture

    enum Kind: CaseIterable { case film, music, receiver }

    /// Nobody but the player says that the picture is there; and once it was, another load does not bring the still back.
    @Test(arguments: Kind.allCases)
    func onlyThePlayerSaysThatThePictureIsThere(_ kind: Kind) async throws {
        try await withWaitingFilm(kind) { controller, c, stage in
            c.firstFrame.mark(c.generation)
            await steps(0.5, controller)
            #expect(controller.camera?.cover == 0 && stage.isHidden, "it gives way to the picture")
            #expect(!controller.session.awaitsFirstPicture)
            c.firstFrame.reset()
            c.model.phase = .buffering(progress: nil)
            await steps(0.5, controller)
            #expect(controller.camera?.cover == 0 && stage.isHidden)
        }
    }

    @Test func theWayOutStaysOpenWhileNothingComes() async throws {
        for usesMenu in [false, true] {
            try await withWaitingFilm(.film) { controller, _, _ in
                let window = try #require(controller.window), session = controller.session
                if usesMenu {
                    let file = try #require(NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.items.contains { $0.keyEquivalent == "w" && $0.keyEquivalentModifierMask == .command } })
                    file.performActionForItem(at: try #require(file.items.firstIndex { $0.keyEquivalent == "w" && $0.keyEquivalentModifierMask == .command }))
                } else {
                    session.customBinding = { _ in nil }
                    let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                               characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
                    #expect(controller.handleMonitored(escape, in: window) == nil)
                }
                #expect(session.ui.roomMove == .leaving, "menu \(usesMenu)")
                await steps(2.5, controller)
                #expect(!session.hasMedia && session.ui.roomMove == nil, "menu \(usesMenu)")
            }
        }
    }

    /// The camera goes by the test's clock, whatever the display does; the window hears the player in between.
    private func steps(_ seconds: Double, _ controller: FlayerWindowController) async {
        for _ in 0..<Int(seconds * 60) { controller.camera?.step(1.0 / 60); for _ in 0..<3 { await Task.yield() } }
    }

    /// A film whose player runs without having shown anything, for longer than the three seconds after which the picture used to be
    /// taken as there. The real window controller and camera; the test says that the window can be seen.
    private func withWaitingFilm(_ kind: Kind, _ run: @MainActor (FlayerWindowController, PlaybackCoordinator, NSView) async throws -> Void) async throws {
        try await withWindow(software: true) { controller, c, folder in
            let window = try #require(controller.window), session = controller.session, camera = try #require(controller.camera)
            let stage = try #require((window.contentView as? FlayerCanvasView)?.layers.stage)
            controller.isSeen = { true }
            let url = folder.appendingPathComponent(kind == .music ? "a.mp3" : "a.mkv")
            camera.enter(RoomCue(still: RoomStageTests.bitmap(320, 180), aspect: 16.0 / 9, keepsWindow: kind == .music, isMusic: kind == .music))
            c.adoptOpenedItemForTesting(MediaSource(url: url))
            if kind == .receiver { c.route.update(engine: .avfoundation, videoCodec: nil, externalPlaybackActive: true, isPlaying: true) }
            session.model.media = FlayerMediaInfo(title: "Sky Tale", sourceURL: url, isAudioOnly: kind == .music, engine: .mpv, renderer: "gpu")
            session.model.phase = .playing
            await steps(4, controller)
            #expect(session.ui.roomMove == nil && camera.cover == 1 && !stage.isHidden && session.ui.roomLights.current == .film, "\(kind): the still waits, the controls are lit")
            #expect(session.awaitsFirstPicture && session.canLeavePlayback)
            try await run(controller, c, stage)
        }
    }

    /// The player may say that it plays although nothing has come yet: the card of the load stays until there is a picture.
    @Test func theWaitIsSaidUntilThePictureIsThere() async throws {
        try await withWindow(software: true) { controller, c, folder in
            let session = controller.session, url = folder.appendingPathComponent("a.mkv")
            @MainActor func shown() -> Bool {
                var frames: [String: CGRect] = [:]
                let root = CenterIndicatorView(session: session).frame(width: 640, height: 400).background(Color.black)
                    .coordinateSpace(name: "flayerLayoutProbe")
                    .environment(\.flayerLayoutProbe) { id, rect in frames[id] = rect }
                    .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true))
                let host = NSHostingView(rootView: root)
                host.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
                let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                defer { window.contentView = nil; window.close() }
                host.layoutSubtreeIfNeeded()
                _ = RunLoop.main.run(mode: .default, before: .distantPast)
                host.layoutSubtreeIfNeeded()
                return frames["player.center.waiting"] != nil
            }
            session.model.media = FlayerMediaInfo(title: "Sky Tale", sourceURL: url, engine: .mpv, renderer: "gpu")
            session.model.phase = .playing
            #expect(!shown(), "no open, so nothing to wait for")
            c.adoptOpenedItemForTesting(MediaSource(url: url))
            #expect(session.awaitsFirstPicture && shown())
            session.model.phase = .paused
            #expect(!shown(), "the play button is there")
            session.model.phase = .playing
            c.firstFrame.mark(c.generation)
            #expect(!session.awaitsFirstPicture && !shown())
        }
    }
}
