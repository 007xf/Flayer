import AppKit
import Testing
@testable import Flayer

/// The camera with a window that is never shown and a clock in the test's hand: `isSeen` says yes, `step` is called by the test.
@MainActor
private final class CameraRig {
    let window = NSWindow(contentRect: NSRect(x: 100, y: 120, width: 1180, height: 760), styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: true)
    let ui: FlayerUIState
    let view: RoomStageView
    var hasMedia = false, isSeen = true, isFree = true, firstFrame = false, reduces = false
    var pauses = 0, closes = 0, holds: [Bool] = [], onHold: (Bool) -> Void = { _ in }
    private(set) var camera: RoomCamera!

    var onChoose: (RoomCue) -> Void = { _ in }
    /// What the player gives for the way back, when the test lets it.
    var picture: () async -> CGImage? = { nil }

    init(ui: FlayerUIState? = nil) {
        let ui = ui ?? FlayerUIState(options: FlayerUIOptions())
        self.ui = ui
        view = RoomStageView(stage: ui.stage)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        view.frame = NSRect(x: 0, y: 0, width: 1180, height: 760)
        camera = RoomCamera(window: window, view: view, ui: ui, around: .init(
            hasMedia: { [self] in hasMedia }, isSeen: { [self] in isSeen }, isFree: { [self] in isFree }, firstFrame: { [self] in firstFrame },
            reducesMotion: { [self] in reduces }, pause: { [self] in pauses += 1 }, close: { [self] in closes += 1; hasMedia = false },
            choosesFrame: { [self] in onChoose($0) }, contentX: { _ in 216 }, frozen: { [self] in await picture() }, holdsWindow: { [self] in holds.append($0); onHold($0) }, changed: {}))
        // Time stands still but for `run`.
        camera.clock = { 0 }
    }

    /// The window as it shows: on the way it is itself as large as all of the way.
    var shown: CGRect { camera.shownFrame ?? window.frame }

    func run(_ seconds: Double, each: () -> Void = {}) {
        for _ in 0..<Int((seconds * 60).rounded()) { camera.step(1.0 / 60); each() }
    }

    /// Into a film of this shape, all the way.
    func play(_ aspect: Double? = nil) {
        camera.enter(RoomCue(aspect: aspect))
        hasMedia = true; firstFrame = true
        camera.mediaChanged(aspect: aspect ?? 16.0 / 9, keepsWindow: false)
        run(2.5)
    }
}

/// Remembered frames in memory, with the same rule as the system's: while a name is followed, whatever frame the window has is stored.
@MainActor
private final class MemoryFrames {
    var stored: [String: NSRect] = [:]
    private(set) var following = ""
    var frames: FlayerWindowFrames {
        .init(save: { self.stored[$1] = $0.frame }, recall: { window, name in self.stored[name].map { window.setFrame($0, display: false) } },
              follow: { window, name in self.following = name; self.look(at: window) })
    }
    func look(at window: NSWindow) { if !following.isEmpty { stored[following] = window.frame } }
}

@Suite("The camera between the room and the film", .serialized)
@MainActor struct RoomCameraTests {
    // MARK: The spring

    @Test func theSpringNeverOvershootsAndArrives() {
        for (from, to, k) in [(0.0, 1.0, RoomSpring.enter), (1.0, 0.0, RoomSpring.leave)] {
            for dt in [1.0 / 120, 1.0 / 60, 1.0 / 30] {
                var spring = RoomSpring(from), last = from
                spring.target = to
                var steps = 0
                while !spring.isSettled, steps < 1000 {
                    spring.step(dt, stiffness: k)
                    #expect(to > from ? spring.value >= last - 1e-9 && spring.value <= 1 + 1e-9 : spring.value <= last + 1e-9 && spring.value >= -1e-9, "dt \(dt)")
                    last = spring.value; steps += 1
                }
                #expect(spring.value == to && Double(steps) * dt < 2.2, "arrived after \(Double(steps) * dt)")
            }
        }
    }

    @Test func turningRoundKeepsPositionAndSpeed() {
        var spring = RoomSpring(0)
        spring.target = 1
        for _ in 0..<12 { spring.step(1.0 / 60, stiffness: RoomSpring.enter) }
        let value = spring.value, speed = spring.velocity
        #expect(value > 0.1 && value < 0.9 && speed > 0)
        spring.target = 0
        spring.step(1.0 / 60, stiffness: RoomSpring.leave)
        #expect(abs(spring.value - value) <= speed / 60 + 1e-9, "no jump")
        #expect(spring.velocity < speed, "it slows down before it goes back")
    }

    @Test func theLightGoesOutBeforeTheControlsComeUp() {
        #expect(RoomLight.at(0) == .room && RoomLight.at(1) == .film)
        for i in 0...100 {
            let light = RoomLight.at(Double(i) / 100)
            #expect(light.pages == 0 || light.player == 0, "never both at \(i)")
            #expect(light.veil <= 0.30)
        }
        #expect(RoomLight.at(0.34).pages == 0 && RoomLight.at(0.90).player == 0)
    }

    // MARK: The window

    @Test func theWindowClosesEvenlyAndComesBackToTheVeryFrame() {
        let start = CGRect(x: 100, y: 121, width: 1180, height: 761)
        var track = RoomWindowTrack(room: start, film: RoomWindowTrack.filmSize(width: 1180, aspect: 16.0 / 9)), now = start
        #expect(track.film.height == 664)
        for round in 0..<5 {
            for i in Array(0...60) + Array(0...60).reversed() {
                if let next = track.frame(at: Double(i) / 60, now: now) { now = next }
                #expect(abs(now.midY - start.midY) <= 1 && now.minX == start.minX && now.width == start.width, "round \(round), \(i): \(now)")
                #expect(now.height == now.height.rounded())
            }
            #expect(now == start, "nothing added up")
        }
    }

    @Test func aWindowMovedByHandStaysWhereItWasPut() {
        let start = CGRect(x: 100, y: 120, width: 1180, height: 760)
        var track = RoomWindowTrack(room: start, film: CGSize(width: 1180, height: 664)), now = start
        now = track.frame(at: 1, now: now) ?? now
        now = now.offsetBy(dx: 200, dy: -50)
        let middle = CGPoint(x: now.midX, y: now.midY)
        now = track.frame(at: 0, now: now) ?? now
        #expect(now.size == start.size)
        #expect(abs(now.midX - middle.x) <= 1 && abs(now.midY - middle.y) <= 1, "\(now)")
    }

    @Test func theFilmsWindowIsAsLowAsTheFilmAndNotHigherThanTheScreen() {
        #expect(RoomWindowTrack.filmSize(width: 700, aspect: 2.39).height == 293, "no bars in a narrow window")
        #expect(RoomWindowTrack.filmSize(width: 1180, aspect: 4.0 / 3, maximumHeight: 800).height == 800)
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900), start = CGRect(x: 100, y: 130, width: 1180, height: 760)
        var track = RoomWindowTrack(room: start, film: CGSize(width: 1180, height: 885)), now = start
        for i in 0...30 { now = track.frame(at: Double(i) / 30, now: now, visible: screen) ?? now; #expect(screen.contains(now), "\(now)") }
        let back = track.frame(at: 0, now: now, visible: screen)
        #expect(back == start)
    }

    // MARK: The way there and back

    @Test func aFilmPushesInAndTheWindowTakesItsShape() {
        let rig = CameraRig(), start = rig.window.frame
        rig.camera.enter(RoomCue())
        #expect(rig.ui.roomMove == .entering && rig.ui.roomFrozenSize == start.size, "in the turn of the click")
        #expect(rig.holds == [true])
        rig.run(0.2)
        #expect(rig.shown.height < start.height && rig.window.frame == start && !rig.view.isHidden)
        // The shape arrives on the way: the height glides to it.
        rig.hasMedia = true
        let before = rig.shown.height
        rig.camera.mediaChanged(aspect: 2.39, keepsWindow: false)
        rig.camera.step(1.0 / 60)
        #expect(abs(rig.shown.height - before) < 30, "no jump")
        rig.run(2.5)
        #expect(abs(rig.window.frame.height - (1180 / 2.39).rounded()) <= 1 && rig.window.frame.width == 1180)
        #expect(rig.ui.roomMove == nil && rig.camera.lockedAspect == 2.39)
        #expect(!rig.view.isHidden && rig.camera.cover == 1, "the still stays until the film's first frame")
        rig.firstFrame = true
        rig.run(0.3)
        #expect(rig.view.isHidden && rig.camera.cover == 0)
        #expect(rig.holds == [true], "still not remembered")
    }

    @Test func leavingClosesOnceWhenTheCameraHasArrived() {
        let rig = CameraRig(), start = rig.window.frame
        rig.play()
        #expect(rig.camera.leave(still: nil))
        #expect(rig.pauses == 1 && rig.closes == 0 && rig.ui.roomMove == .leaving && !rig.view.isHidden)
        rig.run(0.2)
        #expect(rig.closes == 0)
        #expect(rig.camera.leave(still: nil), "asked again on the way")
        rig.run(2.5)
        #expect(rig.closes == 1 && rig.pauses == 1)
        #expect(rig.window.frame == start && rig.holds == [true, false] && rig.ui.roomMove == nil && rig.ui.roomLights.current == .room)
        rig.camera.mediaChanged(aspect: nil, keepsWindow: false)
        rig.run(0.5)
        #expect(rig.closes == 1)
    }

    @Test func aFilmStartedOnTheWayBackTurnsTheCameraRound() {
        let rig = CameraRig(), start = rig.window.frame
        rig.play()
        _ = rig.camera.leave(still: nil)
        rig.run(0.25)
        let progress = rig.camera.spring.value
        #expect(progress > 0.05 && progress < 0.95)
        rig.camera.enter(RoomCue(aspect: 16.0 / 9))
        #expect(rig.ui.roomMove == .entering && rig.camera.spring.value == progress)
        rig.run(2.5)
        #expect(rig.closes == 0, "the new film replaced the old one; nothing is closed")
        #expect(rig.ui.roomMove == nil && rig.window.frame.height == 664)
        _ = rig.camera.leave(still: nil)
        rig.run(2.5)
        #expect(rig.closes == 1 && rig.window.frame == start, "the size in the room was not lost")
    }

    @Test func anOpenThatFailsOrLeadsNowhereGoesBackWithoutClosing() {
        let failing = CameraRig(), start = failing.window.frame
        failing.camera.enter(RoomCue())
        failing.hasMedia = true; failing.camera.mediaChanged(aspect: nil, keepsWindow: false); failing.run(0.3)
        failing.hasMedia = false; failing.camera.mediaChanged(aspect: nil, keepsWindow: false)
        #expect(failing.ui.roomMove == .leaving)
        failing.run(2.5)
        #expect(failing.closes == 0 && failing.window.frame == start && failing.ui.roomMove == nil)

        let handedOver = CameraRig()
        handedOver.camera.enter(RoomCue()); handedOver.run(0.1)
        handedOver.camera.openEnded()
        handedOver.run(2.5)
        #expect(handedOver.closes == 0 && handedOver.ui.roomMove == nil && handedOver.window.frame == start)
    }

    @Test func aFilmClosedByTheQueueStillGoesBackThroughTheCamera() {
        let rig = CameraRig(), start = rig.window.frame
        rig.play()
        rig.hasMedia = false
        rig.camera.mediaChanged(aspect: nil, keepsWindow: false)
        #expect(rig.ui.roomMove == .leaving)
        rig.run(2.5)
        #expect(rig.closes == 0 && rig.window.frame == start && rig.holds == [true, false])
    }

    // MARK: A film that rests in the window

    /// No step is taken by the test: the window is on screen (all but transparent) and the system's frames carry it. The ground is hidden
    /// then, and a hidden view is given no frames. Both ways a new shape can come: the next file, and another form of the window that ends.
    @Test(.timeLimit(.minutes(1))) func theWindowFollowsANewShapeWhileAFilmRests() async throws {
        let rig = CameraRig()
        rig.window.alphaValue = 0.02; rig.window.ignoresMouseEvents = true
        rig.window.orderFrontRegardless()
        defer { rig.camera.finish(); rig.window.orderOut(nil) }
        func settles(_ height: CGFloat) async throws -> Bool {
            for _ in 0..<150 where rig.window.frame.height != height || rig.camera.isRunning { try await Task.sleep(for: .milliseconds(20)) }
            return rig.window.frame.height == height && rig.camera.filmSizeOnTheWay == nil && !rig.camera.isRunning
        }
        rig.play()
        rig.camera.clock = { CACurrentMediaTime() }
        for _ in 0..<50 where rig.camera.isRunning { try await Task.sleep(for: .milliseconds(20)) }
        #expect(rig.view.isHidden && rig.window.frame.height == 664 && !rig.camera.isRunning)
        for (aspect, height) in [(2.39, CGFloat(494)), (16.0 / 9, CGFloat(664))] {
            let from = rig.window.frame.height
            rig.camera.mediaChanged(aspect: aspect, keepsWindow: false)
            #expect(rig.camera.isRunning && rig.camera.filmSizeOnTheWay?.height == height)
            let heights = rig.camera.flight.trajectory?.moments.compactMap { $0.outline?.height } ?? []
            #expect(heights.count > 60 && heights.first == from && zip(heights, heights.dropFirst()).allSatisfy { abs($0 - $1) < 8 }, "it glides there and is not put there at the end")
            #expect(try await settles(height), "\(rig.window.frame)")
        }
        rig.isFree = false
        rig.camera.mediaChanged(aspect: 2.39, keepsWindow: false)
        #expect(rig.window.frame.height == 664)
        rig.isFree = true
        rig.camera.windowFormChanged()
        #expect(rig.camera.isRunning, "a new height is on its way")
        #expect(try await settles(494), "\(rig.window.frame)")
    }

    /// Whatever the reason, a window that gets no frames is put where its film's views are already.
    @Test func withoutFramesTheWindowIsPutInPlace() async throws {
        let rig = CameraRig()   // never on screen: no frame ever comes
        rig.play()
        rig.camera.clock = { CACurrentMediaTime() }
        // The watch over the way in has ended; the new size needs one of its own.
        try await Task.sleep(for: .milliseconds(1200))
        rig.camera.mediaChanged(aspect: 2.39, keepsWindow: false)
        #expect(rig.camera.filmSizeOnTheWay?.height == 494 && rig.window.frame.height == 664)
        for _ in 0..<100 where rig.window.frame.height != 494 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(rig.window.frame.height == 494 && rig.camera.filmSizeOnTheWay == nil && rig.camera.lockedAspect == 2.39)
    }

    /// The shape is the file's. The next one has not said its own yet: the window neither takes the last film's nor changes.
    @Test func theShapeOfTheLastFileIsNotTheNextOnes() {
        let rig = CameraRig(), start = rig.window.frame
        let film = URL(fileURLWithPath: "/a.mkv"), song = URL(fileURLWithPath: "/b.flac"), next = URL(fileURLWithPath: "/c.mkv")
        rig.camera.enter(RoomCue()); rig.hasMedia = true; rig.firstFrame = true
        rig.camera.mediaChanged(aspect: 2.39, keepsWindow: false, file: film); rig.run(2.5)
        rig.camera.mediaChanged(aspect: nil, keepsWindow: true, file: song); rig.run(2.5)
        #expect(rig.window.frame.size == start.size && rig.holds == [true, false])
        rig.camera.mediaChanged(aspect: nil, keepsWindow: false, file: next); rig.run(1)
        #expect(rig.window.frame.size == start.size && rig.holds == [true, false], "it has not said anything yet")
        rig.camera.mediaChanged(aspect: 4.0 / 3, keepsWindow: false, file: next); rig.run(2.5)
        let room = (rig.window.screen ?? NSScreen.main)?.visibleFrame.height ?? 885, expected: CGFloat = min(885, room)
        #expect(rig.window.frame.height == expected && rig.holds == [true, false, true])
    }

    /// The user's wide window over a film goes back for music evenly: no frame of it is a jump.
    @Test func musicAfterAWidenedFilmBringsWidthAndHeightBackTogether() {
        let rig = CameraRig()
        rig.play()
        rig.window.setFrame(NSRect(x: 80, y: 90, width: 1360, height: 765), display: false)
        rig.camera.mediaChanged(aspect: nil, keepsWindow: true)
        var last = rig.shown.width, widest = 0.0
        rig.run(2.5) { widest = max(widest, abs(rig.shown.width - last)); last = rig.shown.width }
        #expect(rig.window.frame.size == NSSize(width: 1180, height: 760) && rig.holds == [true, false])
        #expect(widest > 2 && widest < 30, "\(widest) points in one frame")
    }

    // MARK: Windows that stay as they are

    /// mpv calls the picture inside a song a video track.
    @Test func aSongWithACoverIsMusic() {
        func media(_ name: String, audioOnly: Bool = false) -> FlayerMediaInfo {
            FlayerMediaInfo(title: "", sourceURL: URL(fileURLWithPath: "/" + name), isAudioOnly: audioOnly, container: (name as NSString).pathExtension, width: 600, height: 600, engine: .mpv, renderer: "gpu")
        }
        func track(_ kind: FlayerTrackKind, _ codec: String, _ id: String = "1") -> FlayerTrack { .init(id: .init(kind: kind, raw: id), title: "", codec: codec) }
        let sound = track(.audio, "aac")
        #expect(FlayerSession.isMusic(media("a.mp3"), tracks: []) && FlayerSession.isMusic(media("a.flac"), tracks: [track(.video, "mjpeg"), sound]))
        #expect(FlayerSession.isMusic(media("a.mp4"), tracks: [track(.video, "mjpeg"), sound]) && FlayerSession.isMusic(media("a.webm"), tracks: [track(.video, "png"), sound]))
        #expect(FlayerSession.isMusic(media("a", audioOnly: true), tracks: []))
        #expect(!FlayerSession.isMusic(media("a.mp4"), tracks: [track(.video, "h264"), sound]) && !FlayerSession.isMusic(media("a.mp4"), tracks: [track(.video, "h264"), track(.video, "mjpeg", "2"), sound]))
        #expect(!FlayerSession.isMusic(media("a.avi"), tracks: [track(.video, "mjpeg"), sound]) && !FlayerSession.isMusic(media("a.mp4"), tracks: [track(.video, "mjpeg")]))
    }

    /// Out of the room, and after a film in the queue. (A file dropped on the window goes the way of the first.)
    @Test func aSongWithACoverLeavesTheWindowAlone() async throws {
        let (controller, c, folder) = try makeController(frames: MemoryFrames().frames)
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window), session = controller.session
        let room = NSRect(x: 100, y: 120, width: 1180, height: 760)
        window.setFrame(room, display: false)
        func play(_ name: String, _ width: Int, _ height: Int) async {
            session.model.phase = .playing
            session.model.media = FlayerMediaInfo(title: "", sourceURL: folder.appendingPathComponent(name), engine: .mpv, renderer: "gpu")
            c.firstFrame.setDisplaySize(CGSize(width: width, height: height))
            session.model.tracks = [.init(id: .init(kind: .video, raw: "1"), title: "", codec: name.hasSuffix("mp3") ? "mjpeg" : "h264"), .init(id: .init(kind: .audio, raw: "1"), title: "", codec: "mp3")]
            for _ in 0..<50 { await Task.yield() }
        }
        await play("song.mp3", 600, 600)
        #expect(window.frame == room && controller.camera?.holdsWindow == false)
        await play("film.mkv", 1920, 800)
        #expect(window.frame.height == 492)
        await play("next.mp3", 600, 600)
        #expect(window.frame == room && controller.camera?.holdsWindow == false)
        #expect(session.roomCue(for: folder.appendingPathComponent("song.mp3")).keepsWindow)
        await c.shutdown(); c.library.close()
    }

    @Test func fullScreenMiniDesktopAndZoomedWindowsKeepTheirSize() {
        let rig = CameraRig(), start = rig.window.frame
        rig.isFree = false
        rig.play(2.39)
        #expect(rig.window.frame == start && rig.holds.isEmpty && rig.camera.lockedAspect == nil)
        _ = rig.camera.leave(still: nil)
        rig.run(2.5)
        #expect(rig.window.frame == start && rig.closes == 1)
    }

    @Test func musicAndPicturesKeepTheWindow() {
        let known = CameraRig(), start = known.window.frame
        known.camera.enter(RoomCue(keepsWindow: true))
        known.hasMedia = true; known.firstFrame = true
        known.camera.mediaChanged(aspect: nil, keepsWindow: true)
        known.run(2.5) { #expect(known.window.frame == start) }
        #expect(known.holds.isEmpty)

        // Found out only when the file is open: the window glides back and belongs to the user again.
        let late = CameraRig()
        late.camera.enter(RoomCue()); late.run(0.2)
        late.hasMedia = true; late.firstFrame = true
        late.camera.mediaChanged(aspect: nil, keepsWindow: true)
        late.run(2.5)
        #expect(late.window.frame.size == start.size && late.holds == [true, false] && late.camera.lockedAspect == nil)
    }

    // 7
    @Test func aWindowOutOfSightHasTheFilmsShapeAtOnce() {
        let rig = CameraRig(), start = rig.window.frame
        rig.isSeen = false
        rig.camera.enter(RoomCue(aspect: 2.39))
        #expect(rig.ui.roomMove == nil)
        rig.hasMedia = true
        rig.camera.mediaChanged(aspect: nil, keepsWindow: nil)
        #expect(rig.window.frame == start, "no guess at the shape")
        rig.camera.mediaChanged(aspect: 2.39, keepsWindow: false)
        #expect(rig.view.isHidden && rig.ui.roomLights.current == .film && rig.window.frame.height == 494 && rig.camera.lockedAspect == 2.39)
        #expect(!rig.camera.leave(still: nil), "the caller closes at once")
        rig.hasMedia = false
        rig.camera.mediaChanged(aspect: nil, keepsWindow: nil)
        #expect(!rig.view.isHidden && rig.ui.roomLights.current == .room && rig.window.frame == start && rig.holds == [true, false])
    }

    // 1
    @Test func theSizeInTheRoomSurvivesAnotherFilmInFullScreen() {
        let rig = CameraRig(), start = rig.window.frame
        rig.play()
        rig.isFree = false
        _ = rig.camera.leave(still: nil); rig.run(2.5)
        rig.play(2.39)
        #expect(rig.window.frame.height == 664 && rig.holds == [true], "still held, not touched")
        rig.isFree = true
        rig.camera.windowFormChanged(); rig.run(2)
        #expect(rig.window.frame.height == 494 && rig.camera.lockedAspect == 2.39, "the film that plays now")
        _ = rig.camera.leave(still: nil); rig.run(2.5)
        #expect(rig.window.frame == start && rig.holds == [true, false])
    }

    // 4
    @Test func aFilmStartedInFullScreenGetsItsWindowAfterwards() {
        let rig = CameraRig(), start = rig.window.frame
        rig.isFree = false
        rig.play(2.39)
        #expect(rig.window.frame == start && rig.camera.lockedAspect == nil)
        rig.isFree = true
        rig.camera.windowFormChanged()
        #expect(rig.camera.lockedAspect == nil, "not before the window has the shape")
        rig.run(2)
        #expect(rig.window.frame.height == 494 && rig.camera.lockedAspect == 2.39 && rig.holds == [true])
    }

    // 4
    @Test func aShapeThatChangedInFullScreenComesToTheWindowAfterwards() {
        let rig = CameraRig()
        rig.play()
        rig.isFree = false
        rig.camera.mediaChanged(aspect: 2.39, keepsWindow: false); rig.run(1)
        #expect(rig.window.frame.height == 664 && rig.camera.lockedAspect == nil)
        rig.isFree = true
        rig.camera.windowFormChanged(); rig.run(2)
        #expect(rig.window.frame.height == 494 && rig.camera.lockedAspect == 2.39)
    }

    // 6
    @Test func aSizeTheUserGaveIsNotTakenBack() {
        let rig = CameraRig()
        rig.camera.enter(RoomCue()); rig.hasMedia = true
        rig.camera.mediaChanged(aspect: 16.0 / 9, keepsWindow: false)
        rig.run(2.5)
        let mine = NSRect(x: 80, y: 90, width: 1360, height: 765)
        rig.window.setFrame(mine, display: false)
        rig.firstFrame = true
        rig.run(0.5)
        #expect(rig.window.frame == mine && rig.view.isHidden, "the first frame only takes the still away")
        rig.camera.mediaChanged(aspect: 16.0 / 9, keepsWindow: false); rig.run(0.5)
        #expect(rig.window.frame == mine)
        // Music next: from the present size back to that of the room, about the present middle.
        rig.camera.mediaChanged(aspect: nil, keepsWindow: true); rig.run(2)
        #expect(rig.window.frame.size == NSSize(width: 1180, height: 760) && abs(rig.window.frame.midX - mine.midX) <= 1)
    }

    // 9
    @Test func aFilmAfterMusicGetsItsWindow() {
        let rig = CameraRig()
        rig.camera.enter(RoomCue(keepsWindow: true))
        rig.hasMedia = true; rig.firstFrame = true
        rig.camera.mediaChanged(aspect: nil, keepsWindow: true); rig.run(2.5)
        #expect(rig.holds.isEmpty)
        rig.camera.mediaChanged(aspect: 2.39, keepsWindow: false); rig.run(2)
        #expect(rig.window.frame.height == 494 && rig.holds == [true] && rig.camera.lockedAspect == 2.39)
        rig.camera.mediaChanged(aspect: nil, keepsWindow: true); rig.run(2)
        rig.camera.mediaChanged(aspect: 16.0 / 9, keepsWindow: false); rig.run(2)
        #expect(rig.window.frame.height == 664 && rig.holds == [true, false, true])
    }

    // 3
    @Test func onlyAWindowThatHasTheShapeIsLocked() {
        let rig = CameraRig()
        rig.play(9.0 / 16)   // higher than any screen
        #expect(rig.camera.holdsWindow && rig.camera.lockedAspect == nil)
        rig.camera.mediaChanged(aspect: 2.39, keepsWindow: false); rig.run(2)
        #expect(rig.camera.lockedAspect == 2.39)
        rig.window.setFrame(NSRect(x: 80, y: 90, width: 900, height: 800), display: false)
        #expect(rig.camera.lockedAspect == nil, "a command gave it another one")
    }

    // 12
    @Test func aFilmStartedWhileAFailedOneGoesBackIsNotTurnedBack() {
        let rig = CameraRig()
        rig.camera.enter(RoomCue()); rig.hasMedia = true
        rig.camera.mediaChanged(aspect: nil, keepsWindow: nil); rig.run(0.3)
        rig.hasMedia = false; rig.camera.mediaChanged(aspect: nil, keepsWindow: nil)
        #expect(rig.ui.roomMove == .leaving)
        rig.run(0.1)
        rig.camera.enter(RoomCue())
        rig.camera.mediaChanged(aspect: nil, keepsWindow: nil)   // the player still says that the last one failed
        #expect(rig.ui.roomMove == .entering)
        rig.hasMedia = true; rig.firstFrame = true
        rig.camera.mediaChanged(aspect: 16.0 / 9, keepsWindow: false); rig.run(2.5)
        #expect(rig.window.frame.height == 664 && rig.ui.roomMove == nil)
    }

    // 14
    @Test func theWaitingStillGoesWithAWindowThatIsResized() {
        let rig = CameraRig()
        rig.camera.enter(RoomCue(still: RoomStageTests.bitmap(320, 180)))
        rig.hasMedia = true
        rig.camera.mediaChanged(aspect: 16.0 / 9, keepsWindow: false); rig.run(2.5)
        #expect(rig.camera.cover == 1)
        rig.window.setFrame(NSRect(x: 0, y: 0, width: 1600, height: 900), display: false)
        rig.view.frame = NSRect(x: 0, y: 0, width: 1600, height: 900)
        rig.view.layoutSubtreeIfNeeded()
        #expect(abs(rig.view.frames.still.width - 1600) < 1 && rig.view.frames.ground.insetBy(dx: -1, dy: -1).contains(rig.view.bounds), "\(rig.view.frames)")
        rig.isFree = false
        rig.window.setFrame(NSRect(x: 0, y: 0, width: 1400, height: 1000), display: false)
        rig.view.frame = NSRect(x: 0, y: 0, width: 1400, height: 1000)
        rig.view.layoutSubtreeIfNeeded()
        #expect(abs(rig.view.frames.still.width - 1400) < 1)
    }

    /// The window goes out of sight and comes back while the film still has no picture. Once it had one, nothing brings the still back.
    @Test func theStillGoesOnWaitingWhileNobodySeesTheWindow() {
        let rig = CameraRig()
        rig.camera.enter(RoomCue(still: RoomStageTests.bitmap(320, 180)))
        rig.hasMedia = true
        rig.camera.mediaChanged(aspect: 16.0 / 9, keepsWindow: false); rig.run(2.5)
        rig.isSeen = false
        rig.camera.finish()
        rig.isSeen = true
        rig.camera.wake(); rig.run(0.5)
        #expect(rig.camera.cover == 1 && !rig.view.isHidden)
        rig.firstFrame = true; rig.run(0.5)
        #expect(rig.camera.cover == 0 && rig.view.isHidden)
        rig.firstFrame = false
        rig.camera.mediaChanged(aspect: 16.0 / 9, keepsWindow: false); rig.run(0.5)
        #expect(rig.camera.cover == 0 && rig.view.isHidden)
    }

    @Test func aLateFrameIsMadeUpForWithinLimits() {
        #expect(RoomCamera.elapsed(to: 1.0, since: nil, frame: 1.0 / 60) == 1.0 / 60)
        #expect(abs(RoomCamera.elapsed(to: 1.034, since: 1.0, frame: 1.0 / 60) - 0.034) < 1e-9, "two frames' time, not one")
        #expect(RoomCamera.elapsed(to: 5, since: 1, frame: 1.0 / 60) == RoomCamera.longestStep)
    }

    @Test func theFilmsViewsHaveTheSizeOfTheArrivalFromTheStart() {
        let rig = CameraRig()
        #expect(rig.camera.filmSizeOnTheWay == nil)
        rig.camera.enter(RoomCue(aspect: 16.0 / 9))
        for _ in 0..<20 { #expect(rig.camera.filmSizeOnTheWay == CGSize(width: 1180, height: 664)); rig.camera.step(1.0 / 60) }
        rig.hasMedia = true; rig.firstFrame = true
        rig.camera.mediaChanged(aspect: 16.0 / 9, keepsWindow: false); rig.run(2.5)
        #expect(rig.camera.filmSizeOnTheWay == nil)
        _ = rig.camera.leave(still: nil)
        for _ in 0..<20 { #expect(rig.camera.filmSizeOnTheWay == CGSize(width: 1180, height: 664)); rig.camera.step(1.0 / 60) }
    }

    @Test func theLastPictureIsUsedOnlyWhenItComesInTime() async {
        for (late, used) in [(false, true), (true, false)] {
            let rig = CameraRig()
            rig.play()
            let (stream, feed) = AsyncStream<CGImage?>.makeStream()
            rig.picture = { for await image in stream { return image }; return nil }
            _ = rig.camera.leave(still: nil)
            if late { rig.run(0.3) }
            feed.yield(RoomStageTests.bitmap(32, 18)); feed.finish()
            for _ in 0..<200 { await Task.yield() }
            rig.camera.step(0.001)
            #expect(rig.view.showsFrozen == used, "late: \(late)")
            rig.run(2.5)
            #expect(rig.closes == 1, "nobody waited for it")
        }
    }

    // 5, 10
    @Test func whatAnOrdinaryWindowIsIsReadFromItsFrame() {
        let screen = NSRect(x: 0, y: 0, width: 1512, height: 982), placed = NSRect(x: 100, y: 120, width: 1180, height: 664)
        func ordinary(_ frame: NSRect, zoomed: Bool = false, placed: NSRect? = placed) -> Bool {
            FlayerWindowController.isOrdinary(frame: frame, screen: screen, isZoomed: zoomed, placed: placed)
        }
        #expect(ordinary(placed) && ordinary(placed, zoomed: true), "where the camera put it")
        #expect(!ordinary(NSRect(x: 0, y: 0, width: 1512, height: 945), zoomed: true) && !ordinary(placed, zoomed: true, placed: nil))
        #expect(!ordinary(screen) && ordinary(NSRect(x: 0, y: 0, width: 1400, height: 900)), "dragged smaller, it covers the menu bar no more")
    }

    @Test func thePointerGoesToTheHostThatIsShown() {
        let takes = FlayerWindowController.pagesTakePointer
        #expect(takes(false, nil, .none) && !takes(true, nil, .none))
        #expect(takes(true, .leaving, .none) && !takes(false, .entering, .none) && !takes(false, nil, .palette))
    }

    @Test func closedInFullScreenTheWindowIsGivenBackAfterwards() {
        let rig = CameraRig(), start = rig.window.frame
        rig.play()
        let fitted = rig.window.frame
        #expect(fitted.height == 664)
        rig.isFree = false
        _ = rig.camera.leave(still: nil)
        rig.run(2.5)
        #expect(rig.closes == 1 && rig.window.frame == fitted && rig.holds == [true], "full screen is left alone")
        rig.isFree = true
        rig.camera.windowFormChanged()
        #expect(rig.window.frame == start && rig.holds == [true, false])
    }

    @Test func reduceMotionFadesWithoutAMovement() {
        let rig = CameraRig()
        rig.reduces = true
        rig.camera.enter(RoomCue(aspect: 16.0 / 9))
        rig.camera.step(1.0 / 60)
        #expect(rig.window.frame.height == 664, "the new size at once")
        #expect(rig.view.frames.ground.width == 1180, "the ground does not grow")
        rig.hasMedia = true; rig.firstFrame = true
        rig.camera.mediaChanged(aspect: 16.0 / 9, keepsWindow: false)
        rig.run(0.25)
        #expect(rig.ui.roomMove == nil && rig.ui.roomLights.current == .film)
    }

    @Test func aWindowCommandFindsTheCameraAtTheEndOfItsWay() {
        let rig = CameraRig(), start = rig.window.frame
        rig.camera.enter(RoomCue(aspect: 16.0 / 9))
        rig.hasMedia = true; rig.firstFrame = true
        rig.camera.mediaChanged(aspect: 16.0 / 9, keepsWindow: false)
        rig.run(0.1)
        rig.camera.finish()
        #expect(rig.ui.roomMove == nil && rig.window.frame.height == 664 && rig.view.isHidden)
        _ = rig.camera.leave(still: nil)
        rig.run(0.1)
        rig.camera.finish()
        #expect(rig.closes == 1 && rig.window.frame == start)
    }

    // MARK: The picture never runs out

    @Test func theGroundCoversEveryWindowAtEveryPointOfTheWay() {
        let rooms = [CGSize(width: 640, height: 400), CGSize(width: 1180, height: 760), CGSize(width: 2400, height: 500), CGSize(width: 760, height: 1500), CGSize(width: 2560, height: 1440)]
        for room in rooms {
            let x = RoomLayout.frame(windowSize: room).contentX
            for aspect in [1.0, 4.0 / 3, 16.0 / 9, 2.39] {
                let fitted = RoomWindowTrack.filmSize(width: room.width, aspect: aspect, maximumHeight: 1500)
                for film in [fitted, room] {
                    let layout = RoomPose.Layout(room: room, contentX: x, film: film, aspect: aspect, hasStill: true)
                    for i in 0...20 {
                        let g = Double(i) / 20, height = room.height + (film.height - room.height) * CGFloat(g)
                        let pose = RoomPose.at(g, layout: layout, windowHeight: height)
                        let window = CGRect(x: 0, y: 0, width: room.width, height: height)
                        #expect(pose.ground.insetBy(dx: -0.01, dy: -0.01).contains(window), "\(room) \(aspect) \(g): \(pose.ground)")
                        if i == 0 { #expect(pose.ground == window && abs(pose.still.minX - x) < 0.01) }
                        if i == 20 { #expect(pose.still.insetBy(dx: -0.01, dy: -0.01).contains(layout.picture), "the still covers the film: \(pose.still) \(layout.picture)") }
                    }
                }
            }
        }
    }

    @Test func aSixteenToNineFilmFollowsTheSample() {
        let layout = RoomPose.Layout(room: CGSize(width: 1180, height: 760), contentX: 216, film: CGSize(width: 1180, height: 663.75), aspect: 16.0 / 9, hasStill: true)
        let half = RoomPose.at(0.5, layout: layout, windowHeight: 711.875)
        let zoom = 1 + (1180.0 / 964 - 1) * 0.5
        #expect(abs(half.still.minX - 108) < 0.01 && abs(half.still.minY) < 0.01 && abs(half.still.width - 964 * zoom) < 0.01)
        #expect(abs(half.ground.minX - (108 - 216 * zoom)) < 0.01 && abs(half.ground.width - 1180 * zoom) < 0.01)
    }

    // MARK: The session and the window

    private func makeController(frames: FlayerWindowFrames = .system) throws -> (FlayerWindowController, PlaybackCoordinator, URL) {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-room-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        return (FlayerWindowController(session: FlayerSession(controller: c), frames: frames), c, folder)
    }

    @Test func leavePlaybackClosesTheMediaWithoutAWindowInSight() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = controller.session
        session.model.phase = .playing
        session.model.media = FlayerMediaInfo(title: "Sky Tale", engine: .mpv, renderer: "gpu")
        #expect(session.canLeavePlayback)
        let generation = c.generation
        session.leavePlayback()
        #expect(!session.hasMedia && c.generation == generation &+ 1, "closed once")
        #expect(!session.canLeavePlayback)
        await c.shutdown(); c.library.close()
    }

    // 2
    @Test func anOrderThatWasSupersededDoesNotTurnTheCameraRound() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = controller.session, rig = CameraRig()
        session.roomCamera = rig.camera
        let first = try #require(session.cameraBegins(.init(source: .url(folder.appendingPathComponent("a.mkv")))))
        let second = try #require(session.cameraBegins(.init(source: .url(folder.appendingPathComponent("a.mkv")))))
        session.cameraEnds(first)
        #expect(rig.ui.roomMove == .entering, "the newer order has not reached the player yet")
        session.cameraEnds(second)
        #expect(rig.ui.roomMove == .leaving)
        #expect(session.cameraBegins(.init(source: .files([]), appendToPlaylist: true)) == nil)
        await c.shutdown(); c.library.close()
    }

    // 11
    @Test func anOfflineEpisodeTellsTheCamera() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = controller.session, rig = CameraRig()
        session.roomCamera = rig.camera
        let before = session.cameraOrder
        try? await session.openOfflineEpisode(OfflineEpisodeIdentity(source: "x", locator: "y", mediaID: 1), using: try OfflineEpisodeService(cacheParent: folder))
        #expect(session.cameraOrder == before + 1)
        #expect(rig.ui.roomMove == .leaving, "nothing came of it")
        await c.shutdown(); c.library.close()
    }

    // 19
    @Test func aFileDroppedOnATitlePageDoesNotGoInWithThatPagesStill() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = controller.session, stage = session.ui.stage
        let own = folder.appendingPathComponent("own.mkv"), other = folder.appendingPathComponent("other.mkv")
        stage.makesInPlace = true
        stage.show(RoomSubject(id: "film", source: .pictures(still: NSImage(cgImage: try #require(RoomStageTests.bitmap(320, 180)), size: .zero), poster: nil)))
        session.ui.navigation.openTitle(key: "film")
        #expect(stage.still != nil)
        #expect(session.roomCue(for: other).still == nil)
        session.ui.navigation.playbackStartedFromDetail(key: "film", urls: [own])
        #expect(session.roomCue(for: own).still != nil && session.roomCue(for: other).still == nil)
        await c.shutdown(); c.library.close()
    }

    // 8 and 16, this side of it
    @Test func theShapeThePlayerGaveIsRememberedForTheNextTime() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = controller.session, url = folder.appendingPathComponent("tall.mov")
        session.model.media = FlayerMediaInfo(title: "Sky Tale", sourceURL: url, engine: .mpv, renderer: "gpu")
        session.noteAspect(9.0 / 16)
        #expect(session.roomCue(for: url).aspect == 9.0 / 16)
        await c.shutdown(); c.library.close()
    }

    // 13
    @Test func anotherProfileWaitsUntilTheWindowIsGivenBack() async throws {
        let memory = MemoryFrames(), video = FlayerWindowController.videoFrameName, audio = FlayerWindowController.audioFrameName
        let (controller, c, folder) = try makeController(frames: memory.frames)
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window), session = controller.session, options = session.ui.options
        defer { session.ui.options = options }
        session.ui.options.separateWindowFramesForAudio = true
        let music = NSRect(x: 40, y: 60, width: 800, height: 500), room = NSRect(x: 100, y: 120, width: 1180, height: 760)
        memory.stored[audio] = music
        window.setFrame(room, display: false); memory.look(at: window)
        func play(_ info: FlayerMediaInfo, _ size: CGSize? = nil) async { session.model.phase = .playing; session.model.media = info; c.firstFrame.setDisplaySize(size); for _ in 0..<50 { await Task.yield() }; memory.look(at: window) }
        await play(FlayerMediaInfo(title: "Film", engine: .mpv, renderer: "gpu"), CGSize(width: 1920, height: 1080))
        #expect(window.frame.height == 664 && controller.frameProfile == video && memory.following.isEmpty && memory.stored[video] == room)
        #expect(window.minSize == FlayerMetrics.minimumFilmWindow)
        await play(FlayerMediaInfo(title: "Song", isAudioOnly: true, engine: .mpv, renderer: "gpu"))
        #expect(controller.frameProfile == audio && window.frame == music && memory.stored[audio] == music && memory.stored[video] == room, "\(window.frame) \(memory.stored)")
        #expect(window.minSize == FlayerMetrics.minimumWindow)
        await c.shutdown(); c.library.close()
    }

    @Test func thePagesAndThePlayerHaveHostsOfTheirOwn() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let canvas = try #require(controller.window?.contentView as? FlayerCanvasView)
        let pages = try #require(canvas.layers.pages), stage = try #require(canvas.layers.stage)
        canvas.setFrameSize(NSSize(width: 1000, height: 700))
        #expect(pages.frame.size == NSSize(width: 1000, height: 700) && canvas.layers.film.count == 3)
        canvas.pagesSize = CGSize(width: 1000, height: 700); canvas.filmSize = CGSize(width: 1000, height: 563)
        for height in stride(from: 700.0, through: 563, by: -10) {
            canvas.setFrameSize(NSSize(width: 1000, height: height))
            #expect(pages.frame == NSRect(x: 0, y: height - 700, width: 1000, height: 700), "the pages keep their size and their upper corner")
            #expect(canvas.layers.film.allSatisfy { $0.frame.size == NSSize(width: 1000, height: 563) } && stage.frame == canvas.bounds)
        }
        await c.shutdown(); c.library.close()
    }

    /// What is in a folder or a playlist is known when it plays: until then the window stays where it is, and for music it stays for good.
    @Test func aFolderOfMusicNeverMovesTheWindow() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        for source in [FlayerOpenRequest.Source.folder(folder), .playlist(folder.appendingPathComponent("list.m3u8"))] {
            let rig = CameraRig(), frame = rig.window.frame
            rig.camera.enter(controller.session.roomCue(of: source))
            rig.run(0.3) { #expect(rig.window.frame == frame) }
            rig.hasMedia = true; rig.firstFrame = true
            rig.camera.mediaChanged(aspect: nil, keepsWindow: true, file: folder.appendingPathComponent("a.mp3"))
            rig.run(2.5) { #expect(rig.window.frame == frame) }
            #expect(rig.ui.roomMove == nil && !rig.camera.holdsWindow)
        }
        // A folder of films: as soon as the film is known the window goes with it.
        let rig = CameraRig()
        rig.camera.enter(controller.session.roomCue(of: .folder(folder)))
        rig.run(0.3)
        rig.hasMedia = true; rig.firstFrame = true
        rig.camera.mediaChanged(aspect: 2, keepsWindow: false, file: folder.appendingPathComponent("a.mkv"))
        var last = rig.shown.height
        rig.run(2.5) { #expect(abs(rig.shown.height - last) < 40, "no jump"); last = rig.shown.height }
        #expect(rig.window.frame.size == NSSize(width: 1180, height: 590) && rig.camera.holdsWindow)
        await c.shutdown(); c.library.close()
    }

    /// The window was zoomed while it was still sliding to the shape of the next film; back from that it must not stay half-way.
    @Test func aSlideThatWasInterruptedByAZoomIsFinishedAfterIt() {
        let rig = CameraRig()
        rig.play(16.0 / 9)
        rig.camera.mediaChanged(aspect: 2.4, keepsWindow: false)
        rig.run(0.2)
        let between = rig.shown.integral
        #expect(between.height < 663 && between.height > 493, "\(between)")
        rig.isFree = false
        rig.window.setFrame(NSRect(x: 0, y: 0, width: 1600, height: 900), display: false)
        rig.camera.windowFormChanged()
        rig.run(2)
        rig.isFree = true
        rig.window.setFrame(between, display: false)
        rig.camera.windowFormChanged()
        rig.run(2)
        #expect(abs(rig.window.frame.height - 1180 / 2.4) <= 1, "\(rig.window.frame)")
    }

    /// Turned round on the way back from music: the film has the frame of films, as it would have from the room.
    @Test func aFilmStartedOnTheWayBackFromMusicChoosesTheFrameOfFilms() {
        let rig = CameraRig()
        rig.camera.enter(RoomCue(keepsWindow: true, isMusic: true))
        rig.hasMedia = true; rig.firstFrame = true
        rig.camera.mediaChanged(aspect: nil, keepsWindow: true)
        rig.run(2.5)
        #expect(rig.camera.leave(still: nil))
        rig.run(0.2)
        var chosen: [Bool] = []
        rig.onChoose = { cue in
            chosen.append(cue.isMusic)
            rig.window.setFrame(NSRect(x: 60, y: 80, width: 1000, height: 640), display: false)
        }
        rig.camera.enter(RoomCue(aspect: 2))
        #expect(chosen == [false])
        rig.camera.mediaChanged(aspect: 2, keepsWindow: false)
        rig.run(2.5)
        #expect(rig.window.frame.size == NSSize(width: 1000, height: 500), "\(rig.window.frame)")
    }

    /// They are released while the player's side is still dark, so that they light up together with the film.
    @Test func theCameraHoldsTheControlsUntilTheFilmIsAboutToLightUp() {
        let rig = CameraRig()
        rig.camera.enter(RoomCue(aspect: 2))
        #expect(rig.ui.controlsHeld)
        rig.hasMedia = true; rig.firstFrame = true
        rig.camera.mediaChanged(aspect: 2, keepsWindow: false)
        var releasedAt: RoomLight?
        rig.run(2.5) {
            if !rig.ui.controlsHeld, releasedAt == nil { releasedAt = rig.ui.roomLights.current }
            #expect(!rig.ui.controlsHeld || rig.ui.roomLights.current.player == 0, "lit without its controls")
        }
        #expect(releasedAt?.player == 0 && (releasedAt?.pages ?? 1) < 0.1, "\(String(describing: releasedAt))")
        #expect(!rig.ui.controlsHeld)
        #expect(rig.camera.leave(still: nil))
        #expect(!rig.ui.controlsHeld, "they fade as they are")
        rig.run(2.5)
        #expect(rig.closes == 1 && rig.ui.controlsHeld, "ready for the next film")
        // Without a window in sight there is no way, and nothing waits.
        rig.isSeen = false; rig.hasMedia = true
        rig.camera.mediaChanged(aspect: 2, keepsWindow: false)
        #expect(!rig.ui.controlsHeld)
        // A film whose picture is slow has not said everything: the controls come with the picture, or on arrival at the latest.
        let slow = CameraRig()
        slow.camera.enter(RoomCue(aspect: 2))
        slow.hasMedia = true
        slow.camera.mediaChanged(aspect: 2, keepsWindow: false)
        slow.run(0.6)
        #expect(slow.ui.controlsHeld && slow.ui.roomMove == .entering)
        slow.firstFrame = true
        slow.run(1.0 / 60)
        #expect(!slow.ui.controlsHeld && slow.ui.roomMove == .entering)
    }

    /// A folder is no kind: once the player says what is in it, the window takes the frame of films, with the real window controller.
    @Test func aFolderOfFilmsAndATurnFromMusicTakeTheFilmsOwnWindow() async throws {
        let memory = MemoryFrames(), video = FlayerWindowController.videoFrameName, audio = FlayerWindowController.audioFrameName
        let (controller, c, folder) = try makeController(frames: memory.frames)
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window), session = controller.session, options = session.ui.options
        defer { session.ui.options = options }
        session.ui.options.separateWindowFramesForAudio = true
        let music = NSRect(x: 40, y: 60, width: 800, height: 500), films = NSRect(x: 100, y: 120, width: 1000, height: 700)
        window.setFrame(films, display: false); memory.look(at: window)
        memory.stored[audio] = music
        let song = folder.appendingPathComponent("a.mp3")
        for turns in [false, true] {
            controller.chooseFrame(for: session.roomCue(for: song))
            #expect(window.frame == music && controller.frameProfile == audio)
            let rig = CameraRig(ui: session.ui)
            rig.window.setFrame(music, display: false)
            rig.onChoose = { cue in controller.chooseFrame(for: cue); rig.window.setFrame(window.frame, display: false) }
            if turns {
                rig.camera.enter(session.roomCue(for: song))
                rig.hasMedia = true; rig.firstFrame = true
                rig.camera.mediaChanged(aspect: nil, keepsWindow: true, isMusic: true)
                rig.run(2.5)
                #expect(rig.camera.leave(still: nil))
                rig.run(0.2)
                rig.camera.enter(session.roomCue(for: folder.appendingPathComponent("b.mkv")))
            } else {
                rig.camera.enter(session.roomCue(of: .folder(folder)))
                rig.run(0.1)
                #expect(controller.frameProfile == audio, "not known yet")
                rig.hasMedia = true; rig.firstFrame = true
            }
            rig.camera.mediaChanged(aspect: 2, keepsWindow: false)
            #expect(controller.frameProfile == video && window.frame == films, "turns \(turns)")
            rig.run(2.5)
            #expect(rig.window.frame.size == NSSize(width: 1000, height: 500), "turns \(turns): \(rig.window.frame)")
            _ = rig.camera.leave(still: nil); rig.run(2.5)
        }
        await c.shutdown(); c.library.close()
    }

    /// A playlist or a folder is one however it was handed over; a playlist on the net is a stream.
    @Test func thePlaylistFileThatWasDroppedIsNoKindEither() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = controller.session, list = folder.appendingPathComponent("list.m3u8")
        for source in [FlayerOpenRequest.Source.files([list]), .url(list), .files([URL(fileURLWithPath: folder.path, isDirectory: true)])] {
            #expect(!session.roomCue(of: source).kindIsKnown, "\(source)")
        }
        let stream = try #require(URL(string: "https://example.invalid/live.m3u8"))
        for source in [FlayerOpenRequest.Source.files([folder.appendingPathComponent("a.mkv")]), .url(stream)] {
            #expect(session.roomCue(of: source).kindIsKnown, "\(source)")
        }
        await c.shutdown(); c.library.close()
    }

    /// What a file says of itself comes in ten pieces while the camera is on its way. No part of the controls is evaluated for any of them;
    /// on arrival, still unseen, each is evaluated once and has the newest state.
    @Test func theControlsAreNotEvaluatedOnTheWayAndOnceOnArrival() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = controller.session, rig = CameraRig(ui: session.ui), model = session.model
        session.ui.playerMounted = true
        final class Tally { var counts: [String: Int] = [:]; var stale: Set<String> = [] }
        let tally = Tally(), bounds = FlayerLocal(FlayerChromeBounds())
        let parts: [(String, @MainActor () -> Void)] = [
            ("layer", { _ = PlayerLayer(session: session).body }), ("family", { _ = PlayerRootFamily.isOnVideo(session) }),
            ("overlays", { _ = PlayerOverlays(session: session, bounds: bounds).body }), ("top", { _ = TopBarView(session: session).body }),
            ("title", { _ = PlayerTitleBlock(session: session).body }), ("line", { _ = PlayerLine(session: session).body }),
            ("clock", { _ = PlayerClock(session: session).body }), ("play", { _ = TransportPlayButton(session: session).body }),
            ("row", { _ = PlayerRow(session: session, playlist: session.controller.playlist, width: 1180).body }),
            ("words", { _ = PlayerWords(session: session, isNarrow: false).body }), ("huds", { _ = PlayerHUDs(session: session).body }),
            ("backdrops", { _ = PlayerBackdrops(session: session).body }), ("subtitles", { _ = PlayerSubtitles(session: session).body }),
            ("dark", { _ = PlayerListDark(session: session).body }), ("list", { _ = PlayerListLayer(session: session).body }),
            ("centre", { _ = PlayerCentre(session: session).body })]
        rig.camera.enter(RoomCue(aspect: 2))
        tally.stale = Set(parts.map(\.0))
        /// Makes one change and notes which parts it reached. A part is read again only after a change has reached it, as SwiftUI does.
        func change(_ body: () -> Void) {
            for (name, read) in parts where tally.stale.remove(name) != nil {
                withObservationTracking(read) { MainActor.assumeIsolated { tally.counts[name, default: 0] += 1; tally.stale.insert(name) } }
            }
            body()
        }
        let track = FlayerTrack(id: .init(kind: .audio, raw: "1"), title: "Main", language: "en", codec: "aac", isDefault: true, isExternal: false)
        let changes: [() -> Void] = [
            { model.phase = .opening(.detectingPlatform) }, { model.capabilities.canSeek = true }, { model.media = FlayerMediaInfo(title: "Sky Tale", engine: .mpv, renderer: "gpu") },
            { model.tracks = [track] }, { model.selectedTracks[.audio] = track.id }, { model.duration = 3600 }, { model.capabilities.canChangeRate = true },
            { model.phase = .playing }, { model.media?.framesPerSecond = 23.976 }, { model.position = 1.5 }, { model.isMuted.toggle(); model.isMuted.toggle() }]
        var next = 0
        rig.hasMedia = true
        while rig.ui.roomLights.current.player == 0, next < 600 {
            change { if next < changes.count { changes[next]() } else { model.position += 0.05 } }
            next += 1
            rig.camera.step(1.0 / 60)
        }
        #expect(next > changes.count && session.ui.roomMove == .entering, "the camera is nearly there: \(next)")
        #expect(tally.counts.isEmpty, "\(tally.counts)")
        rig.firstFrame = true
        rig.camera.mediaChanged(aspect: 2, keepsWindow: false)
        change { rig.run(2.5) }
        #expect(session.ui.roomMove == nil && !session.ui.controlsHeld)
        // The top bar has only the way back and the layer only its host: neither depends on the film.
        let expected = Dictionary(uniqueKeysWithValues: parts.map(\.0).filter { $0 != "top" && $0 != "layer" }.map { ($0, 1) })
        #expect(tally.counts == expected, "\(tally.counts)")
        #expect(PlayerClock.end(position: model.position, duration: model.duration, remaining: false) == FlayerFormat.time(3600))
        await c.shutdown(); c.library.close()
    }

    /// Evaluating the pages means evaluating all of the page that is open: tens of milliseconds in the first frames of the way in.
    @Test func theCameraDoesNotEvaluateThePagesOrTheControls() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = controller.session, ui = session.ui
        final class Count { var value = 0 }
        func evaluations(_ read: () -> Void, _ change: () -> Void) -> Int {
            let count = Count()
            withObservationTracking(read) { MainActor.assumeIsolated { count.value += 1 } }
            change()
            return count.value
        }
        let pages = RoomPagesView(session: session, isHosted: true), player = PlayerChromeView(session: session, embedsPages: false)
        func begin() { ui.roomFrozenSize = CGSize(width: 1000, height: 700); ui.roomMove = .entering }
        func end() { ui.roomMove = nil; ui.roomFrozenSize = nil }
        #expect(evaluations({ _ = pages.body }, begin) == 0 && evaluations({ _ = pages.body }, end) == 0)
        #expect(evaluations({ _ = player.body }, begin) == 0 && evaluations({ _ = player.body }, end) == 0)
        #expect(evaluations({ _ = pages.body }, {
            session.model.phase = .playing
            session.model.media = FlayerMediaInfo(title: "Sky Tale", engine: .mpv, renderer: "gpu")
        }) == 0, "nor does a film that starts")
        #expect(evaluations({ _ = RoomPagesView(session: session).body }, begin) == 1, "without a host the view follows the camera itself")
        end()
        await c.shutdown(); c.library.close()
    }

    @Test func aHostThatIsNotShownHasNeitherPointerNorKeys() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = controller.session, canvas = try #require(controller.window?.contentView as? FlayerCanvasView)
        session.ui.playerMounted = true
        canvas.layoutSubtreeIfNeeded()
        let pages = try #require(canvas.layers.pages as? FlayerChromeHostingView), player = try #require(canvas.layers.film.last as? FlayerChromeHostingView)
        /// The pointer, the keys, VoiceOver. Whether the host that is shown takes the keys itself is SwiftUI's to say (it does with a control in it).
        func has(_ host: FlayerChromeHostingView) -> [Bool] { [host.hitTest(NSPoint(x: 600, y: 60)) != nil, host.acceptsFirstResponder, !host.isAccessibilityHidden()] }
        // SwiftUI builds its tree only for an app that somebody reads.
        let app = NSApplication.shared, read = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        app.accessibilitySetValue(true, forAttribute: read)
        defer { app.accessibilitySetValue(false, forAttribute: read) }
        /// Whether a program that walks the tree finds something in it.
        func isRead(_ host: FlayerChromeHostingView) async -> [Bool] {
            for _ in 0..<40 where (host.accessibilityChildren() ?? []).isEmpty { try? await Task.sleep(for: .milliseconds(25)) }
            return [!(host.accessibilityChildren() ?? []).isEmpty, !(host.accessibilityChildrenInNavigationOrder() ?? []).isEmpty]
        }
        #expect(has(player) == [false, false, false])
        #expect(has(pages)[0] && has(pages)[2])
        #expect(await isRead(pages) == [true, true])
        #expect(await isRead(player) == [false, false])
        session.model.phase = .playing
        session.model.media = FlayerMediaInfo(title: "Sky Tale", engine: .mpv, renderer: "gpu")
        #expect(has(pages) == [false, false, false])
        #expect(has(player)[0] && has(player)[2])
        #expect(await isRead(player) == [true, true])
        #expect(await isRead(pages) == [false, false])
        for _ in 0..<50 { await Task.yield() }
        #expect(controller.window?.firstResponder === player, "the keys went over")
        await c.shutdown(); c.library.close()
    }

    /// On the way back the pages are the host that is asked, but nobody can see them for the first third of a second.
    @Test func pagesThatCannotBeSeenYetTakeNoClick() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = controller.session, canvas = try #require(controller.window?.contentView as? FlayerCanvasView)
        canvas.layoutSubtreeIfNeeded()
        let pages = try #require(canvas.layers.pages as? FlayerChromeHostingView), place = NSPoint(x: 600, y: 60)
        session.ui.roomMove = .leaving
        for (progress, takes) in [(0.9, false), (0.3, false), (0.05, true)] {
            session.ui.roomLights.set(.at(progress))
            #expect((pages.hitTest(place) != nil) == takes && !pages.isAccessibilityHidden(), "at \(progress)")
        }
        session.ui.roomMove = nil
        await c.shutdown(); c.library.close()
    }

    /// Left with Esc while the controls are hidden: the film is paused for the way back, and that brings nothing up. A film that is started
    /// on the way has its controls as ever.
    @Test func hiddenControlsStayOutOnTheWayBack() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = controller.session, ui = session.ui, camera = try #require(controller.camera)
        for (isHidden, isSeen) in [(true, true), (false, true), (true, false)] {
            let what: Comment = "hidden \(isHidden), seen \(isSeen)"
            controller.isSeen = { true }
            session.model.phase = .playing
            session.model.media = FlayerMediaInfo(title: "Sky Tale", engine: .mpv, renderer: "gpu")
            for _ in 0..<50 { await Task.yield() }
            camera.finish()
            ui.chromeVisible = !isHidden
            #expect(session.controlsShown == !isHidden && session.isPlaybackRunning, what)
            controller.isSeen = { isSeen }
            session.leavePlayback()
            guard isSeen else { #expect(!ui.controlsStayOut && ui.roomMove == nil, what); continue }
            session.model.phase = .paused
            #expect(ui.roomMove == .leaving && session.controlsShown == !isHidden && controller.roomHosts.showsButtons == !isHidden, what)
            #expect(CenterIndicatorView.drawsPlayButton(overlay: .none, controlsStayOut: ui.controlsStayOut) == !isHidden, what)
            camera.enter(RoomCue(aspect: 16.0 / 9))
            #expect(!ui.controlsStayOut && session.controlsShown, what)
            camera.finish()
            session.model.media = nil; session.model.phase = .idle
            for _ in 0..<50 { await Task.yield() }
            camera.finish()
        }
        await c.shutdown(); c.library.close()
    }

    /// Back in the room the keys are with the pages: Tab, Space and the arrows would otherwise go to a player nobody sees.
    @Test func afterAFilmTheKeysAreWithThePages() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window), session = controller.session, layers = try #require(window.contentView as? FlayerCanvasView).layers
        let pages = try #require(layers.pages), player = try #require(layers.film.last)
        session.customBinding = { _ in nil }
        func key(_ code: UInt16) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                          characters: code == 48 ? "\t" : " ", charactersIgnoringModifiers: code == 48 ? "\t" : " ", isARepeat: false, keyCode: code))
        }
        func settle() async { for _ in 0..<50 { await Task.yield() } }
        let pageControl = UUID()
        // The host itself, and a control in it that Tab has reached.
        for inside in [false, true] {
            session.model.phase = .playing
            session.model.media = FlayerMediaInfo(title: "Sky Tale", engine: .mpv, renderer: "gpu")
            await settle()
            #expect(window.firstResponder === player)
            let control = NSTextView(frame: NSRect(x: 0, y: 0, width: 80, height: 20))
            if inside {
                player.addSubview(control)
                #expect(window.makeFirstResponder(control))
                session.ui.keyboardFocus.set(UUID(), focused: true); session.ui.keyboardFocus.setFocusMovedByKeyboard(true)
            }
            session.model.media = nil; session.model.phase = .idle
            await settle()
            #expect(session.ui.roomMove == nil && window.firstResponder === pages, "a control had them: \(inside); now \(String(describing: window.firstResponder))")
            #expect(!session.ui.keyboardFocus.isActive && !session.ui.keyboardFocus.focusMovedByKeyboard)
            for code: UInt16 in [48, 49, 123, 124, 125, 126] {
                // What a control of the page reports once Tab has reached it.
                if code == 49 { session.ui.keyboardFocus.set(pageControl, focused: true) }
                let event = try key(code)
                #expect(controller.handleMonitored(event, in: window) === event, "key \(code) is the page's")
                #expect(window.firstResponder === pages)
            }
            session.ui.keyboardFocus.clear(); session.ui.keyboardFocus.setFocusMovedByKeyboard(false)
            control.removeFromSuperview()
        }
        // An overlay lies in the player's host, over the room as well.
        session.ui.overlay = .palette; await settle()
        #expect((window.firstResponder as? NSView)?.isDescendant(of: player) == true, "the search field of the palette")
        session.ui.overlay = .none; await settle()
        #expect(window.firstResponder === pages)
        await c.shutdown(); c.library.close()
    }

    /// What was typed in the panels during one film is gone with it, and nothing is taken down or put up while the camera moves.
    @Test func everyFilmFindsTheControlsNew() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = controller.session, ui = session.ui
        func play(_ plays: Bool) async {
            session.model.phase = plays ? .playing : .idle
            session.model.media = plays ? FlayerMediaInfo(title: "Sky Tale", engine: .mpv, renderer: "gpu") : nil
            for _ in 0..<50 { await Task.yield() }
        }
        await play(true)
        #expect(ui.playerMounted && ui.playerNumber == 0)
        await play(false)
        #expect(ui.playerMounted, "not in the frame of the arrival")
        await play(true)
        #expect(ui.playerMounted && ui.playerNumber == 1, "too soon to have been taken down: made anew with the click")
        await play(false)
        for _ in 0..<100 where ui.playerMounted { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!ui.playerMounted)
        await play(true)
        #expect(ui.playerMounted && ui.playerNumber == 1)
        await c.shutdown(); c.library.close()
    }

    /// The film has the window of the films, although the last thing played was music with a window of its own.
    @Test func aFilmFromTheRoomLeavesFromTheFilmsOwnWindow() async throws {
        let memory = MemoryFrames(), video = FlayerWindowController.videoFrameName, audio = FlayerWindowController.audioFrameName
        let (controller, c, folder) = try makeController(frames: memory.frames)
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window), session = controller.session, options = session.ui.options
        defer { session.ui.options = options }
        session.ui.options.separateWindowFramesForAudio = true
        let music = NSRect(x: 40, y: 60, width: 800, height: 500), room = NSRect(x: 100, y: 120, width: 1180, height: 760)
        window.setFrame(room, display: false); memory.look(at: window)
        memory.stored[audio] = music
        session.model.phase = .playing
        session.model.media = FlayerMediaInfo(title: "Song", sourceURL: folder.appendingPathComponent("a.mp3"), engine: .mpv, renderer: "gpu")
        for _ in 0..<50 { await Task.yield() }
        session.model.media = nil; session.model.phase = .idle
        for _ in 0..<50 { await Task.yield() }
        #expect(window.frame == music && controller.frameProfile == audio, "the room keeps the window that was used last")
        // What the camera asks before it reads the size of the room.
        controller.chooseFrame(for: session.roomCue(for: folder.appendingPathComponent("b.mkv")))
        #expect(window.frame == room && controller.frameProfile == video && memory.stored[audio] == music)
        controller.chooseFrame(for: session.roomCue(for: folder.appendingPathComponent("a.mp3")))
        #expect(window.frame == music && controller.frameProfile == audio)
        await c.shutdown(); c.library.close()
    }

    /// And the camera does ask, before it reads it.
    @Test func theRoomIsMeasuredAfterItsFrameWasChosen() {
        let rig = CameraRig(), films = NSRect(x: 60, y: 80, width: 1000, height: 700)
        rig.onChoose = { cue in #expect(!cue.isMusic); rig.window.setFrame(films, display: false) }
        rig.play(2.39)
        #expect(rig.window.frame.width == 1000 && rig.window.frame.height == 418)
        rig.onChoose = { _ in }
        _ = rig.camera.leave(still: nil); rig.run(2.5)
        #expect(rig.window.frame == films)
    }

    /// The system's own memory of a window's frame, under a name nobody else has, which is removed again.
    @Test func theSystemRemembersTheFrameOfTheRoomAndNotOfTheFilm() {
        let name = "FlayerRoomTest" + UUID().uuidString, frames = FlayerWindowFrames.system
        defer { NSWindow.removeFrame(usingName: name) }
        func window() -> NSWindow {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            return window
        }
        let first = window(), room = NSRect(x: 120, y: 140, width: 900, height: 600)
        frames.follow(first, name)
        first.setFrame(room, display: false)
        FlayerWindowController.suspendFrameSaving(true, of: first, profile: name, in: frames)
        first.setFrame(NSRect(x: 120, y: 200, width: 900, height: 380), display: false)
        let second = window()
        frames.recall(second, name)
        #expect(second.frame == room, "the film's size was not stored: \(second.frame)")
        first.setFrame(room.offsetBy(dx: 10, dy: 0), display: false)
        FlayerWindowController.suspendFrameSaving(false, of: first, profile: name, in: frames)
        frames.recall(second, name)
        #expect(second.frame == room.offsetBy(dx: 10, dy: 0))
        frames.follow(first, "")
    }

    /// 最大化并盖住菜单栏 and back, with the real window on the real screen.
    @Test func aWindowThatCoveredTheMenuBarGetsTheFilmsShapeAgain() async throws {
        let (controller, c, folder) = try makeController(frames: MemoryFrames().frames)
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window), session = controller.session, screen = try #require(NSScreen.main)
        window.alphaValue = 0.02; window.ignoresMouseEvents = true
        window.setFrame(NSRect(x: screen.visibleFrame.minX + 60, y: screen.visibleFrame.minY + 40, width: 1000, height: 700), display: false)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        func shape(_ width: Int, _ height: Int) async {
            session.model.phase = .playing
            session.model.media = FlayerMediaInfo(title: "", engine: .mpv, renderer: "gpu")
            c.firstFrame.setDisplaySize(CGSize(width: width, height: height))
            for _ in 0..<200 { try? await Task.sleep(for: .milliseconds(10)); if controller.camera?.isRunning == false, session.ui.roomMove == nil, controller.camera?.filmSizeOnTheWay == nil, !window.inLiveResize { break } }
        }
        await shape(1600, 900)
        for _ in 0..<150 where window.frame.height != 563 { try await Task.sleep(for: .milliseconds(20)) }
        let film = window.frame
        #expect(film.size == NSSize(width: 1000, height: 563))
        session.model.phase = .paused
        controller.perform(.maximizeCoveringMenuBar)
        // The system keeps it below the menu bar; the film's shape does not keep it from the rest of the screen.
        let large = window.frame
        #expect(large.width == screen.frame.width && large.height >= screen.visibleFrame.height, "\(large) of \(screen.frame)")
        await shape(2390, 1000)
        try await Task.sleep(for: .milliseconds(500))
        #expect(window.frame == large, "not an ordinary window: it keeps its size")
        controller.perform(.maximizeCoveringMenuBar)
        for _ in 0..<150 where window.frame.height != 418 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(window.frame.size == NSSize(width: 1000, height: 418), "\(window.frame)")
        #expect((window.contentView as? FlayerCanvasView)?.layers.film.first?.frame.size == window.frame.size)
        // Zoomed, and back: the system's own idea of it is right although the shape is locked.
        controller.perform(.toggleMaximize)
        try await Task.sleep(for: .milliseconds(600))
        let zoomed = window.isZoomed, zoomedFrame = window.frame
        controller.perform(.toggleMaximize)
        for _ in 0..<150 where window.frame.height != 418 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(zoomed && !window.isZoomed && window.frame.size == NSSize(width: 1000, height: 418), "zoomed \(zoomedFrame), then \(window.frame)")
        await c.shutdown(); c.library.close()
    }

    @Test func escapeInAWindowLeavesTheFilm() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window), session = controller.session
        session.customBinding = { _ in nil }
        func escape() throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                          characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        }
        #expect(!controller.handleKey(try escape()), "nothing plays: Esc is not taken")
        session.model.phase = .playing
        session.model.media = FlayerMediaInfo(title: "Sky Tale", engine: .mpv, renderer: "gpu")
        #expect(controller.handleKey(try escape()) && !session.hasMedia)
        await c.shutdown(); c.library.close()
    }

    @Test func theClosedHeightIsNeverTheRememberedOne() {
        let rig = CameraRig(), memory = MemoryFrames(), window = rig.window, start = window.frame, name = "room"
        rig.onHold = { FlayerWindowController.suspendFrameSaving($0, of: window, profile: name, in: memory.frames) }
        memory.frames.follow(window, name)
        rig.camera.enter(RoomCue(aspect: 16.0 / 9))
        rig.hasMedia = true; rig.firstFrame = true
        rig.camera.mediaChanged(aspect: 16.0 / 9, keepsWindow: false)
        rig.run(2.5) { memory.look(at: window); #expect(memory.stored[name] == start) }
        #expect(window.frame.height == 664 && memory.following.isEmpty)
        _ = rig.camera.leave(still: nil)
        rig.run(2.5) { memory.look(at: window); #expect(memory.stored[name] == start) }
        #expect(memory.following == name && window.frame == start)
    }

    @Test func theTitleBarTakesNoClicksFromTheTopRow() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        let close = try #require(window.standardWindowButton(.closeButton))
        #expect(abs(window.frame.height - close.convert(close.bounds, to: nil).midY - 26) <= 1)
        #expect(window.toolbar?.items.isEmpty == true)
        // The middle of the top row, right of the window buttons: the interface gets it, not the title bar.
        let frameView = try #require(window.contentView?.superview)
        let hit = frameView.hitTest(NSPoint(x: 600, y: window.frame.height - 38))
        let content = try #require(window.contentView)
        #expect(hit?.isDescendant(of: content) == true, "\(String(describing: hit))")
        await c.shutdown(); c.library.close()
    }
}
