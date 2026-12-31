import AppKit
import SwiftUI

// The way from the room to the film and back is one movement: a single value `progress` from 0 (the room) to 1 (the film) that a
// critically damped spring carries, so that it never overshoots and can turn round at any moment. The ground, the still, the size of
// the window and the light are all read from that one value. The numbers are the approved sample's.
//
// Who the window's size belongs to. The camera "holds" the window from the moment a film takes its shape until the size in the room has
// been given back; while it does, the size in the room is kept in `RoomWindowTrack` and nothing is remembered as the user's frame
// (`FlayerWindowController.holdWindow`). "Ordinary" is a window that is not full screen, mini, on the desktop, covering the screen or zoomed.
//
// | window             | what happens                             | held afterwards | size                          | shape locked    | frame remembered            |
// |--------------------|------------------------------------------|-----------------|-------------------------------|-----------------|-----------------------------|
// | ordinary, room     | anything starts, frames kept apart       | –               | first the frame of its kind   | –               | the old one, under its name |
// | ordinary, room     | a film starts (seen: glides; unseen: at once) | yes        | room's width, film's shape    | on arrival      | no; the room's was stored   |
// | ordinary, room     | music or a picture starts                | no              | stays                         | no              | yes                         |
// | ordinary, film     | the next item has not said its shape yet | yes             | stays                         | stays           | no                          |
// | ordinary, film     | the next item has another shape          | yes             | present width, new shape      | again           | no                          |
// | ordinary, film     | the user resizes it                      | yes             | the user's                    | stays           | no                          |
// | ordinary, film     | the next item is music                   | no              | back to the room's            | no              | yes, under its own profile  |
// | ordinary, music    | the next item is a film                  | yes             | present width, film's shape   | yes             | no                          |
// | ordinary, film     | back to the room                         | no              | the room's, about its middle  | no              | yes                         |
// | not ordinary       | a film starts, changes or closes         | as before       | never touched                 | no              | as before                   |
// | ordinary again     | a film is playing                        | yes             | film's shape if it differs    | yes             | no                          |
// | ordinary again     | nothing plays, and it was held           | no              | the room's                    | no              | yes                         |

/// A critically damped spring towards a target, by its formula: where it is depends on the time that has passed and not on how often
/// anybody looked.
struct RoomSpring: Equatable {
    var value: Double
    var velocity = 0.0
    var target: Double
    /// The distance and speed under which the spring has arrived.
    var tolerance = 0.0006
    static let enter = 7.6
    static let leave = 8.6

    init(_ value: Double, tolerance: Double = 0.0006) { self.value = value; target = value; self.tolerance = tolerance }

    var isSettled: Bool { value == target && velocity == 0 }

    mutating func step(_ dt: Double, stiffness k: Double) {
        guard !isSettled, dt > 0 else { return }
        let away = value - target, pull = velocity + k * away, fade = exp(-k * dt)
        value = target + (away + pull * dt) * fade
        velocity = (velocity - k * pull * dt) * fade
        if abs(target - value) < tolerance, abs(velocity) < tolerance * 17 { finish() }
    }

    mutating func finish() { value = target; velocity = 0 }
}

enum RoomCurve {
    static func smooth(_ x: Double, _ from: Double = 0, _ to: Double = 1) -> Double {
        let t = min(max((x - from) / (to - from), 0), 1)
        return t * t * (3 - 2 * t)
    }
}

/// How bright the three things of the window are at a point of the way.
struct RoomLight: Equatable, Sendable {
    /// The pages, the sidebar and the window buttons of the room.
    var pages = 1.0
    /// Black over the ground.
    var veil = 0.0
    /// The controls of the player.
    var player = 0.0

    static let room = RoomLight()
    static let film = RoomLight(pages: 0, veil: 0.30, player: 1)

    /// While the camera moves. Under Reduce Motion it does not: one cross-fade.
    static func at(_ progress: Double, moves: Bool = true) -> RoomLight {
        guard moves else { return RoomLight(pages: 1 - progress, veil: 0.30 * progress, player: progress) }
        return RoomLight(pages: 1 - RoomCurve.smooth(progress, 0, 0.34), veil: 0.30 * RoomCurve.smooth(progress, 0, 0.92),
                         player: RoomCurve.smooth(progress, 0.90, 0.99))
    }
}

/// Publishes the light to the few small modifiers that follow it; the pages themselves are not evaluated again for it.
@MainActor
final class RoomLights: ObservableObject {
    @Published private(set) var light = RoomLight.room
    /// The host of the pages follows the light itself (its transparency is a property of a view, nothing is evaluated for it).
    var applies: ((RoomLight) -> Void)?
    /// A window drives the light. Without one (offscreen pictures, a view under test) both sides are simply lit.
    var isDriven = false

    /// `player`: how the player's side is to be drawn meanwhile, where its host or SwiftUI itself carries the fade.
    func set(_ next: RoomLight, player: Double? = nil) {
        let drawn = player ?? next.player
        guard next != current || drawn != light.player else { return }
        // The player's side is the only one that SwiftUI draws in the window; it is not told of steps that change nothing for it.
        let changesPlayer = drawn != light.player || applies == nil
        if drawn != next.player { quiet = next } else { quiet = changesPlayer ? nil : next }
        if changesPlayer { light = RoomLight(pages: next.pages, veil: next.veil, player: drawn) }
        applies?(next)
    }

    /// The light as it is now, also where only the pages' part of it has changed.
    var current: RoomLight { quiet ?? light }
    private var quiet: RoomLight?
}

/// Lights a side of the window by the camera's position. It is the only thing evaluated for every frame.
struct RoomLit: ViewModifier {
    enum Side { case pages, player }
    @ObservedObject var lights: RoomLights
    let side: Side

    func body(content: Content) -> some View {
        let light = !lights.isDriven ? 1 : side == .pages ? lights.light.pages : lights.light.player
        content.opacity(light).allowsHitTesting(light > 0.5)
    }
}

/// Where the ground, the still and the frozen picture of the film stand (top-left origin) at a point of the way.
struct RoomPose: Equatable {
    /// The whole ground: at rest exactly the window.
    var ground: CGRect
    var still: CGRect
    /// The still and the frozen picture show only inside this: the window, closing to the film's own shape where bars remain.
    var clip: CGRect
    var frozen: CGRect
    var stillOpacity: Double
    /// How soft the still's left and lower edges are: 1 in the room, where it runs into the ground, 0 on the screen.
    var stillEdge: Double
    /// Black over the ground.
    var veil: Double

    struct Layout: Equatable {
        /// The window as it was in the room, and where its content column begins.
        var room: CGSize
        var contentX: CGFloat
        /// The window as it is on arrival, and the shape of the film in it.
        var film: CGSize
        var aspect: Double
        var hasStill: Bool
        /// 1: the room is there from the start of the way, and nothing goes to black for want of a still (`RoomWay.lit`). nil: as the still says.
        var lit: Double?

        /// The film's own rectangle in the window on arrival.
        var picture: CGRect {
            let ratio = CGFloat(max(aspect, 0.1))
            let width = min(film.width, film.height * ratio), height = width / ratio
            return CGRect(x: (film.width - width) / 2, y: (film.height - height) / 2, width: width, height: height)
        }
    }

    /// `window` is the height the window has now.
    static func at(_ progress: Double, layout l: Layout, windowHeight: CGFloat, moves: Bool = true) -> RoomPose {
        let g = CGFloat(moves ? progress : 0), s = moves ? g : 1
        let content = max(l.room.width - l.contentX, 1), height = content * 9 / 16
        let picture = l.picture
        // On arrival the still fills the film's rectangle; for a film of 16:9 that is exactly the window's width.
        let end = max(picture.width / content, picture.height / height)
        let endX = l.film.width / 2 - content * end / 2, endY = l.film.height / 2 - height * end / 2
        func still(_ g: CGFloat) -> CGRect {
            let zoom = 1 + (end - 1) * g
            return CGRect(x: l.contentX * (1 - g) + endX * g, y: endY * g, width: content * zoom, height: height * zoom)
        }
        let now = still(g), zoom = now.width / content
        // The ground goes with the still. A low, wide window can grow for the film: the ground then grows a little more, so that it
        // never runs out.
        let width = l.room.width + (l.film.width - l.room.width) * s
        let scale = max(zoom, windowHeight / max(l.room.height, 1), width / max(l.room.width, 1))
        let size = CGSize(width: l.room.width * scale, height: l.room.height * scale)
        let ground = CGRect(x: min(max(now.minX - l.contentX * scale, width - size.width), 0), y: min(max(now.minY, windowHeight - size.height), 0), width: size.width, height: size.height)
        let whole = CGRect(x: 0, y: 0, width: width, height: windowHeight)
        let clip = blend(whole, picture, s)
        // The frozen picture is the film as it stood: it goes back into the place of the still.
        let ratio = picture.width / max(picture.height, 1), home = still(0)
        let column = CGRect(x: home.minX, y: home.midY - home.width / ratio / 2, width: home.width, height: home.width / ratio)
        let bars = picture.width < l.film.width - 1 || picture.height < l.film.height - 1
        let light = RoomLight.at(progress, moves: moves), dark = bars ? 1 : 1 - (l.lit ?? (l.hasStill ? 1 : 0))
        return RoomPose(ground: ground, still: still(s), clip: clip, frozen: blend(column, picture, s),
                        stillOpacity: l.hasStill ? (moves ? RoomCurve.smooth(progress, 0, 0.62) : progress) : 0, stillEdge: Double(1 - s),
                        // Without a still, and beside a film that does not fill the window, the room goes all the way to black.
                        veil: light.veil + max(0, RoomCurve.smooth(progress, 0.25, 0.95) - light.veil) * dark)
    }

    private static func blend(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
        CGRect(x: a.minX + (b.minX - a.minX) * t, y: a.minY + (b.minY - a.minY) * t, width: a.width + (b.width - a.width) * t, height: a.height + (b.height - a.height) * t)
    }
}

/// The window's own part of the movement: from the size it has in the room to the film's shape, evenly above and below its middle.
/// Every frame is measured from the fixed middle and never from the last rounded one, so nothing adds up.
struct RoomWindowTrack: Equatable {
    /// The size in the room; the way back ends exactly there.
    var room: CGSize
    var film: CGSize
    private(set) var middle: CGPoint
    private(set) var placed: CGRect?
    /// Where the window started; if nobody moved it, it comes back to this very frame.
    private var origin: CGRect?

    init(room frame: CGRect, film: CGSize) {
        room = frame.size; self.film = film
        middle = CGPoint(x: frame.midX, y: frame.midY)
        placed = frame; origin = frame
    }

    /// The film's window: the same width and the film's height, not higher than the screen. The smallest height of the room does not
    /// apply: a wide film in a narrow window is a low window, without bars.
    static func filmSize(width: CGFloat, aspect: Double, maximumHeight: CGFloat = .greatestFiniteMagnitude) -> CGSize {
        CGSize(width: width, height: max(min((width / CGFloat(max(aspect, 0.1))).rounded(), maximumHeight), FlayerMetrics.minimumFilmWindow.height))
    }

    /// Moved by hand meanwhile (or resized), the window goes on from where it was put.
    mutating func follow(_ now: CGRect) {
        guard let placed, abs(placed.minX - now.minX) >= 1 || abs(placed.minY - now.minY) >= 1 || abs(placed.width - now.width) >= 1 || abs(placed.height - now.height) >= 1 else { return }
        middle = CGPoint(x: now.midX, y: now.midY)
        self.placed = now
        origin = nil
    }

    /// Where the window shows at a point of the way, unrounded; `film` is the size it is going to at that moment. A film higher than the
    /// room's window must not push it out of the screen it was in.
    func outline(at t: CGFloat, film: CGSize, visible: CGRect?) -> CGRect {
        func middled(_ size: CGSize) -> CGRect { CGRect(x: middle.x - size.width / 2, y: middle.y - size.height / 2, width: size.width, height: size.height) }
        var now = middled(CGSize(width: room.width + (film.width - room.width) * t, height: room.height + (film.height - room.height) * t))
        if let visible, film.height > room.height, film.height <= visible.height {
            let end = middled(film)
            now.origin.y += (min(max(end.minY, visible.minY), visible.maxY - film.height) - end.minY) * t
        }
        return now
    }

    /// A frame of whole points.
    func rest(at t: CGFloat, visible: CGRect?) -> CGRect {
        if t == 0, let origin { return origin }
        let size = CGSize(width: (room.width + (film.width - room.width) * t).rounded(), height: (room.height + (film.height - room.height) * t).rounded())
        var next = CGRect(x: (middle.x - size.width / 2).rounded(.down), y: (middle.y - size.height / 2).rounded(.down), width: size.width, height: size.height)
        // A film higher than the room's window must not push the window out of the screen it was in.
        if let visible, size.height > room.height, size.height <= visible.height { next.origin.y = min(max(next.minY, visible.minY), visible.maxY - size.height) }
        return next
    }

    /// The camera gave the window this frame, to have room for the way.
    mutating func stand(at frame: CGRect) { placed = frame }

    /// The frame at a point of the way; nil when it is less than a point away from where the window stands.
    mutating func frame(at progress: Double, now: CGRect, visible: CGRect? = nil) -> CGRect? {
        follow(now)
        let t = CGFloat(min(max(progress, 0), 1))
        let next = rest(at: t, visible: visible)
        if t == 0, origin != nil { placed = next; return next == now ? nil : next }
        guard abs(next.height - now.height) >= 1 || abs(next.width - now.width) >= 1 || abs(next.minY - now.minY) >= 1 else { return nil }
        placed = next
        return next
    }
}

extension FlayerMetrics {
    /// The smallest window while a film gives it its shape: 640 × 400 would put bars beside many films.
    static let minimumFilmWindow = minimumMiniWindow
}

/// What the camera is told when a film is started.
struct RoomCue {
    var still: CGImage?
    /// Width by height, when the library knows it; the engine says it later.
    var aspect: Double?
    /// The file has no moving picture (music, with a cover or without) or is a picture itself: the window keeps its size.
    var keepsWindow = false
    /// Music may have a window frame of its own.
    var isMusic = false
    /// What it is cannot be told before the player has opened it (a folder, a playlist): the window waits for that where it stands.
    var kindIsKnown = true
}

/// Where the main window is between its two states. nil in `FlayerUIState.roomMove` means it rests in one of them.
enum RoomMove: Equatable, Sendable { case entering, leaving }

/// Moves the main window between the room and the film. The window controller owns it and answers its questions; it knows nothing of
/// the player. It decides where things go and when; the pictures in between are drawn up at once with every order and played by the
/// window server (`RoomTrajectory`, `RoomFlight`), however busy the main thread is.
@MainActor
final class RoomCamera: NSObject {
    /// What the camera asks of the window and the player.
    struct Surroundings {
        var hasMedia: () -> Bool
        /// The window can be seen, so a movement can be.
        var isSeen: () -> Bool
        /// The window is an ordinary one: not full screen, not the mini player, not on the desktop, not zoomed.
        var isFree: () -> Bool
        var firstFrame: () -> Bool
        var reducesMotion: () -> Bool = { FlayerAccessibility.reduceMotion }
        var pause: () -> Void
        var close: () -> Void
        /// Before the size in the room is read: the window may have another frame for this kind of file.
        var choosesFrame: (RoomCue) -> Void = { _ in }
        /// Where the content column begins in a window of this size.
        var contentX: (CGSize) -> CGFloat
        /// The picture on the screen, for the way back, if it can be had while the film still fills the window. Nobody waits for it.
        var frozen: () async -> CGImage?
        /// The camera takes the window's size (true, asked before it changes) or has given it back (false).
        var holdsWindow: (Bool) -> Void
        /// The window is moved for a moment and will be put back: nobody is to remember where it stands (true), or it is back (false).
        var standsAside: (Bool) -> Void = { _ in }
        /// Everything else that depends on where the window is (buttons, the aspect lock).
        var changed: () -> Void
        /// The views that fade on the way.
        var hosts: () -> RoomHosts = { RoomHosts() }
        /// Runs something while the film's own thread draws nothing, and is told when that may go on (`MPVVideoView.whileDrawingRests`).
        var whileFilmRests: @MainActor (_ work: @escaping @MainActor (_ done: @escaping () -> Void) -> Void) -> Void = { $0({}) }
    }

    private weak var window: NSWindow?
    private let view: RoomStageView
    private let ui: FlayerUIState
    private let around: Surroundings

    /// How far everything is, at `time`.
    private var way = RoomWay()
    private(set) var spring: RoomSpring { get { way.spring } set { way.spring = newValue } }
    private var filmWidth: RoomSpring { get { way.filmWidth } set { way.filmWidth = newValue } }
    private var filmHeight: RoomSpring { get { way.filmHeight } set { way.filmHeight = newValue } }
    private var sizeIsSettled: Bool { way.sizeIsSettled }
    /// Set while the camera holds the window.
    private(set) var track: RoomWindowTrack?
    private var cue = RoomCue()
    private var aspect = 16.0 / 9 {
        didSet {
            way.tall.target = 1 / aspect
            if way.isSettled || spring.value == 0 { way.tall.finish() }
        }
    }
    /// The player has said what shape this file has; until then 16:9 is a guess, good enough for the way in only.
    private var knowsAspect = false
    /// The file `knowsAspect` is about. Another one says its own shape, and until it does the window stays as it is.
    private var file: URL?
    /// The shape the window was last given.
    private var shaped: Double?
    /// What is loaded has no picture: the window keeps the size of the room.
    private var keepsWindow = false
    /// The room's size and column the pictures are laid out for.
    private var room = CGSize.zero
    private var contentX: CGFloat = 0
    private var moves: Bool { get { way.moves } set { way.moves = newValue } }
    /// The window follows this movement: it is held, and an ordinary one.
    private var resizes = false
    /// 1 while the still lies over the video, down to 0 when the film's first frame is there. Without a limit: a source may never give one.
    private(set) var cover: Double { get { way.cover } set { way.cover = newValue } }
    private var frozenOpacity: Double { get { way.frozen } set { way.frozen = newValue } }
    /// The same on the way back, up to 1.
    private var reveal: Double { get { way.reveal } set { way.reveal = newValue } }
    /// On the way back: the player is still to be closed, whatever has become of the film since.
    private(set) var closesOnArrival = false
    /// Media has been there since the last order to play, so its absence means that the open failed.
    private var sawMedia = false
    /// Has the window server play the way.
    let flight: RoomFlight
    /// What the way that is being played was drawn up from; another order means another way.
    private var order: Order?
    /// The time `way` is at. Whoever looks takes it on to now (`catchUp`).
    private var time = 0.0
    /// The clock the window server goes by. Tests set their own.
    var clock: () -> Double = { CACurrentMediaTime() }
    private var follower: Task<Void, Never>?
    /// Counts the ways, so that nothing is done for one that is over.
    private var number = 0
    /// A way is drawn up and nothing of it has been handed over yet. It begins then, however long that takes; until then nothing moves.
    private var waits = false

    static let dissolve = RoomWay.dissolve
    static let arrival = RoomWay.arrival
    /// The picture stands still for as long as this after a click: the way has to be with the window server before it begins, and so
    /// nothing of it is missed. Nobody sees it; the button has answered already.
    static let readying = 0.05
    /// A way that is changed goes on for two refreshes as it was.
    static let handover = 1.0 / 30

    init(window: NSWindow, view: RoomStageView, ui: FlayerUIState, around: Surroundings) {
        self.window = window; self.view = view; self.ui = ui; self.around = around
        flight = RoomFlight(window: window, stage: view)
        super.init()
        ui.roomLights.isDriven = true
        view.needsFrames = { [weak self] in self?.run() }
        view.clock = { [weak self] in self?.clock() ?? CACurrentMediaTime() }
        view.changedSize = { [weak self] in self?.windowChangedSize() }
        rest()
    }

    var move: RoomMove? { ui.roomMove }
    /// The window's size belongs to the film; its size in the room is kept and given back.
    var holdsWindow: Bool { track != nil }
    /// Where the camera itself last put the window.
    var placedFrame: CGRect? { track?.placed }
    /// The window as it shows; on the way the window itself is as large as all of the way.
    var shownFrame: CGRect? { flight.isShaped ? scene().outline(way) : window?.frame }
    var isRunning: Bool { view.isTurning || flight.trajectory != nil }
    private var restsAtFilm: Bool { ui.roomMove == nil && spring.target == 1 }

    // MARK: Orders

    /// A film was started. Called in the same turn as the click; the player opens it meanwhile.
    func enter(_ next: RoomCue) {
        catchUp()
        let turns = ui.roomMove == .leaving
        if ui.roomMove == nil {
            guard !around.hasMedia() else { return }
            cue = next
            // Nobody would see the way: the film's shape is given at once when the player knows it (`mediaChanged`).
            guard around.isSeen(), let window else { return }
            RoomPace.shared?.begin("in")
            keepsWindow = next.keepsWindow || !next.kindIsKnown
            begin(at: window)
        }
        cue = next
        keepsWindow = next.keepsWindow || !next.kindIsKnown
        // Nobody sees the player's controls before the film lights up; until then they do not follow what the player says.
        ui.holdControls()
        if turns { turnRound() }
        // Turned round on the way back: the new film replaces the one that was to be closed.
        closesOnArrival = false
        // The state of the open before this one says nothing about this one.
        sawMedia = around.hasMedia()
        if ui.roomMove != .entering { cover = 1 }
        knowsAspect = false
        aim(next.aspect ?? (turns ? aspect : 16.0 / 9))
        view.setStill(next.still)
        aimLight(next.still != nil, atOnce: ui.roomMove == nil)
        spring.target = 1
        ui.roomMove = .entering
        ui.roomFrozenSize = room
        around.changed()
        run()
    }

    /// Turned round on the way back. After music the window is nobody's: it takes the frame this kind of file has and follows the new film
    /// from there. After a film it is still held; for what keeps the window it goes on to the size it had in the room.
    private func turnRound() {
        guard let window, around.isFree() else { return }
        if track == nil {
            chooseFrameOnTheWay()
            if !keepsWindow { takeWindow(window); resizes = true }
        } else if keepsWindow, resizes, let track { aimSize(track.room) }
    }

    private func chooseFrameOnTheWay() {
        guard let window else { return }
        around.choosesFrame(cue)
        guard window.frame.size != room else { return }
        room = window.frame.size
        contentX = around.contentX(room)
        startSize(room)
        ui.roomFrozenSize = room
    }

    /// Back to the room; the player is closed when the camera has arrived. Returns false when nothing can be shown and the caller
    /// closes at once.
    func leave(still: CGImage?) -> Bool {
        if ui.roomMove == .leaving { return true }
        catchUp()
        guard around.hasMedia() || ui.roomMove == .entering, around.isSeen(), let window else { return false }
        RoomPace.shared?.begin("out")
        // Before anything that takes time: the order is answered with it.
        putControlsOut()
        let rests = ui.roomMove == nil
        if rests || spring.isSettled { beginReturn(at: window) }
        let shown = rests && cover == 0
        view.setFrozen(nil)
        frozenOpacity = 0
        // Until there is a picture of the film, and if there is none, the room comes up over the paused film itself.
        reveal = shown ? 0 : cover
        around.pause()
        cue.still = still ?? (rests ? nil : cue.still)
        view.setStill(cue.still)
        // Back from a film that fills a window which grows on the way: what comes up beside the film is the room, not black.
        aimLight(cue.still != nil || shown && resizes, atOnce: rests)
        cover = 1
        // Nothing to close when the film never got as far as being opened.
        closesOnArrival = around.hasMedia()
        turnBack(isOut: true)
        if shown { askForPicture() }
        return true
    }

    private func aimLight(_ lit: Bool, atOnce: Bool) {
        way.litTarget = lit ? 1 : 0
        if atOnce { way.lit = way.litTarget }
    }

    /// The film's last picture goes back into the room with the camera. It is of use only while the film still nearly fills the window;
    /// one that comes later is dropped.
    private func askForPicture() {
        trip += 1
        let asked = trip
        picture?.cancel()
        picture = Task { [weak self] in
            guard let frozen = self?.around.frozen, let image = await frozen(), !Task.isCancelled else { return }
            self?.catchUp()
            guard let self, self.trip == asked,
                  self.ui.roomMove == .leaving, self.moves, self.spring.value > Self.pictureUntil else { return }
            self.view.setFrozen(image)
            self.frozenOpacity = 1
            self.reveal = 1
            self.run()
        }
    }
    private var trip = 0
    private var picture: Task<Void, Never>?
    private static let pictureUntil = 0.85
    static let controlsFrom = 0.85

    /// The player's state changed: media came, went, or turned out to have another shape. `keepsWindow` is nil while nothing is known.
    func mediaChanged(aspect known: Double?, keepsWindow keeps: Bool?, isMusic: Bool = false, file loaded: URL? = nil) {
        catchUp()
        let hasMedia = around.hasMedia()
        if let loaded, loaded != file { file = loaded; knowsAspect = false }
        switch ui.roomMove {
        case .leaving: return run()
        case .entering:
            if hasMedia { sawMedia = true } else if sawMedia { reveal = 1; return turnBack() }
        case nil:
            // Closed by something other than the way back (a failure, the end of the queue): the camera still goes back.
            if !hasMedia, spring.target == 1 {
                guard around.isSeen(), let window else { return cut() }
                beginReturn(at: window)
                cover = 1; reveal = 1
                view.setStill(cue.still)
                aimLight(cue.still != nil, atOnce: true)
                return turnBack()
            }
            if hasMedia != (spring.target == 1) { cut() }
        }
        guard hasMedia else { return run() }
        defer { around.changed() }
        if let keeps, !cue.kindIsKnown {
            // What was in the folder is known now: the window takes the frame of its kind before the film takes the window.
            cue.kindIsKnown = true
            cue.isMusic = isMusic
            if ui.roomMove == .entering, track == nil, around.isFree() { chooseFrameOnTheWay() }
        }
        if let keeps, keeps != keepsWindow {
            keepsWindow = keeps
            if keeps { shaped = nil }
            if keeps, resizes, !restsAtFilm, let track { aimSize(track.room) }
            // It is a film after all: from where it stands, the window goes the rest of the way with it.
            if !keeps, ui.roomMove == .entering, track == nil, around.isFree(), let window { takeWindow(window); resizes = true }
        }
        if !keepsWindow, let known, known.isFinite, known > 0.1 {
            knowsAspect = true
            if restsAtFilm { aspect = known } else { aim(known) }
        }
        if restsAtFilm { fitAtRest() }
        run()
    }

    /// Nothing came of an order to play (handed to another application, refused): back to the room.
    func openEnded() {
        guard ui.roomMove == .entering, !around.hasMedia() else { return }
        catchUp()
        reveal = 1
        turnBack()
    }

    /// To the end of whatever is under way, at once: before a command that sets the window itself, when the window goes out of sight.
    func finish() {
        // Whatever becomes of it, the window is an ordinary one again.
        defer { endFlight() }
        guard ui.roomMove != nil || !sizeIsSettled || cover > 0 else { return }
        let moved = !sizeIsSettled || !spring.isSettled
        way.lead = nil
        finishSize(); spring.finish()
        if moved { placeWindow() }
        if spring.target == 1 {
            if ui.roomMove == .entering, !around.hasMedia() { spring.target = 0; spring.finish(); placeWindow(); arriveInRoom(); return }
            // Nobody sees the window and the film still has no picture: the still goes on waiting, for when it is seen again.
            if around.firstFrame() { cover = 0 }
            arriveAtFilm()
        } else { arriveInRoom() }
    }

    /// The window can be seen again: what the ground still had to change goes on.
    func wake() { run() }

    /// The window left or took one of its other forms (full screen, mini, desktop, covering the screen, zoomed).
    func windowFormChanged() {
        if flight.isShaped, !around.isFree() { giveUpShape() }
        guard ui.roomMove == nil else { return }
        catchUp()
        if spring.target == 1 { fitAtRest() } else if around.isFree() { giveWindowBack() }
        around.changed()
        run()
    }

    // MARK: The window

    private func takeWindow(_ window: NSWindow) {
        around.holdsWindow(true)
        track = RoomWindowTrack(room: window.frame, film: window.frame.size)
        shaped = nil
    }

    /// The room's size again, about where the window stands, and the window is the user's.
    private func giveWindowBack() {
        guard var last = track, let window else { return }
        if let frame = last.frame(at: 0, now: window.frame) { window.setFrame(frame, display: true) }
        track = nil; shaped = nil; resizes = false
        around.holdsWindow(false)
    }

    /// From the size the window has now, which the user may have changed.
    private func adopt(_ window: NSWindow) {
        // Still on its way to another size: it goes on from where it is, as fast as it is.
        if flight.isShaped { return }
        track?.follow(window.frame)
        startSize(window.frame.size)
    }

    private func startSize(_ size: CGSize) {
        track?.film = size
        filmWidth = RoomSpring(Double(size.width), tolerance: 0.4)
        filmHeight = RoomSpring(Double(size.height), tolerance: 0.4)
        way.tall.finish()
    }

    /// Another form (zoomed, full screen, mini) took the window while it was on its way to a new size: it still has to get there.
    private var isUnfinished = false

    private func noteUnfinished() {
        guard resizes, restsAtFilm, let placed = track?.placed?.size else { return }
        if abs(placed.width - CGFloat(filmWidth.target)) > 1 || abs(placed.height - CGFloat(filmHeight.target)) > 1 { isUnfinished = true }
    }

    private func aimSize(_ size: CGSize) { filmWidth.target = Double(size.width); filmHeight.target = Double(size.height) }
    private func finishSize() { way.finishSize() }

    /// Out of the room: the window as it stands is what the way back ends at.
    private func begin(at window: NSWindow) {
        if track != nil, around.isFree() { giveWindowBack() }
        around.choosesFrame(cue)
        room = window.frame.size
        contentX = around.contentX(room)
        moves = !around.reducesMotion()
        frozenOpacity = 0
        view.setFrozen(nil)
        startSize(room)
        // Not ordinary: a window that is still held from before stays held, so that its size in the room is not lost.
        guard !keepsWindow, around.isFree() else { resizes = false; return }
        takeWindow(window)
        resizes = true
    }

    private func beginReturn(at window: NSWindow) {
        resizes = track != nil && around.isFree()
        room = resizes ? track?.room ?? window.frame.size : window.frame.size
        if resizes { adopt(window) } else { startSize(window.frame.size) }
        contentX = around.contentX(room)
        leftAt = flight.isShaped ? CGSize(width: filmWidth.target, height: filmHeight.target) : window.frame.size
        isUnfinished = false
        spring = RoomSpring(1)
    }

    private func filmHeight(for width: CGFloat) -> Double {
        let limit = (window?.screen ?? NSScreen.main)?.visibleFrame.height ?? .greatestFiniteMagnitude
        return Double(RoomWindowTrack.filmSize(width: width, aspect: aspect, maximumHeight: limit).height)
    }

    /// The film has this shape. Before the camera has left, the way is simply another one; on the way the height glides to it.
    private func aim(_ next: Double) {
        guard next.isFinite, next > 0.1 else { return }
        aspect = next
        guard resizes, !keepsWindow, track != nil else { return }
        filmHeight.target = filmHeight(for: CGFloat(filmWidth.target))
        shaped = next
        if spring.value == 0 { finishSize() }
    }

    /// While a film rests in the window: takes, shapes or gives back the window as the table says. Nothing happens when it is right.
    private func fitAtRest() {
        guard restsAtFilm, around.hasMedia(), let window else { return }
        guard around.isFree() else { noteUnfinished(); giveUpShape(); resizes = false; return }
        let unfinished = isUnfinished
        isUnfinished = false
        if keepsWindow {
            guard let home = track?.room else { return }
            // Width and height go back together; the window is given back when it has arrived.
            if unfinished || ((!resizes || sizeIsSettled) && CGSize(width: filmWidth.target, height: filmHeight.target) != home) { adopt(window); aimSize(home) }
            resizes = true
        } else {
            guard knowsAspect else { return }
            if track == nil { takeWindow(window) }
            guard shaped.map({ abs($0 - aspect) >= 0.005 }) ?? true || unfinished else { resizes = true; return }
            adopt(window)
            resizes = true
            shaped = aspect
            filmHeight.target = filmHeight(for: flight.isShaped ? CGFloat(filmWidth.target) : window.frame.width)
        }
        moves = true
        if !around.isSeen() || around.reducesMotion() { finishSize(); placeWindow() }
        settleAtRest()
        around.changed()
        // The film's own views have the new size already, so the window must get there, whoever asked for it.
        guard !sizeIsSettled else { return }
        run()
    }

    private func settleAtRest() {
        if restsAtFilm, keepsWindow, track != nil, resizes, sizeIsSettled, spring.isSettled { giveWindowBack(); around.changed() }
    }

    /// The size the film's own views have while the window is on its way: that of the arrival, from the first moment. nil at rest.
    var filmSizeOnTheWay: CGSize? {
        guard let window, ui.roomMove != nil || !sizeIsSettled else { return nil }
        guard resizes, track != nil else { return window.frame.size }
        return ui.roomMove == .leaving ? leftAt : CGSize(width: filmWidth.target, height: filmHeight.target)
    }
    /// The film's size when the way back began.
    private var leftAt = CGSize.zero

    /// The shape the window keeps while the film plays in it; nil when the user may give it any, and when it does not have the shape
    /// (a film too high for the screen, a size chosen by a command): a lock would make it jump.
    var lockedAspect: Double? {
        guard resizes, !keepsWindow, track != nil, restsAtFilm, spring.isSettled, sizeIsSettled, shaped != nil, let size = window?.frame.size,
              around.isFree(), abs(size.width / CGFloat(aspect) - size.height) <= 2 else { return nil }
        return aspect
    }

    /// `isOut`: the controls have been put out already.
    private func turnBack(isOut: Bool = false) {
        if !isOut { putControlsOut() }
        if spring.value < 1 { leftAt = CGSize(width: filmWidth.target, height: filmHeight.target) }
        spring.target = 0
        moves = !around.reducesMotion()
        ui.roomMove = .leaving
        ui.roomFrozenSize = room
        // It is out of sight over a film; what it shows when it is there again is the beginning of this way.
        pose(scene().moment(way))
        view.isHidden = false
        around.changed()
        run()
    }

    /// Under Reduce Motion they fade with the pages, in one.
    private func putControlsOut() {
        if !around.reducesMotion() { flight.putOut(around.hosts(), isLit: ui.roomLights.light.player > 0, now: clock()) }
    }

    // MARK: Steps

    /// Takes everything on by so much time, by hand. In the window it is the clock that does (`catchUp`).
    func step(_ dt: Double) {
        _ = view.step(dt, reducesMotion: around.reducesMotion())
        time += dt
        go(dt)
    }

    /// Up to now. While nothing is on its way there is nothing to take on.
    private func catchUp() {
        guard flight.trajectory != nil, !waits else { return }
        let now = clock(), passed = now - time
        guard passed > 0 else { return }
        time = now
        go(passed)
    }

    private func go(_ dt: Double) {
        // A window that rests is the user's to resize: it is placed only while something moves it.
        let places = !spring.isSettled || !sizeIsSettled
        // The time that has passed was still without the film's first picture, if it has only come now.
        way.advance(dt, move: ui.roomMove)
        way.mayUncover = around.hasMedia() && around.firstFrame()
        if flight.isShaped, !around.isFree() { noteUnfinished(); giveUpShape() }
        if places, way.isSettled { placeWindow() }
        // While the player's side is still dark: what it lights up then has everything, and is evaluated once. A film that has no picture
        // yet has not said everything either; its controls come with the picture or on arrival. Under Reduce Motion the way is as short as
        // their own fade, which comes after it.
        if moves, ui.roomMove == .entering, ui.controlsHeld, spring.target == 1, spring.value >= Self.controlsFrom, around.hasMedia(), around.firstFrame() {
            ui.releaseControls()
            // They come late, into a light that is on already: the window buttons with them.
            if ui.roomLights.light.player > 0 { flight.lightButtons(around.hosts(), now: time) }
        }
        draw()
        if spring.isSettled {
            if spring.target == 0, ui.roomMove == .leaving { arriveInRoom() }
            else if spring.target == 1, ui.roomMove == .entering, around.hasMedia() { arriveAtFilm() }
        }
        settleAtRest()
        if needsFrames { fly() } else { endFlight() }
    }

    /// Whether another frame would differ. Waiting for a slow film does not count: its first frame starts the way again.
    private var needsFrames: Bool {
        if !spring.isSettled || !sizeIsSettled || ui.roomMove == .leaving { return true }
        // Arrived, but not yet told so.
        if ui.roomMove == .entering, around.hasMedia() { return true }
        if frozenOpacity > 0, ui.roomMove == .entering { return true }
        guard spring.target == 1, cover > 0 else { return false }
        // Under Reduce Motion the camera can have turned round and be there before the ground is dark.
        return way.lit != way.litTarget || around.hasMedia() && around.firstFrame()
    }

    /// The window's real frame, at the end of a way.
    private func placeWindow() {
        guard resizes, let window, track != nil else { return }
        guard around.isFree() else { return noteUnfinished() }
        track?.film = CGSize(width: filmWidth.value, height: filmHeight.value)
        let next = track?.frame(at: moves ? spring.value : spring.target, now: window.frame, visible: visible)
        if flight.isShaped { land(at: next) } else if let next { roomPaced("setFrame") { window.setFrame(next, display: false) } }
    }

    private var visible: CGRect? { (window?.screen ?? NSScreen.main)?.visibleFrame }

    /// The way is over, or another way begins where the window stands: everything is where it is at this moment, for good.
    private func land(at frame: CGRect?) {
        order = nil
        number += 1
        waits = false
        // The controls that their host has put out: it lets go of them now, and they must not be there again for a moment.
        if ui.roomMove == .leaving, flight.isPutOut, flight.fadesPlayer {
            ui.roomLights.set(withoutControls(ui.roomLights.current))
            around.hosts().player?.layoutSubtreeIfNeeded()
        }
        flight.giveControlsBack(around.hosts())
        flight.land(at: frame) { [self] in draw() }
    }

    /// Another form (full screen, zoomed) took the window on the way. It has its frame already.
    private func giveUpShape() { if flight.isShaped { land(at: nil) } }

    private func endFlight() {
        follower?.cancel()
        if flight.trajectory != nil || flight.isShaped { land(at: nil) }
    }

    /// The still waits over a slow film while the user resizes the window: it goes with the window.
    private func windowChangedSize() {
        if restsAtFilm, cover > 0, spring.isSettled { draw() }
    }

    /// What stays the same all the way.
    private func scene() -> RoomScene {
        var scene = RoomScene(room: room, contentX: contentX, hasStill: cue.still != nil, move: ui.roomMove, window: window?.frame.size ?? room)
        // At rest the pictures stand where the window is.
        guard resizes, moves, !way.isSettled, around.isFree(), let window, let track else { return scene }
        scene.track = track; scene.visible = visible
        // The real frames at both ends are of whole points and where the system lets a window stand.
        func rest(_ end: Double) -> CGRect {
            var real = track, sizes = way
            sizes.finishSize(); sizes.spring = RoomSpring(end)
            real.film = CGSize(width: filmWidth.target, height: filmHeight.target)
            var frame = real.rest(at: CGFloat(end), visible: visible)
            guard let plain = scene.outline(sizes) else { return .zero }
            if window.isVisible { frame = window.constrainFrameRect(frame, to: window.screen) }
            return CGRect(x: frame.minX - plain.minX, y: frame.minY - plain.minY, width: frame.width - plain.width, height: frame.height - plain.height)
        }
        let atRoom = rest(0), atFilm = rest(1)
        scene.atRoom = atRoom; scene.atFilm = atFilm
        return scene
    }

    private func draw() {
        let now = scene().moment(way)
        light(now)
        let atFilm = spring.target == 1 && spring.isSettled && cover == 0
        // Also when it goes out of sight: it comes back as it is left.
        pose(now)
        view.isHidden = atFilm
        around.changed()
    }

    private func pose(_ now: RoomMoment) { view.pose(now.pose, frozen: now.frozen, whole: now.whole) }

    var hosts: RoomHosts { around.hosts() }
    func standAside(_ aside: Bool) { around.standsAside(aside) }

    /// How far the window's content shows to the right of and above the place its views have, at this moment. nil: it is where they are.
    var shownOffset: CGSize? {
        guard flight.isShaped, !flight.isChanging, let window, let outline = flight.trajectory?.moment(at: clock()).outline else { return nil }
        return CGSize(width: outline.minX - window.frame.minX, height: outline.maxY - window.frame.maxY)
    }

    /// The controls light up and go out by a fade that nobody has to be asked about on the way: that of their host, or, when something else
    /// in it has to stay, SwiftUI's own; never both. Under Reduce Motion nothing is to be seen of them on the way in: they come up by
    /// themselves on arrival (`PlayerFade`).
    private func light(_ now: RoomMoment) {
        guard let flown = flight.trajectory, ui.roomMove != nil else {
            // The window was taken on the way back: the controls are out, however little of the way is behind.
            return ui.roomLights.set(ui.roomMove == .leaving && moves ? withoutControls(now.light) : now.light)
        }
        let lights = ui.roomLights, entering = spring.target == 1, drawn = lights.light.player
        // On the way back what its host does not fade goes out at once, and nothing lights up again.
        let isLit = moves ? entering ? spring.value > Self.lightsFrom : drawn > 0 && flight.fadesPlayer && spring.value > 0.90 : entering || flight.fadesPlayer && !spring.isSettled
        let next: Double = isLit ? 1 : 0
        guard next != drawn else {
            lights.set(now.light, player: next)
            // Beside something that stays SwiftUI has them; what was put out with them is let go when the way is well under way.
            if !entering, next == 0, flight.fadesPlayer || spring.value <= 0.90 { flight.releasePlayer(around.hosts()) }
            return
        }
        let hosts = around.hosts()
        if entering { flight.lightButtons(hosts, now: time) }
        if entering, moves, hosts.playerIsAlone {
            flight.lightPlayer(hosts, now: time)
        } else if !flight.fadesPlayer {
            guard moves else { return withAnimation(.linear(duration: Self.dissolve)) { lights.set(now.light, player: next) } }
            let begins = entering ? flown.time(of: 0.90, from: time) : nil, ends = entering ? flown.time(of: 0.99, from: time) : nil
            let length = entering ? (ends ?? time) - (begins ?? time) : RoomFlight.fade
            return withAnimation(.linear(duration: max(length, 0.02)).delay(max((begins ?? time) - time, 0))) { lights.set(now.light, player: next) }
        }
        lights.set(now.light, player: next)
        if !entering { flight.releasePlayer(hosts) }
    }
    private func withoutControls(_ light: RoomLight) -> RoomLight { RoomLight(pages: light.pages, veil: light.veil, player: 0) }
    /// Just before they are seen.
    private static let lightsFrom = 0.87

    private func arriveAtFilm() {
        RoomPace.shared?.arrive()
        ui.roomMove = nil
        ui.roomFrozenSize = nil
        ui.releaseControls()
        draw()
        flight.giveControlsBack(around.hosts())
        fitAtRest()
        settleAtRest()
    }

    private func arriveInRoom() {
        RoomPace.shared?.arrive()
        let closes = closesOnArrival
        closesOnArrival = false
        ui.filmWasLeft()
        // The player goes before the move ends: the root view sees one change, from the way back to the room.
        ui.holdControls()
        if closes { roomPaced("close") { around.close() } }
        if track != nil, around.isFree() { giveWindowBack() }
        rest()
        ui.roomMove = nil
        ui.roomFrozenSize = nil
        around.changed()
    }

    /// Without any movement: a film opened while the window cannot be seen, or by something that has no camera.
    private func cut() {
        endFlight()
        way.lead = nil
        spring = RoomSpring(around.hasMedia() ? 1 : 0)
        if around.hasMedia() { ui.releaseControls() } else { ui.holdControls(); ui.filmWasLeft() }
        closesOnArrival = false
        isUnfinished = false
        knowsAspect = false
        keepsWindow = false
        ui.roomMove = nil
        ui.roomFrozenSize = nil
        cover = 0
        rest()
        if !around.hasMedia(), around.isFree() { giveWindowBack() }
        around.changed()
    }

    private func rest() {
        frozenOpacity = 0
        let film = spring.target == 1
        if !film { cover = 0; cue = RoomCue(); keepsWindow = false; view.setStill(nil) }
        view.setFrozen(nil)
        view.pose(nil, frozen: 0, whole: film ? 0 : 1)
        view.isHidden = film
        ui.roomLights.set(film ? .film : .room)
    }

    // MARK: Flying

    /// Everything a way is drawn up from except where it begins.
    private struct Order: Equatable {
        var targets: RoomWay.Targets
        var move: RoomMove?
        var moves, uncovers, hasFrozen, hasStill, follows: Bool
        var room: CGSize
        var contentX: CGFloat
    }

    private func run() {
        guard around.isSeen() else { return }
        if view.isAnimating { view.play(reducesMotion: around.reducesMotion()) }
        if needsFrames { fly() }
    }

    /// Draws up the way from here on and hands it over, unless that has been done.
    private func fly() {
        guard around.isSeen() else { return }
        way.mayUncover = around.hasMedia() && around.firstFrame()
        let next = Order(targets: way.targets, move: ui.roomMove, moves: moves, uncovers: way.mayUncover, hasFrozen: frozenOpacity > 0, hasStill: cue.still != nil,
                         follows: resizes && track != nil && around.isFree(), room: room, contentX: contentX)
        guard flight.trajectory == nil || next != order else { return }
        // Nothing of it has been seen yet.
        let isNew = flight.trajectory == nil || !view.isFlying
        if let order, !isNew {
            // It goes on as it was until the new way is with the window server.
            if way.lead == nil { way.lead = .init(left: Self.handover, targets: order.targets) }
        } else {
            time = clock()
            if !way.isSettled { way.lead = .init(left: Self.readying, targets: nil) }
        }
        if !moves { finishSize(); placeWindow() }
        order = next
        let trajectory = RoomTrajectory(from: way, in: scene(), begins: time)
        flight.plan(trajectory)
        number += 1
        let mine = number
        func take(_ trajectory: RoomTrajectory) {
            roomPaced("fly") { flight.take(trajectory, hosts: around.hosts()) }
            if flight.isShaped, let window { track?.stand(at: window.frame) }
            light(trajectory.moments[0])
        }
        // The window may get another frame now, and a film that is there may be seen.
        guard trajectory.moments[0].outline != nil, way.mayUncover else {
            waits = false
            take(trajectory)
            return follow()
        }
        if isNew {
            waits = true
            follower?.cancel()
            // Beside something that stays the controls go out in SwiftUI, and that begins now as well.
            if moves, ui.roomMove == .leaving { light(trajectory.moments[0]) }
            // The pages are laid out for the way back first: that takes longer than the picture stands still for, and nothing of the way may be
            // missed.
            window?.layoutIfNeeded(); CATransaction.flush()
        } else { follow() }
        around.whileFilmRests { [weak self] done in
            defer { done() }
            guard let self, self.number == mine else { return }
            guard isNew else { return take(trajectory) }
            // It begins when it is handed over, not when it was asked for.
            self.waits = false
            self.time = self.clock()
            let next = RoomTrajectory(from: self.way, in: self.scene(), begins: self.time)
            self.flight.plan(next)
            take(next)
            self.follow()
        }
    }

    /// Looks after what is not a picture, and ends the way, by the clock: the window may be covered or on another space, where the system
    /// calls nobody for a new frame, and the film that is to be closed must still be closed.
    private func follow() {
        follower?.cancel()
        let mine = number
        follower = Task { [weak self] in
            while !Task.isCancelled {
                guard let next = self?.nextBeat else { return }
                try? await Task.sleep(for: .seconds(max(next.wait, 0.001)), tolerance: .milliseconds(1))
                guard !Task.isCancelled, let rests = self?.around.whileFilmRests else { return }
                guard next.lands else { self?.catchUp(); continue }
                await withCheckedContinuation { (landed: CheckedContinuation<Void, Never>) in
                    rests { done in
                        if let self, self.number == mine {
                            self.flight.filmGoesOn = done
                            self.catchUp()
                            self.flight.filmGoesOn = nil
                        }
                        done()
                        landed.resume()
                    }
                }
            }
        }
    }

    private var nextBeat: (wait: Double, lands: Bool)? {
        flight.trajectory.map { way in
            let next = way.beat(after: time)
            return (next - clock(), flight.isShaped && next >= (way.lands ?? way.ends) - 1e-6)
        }
    }

    /// The time a frame stands for: what has really passed since the last one, up to a limit; more would be a jump.
    nonisolated static func elapsed(to now: Double, since last: Double?, frame: Double) -> Double {
        min(max(last.map { now - $0 } ?? frame, 0), longestStep)
    }
    nonisolated static let longestStep = 1.0 / 20
}
