import SwiftUI

/// What is said under 正在缓冲… and 正在载入…: how fast the data comes, for how long none has come, or, where nobody knows either, for how long the viewer
/// has been waiting. The engine's own speed is not asked: it stays at its last value while the player stands still.
enum PlayerBufferWord: Equatable {
    case speed(String), quiet(String), waited(String)
    enum Kind { case speed, quiet, waited }

    /// Longer than this without data, and the speed gives way to the wait. No line stays empty for longer either.
    static let patience: TimeInterval = 3

    /// `quiet`: for how long no data has come, nil while some comes. Nothing is said while neither is known.
    static func of(bytesPerSecond: Double?, quiet: TimeInterval?) -> PlayerBufferWord? {
        if let quiet, quiet > patience {
            let seconds = Int(quiet)
            return .quiet(seconds < 60 ? FL("暂时没有收到数据 · 已等 \(seconds) 秒") : FL("暂时没有收到数据 · 已等 \(seconds / 60) 分钟"))
        }
        guard let bytesPerSecond, bytesPerSecond >= 1 else { return nil }
        return .speed(FlayerFileFacts.speed(bytesPerSecond))
    }

    /// Only the time is claimed. That no data comes is not known here.
    static func waited(for time: TimeInterval) -> PlayerBufferWord {
        let seconds = Int(time)
        return .waited(whole(seconds < 60 ? FL("已等 \(seconds) 秒") : FL("已等 \(seconds / 60) 分钟")))
    }

    /// A number and its unit stay on one line, whether the language puts a space between them or not.
    private static func whole(_ text: String) -> String {
        text.replacingOccurrences(of: #"(\d) "#, with: "$1\u{00A0}", options: .regularExpression)
            .replacingOccurrences(of: #"(\d)(?=[^\d\s])"#, with: "$1\(FlayerFit.wordJoiner)", options: .regularExpression)
    }

    var text: String { switch self { case .speed(let text), .quiet(let text), .waited(let text): text } }
    var kind: Kind { switch self { case .speed: .speed; case .quiet: .quiet; case .waited: .waited } }
    var isQuiet: Bool { kind == .quiet }
}

/// Another stream of the same film takes the place of the one that played.
enum PlayerStreamChange: Equatable {
    /// Another clarity of a web video. The meter goes on with the old stream and hears nothing of the new one before that is ready.
    case unheard
    /// Another line of a broadcast. The meter begins anew as soon as the engine loads it; only the last speed is still that of the old one.
    case heard

    @MainActor static func of(_ session: FlayerSession) -> PlayerStreamChange? {
        if session.controller.webQuality.isSwitching { return .unheard }
        return session.model.live != nil && session.model.phase == .loading ? .heard : nil
    }
}

/// What the viewer waits for, as the middle of the picture shows it: a film opens, loads or buffers.
struct PlayerWaiting: Equatable {
    /// It has had no picture yet.
    var opens = false
    /// Another clarity is on its way. The picture of the old one is no sign that this wait is over.
    var changes = false
    /// It is to play as soon as it can.
    var plays = true
    /// It had begun to play and has run dry.
    var buffers = false
    /// It is paused, and no card tells of a wait.
    var stands = false

    @MainActor static func of(_ session: FlayerSession) -> PlayerWaiting? {
        let controller = session.controller, phase = session.model.phase
        // A broadcast that reconnects has a card of its own.
        if session.model.live?.isReconnecting == true { return nil }
        var waiting = PlayerWaiting(opens: controller.item.stage != .none && !controller.firstFramePresented, changes: controller.webQuality.isSwitching,
                                    plays: controller.webQuality.playsAfterSwitch)
        // On its way to the picture an engine may pause by itself, stop, or fail and leave the film to another one: the viewer waits on.
        let loads = waiting.changes || waiting.opens && [.resolving, .loading].contains(controller.item.stage)
        switch phase {
        case .opening, .loading: return waiting
        case .buffering: waiting.buffers = !waiting.opens; return waiting
        case .paused: waiting.stands = !(loads && waiting.plays); return waiting
        // The engine may play before there is a picture.
        case .playing: return waiting.opens ? waiting : nil
        case .idle: return waiting.opens || loads ? waiting : nil
        case .failed: return loads ? waiting : nil
        case .ended: return nil
        }
    }
}

/// For how long the viewer has been waiting: from the first card of a film to its first picture, or since this buffering began, whatever the steps in
/// between are called. The time in which the viewer had paused the film is not in it.
struct PlayerWait {
    private var began: TimeInterval?, paused: TimeInterval?
    /// What is waited for is to stand still: a film opened with 打开后自动开始播放 off, or another clarity of a paused one. That is no pause of the wait.
    private var isStill = false
    private var buffers = false
    /// When the meter had something to say last.
    private var told: TimeInterval?

    mutating func note(_ waiting: PlayerWaiting?, now: TimeInterval) {
        guard let waiting else { self = .init(); return }
        if waiting.stands {
            // Without its picture the film is still waited for afterwards, and so is one that was paused because it had run dry. Any other wait is over.
            if waiting.opens || waiting.changes || buffers && !isStill { pause(now) } else { self = .init() }
            return
        }
        buffers = waiting.buffers
        if began != nil, !waiting.plays, !isStill { pause(now); return }
        if began == nil { began = now; isStill = !waiting.plays } else if waiting.plays { isStill = false }
        if let paused { began? += now - paused }
        paused = nil
    }

    private mutating func pause(_ now: TimeInterval) { if began != nil, paused == nil { paused = now } }

    mutating func told(at now: TimeInterval) { told = now }

    /// Nothing while the line has not been empty for long.
    func word(now: TimeInterval) -> PlayerBufferWord? {
        guard let began else { return nil }
        let time = (paused ?? now) - began
        return time > PlayerBufferWord.patience && now - (told ?? began) > PlayerBufferWord.patience ? .waited(for: time) : nil
    }
}

/// What the line said last, which decides two cases the reading alone does not: a speed gives way to the sentence and not to an empty line, and one
/// of the engine's that stands still to the last bit is an old one that nobody renews. The player has one, not each view: a film goes from
/// 正在载入… to its first picture and to 正在缓冲…, a list may hide the line in between, and the line goes on.
@MainActor
final class PlayerBufferMemory {
    private var last: (speed: Double, since: TimeInterval)?
    private var item: UInt64?
    private var slow = PlayerSlowWait()
    private var change: PlayerStreamChange?
    /// The last speed of the stream that was left, and when it was left. A change that failed before anything was replaced looks the same from here: the
    /// wait then begins anew as well, and is told too short until something comes, never too long.
    private var left: (speed: Double?, at: TimeInterval)?
    private var wait = PlayerWait()
    /// Another line was asked for, and the engine has not begun with it yet.
    private var isAsked = false
    /// Tests set the time.
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    /// The waits of this film have been slow for long enough to say what may help, and the film waits now.
    func isSlow(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool { slow.isLong(now: now) }

    /// Whether another stream takes the place of the one that played, and whether the viewer waits. The line tells of it with each reading, and the player
    /// when it begins and ends (`PlayerStreamObserver`), for the line is not always there.
    func note(_ change: PlayerStreamChange?, waiting: PlayerWaiting?, of status: PlaybackBufferState, item: UInt64, now: TimeInterval) {
        begin(item)
        if change != nil, self.change == nil {
            // The first load of a broadcast is one more step of its opening, unless another line was asked for.
            if change == .unheard || isAsked || waiting?.opens == false { wait = .init() }
            isAsked = false
            leave(status, item: item, now: now)
        } else if change == .unheard {
            leave(status, item: item, now: now)
        } else if self.change == .unheard { left?.at = now }
        self.change = change
        wait.note(waiting, now: now)
    }

    /// The player has taken the choice of another clarity or line. One that is still loading makes way for it, and the state looks the same as before.
    func noteChoice(waiting: PlayerWaiting?, of status: PlaybackBufferState, item: UInt64, now: TimeInterval) {
        begin(item)
        guard change != nil else { isAsked = true; return }
        leave(status, item: item, now: now)
        wait = .init()
        wait.note(waiting, now: now)
    }

    private func leave(_ status: PlaybackBufferState, item: UInt64, now: TimeInterval) {
        left = ((status.generation == item ? status.readBytesPerSecond : nil) ?? last?.speed ?? left?.speed, now)
        last = nil
    }

    /// What was read of one film says nothing about the next.
    private func begin(_ item: UInt64) {
        if item != self.item { self.item = item; last = nil; slow = .init(); change = nil; left = nil; wait = .init(); isAsked = false }
    }

    /// What the meter of a film says now, or for how long the viewer has been waiting when it has had nothing to say for a while. Until the engine has the
    /// new film, the meter may still be that of the one before.
    func word(of status: PlaybackBufferState, change: PlayerStreamChange?, waiting: PlayerWaiting? = nil, item: UInt64,
              now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> PlayerBufferWord? {
        note(change, waiting: waiting, of: status, item: item, now: now)
        let isOfItem = status.generation == item
        let word = self.word(bytesPerSecond: isOfItem ? status.readBytesPerSecond : nil, quiet: isOfItem ? status.secondsWithoutData() : nil,
                             counted: isOfItem && status.usesRemoteCache && status.readBeatIsRunning, item: item, now: now)
        if word != nil { wait.told(at: now) }
        return word ?? wait.word(now: now)
    }

    /// `counted`: Flayer has just counted this itself, as it does for what goes through its cache. Blocks of one size make the same number each
    /// time, and each is news.
    func word(bytesPerSecond: Double?, quiet: TimeInterval?, counted: Bool = false, item: UInt64 = 0,
              now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> PlayerBufferWord? {
        begin(item)
        // Nothing is claimed while the clarity changes: what is read is still the old stream.
        if change == .unheard { return nil }
        var bytesPerSecond = bytesPerSecond, quiet = quiet
        if change == .heard, bytesPerSecond == nil, quiet == nil { last = nil }
        if let left {
            // Of the stream that was left the last speed may still stand there, and its wait: the new one has been waited for no longer than it is there.
            if !counted, bytesPerSecond == left.speed { bytesPerSecond = nil } else if bytesPerSecond != nil { self.left?.speed = nil }
            quiet = quiet.map { min($0, now - left.at) }
        }
        // The speed is an average that has the silence in it already: data that comes in bursts is not slow because some seconds bring none.
        slow.note(bytesPerSecond: bytesPerSecond ?? (quiet == nil ? nil : 0), now: now)
        var speed = bytesPerSecond.flatMap { $0 >= 1 ? $0 : nil }
        if let speed, counted || speed != last?.speed { last = (speed, now) }
        if speed == nil { speed = last?.speed }
        if let last, now - last.since > PlayerBufferWord.patience + 1 { speed = nil }
        let word = PlayerBufferWord.of(bytesPerSecond: speed, quiet: quiet)
        // Once the wait has been said, the speed from before it is over, also when the wait is counted anew.
        if word?.isQuiet == true { last?.since = -.infinity }
        return word
    }
}

/// The last minute that was spent waiting, over as many waits as it takes. What is read while the film plays says nothing about the drive: the
/// player asks for no more than it needs.
struct PlayerSlowWait {
    static let least: TimeInterval = 60, bytesPerSecond = 200_000.0
    /// Two readings further apart than this belong to two waits.
    static let pause: TimeInterval = 3
    /// What was waited longer ago than this says nothing about the drive as it is now.
    static let lasts: TimeInterval = 300
    /// A wait that comes after others lasts this long itself before anything is said: a short one is over before it could be read.
    static let settles: TimeInterval = 8
    /// The meter divides the first seconds of a wait by the silence before it as well. Only after this does it say the whole speed.
    static let climbs: TimeInterval = 5

    private var steps: [(end: TimeInterval, time: TimeInterval, bytes: Double)] = []
    private var began: TimeInterval?, before: TimeInterval?

    private var time: TimeInterval { steps.reduce(0) { $0 + $1.time } }

    /// The minute was slow, and so is the wait of now for itself: the sentence does not stand beside a good speed.
    func isLong(now: TimeInterval) -> Bool {
        guard let began, let before, now - before <= Self.pause, before - began >= Self.settles, time >= Self.least else { return false }
        return Self.isSlow(steps[...]) && Self.isSlow(steps.drop { $0.end <= began + Self.climbs })
    }

    private static func isSlow(_ steps: ArraySlice<(end: TimeInterval, time: TimeInterval, bytes: Double)>) -> Bool {
        steps.reduce(0) { $0 + $1.bytes } < steps.reduce(0) { $0 + $1.time } * bytesPerSecond
    }

    /// A speed that is not known is not counted as a slow one.
    mutating func note(bytesPerSecond: Double?, now: TimeInterval) {
        steps.removeAll { now - $0.end > Self.lasts }
        guard let before, now - before <= Self.pause else { began = now; self.before = now; return }
        self.before = now
        guard let bytesPerSecond, now > before else { return }
        steps.append((now, now - before, bytesPerSecond * (now - before)))
        while let first = steps.first, time - first.time >= Self.least { steps.removeFirst() }
    }
}

/// Tells the memory of the line when a wait begins and ends and when another stream takes the place of the one that played, whether the line is there or
/// not. No clock runs for it.
struct PlayerStreamObserver: View {
    private struct Seen: Equatable { var item: UInt64, change: PlayerStreamChange?, waiting: PlayerWaiting? }
    let session: FlayerSession

    var body: some View {
        Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
            .onChange(of: Seen(item: session.controller.item.generation, change: .of(session), waiting: .of(session)), initial: true) { Self.tell(session) }
    }

    static func tell(_ session: FlayerSession) {
        let memory = session.ui.bufferMemory
        memory.note(.of(session), waiting: .of(session), of: session.bufferStatus, item: session.controller.generation, now: memory.clock())
    }
}

/// The line itself. Its place is kept as high as the longest sentence needs, so that what stands above does not move, whatever is said.
struct PlayerBufferNote: View {
    let session: FlayerSession
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        // The wait grows by itself: nobody tells of a second in which nothing came.
        TimelineView(.periodic(from: .now, by: 1)) { _ in line(session.ui.snapshotBufferWord ?? Self.word(in: session)) }
    }

    static func word(in session: FlayerSession) -> PlayerBufferWord? {
        let memory = session.ui.bufferMemory
        return memory.word(of: session.bufferStatus, change: .of(session), waiting: .of(session), item: session.controller.generation, now: memory.clock())
    }

    /// The longest that can be said, a wait of seconds and one of minutes: beside an open list and at large text it takes two lines.
    private static var longest: [PlayerBufferWord] { [59, 599 * 60].flatMap { [.of(bytesPerSecond: nil, quiet: $0), .waited(for: $0)] }.compactMap { $0 } }

    private func text(_ word: PlayerBufferWord) -> some View {
        Text(word.text).multilineTextAlignment(.center).lineLimit(2).fixedSize(horizontal: false, vertical: true)
    }

    private func line(_ word: PlayerBufferWord?) -> some View {
        ZStack(alignment: .top) {
            ForEach(Self.longest, id: \.text) { text($0).hidden().accessibilityHidden(true) }
            if let word {
                text(word)
                    .foregroundStyle(FlayerPalette.textSecondary)
                    // Each kind is a sentence of its own: one fades into the other. Within one of them only the number changes.
                    .id(word.kind).transition(.opacity)
                    .flayerLayoutProbe("player.center.buffer")
            }
        }
        .flayerFont(.time)
        .frame(maxWidth: RoomMetrics.playerMessageWidth)
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: word?.kind)
    }
}

/// QuarkFS that stays slow: a sign-in that has run out reads like this, and nothing else tells of it. The sentence stands below what is said. Its
/// room is known from the beginning and not from the moment it comes, so nothing moves for it.
struct PlayerSlowDriveNote: ViewModifier {
    let session: FlayerSession
    @Environment(\.flayerReduceMotion) private var reduceMotion

    static func isShown(slow: Bool, driveID: String?) -> Bool { slow && concerns(driveID) }
    static func concerns(_ driveID: String?) -> Bool { driveID == "quarkfs" }

    func body(content: Content) -> some View {
        PlayerSaidBelow {
            content
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let driveID = session.controller.originalSource?.driveID, forced = session.ui.snapshotSlowDrive, memory = session.ui.bufferMemory
                let shown = forced || Self.isShown(slow: memory.isSlow(now: memory.clock()), driveID: driveID)
                ZStack {
                    if forced || Self.concerns(driveID) { sentence.hidden().accessibilityHidden(true) }
                    if shown { sentence.transition(.opacity).flayerLayoutProbe("player.center.slow") }
                }
                .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: shown)
            }
        }
    }

    private var sentence: some View {
        Text(FL("如果夸克官方应用速度正常，请在 QuarkFS 里重新扫码登录"))
            .flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }
}

extension VerticalAlignment {
    private enum PlayerReach: AlignmentID { static func defaultValue(in context: ViewDimensions) -> CGFloat { context.height } }
    /// How far down the block in the middle of the picture reaches, with what may still come below it. `PlayerMiddle` keeps that clear of the controls.
    static let playerReach = VerticalAlignment(PlayerReach.self)
}

/// Two views, the second below the first. The size is that of the first alone, so the first stays in the middle; the second is told of in `playerReach`.
struct PlayerSaidBelow: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { subviews.first?.sizeThatFits(proposal) ?? .zero }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let said = subviews.first, let below = subviews.dropFirst().first else { return }
        said.place(at: bounds.origin, proposal: proposal)
        below.place(at: CGPoint(x: bounds.midX, y: bounds.maxY + FlayerSpace.md), anchor: .top, proposal: Self.offer(proposal))
    }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGFloat? {
        guard guide == .playerReach, let below = subviews.dropFirst().first else { return nil }
        let height = below.sizeThatFits(Self.offer(proposal)).height
        return bounds.maxY + (height > 0 ? FlayerSpace.md + height : 0)
    }

    private static func offer(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: min(proposal.width ?? RoomMetrics.playerMessageWidth, RoomMetrics.playerMessageWidth), height: nil)
    }
}
