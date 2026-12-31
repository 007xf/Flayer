import AppKit

/// Everything that moves on the way between the room and the film, at one moment. It is taken through time without a window: the camera
/// keeps one that says how far it is, and looks ahead with a copy of it to draw up the whole way at once (`RoomTrajectory`).
struct RoomWay: Equatable {
    /// Where the four springs are going.
    struct Targets: Equatable {
        var way, width, height, tall: Double
    }

    /// A new order takes hold a moment later than it is given: what it needs has to reach the window server first. Until then things
    /// stand still (nil), or go on to where they were going, so that place and speed stay what they are on the screen.
    struct Lead: Equatable {
        var left: Double
        var targets: Targets?
    }

    var spring = RoomSpring(0)
    /// The size the film's window should have; it glides when the film's shape is learned on the way, and back to the room's for music.
    var filmWidth = RoomSpring(0, tolerance: 0.4)
    var filmHeight = RoomSpring(0, tolerance: 0.4)
    /// The film's height by its width. It goes with the height of the window, so that the picture fills the window all the while.
    var tall = RoomSpring(9.0 / 16, tolerance: 0.0003)
    /// Off under Reduce Motion: one plain cross-fade.
    var moves = true
    /// 1 while the still lies over the video, down to 0 when the film's first frame is there.
    var cover = 0.0
    var frozen = 0.0
    /// The same as `cover` on the way back, up to 1.
    var reveal = 1.0
    /// The film is there with its first picture.
    var mayUncover = false
    /// 1 while nothing goes to black for want of a still: there is one, or the way leads out of a film. It glides, for the camera may turn
    /// round for a film that has none.
    var lit = 1.0
    var litTarget = 1.0
    var lead: Lead?

    /// The time between two places that are worked out; between them the window server goes evenly.
    static let slice = 1.0 / 120
    /// How long the still takes to give way to the film, and Reduce Motion's cross-fade.
    static let dissolve = 0.20
    static let arrival = 0.985

    var targets: Targets { Targets(way: spring.target, width: filmWidth.target, height: filmHeight.target, tall: tall.target) }
    var sizeIsSettled: Bool { filmWidth.isSettled && filmHeight.isSettled }
    /// The window is where it is going.
    var isSettled: Bool { spring.isSettled && sizeIsSettled }

    mutating func finishSize() { filmWidth.finish(); filmHeight.finish(); tall.finish() }

    mutating func advance(_ dt: Double, move: RoomMove?) {
        var left = dt
        while left > 1e-9 {
            let part = min(left, Self.slice, lead.map(\.left) ?? .infinity)
            left -= part
            if let now = lead {
                if let old = now.targets { step(part, towards: old) }
                lead = now.left - part > 1e-9 ? Lead(left: now.left - part, targets: now.targets) : nil
            } else {
                step(part, towards: targets)
                fade(part, move: move)
            }
        }
    }

    private mutating func step(_ dt: Double, towards goal: Targets) {
        func go(_ spring: inout RoomSpring, to target: Double, _ stiffness: Double) {
            let own = spring.target
            if own != target { spring.target = target }
            spring.step(dt, stiffness: stiffness)
            if own != target { spring.target = own }
        }
        if moves {
            go(&spring, to: goal.way, goal.way == 1 ? RoomSpring.enter : RoomSpring.leave)
        } else {
            let part = dt / Self.dissolve
            spring.value = goal.way == 1 ? min(1, spring.value + part) : max(0, spring.value - part)
            spring.velocity = 0
        }
        go(&filmWidth, to: goal.width, RoomSpring.enter)
        go(&filmHeight, to: goal.height, RoomSpring.enter)
        go(&tall, to: goal.tall, RoomSpring.enter)
        // It decides nothing about the window by itself and does not keep the way going.
        if isSettled, goal == targets { tall.finish() }
    }

    private mutating func fade(_ dt: Double, move: RoomMove?) {
        let part = dt / Self.dissolve
        if frozen > 0, move == .entering { frozen = max(0, frozen - part) }
        if spring.target == 1, cover > 0, spring.value >= Self.arrival, mayUncover { cover = max(0, cover - part) }
        if spring.target == 0, reveal < 1 { reveal = min(1, reveal + part) }
        lit = litTarget > lit ? min(litTarget, lit + part) : max(litTarget, lit - part)
    }

    /// Nothing changes any more by itself.
    func isOver(_ move: RoomMove?) -> Bool {
        guard lead == nil, isSettled else { return false }
        if frozen > 0, move == .entering { return false }
        return spring.target == 1 ? cover == 0 || !mayUncover && lit == litTarget : reveal == 1
    }
}

/// What is to be seen at one moment of the way.
struct RoomMoment: Equatable {
    /// The window as it shows on the screen; nil where the window itself does not move.
    var outline: CGRect?
    /// nil at rest in the room.
    var pose: RoomPose?
    var light = RoomLight.room
    var frozen = 0.0
    /// How much of the ground and the still there is over the film.
    var whole = 1.0
    var progress = 0.0

    /// The window buttons go with the pages, only sooner: the edge they stand at moves away under them.
    var buttonsOfTheRoom: Double { 1 - RoomCurve.smooth(progress, 0, 0.22) }
}

/// What stays the same all the way: the room it leads out of, and the window it is seen in.
struct RoomScene {
    var room = CGSize.zero
    var contentX: CGFloat = 0
    var hasStill = false
    var move: RoomMove?
    /// The size of a window that does not follow.
    var window = CGSize.zero
    /// Set when the window follows.
    var track: RoomWindowTrack?
    var visible: CGRect?
    /// What the real frames at the two ends have over the calculated ones: whole points, and what the system allows a window.
    var atRoom = CGRect.zero, atFilm = CGRect.zero

    func outline(_ way: RoomWay) -> CGRect? {
        guard let track else { return nil }
        let t = CGFloat(min(max(way.spring.value, 0), 1))
        let now = track.outline(at: t, film: CGSize(width: way.filmWidth.value, height: way.filmHeight.value), visible: visible)
        func add(_ part: KeyPath<CGRect, CGFloat>) -> CGFloat { now[keyPath: part] + atRoom[keyPath: part] * (1 - t) + atFilm[keyPath: part] * t }
        return CGRect(x: add(\.origin.x), y: add(\.origin.y), width: add(\.size.width), height: add(\.size.height))
    }

    func moment(_ way: RoomWay) -> RoomMoment {
        let outline = outline(way), size = outline?.size ?? window, progress = way.spring.value, entering = way.spring.target == 1
        // On arrival the pictures stand where the window is; on the way, where it will be.
        let film = track != nil && !(entering && way.isSettled) ? CGSize(width: way.filmWidth.value, height: way.filmHeight.value) : size
        let layout = RoomPose.Layout(room: room, contentX: contentX, film: film, aspect: 1 / max(way.tall.value, 0.001), hasStill: hasStill, lit: way.lit)
        let isAway = move != nil || progress > 0
        // Back in the room, the frozen picture gives way to the still it came from.
        let frozen = move == .leaving ? way.frozen * (way.moves ? RoomCurve.smooth(progress, 0.45, 0.95) : 1) : way.frozen
        return RoomMoment(outline: outline, pose: isAway ? .at(progress, layout: layout, windowHeight: size.height, moves: way.moves) : nil,
                          light: way.spring.isSettled ? (entering ? .film : .room) : .at(progress, moves: way.moves),
                          frozen: frozen, whole: entering ? way.cover : way.reveal, progress: progress)
    }
}

/// The whole way from one order on, drawn up in the turn of that order: what is to be seen at every hundred-and-twentieth of a second. The
/// window server plays it by itself (`RoomFlight`), so nothing the main thread does meanwhile can hold it up.
struct RoomTrajectory {
    let begins: Double
    /// Off under Reduce Motion.
    let moves: Bool
    private(set) var moments: [RoomMoment] = []
    /// When the camera has to look after something: the controls, the pages, the end of the window's way and the end of it all.
    private(set) var beats: [Double] = []
    /// When the window gets its real frame.
    private(set) var lands: Double?

    /// Points of the way at which something else than a picture changes: the controls are let go and lit, the pages are out of sight or can
    /// be clicked again.
    static let marks = [0.17, 0.345, 0.855, 0.875, 0.90, 0.99]
    static let longest = 5.0

    init(from start: RoomWay, in scene: RoomScene, begins: Double) {
        self.begins = begins
        moves = start.moves
        var way = start, time = begins
        moments.append(scene.moment(way))
        if way.isSettled { lands = time }
        while !way.isOver(scene.move), time - begins < Self.longest {
            let before = way
            way.advance(RoomWay.slice, move: scene.move)
            time += RoomWay.slice
            moments.append(scene.moment(way))
            let a = before.spring.value, b = way.spring.value
            if Self.marks.contains(where: { a < $0 && $0 <= b || b <= $0 && $0 < a }) || !before.isSettled && way.isSettled { beats.append(time) }
            if lands == nil, way.isSettled { lands = time }
        }
        if beats.last != time { beats.append(time) }
    }

    var ends: Double { begins + Double(moments.count - 1) * RoomWay.slice }
    /// It is for the film's shape or its picture alone: the camera is there and stays.
    var staysAtFilm: Bool { moments.first?.progress == 1 && moments.last?.progress == 1 }
    func beat(after time: Double) -> Double { beats.first { $0 > time + 1e-6 } ?? max(ends, time) + 1.0 / 60 }
    func moment(at time: Double) -> RoomMoment { moments[min(max(Int(((time - begins) / RoomWay.slice).rounded()), 0), moments.count - 1)] }
    /// The first time from `time` on at which the way has come this far.
    func time(of progress: Double, from time: Double) -> Double? {
        let first = min(max(Int((time - begins) / RoomWay.slice), 0), moments.count - 1)
        return moments[first...].firstIndex { $0.progress >= progress }.map { begins + Double($0) * RoomWay.slice }
    }
}
