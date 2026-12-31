import AppKit
import QuartzCore

/// Measures the way into the film and back in a real window, for an isolated test run with `FLAYER_UI_TEST_PACE=<file>` only. Each way
/// adds one line of JSON to the file: when each frame came, how many came late, and every stretch longer than 8 ms for which the main
/// thread did not come back to its run loop, with the named pieces of work inside it. No title, path or address is written.
@MainActor
final class RoomPace {
    struct Stretch: Equatable { var start: Double; var length: Double; var parts: [String: Double] }

    /// nil in every ordinary run.
    static let shared: RoomPace? = {
        guard FlayerUITestEnvironment.rootURL != nil, let path = ProcessInfo.processInfo.environment["FLAYER_UI_TEST_PACE"], path.hasPrefix("/") else { return nil }
        return RoomPace(file: URL(fileURLWithPath: path))
    }()

    static let longStretch = 0.008
    private let file: URL
    private var observer: CFRunLoopObserver?
    private var kind: String?
    private var began = 0.0
    struct Frame {
        var time: Double
        var length: Double
        var called = 0.0
        /// The first after a pause: there was nothing to draw before it.
        var resumes = false
    }
    private var frames: [Frame] = []
    private var paused = false
    private var stretches: [Stretch] = []
    private var parts: [String: Double] = [:]
    private var busySince: Double?
    private var arrived: Double?
    private var counts: [String: Int] = [:]
    private var ending: Task<Void, Never>?

    init(file: URL) { self.file = file }

    /// A way begins. The one before it, if it was still being followed, is written first.
    func begin(_ next: String) {
        finish()
        kind = next; began = CACurrentMediaTime()
        frames = []; stretches = []; parts = [:]; arrived = nil; paused = false
        busySince = began
        counts[next, default: 0] += 1
        let watch = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.allActivities.rawValue, true, CFIndex.max) { [weak self] _, activity in
            MainActor.assumeIsolated { self?.passed(waits: activity == .beforeWaiting) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), watch, .commonModes)
        observer = watch
        // Whatever happens, a way is written after five seconds.
        ending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { self?.finish() }
        }
    }

    func frame(at time: Double, length: Double) {
        guard kind != nil else { return }
        frames.append(Frame(time: time, length: length, called: CACurrentMediaTime(), resumes: paused))
        paused = false
    }

    /// The camera asks for no more frames (it waits for the film's first picture, say). The time until it does again is no late frame.
    func pause() { if kind != nil { paused = true } }

    func arrive() { if kind != nil, arrived == nil { arrived = CACurrentMediaTime() - began } }

    func span<T>(_ name: String, _ work: () throws -> T) rethrows -> T {
        guard kind != nil else { return try work() }
        let start = CACurrentMediaTime()
        defer { parts[name, default: 0] += CACurrentMediaTime() - start }
        return try work()
    }

    private func passed(waits: Bool) {
        let now = CACurrentMediaTime()
        if let busySince, now - busySince > Self.longStretch { stretches.append(Stretch(start: busySince - began, length: now - busySince, parts: parts)) }
        parts = [:]
        busySince = waits ? nil : now
    }

    /// Late: a frame whose predecessor stood for more than one and a half times its length.
    nonisolated static func lateFrames(_ frames: [Frame]) -> (late: Int, worst: Double) {
        var late = 0, worst = 0.0
        for (a, b) in zip(frames, frames.dropFirst()) where !b.resumes {
            worst = max(worst, b.time - a.time)
            if b.time - a.time > b.length * 1.5 { late += 1 }
        }
        return (late, worst)
    }

    func finish() {
        ending?.cancel(); ending = nil
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observer = nil
        guard let kind else { return }
        self.kind = nil
        let pace = Self.lateFrames(frames)
        func ms(_ seconds: Double) -> Double { (seconds * 10_000).rounded() / 10 }
        let line: [String: Any] = [
            "way": kind, "number": counts[kind] ?? 0, "arrivedMS": arrived.map(ms) ?? NSNull(), "frames": frames.count,
            "frameLengthMS": ms(frames.first?.length ?? 0), "firstFrameMS": frames.first.map { ms($0.called - began) } ?? NSNull(),
            "worstFrameMS": ms(pace.worst), "lateFrames": pace.late, "longestStretchMS": ms(stretches.map(\.length).max() ?? 0),
            "frameTimesMS": frames.map { ms($0.time - began) }, "resumedAtMS": frames.filter(\.resumes).map { ms($0.time - began) },
            "stretches": stretches.map { s in ["atMS": ms(s.start), "lengthMS": ms(s.length), "parts": s.parts.mapValues(ms)] as [String: Any] },
        ]
        guard var data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        if let handle = try? FileHandle(forWritingTo: file) { _ = try? handle.seekToEnd(); try? handle.write(contentsOf: data); try? handle.close() } else { try? data.write(to: file) }
    }
}

/// Runs a piece of main-thread work under a name where a way is being measured, and simply runs it everywhere else.
@MainActor
func roomPaced<T>(_ name: String, _ work: () throws -> T) rethrows -> T {
    guard let pace = RoomPace.shared else { return try work() }
    return try pace.span(name, work)
}
