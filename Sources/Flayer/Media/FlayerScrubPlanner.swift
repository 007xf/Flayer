import Foundation

public enum FlayerSeekRefusal: Equatable, Sendable {
    /// Nothing is open or opening.
    case noMedia
    case loading
    case liveWithoutSeekableWindow
    case notSeekable

    public var message: String {
        switch self {
        case .noMedia: FL("请先打开媒体")
        case .loading: FL("正在打开，暂不能定位")
        case .liveWithoutSeekableWindow: FL("当前直播没有可定位的缓冲区")
        case .notSeekable: FL("当前媒体不可定位")
        }
    }

    static func reason(phase: FlayerPhase, canSeek: Bool, isLive: Bool, hasSeekableWindow: Bool) -> Self? {
        if !canSeek {
            switch phase {
            case .opening, .loading: return .loading
            default: break
            }
        }
        if isLive && (!canSeek || !hasSeekableWindow) {
            return .liveWithoutSeekableWindow
        }
        return canSeek ? nil : .notSeekable
    }
}

public enum FlayerHoldDirection: Equatable, Sendable {
    case forward
    case backward
}

public enum FlayerHoldOutcome: Equatable, Sendable {
    case started(rate: Double)
    case refused(FlayerHoldRefusal)
}

public enum FlayerHoldRefusal: Equatable, Sendable {
    case qualitySwitch
    case notPlaying
    case rateUnavailable
    case notSeekable
    case liveWithoutSeekableWindow
    case liveReverse
    case liveBufferTooShort
    case alreadyHolding
    case atBeginning
    case unavailable

    public var message: String {
        switch self {
        case .qualitySwitch: FL("正在切换画质，暂不能长按变速")
        case .notPlaying: FL("请在播放时长按变速")
        case .rateUnavailable: FL("当前媒体不支持变速")
        case .notSeekable: FlayerSeekRefusal.notSeekable.message
        case .liveWithoutSeekableWindow: FlayerSeekRefusal.liveWithoutSeekableWindow.message
        case .liveReverse: FL("直播无法倒放")
        case .liveBufferTooShort: FL("直播缓冲不足，无法倍速快进")
        case .alreadyHolding: FL("正在长按变速")
        case .atBeginning: FL("已到媒体开头")
        case .unavailable: FL("暂不能长按变速")
        }
    }
}

enum FlayerHoldEndReason: Equatable, Sendable {
    case liveEdge
    case engineError

    var message: String {
        switch self {
        case .liveEdge: FL("已追上直播")
        case .engineError: FL("长按变速失败")
        }
    }
}

/// Plans a hold without scheduling work or talking to an engine.
struct FlayerScrubPlanner {
    static let rate = 2.0
    static let tickInterval = Duration.milliseconds(250)
    private static let minimumLiveLead = 3.0
    private static let liveEdgeTolerance = 1.0

    private let startPosition: Double
    private let startedAt: TimeInterval
    private let now: () -> TimeInterval
    private var lastTickTarget: Double
    private var tickInFlight = false

    init(startPosition: Double, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        let position = startPosition.isFinite ? max(0, startPosition) : 0
        self.startPosition = position
        self.startedAt = now()
        self.now = now
        self.lastTickTarget = position
    }

    static func refusal(
        for direction: FlayerHoldDirection, phase: FlayerPhase, isSwitching: Bool,
        canSeek: Bool, canChangeRate: Bool, isLive: Bool, seekableRange: ClosedRange<Double>?,
        cacheSeconds: Double?, position: Double
    ) -> FlayerHoldRefusal? {
        guard !isSwitching else { return .qualitySwitch }
        switch phase {
        case .playing, .buffering: break
        default: return .notPlaying
        }
        if isLive {
            guard canSeek, let lead = liveBufferLead(
                seekableRange: seekableRange, cacheSeconds: cacheSeconds, position: position
            ) else { return .liveWithoutSeekableWindow }
            guard direction == .forward else { return .liveReverse }
            guard lead >= minimumLiveLead else { return .liveBufferTooShort }
        }
        switch direction {
        case .forward:
            return canChangeRate ? nil : .rateUnavailable
        case .backward:
            guard canSeek else { return .notSeekable }
            return position.isFinite && position > 0 ? nil : .atBeginning
        }
    }

    static func liveBufferLead(
        seekableRange: ClosedRange<Double>?, cacheSeconds: Double?, position: Double
    ) -> Double? {
        guard let range = seekableRange, range.lowerBound.isFinite, range.upperBound.isFinite,
              range.lowerBound < range.upperBound, range.contains(position) else { return nil }
        let windowLead = range.upperBound - position
        if let cacheSeconds, cacheSeconds.isFinite, cacheSeconds >= 0 {
            return min(windowLead, cacheSeconds)
        }
        return windowLead
    }

    static func reachedLiveEdge(
        seekableRange: ClosedRange<Double>?, cacheSeconds: Double?, position: Double
    ) -> Bool {
        guard let lead = liveBufferLead(
            seekableRange: seekableRange, cacheSeconds: cacheSeconds, position: position
        ) else { return false }
        return lead <= liveEdgeTolerance
    }

    /// Sample on release to compute a final target even between ticks.
    func rewindTarget() -> Double {
        let elapsed = now() - startedAt
        guard elapsed.isFinite else { return lastTickTarget }
        return min(lastTickTarget, max(0, startPosition - Self.rate * max(0, elapsed)))
    }

    /// While a seek is outstanding, coalesce later ticks into the next sample of the clock.
    mutating func beginTick() -> Double? {
        guard !tickInFlight else { return nil }
        let target = rewindTarget()
        guard target < lastTickTarget else { return nil }
        lastTickTarget = target
        tickInFlight = true
        return target
    }

    mutating func endTick() {
        tickInFlight = false
    }
}
