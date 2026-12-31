import AppKit
import QuartzCore

/// The change from one film's ground to the next, as plain state. A film that is asked for while another is coming waits its turn, and
/// only the latest one waits.
struct RoomMix<Picture> {
    private(set) var base: Picture?
    private(set) var next: Picture?
    private(set) var waiting: Picture?
    private(set) var progress = 0.0

    var isMixing: Bool { next != nil }

    mutating func show(_ picture: Picture) {
        if base == nil { base = picture } else if next == nil { next = picture; progress = 0 } else { waiting = picture }
    }

    /// The same film for another size or appearance: it takes the place of the one on top without a change-over.
    mutating func refresh(_ picture: Picture) {
        if waiting != nil { waiting = picture } else if next != nil { next = picture } else { base = picture }
    }

    /// Returns true when the pictures changed places.
    mutating func step(_ part: Double) -> Bool {
        guard let coming = next else { return false }
        progress += part
        guard progress >= 1 else { return false }
        base = coming; next = waiting; waiting = nil; progress = 0
        return true
    }
}

/// The ground of the main window, in layers: the current film out of focus and in focus, the film that is coming over it, the shade of
/// a list, the dark of the way into the film, the still that becomes the film, and the film's last picture on the way back. It lies
/// over the video and under the interface and takes no part in clicks or VoiceOver. `RoomCamera` moves it; at rest nothing runs.
@MainActor
final class RoomStageView: NSView {
    private final class Ground {
        let group = CALayer(), soft = CALayer(), clear = CALayer()
        init() {
            group.allowsGroupOpacity = true
            for layer in [soft, clear] { layer.contentsGravity = .resize; group.addSublayer(layer) }
        }
        func set(_ ground: RoomGround?) { soft.contents = ground?.soft; clear.contents = ground?.clear }
        func place(_ frame: CGRect) {
            group.frame = frame
            soft.frame = CGRect(origin: .zero, size: frame.size); clear.frame = soft.frame
        }
    }

    private let stage: RoomStage
    private let root = CALayer()
    private let under = Ground(), over = Ground()
    /// `head` lies in the shade of a list and comes and goes with it.
    private let list = CAGradientLayer(), listFade = CAGradientLayer(), head = CAGradientLayer()
    private let veil = CALayer()
    /// Clips the still and the frozen picture to the window, or to the film where bars remain.
    private let screen = CALayer()
    private let still = CALayer(), stillSide = CAGradientLayer(), stillFoot = CAGradientLayer(), frozen = CALayer()
    /// The same ground once more, for under the film: on the way the outline grows beyond the film, and there it is to be seen at once, while
    /// it still fades in over the film itself.
    let behind = CALayer()
    private let behindGround = Ground(), behindVeil = CALayer()
    /// The window server moves the layers (`RoomFlight`); what is asked for meanwhile holds when it is done.
    private(set) var isFlying = false
    private var opacity = (whole: 1.0, frozen: 0.0)

    private(set) var mix = RoomMix<RoomGround>()
    /// 0 in focus, 1 out of focus; and the shade of a list. Both go evenly and are eased where they are drawn.
    private var soft = 0.0, listed = 0.0
    private var pose: RoomPose?
    /// The change of the ground itself, as the window server plays it: the time the state here is at, and where the focus was going when
    /// it was handed over. nil: nothing changes, or it is stepped by hand.
    private var turn: (time: Double, aims: (soft: Double, list: Double), reduced: Bool)?
    private var turner: Task<Void, Never>?
    /// The camera's clock.
    var clock: () -> Double = { CACurrentMediaTime() }
    /// Something here has begun to change: the camera is asked to have it played.
    var needsFrames: (() -> Void)?
    /// The view has another size.
    var changedSize: (() -> Void)?

    init(stage: RoomStage) {
        self.stage = stage
        super.init(frame: .zero)
        // A layer the view brings along has no delegate, so hiding it would fade out what it showed at rest, over the film. What fades is
        // decided by the camera alone.
        root.actions = ["hidden": NSNull()]
        layer = root
        wantsLayer = true
        root.masksToBounds = true
        veil.backgroundColor = NSColor.black.cgColor; behindVeil.backgroundColor = veil.backgroundColor
        behind.addSublayer(behindGround.group); behind.addSublayer(behindVeil)
        behind.zPosition = -1
        screen.masksToBounds = true
        still.contentsGravity = .resizeAspectFill
        still.masksToBounds = true
        frozen.contentsGravity = .resizeAspectFill
        frozen.masksToBounds = true
        for gradient in [list, stillSide] { gradient.startPoint = CGPoint(x: 0, y: 0.5); gradient.endPoint = CGPoint(x: 1, y: 0.5) }
        for gradient in [listFade, head, stillFoot] { gradient.startPoint = CGPoint(x: 0.5, y: 1); gradient.endPoint = CGPoint(x: 0.5, y: 0) }
        list.locations = RoomPalette.listShade.map { NSNumber(value: $0.at) }
        listFade.colors = [Self.black(1), Self.black(1), Self.black(0)]
        listFade.locations = [0, 0.50, 0.70]
        list.mask = listFade
        list.addSublayer(head)
        for layer in [under.group, over.group, list, veil, screen] { root.addSublayer(layer) }
        screen.addSublayer(still); screen.addSublayer(frozen)
        over.group.opacity = 0; list.opacity = 0; veil.opacity = 0; screen.isHidden = true
        setAccessibilityElement(false)
        setAccessibilityHidden(true)
        soft = stage.focus == .soft ? 1 : 0
        listed = stage.focus == .list ? 1 : 0
        if let ready = stage.ground ?? stage.lastGround { mix.show(ready); under.set(ready); if stage.ground == nil { soft = 1 } }
        stage.viewSetsInk = true
        stage.onGround = { [weak self] in self?.take($0, changesFilm: $1) }
        stage.onFocus = { [weak self] _ in self?.catchUp(); self?.needsFrames?() }
        draw()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        draw()
        changedSize?()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for layer in [still, frozen, under.soft, under.clear, over.soft, over.clear] { layer.contentsScale = scale }
        CATransaction.commit()
    }

    // MARK: What it shows

    private func take(_ ground: RoomGround, changesFilm: Bool) {
        catchUp()
        if changesFilm { mix.show(ground) } else { mix.refresh(ground) }
        if !mix.isMixing { stage.takeInk(ground.ink) }
        load()
        draw()
        needsFrames?()
    }

    private func load() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        under.set(mix.base); over.set(mix.next); behindGround.set(mix.base)
        CATransaction.commit()
    }

    func setStill(_ image: CGImage?) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        still.contents = image
        CATransaction.commit()
    }

    func setFrozen(_ image: CGImage?) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        frozen.contents = image
        CATransaction.commit()
    }

    /// Where everything stands. nil: at rest in the room, the ground fills the view. `whole` fades all of it, when the film under it is there.
    func pose(_ next: RoomPose?, frozen opacity: Double, whole: Double) {
        pose = next
        self.opacity = (whole, opacity)
        draw()
    }

    // MARK: The way, played by the window server

    /// Every layer gets its places on the whole way at once. `height`: that of the window meanwhile, when it is another one than the
    /// view has already.
    func fly(_ moments: [RoomMoment], _ keys: FlightKeys, height: CGFloat?) {
        let height = height ?? bounds.height, rest = CGRect(origin: .zero, size: bounds.size)
        isFlying = true
        let grounds = moments.map { $0.pose.map { Self.flipped($0.ground, in: height) } ?? rest }
        keys.place([under.group, over.group, behindGround.group, list], grounds)
        let inside = grounds.map { CGRect(origin: .zero, size: $0.size) }
        keys.place([under.soft, under.clear, over.soft, over.clear, behindGround.soft, behindGround.clear, listFade, head], inside)
        for layer in [veil, behindVeil] { layer.frame = CGRect(x: 0, y: 0, width: bounds.width, height: height); layer.isHidden = false }
        let veils = moments.map { $0.pose?.veil ?? 0 }
        keys.add(veil, "opacity", veils); keys.add(behindVeil, "opacity", veils)
        keys.add(root, "opacity", moments.map(\.whole))
        // Without a pose the still is out of sight, wherever it is.
        let away = moments.map { $0.pose ?? RoomPose(ground: rest, still: rest, clip: rest, frozen: rest, stillOpacity: 0, stillEdge: 1, veil: 0) }
        let stills = away.map { Self.inScreen($0.still, $0) }, faces = moments.map(\.frozen)
        screen.isHidden = false
        keys.place([screen], away.map { Self.flipped($0.clip, in: height) })
        keys.place([still], stills)
        keys.add(still, "opacity", away.map(\.stillOpacity))
        still.isHidden = !away.contains { $0.stillOpacity > 0 }
        keys.place([frozen], away.map { Self.inScreen($0.frozen, $0) })
        keys.add(frozen, "opacity", faces)
        frozen.isHidden = !faces.contains { $0 > 0 }
        guard !still.isHidden, away.contains(where: { $0.stillEdge > 0.0005 }) else { return }
        if stillSide.mask == nil { stillSide.mask = stillFoot }
        if still.mask == nil { still.mask = stillSide }
        let edges = away.map { Self.edge($0.stillEdge) }
        keys.place([stillSide, stillFoot], stills.map { CGRect(origin: .zero, size: $0.size) })
        keys.add(stillSide, "colors", edges.map(\.side)); keys.add(stillSide, "locations", edges.map(\.sideAt))
        keys.add(stillFoot, "colors", edges.map(\.foot)); keys.add(stillFoot, "locations", edges.map(\.footAt))
    }

    /// Everything stands where the last `pose` says.
    func stand() {
        guard isFlying else { return }
        isFlying = false
        for layer in [root, under.group, under.soft, under.clear, over.group, over.soft, over.clear, behindGround.group, behindGround.soft, behindGround.clear, list, listFade, head, veil, behindVeil,
                      screen, still, stillSide, stillFoot, frozen] { FlightKeys.clear(layer) }
        draw()
    }

    // MARK: Steps

    private var focusTargets: (soft: Double, list: Double) { (stage.focus == .soft ? 1 : 0, stage.focus == .list ? 1 : 0) }

    var isAnimating: Bool { mix.isMixing || soft != focusTargets.soft || listed != focusTargets.list }

    /// The ground's own changes, `dt` further. Returns whether there is more to come.
    func step(_ dt: Double, reducesMotion: Bool) -> Bool {
        turn?.time = clock()
        return advance(dt, to: focusTargets, reducesMotion: reducesMotion)
    }

    private static func lengths(_ reduced: Bool) -> (change: Double, focus: Double) {
        reduced ? (RoomCamera.dissolve, RoomCamera.dissolve) : (FlayerMotion.ground.seconds, FlayerMotion.groundFocus.seconds)
    }

    private func advance(_ dt: Double, to focusTargets: (soft: Double, list: Double), reducesMotion: Bool) -> Bool {
        guard isAnimating || turn != nil else { return false }
        let (change, focus) = Self.lengths(reducesMotion)
        func go(_ value: inout Double, to target: Double) { value = target > value ? min(target, value + dt / focus) : max(target, value - dt / focus) }
        go(&soft, to: focusTargets.soft)
        go(&listed, to: focusTargets.list)
        let before = mix.progress
        if mix.step(dt / change) { load() }
        // The glass takes the colour of the film that is coming when half of it is there.
        if let coming = mix.next, before < 0.5, mix.progress >= 0.5 { stage.takeInk(coming.ink) }
        if !mix.isMixing, let ground = mix.base { stage.takeInk(ground.ink) }
        eased = !reducesMotion
        if !isAnimating { endTurn() }
        draw()
        return isAnimating
    }
    private var eased = true

    // MARK: The changes, played by the window server

    /// Hands over what is left of the changes, from now on; the pages may keep the main thread busy meanwhile. The clock then calls for what
    /// is not a picture: the colour half way, the next film, the end.
    func play(reducesMotion: Bool) {
        catchUp()
        guard isAnimating else { return }
        let now = clock(), aims = focusTargets, (change, focus) = Self.lengths(reducesMotion)
        turn = (now, aims, reducesMotion)
        eased = !reducesMotion
        let mixing = mix.isMixing ? (1 - mix.progress) * change : 0
        let sharpening = abs(aims.soft - soft) * focus, shading = abs(aims.list - listed) * focus
        let length = max(mixing, sharpening, shading), keys = FlightKeys(from: now, for: length, name: Self.turnName)
        let times = (0...max(1, Int((length * 120).rounded(.up)))).map { min(Double($0) / 120, length) }
        func toward(_ value: Double, _ aim: Double, _ t: Double) -> Double { aim > value ? min(aim, value + t / focus) : max(aim, value - t / focus) }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        draw()
        let begun = mix.progress
        keys.add(over.group, "opacity", times.map { ease(mix.isMixing ? min(1, begun + $0 / change) : 0) })
        for layer in [under.clear, over.clear, behindGround.clear] { keys.add(layer, "opacity", times.map { 1 - ease(toward(soft, aims.soft, $0)) }) }
        keys.add(list, "opacity", times.map { ease(toward(listed, aims.list, $0)) })
        keys.add(head, "opacity", times.map { headShare(ease(mix.isMixing ? min(1, begun + $0 / change) : 0)) })
        CATransaction.commit()
        let half = mix.isMixing && begun < 0.5 ? (0.5 - begun) * change : nil
        let next = [half, mixing, sharpening, shading].compactMap { $0 }.filter { $0 > 0 }.min() ?? 0
        turner?.cancel()
        turner = Task { [weak self] in
            // A little after it, so that the state is past the point.
            try? await Task.sleep(for: .seconds(next + 0.002), tolerance: .milliseconds(1))
            if !Task.isCancelled { self?.play(reducesMotion: reducesMotion) }
        }
    }

    /// Takes the state to now, before anything else is asked of it.
    private func catchUp() {
        guard let turn else { return }
        let now = clock()
        self.turn?.time = now
        _ = advance(now - turn.time, to: turn.aims, reducesMotion: turn.reduced)
    }

    private func endTurn() {
        guard turn != nil else { return }
        turn = nil
        turner?.cancel(); turner = nil
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for layer in [over.group, under.clear, over.clear, behindGround.clear, list, head] { FlightKeys.clear(layer, name: Self.turnName) }
        CATransaction.commit()
    }

    var isTurning: Bool { turn != nil }
    private static let turnName = "turn."

    /// What the head of a list needs while one film goes over into the next.
    private func headShare(_ progress: Float) -> Float {
        let from = Float(mix.base?.head ?? 0)
        return from + (Float(mix.next?.head ?? 0) - from) * (mix.isMixing ? progress : 0)
    }

    private func ease(_ value: Double) -> Float { Float(eased ? RoomCurve.smooth(value) : value) }

    private func draw() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let height = bounds.height
        let ground = pose.map { Self.flipped($0.ground, in: height) } ?? bounds
        if !isFlying { under.place(ground); over.place(ground) }
        let blur = ease(soft)
        let aims = focusTargets
        for g in [under, over, behindGround] {
            g.clear.opacity = 1 - blur
            // A picture that is fully covered, and stays so, is not composed.
            g.clear.isHidden = blur >= 1 && aims.soft == 1; g.soft.isHidden = blur <= 0 && aims.soft == 0
        }
        over.group.isHidden = !mix.isMixing
        over.group.opacity = ease(mix.progress)
        let shade = ease(listed)
        list.isHidden = shade <= 0 && aims.list == 0
        list.opacity = shade
        if !list.isHidden {
            if !isFlying { list.frame = ground; listFade.frame = list.bounds; head.frame = list.bounds }
            let ink = stage.ink.color.cgColor
            let more = stage.reading.shade
            list.colors = RoomPalette.listShade.compactMap { ink.copy(alpha: $0.alpha * more) }
            head.colors = [1, 1, 0].compactMap { ink.copy(alpha: $0) }
            head.locations = [0, RoomMetrics.headEnd, RoomMetrics.headFade].map { NSNumber(value: min($0 / max(height, 1), 1)) }
            head.opacity = headShare(ease(mix.progress))
        }
        if isFlying { return }
        root.opacity = Float(opacity.whole)
        frozen.opacity = Float(opacity.frozen)
        frozen.isHidden = opacity.frozen <= 0
        veil.frame = bounds
        veil.opacity = Float(pose?.veil ?? 0)
        veil.isHidden = (pose?.veil ?? 0) <= 0
        guard let pose else { screen.isHidden = true; return }
        screen.isHidden = false
        screen.frame = Self.flipped(pose.clip, in: height)
        still.frame = Self.inScreen(pose.still, pose)
        still.opacity = Float(pose.stillOpacity)
        still.isHidden = pose.stillOpacity <= 0
        frozen.frame = Self.inScreen(pose.frozen, pose)
        soften(pose.stillEdge)
    }

    /// The poses count from the top, layers from the bottom.
    private static func flipped(_ r: CGRect, in height: CGFloat) -> CGRect { CGRect(x: r.minX, y: height - r.maxY, width: r.width, height: r.height) }
    private static func inScreen(_ r: CGRect, _ pose: RoomPose) -> CGRect { flipped(r.offsetBy(dx: -pose.clip.minX, dy: -pose.clip.minY), in: pose.clip.height) }

    /// The still runs into the ground at its left and lower edge; on the screen it has hard edges and needs no mask.
    private func soften(_ edge: Double) {
        guard edge > 0.0005 else { if still.mask != nil { still.mask = nil }; return }
        let now = Self.edge(edge)
        stillSide.colors = now.side; stillSide.locations = now.sideAt
        stillFoot.colors = now.foot; stillFoot.locations = now.footAt
        stillSide.frame = still.bounds
        stillFoot.frame = still.bounds
        if stillSide.mask == nil { stillSide.mask = stillFoot }
        if still.mask == nil { still.mask = stillSide }
    }

    private static func edge(_ edge: Double) -> (side: [CGColor], sideAt: [NSNumber], foot: [CGColor], footAt: [NSNumber]) {
        let faint = black(1 - min(1, edge * 6))
        return ([faint, black(1)], [0, NSNumber(value: 0.001 + 0.42 * edge)], [black(1), faint], [NSNumber(value: 0.999 - 0.55 * edge), 1])
    }

    private static func black(_ alpha: Double) -> CGColor { CGColor(gray: 0, alpha: alpha) }

    // MARK: Tests

    /// How much of all of it there is, once it is in sight.
    var whole: Float { root.opacity }
    var showsFrozen: Bool { !frozen.isHidden && frozen.contents != nil }
    /// Where the layers are at one place of the way that is being flown.
    func flown(_ n: Int) -> (ground: CGRect, still: CGRect, behind: CGRect, veil: Float) {
        func value(_ layer: CALayer, _ path: String) -> Any? { (layer.animation(forKey: "way." + path) as? CAKeyframeAnimation)?.values?[n] }
        func frame(_ layer: CALayer) -> CGRect {
            let size = (value(layer, "bounds") as? NSValue)?.rectValue.size ?? .zero, middle = (value(layer, "position") as? NSValue)?.pointValue ?? .zero
            return CGRect(x: middle.x - size.width / 2, y: middle.y - size.height / 2, width: size.width, height: size.height)
        }
        return (frame(under.group), frame(still), frame(behindGround.group), Float(value(veil, "opacity") as? Double ?? -1))
    }
    /// The keyframes of the ground's own change: the film that is coming, the picture in focus, the shade of a list.
    var turned: (over: [Float], clear: [Float], list: [Float], begins: Double, length: Double)? {
        func keys(_ layer: CALayer) -> CAKeyframeAnimation? { layer.animation(forKey: Self.turnName + "opacity") as? CAKeyframeAnimation }
        guard let mixing = keys(over.group), let sharp = keys(under.clear), let shade = keys(list) else { return nil }
        func values(_ a: CAKeyframeAnimation) -> [Float] { a.values as? [Float] ?? [] }
        return (values(mixing), values(sharp), values(shade), mixing.beginTime, mixing.duration)
    }
    var opacities: (over: Float, clear: Float, list: Float) { (over.group.opacity, under.clear.opacity, list.opacity) }
    /// The shade under the head of a list, and its keyframes while the ground changes.
    var headOpacity: Float { head.opacity }
    var turnedHead: [Float]? { (head.animation(forKey: Self.turnName + "opacity") as? CAKeyframeAnimation)?.values as? [Float] }
    var frames: (ground: CGRect, still: CGRect, veil: Float) { (under.group.frame, still.frame, veil.opacity) }
}
