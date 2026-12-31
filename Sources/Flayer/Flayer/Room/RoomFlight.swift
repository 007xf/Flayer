import AppKit
import QuartzCore

/// The parts of the window that belong neither to the camera nor to its ground.
struct RoomHosts {
    var pages: NSView?
    var player: NSView?
    /// Nothing of the player's side is on screen that has to stay while its controls fade (a notice, an overlay).
    var playerIsAlone = false
    /// Something lies over the player that has a light of its own.
    var hasOverlay = false
    /// The window buttons are shown once the film has the window.
    var showsButtons = true
}

/// Has the window server play a way (`RoomTrajectory`) in the real window. All of it is handed over at once. On the way the window has the
/// size of everything it will cover, is transparent, and shows only the part inside the outline that moves; the system's own shadow goes
/// with that outline. When the way is over the window gets its real frame, once.
@MainActor
final class RoomFlight {
    private weak var window: NSWindow?
    private let stage: RoomStageView
    private(set) var trajectory: RoomTrajectory?
    /// The window is larger than what shows of it.
    private(set) var isShaped = false
    private var wasOpaque = true
    private var background: NSColor?
    private var wasMovable = true
    private var flown: [CALayer] = []
    private(set) var fadesPlayer = false
    /// The window buttons come back with the film's controls: since when, and how long they take where the controls are lit already.
    private var buttonsLit: (from: Double, length: Double)?
    /// What they and the player's side have been given, so that another way goes on from there.
    private var buttonsShown: Shown?, playerShown: Shown?
    /// The controls were put out by the clock (`putOut`). Until they are let go or the way is over, they come back from where they are.
    private(set) var isPutOut = false
    /// How long the controls take to go out.
    static let fade = 0.08
    /// The camera itself is giving the window a frame.
    private(set) var isChanging = false
    /// Set while the film's queue stands still for the landing.
    var filmGoesOn: (() -> Void)?

    /// The corners of a window with a unified toolbar, measured against the system's own (macOS 27); before macOS 26 they were smaller.
    static var cornerRadius: CGFloat { if #available(macOS 26.0, *) { 16 } else { 10 } }

    /// The transparency a layer has been given, by the clock.
    private struct Shown {
        let begins: Double, values: [Double]
        func at(_ time: Double) -> Double {
            let place = min(max((time - begins) / RoomWay.slice, 0), Double(values.count - 1)), n = Int(place)
            return n + 1 < values.count ? values[n] + (values[n + 1] - values[n]) * (place - Double(n)) : values[n]
        }
    }

    init(window: NSWindow, stage: RoomStageView) { self.window = window; self.stage = stage }

    /// All of `change` reaches the screen in one picture, if nobody else sends off layers meanwhile (`MPVVideoView.whileDrawingRests`).
    private func atOnce(_ change: () -> Void) {
        let outer = isChanging
        isChanging = true; defer { isChanging = outer }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
        CATransaction.flush()
    }

    /// The way is drawn up; `take` hands it over, at once or a moment later.
    func plan(_ next: RoomTrajectory) { trajectory = next }

    func take(_ next: RoomTrajectory, hosts: RoomHosts) {
        guard let window, let canvas = window.contentView else { return }
        plan(next)
        canvas.wantsLayer = true
        atOnce {
            if next.moments[0].outline != nil { shape(window, canvas, next) }
            let keys = FlightKeys(next)
            stage.fly(next.moments, keys, height: isShaped ? window.frame.height : nil)
            if let layer = hosts.pages?.layer { add(keys, layer, "opacity", next.moments.map(\.light.pages)) }
            // Controls that are lit fade with the way; those of a film that is only coming get theirs later (`lightPlayer`). What has come up
            // beside controls that are going out waits until they are out: let go now, they would be there again.
            // Over a film that rests nobody fades them (`giveControlsBack`).
            if fadesPlayer || next.moments[0].light.player > 0 && !next.staysAtFilm, hosts.playerIsAlone || fadesPlayer && isPutOut, let layer = hosts.player?.layer {
                fadePlayer(layer, next)
            } else if fadesPlayer { releasePlayer(hosts) }
            flyButtons(window, next.moments, keys, hosts)
        }
    }

    /// The way back is ordered: the film's controls go out at once and by the clock, the window buttons with them, while the pages are laid
    /// out and nothing moves yet. So the order is answered at once, and the window server has the controls and their glass no more to draw
    /// when the window begins to move, which is when it has the least time to spare.
    func putOut(_ hosts: RoomHosts, isLit: Bool, now: Double) {
        guard let window else { return }
        let steps = Int((Self.fade / RoomWay.slice).rounded(.up)), keys = FlightKeys(from: now, for: Double(steps) * RoomWay.slice), rests = trajectory == nil
        func out(_ layer: CALayer, from first: Double) -> Shown {
            let values = (0...steps).map { max(0, first - Double($0) * RoomWay.slice / Self.fade) }
            add(keys, layer, "opacity", values)
            return Shown(begins: now, values: values)
        }
        atOnce {
            isPutOut = rests || isLit && hosts.playerIsAlone
            if isLit, hosts.playerIsAlone, let layer = hosts.player?.layer {
                playerShown = out(layer, from: playerShown?.at(now) ?? Self.shown(layer))
                fadesPlayer = true
            }
            // On the way they may be the room's; the way back that follows sorts that out (`fadeButtons`).
            guard rests, let buttons = Self.buttons(of: window) else { return }
            buttons.wantsLayer = true
            if let layer = buttons.layer { buttonsShown = out(layer, from: Self.shown(layer)) }
        }
    }

    /// What is on the screen: while an animation of somebody else's runs (`animator()`), the layer itself has the end of it already.
    private static func shown(_ layer: CALayer) -> Double { Double(layer.presentation()?.opacity ?? layer.opacity) }

    /// How bright the host of the controls is on the screen; nil when nothing has been drawn up.
    func playerLight(at time: Double) -> Double? { playerShown?.at(time) ?? trajectory?.moment(at: time).light.player }

    private func fadePlayer(_ layer: CALayer, _ way: RoomTrajectory) {
        let goesBack = way.moves && way.moments.last?.progress == 0, now = playerShown?.at(way.begins) ?? 1
        fadesPlayer = true
        let values = !goesBack && isPutOut ? comingBack(way, from: now, at: way.begins) : way.moments.enumerated().map { n, moment -> Double in
            goesBack ? min(moment.light.player, max(0, now - Double(n) * RoomWay.slice / Self.fade)) : moment.light.player
        }
        playerShown = Shown(begins: way.begins, values: values)
        add(FlightKeys(way), layer, "opacity", values)
    }

    /// Controls that were put out, on a way that turned round to a film: from `now` at `time` on they come up as fast as they went out, and
    /// never brighter than the way has them. It may still lead away from the film for a moment: until it does not, nothing comes up that
    /// would only go down again.
    private func comingBack(_ way: RoomTrajectory, from now: Double, at time: Double) -> [Double] {
        let lights = way.moments.map(\.light.player), first = min(max(Int(((time - way.begins) / RoomWay.slice).rounded()), 0), lights.count - 1)
        let turn = lights.indices[first...].min { lights[$0] < lights[$1] } ?? first
        var last = now
        return lights.enumerated().map { n, light in
            last = min(light, n > turn ? last + RoomWay.slice / Self.fade : last)
            return n < first ? now : last
        }
    }

    private func add(_ keys: FlightKeys, _ layer: CALayer, _ path: String, _ values: [Any]) {
        keys.add(layer, path, values)
        if !flown.contains(where: { $0 === layer }) { flown.append(layer) }
    }

    private func shape(_ window: NSWindow, _ canvas: NSView, _ way: RoomTrajectory) {
        let outlines = way.moments.compactMap(\.outline)
        var all = outlines.dropFirst().reduce(outlines[0]) { $0.union($1) }.integral
        // Changed on the way, it only grows: what is on the screen now must stay inside.
        if isShaped { all = all.union(window.frame) }
        if window.frame != all { roomPaced("setFrame") { window.setFrame(all, display: false) } }
        guard let layer = canvas.layer else { return }
        if !isShaped {
            wasOpaque = window.isOpaque; background = window.backgroundColor
            isShaped = true
            // What the pages do not take would otherwise drag a window that is larger than what shows of it.
            wasMovable = window.isMovableByWindowBackground
            window.isMovableByWindowBackground = false
            (canvas as? FlayerCanvasView)?.isShaped = true
            window.isOpaque = false
            window.backgroundColor = .clear
            layer.cornerRadius = Self.cornerRadius
            layer.cornerCurve = .continuous
            layer.masksToBounds = true
        }
        // The canvas shows its upper left part, as large as the outline, where the outline is. Everything in it stands at that corner.
        let frame = window.frame, keys = FlightKeys(way), anchor = layer.anchorPoint
        add(keys, layer, "bounds", outlines.map { NSValue(rect: CGRect(x: 0, y: frame.height - $0.height, width: $0.width, height: $0.height)) })
        add(keys, layer, "position", outlines.map { NSValue(point: CGPoint(x: $0.minX - frame.minX + anchor.x * $0.width, y: $0.minY - frame.minY + anchor.y * $0.height)) })
        if stage.behind.superlayer !== layer { layer.addSublayer(stage.behind) }
    }

    private func flyButtons(_ window: NSWindow, _ moments: [RoomMoment], _ keys: FlightKeys, _ hosts: RoomHosts) {
        guard let buttons = Self.buttons(of: window) else { return }
        buttons.wantsLayer = true
        guard let layer = buttons.layer else { return }
        fadeButtons(layer)
        guard isShaped else { return }
        let frame = window.frame, up: CGFloat = layer.superlayer?.isGeometryFlipped == true ? -1 : 1
        add(keys, layer, "transform.translation.y", moments.map { (($0.outline?.maxY ?? frame.maxY) - frame.maxY) * up })
        add(keys, layer, "transform.translation.x", moments.map { ($0.outline?.minX ?? frame.minX) - frame.minX })
    }

    static func buttons(of window: NSWindow) -> NSView? { window.standardWindowButton(.closeButton)?.superview }

    /// The only place that fades the window buttons, whatever becomes of the player's side and however often the way is drawn up again.
    private func fadeButtons(_ layer: CALayer) {
        guard let way = trajectory, let first = way.moments.first, let last = way.moments.last else { return }
        if last.progress != 1 { buttonsLit = nil }
        // Over a film that rests they belong to the controls alone.
        if way.staysAtFilm, !isPutOut { buttonsShown = nil; return FlightKeys.clear(layer, path: "opacity") }
        let now = buttonsShown?.at(way.begins) ?? Self.shown(layer)
        // On the way in, what is left of an earlier film's goes quickly.
        let left = now > first.buttonsOfTheRoom + 0.01 ? now : 0
        let back = isPutOut && last.progress == 1 ? buttonsLit.map { lit in comingBack(way, from: buttonsShown?.at(max(lit.from, way.begins)) ?? now, at: lit.from) } : nil
        let values = way.moments.enumerated().map { n, moment -> Double in
            let time = Double(n) * RoomWay.slice, film: Double
            if let back { film = back[n] } else if last.progress != 1 { film = min(moment.light.player, way.moves ? max(0, now - time / Self.fade) : now) } else if let lit = buttonsLit {
                film = moment.light.player * (lit.length > 0 ? min(max((way.begins + time - lit.from) / lit.length, 0), 1) : 1)
            } else { film = left * max(0, 1 - time / Self.fade) }
            return max(moment.buttonsOfTheRoom, film)
        }
        buttonsShown = Shown(begins: way.begins, values: values)
        add(FlightKeys(way), layer, "opacity", values)
    }

    /// The film's controls light up over the last part of the way in. SwiftUI draws them at full strength from here on; their host fades.
    func lightPlayer(_ hosts: RoomHosts, now: Double) {
        guard let trajectory else { return }
        let from = Int(max(0, (now - trajectory.begins) / RoomWay.slice))
        guard from < trajectory.moments.count else { return }
        if let layer = hosts.player?.layer { fadePlayer(layer, trajectory) }
    }

    /// The window buttons belong to the controls from here on.
    func lightButtons(_ hosts: RoomHosts, now: Double) {
        guard let trajectory, let window, hosts.showsButtons, buttonsLit == nil, let layer = Self.buttons(of: window)?.layer else { return }
        let isLate = trajectory.moment(at: now).light.player > 0
        buttonsLit = (now, isLate ? min(RoomWay.dissolve, max(trajectory.ends - now, 0)) : 0)
        fadeButtons(layer)
    }

    /// The controls are out; what else the player's side has to show is not to be kept dark.
    func releasePlayer(_ hosts: RoomHosts) {
        isPutOut = false
        guard fadesPlayer else { return }
        fadesPlayer = false; playerShown = nil
        hosts.player?.layer.map { FlightKeys.clear($0) }
    }

    /// The camera is at the film again, and controls that were put out are nobody's to hold any more. What is still missing of them comes up
    /// by a fade that removes itself, so that the way may end meanwhile or go on for the film's shape alone. It has the name of the one that
    /// `animator()` uses: each takes the other's place.
    func giveControlsBack(_ hosts: RoomHosts) {
        guard isPutOut, let window, trajectory?.moments.last?.progress == 1 else { return }
        let now = stage.clock()
        atOnce {
            for case let (layer?, shown?) in [(hosts.player?.layer, playerShown), (Self.buttons(of: window)?.layer, buttonsShown)] {
                let rest = CABasicAnimation(keyPath: "opacity"), from = shown.at(now), to = Double(layer.opacity)
                rest.fromValue = from; rest.toValue = to
                rest.beginTime = layer.convertTime(now, from: nil); rest.duration = abs(to - from) * Self.fade
                if rest.duration > 0.001 { layer.add(rest, forKey: "opacity") }
                FlightKeys.clear(layer, path: "opacity")
            }
        }
        // Whoever asks how bright the controls are is told of this fade.
        playerShown = playerShown.map { shown in
            let from = shown.at(now)
            return Shown(begins: now, values: (0...Int((Self.fade / RoomWay.slice).rounded(.up))).map { min(1, from + Double($0) * RoomWay.slice / Self.fade) })
        }
        fadesPlayer = false; isPutOut = false; buttonsLit = nil; buttonsShown = nil
    }

    /// The end of the way: the window's real frame, and nothing left of the flight. `last` puts everything where it stays.
    func land(at frame: CGRect?, _ last: () -> Void = {}) {
        guard let window, trajectory != nil || isShaped else { return }
        trajectory = nil
        fadesPlayer = false; isPutOut = false; buttonsLit = nil; buttonsShown = nil; playerShown = nil
        atOnce {
            if let frame, window.frame != frame { roomPaced("setFrame") { window.setFrame(frame, display: false) } }
            last()
            stage.stand()
            for layer in flown { FlightKeys.clear(layer) }
            flown = []
            guard isShaped, let layer = window.contentView?.layer else { return }
            isShaped = false
            stage.behind.removeFromSuperlayer()
            layer.masksToBounds = false
            layer.cornerRadius = 0
            window.isMovableByWindowBackground = wasMovable
            window.isOpaque = wasOpaque
            window.backgroundColor = background
            (window.contentView as? FlayerCanvasView)?.isShaped = false
        }
        // The film may go on; what comes now (closing it, say) may need its queue.
        filmGoesOn?(); filmGoesOn = nil
    }
}

/// Puts the same way into as many layers as it takes, all by one clock.
@MainActor
struct FlightKeys {
    private let begins: Double, duration: Double, name: String
    private static let name = "way."

    init(_ way: RoomTrajectory) { self.init(from: way.begins, for: way.ends - way.begins) }
    init(from begins: Double, for duration: Double, name: String = Self.name) { self.begins = begins; self.duration = max(duration, 0.001); self.name = name }

    func add(_ layer: CALayer, _ path: String, _ values: [Any]) {
        let animation = CAKeyframeAnimation(keyPath: path)
        animation.values = values.count > 1 ? values : values + values
        animation.calculationMode = .linear
        animation.beginTime = layer.convertTime(begins, from: nil)
        animation.duration = duration
        animation.fillMode = .both
        animation.isRemovedOnCompletion = false
        // A large movement: as many pictures as the screen can show.
        animation.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        layer.add(animation, forKey: name + path)
    }

    func place(_ layers: [CALayer], _ frames: [CGRect]) {
        let bounds = frames.map { NSValue(rect: CGRect(origin: .zero, size: $0.size)) }, middles = frames.map { NSValue(point: CGPoint(x: $0.midX, y: $0.midY)) }
        for layer in layers { add(layer, "bounds", bounds); add(layer, "position", middles) }
    }

    static func clear(_ layer: CALayer, path: String) { layer.removeAnimation(forKey: name + path) }

    static func clear(_ layer: CALayer, name: String = Self.name) {
        for key in layer.animationKeys() ?? [] where key.hasPrefix(name) { layer.removeAnimation(forKey: key) }
    }

    static func isFlying(_ layer: CALayer) -> Bool { layer.animationKeys()?.contains { $0.hasPrefix(name) } == true }
}
