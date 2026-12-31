import Darwin
import Foundation
import os
@testable import Flayer

enum FirstPictureFixtureError: Error { case noEvent, noFrames }

/// The deadline is a failure guard. Only a real notification ever returns a value.
func firstPictureNext<T: Sendable>(_ pair: (stream: AsyncStream<T>, continuation: AsyncStream<T>.Continuation),
                                   matching predicate: @Sendable (T) -> Bool = { _ in true }) async throws -> T {
    let guardTimer = DispatchWorkItem { pair.continuation.finish() }
    DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: guardTimer)
    defer { guardTimer.cancel() }
    for await value in pair.stream where predicate(value) { return value }
    throw FirstPictureFixtureError.noEvent
}

/// Attach before opening: a legacy immediate completion cannot erase the registration event.
final class FirstPictureEvents: Sendable {
    struct TimedNativeEvent: Sendable {
        let event: MPVPictureNativeTrace
        let uptimeNanoseconds: UInt64
    }

    private struct Trace: Sendable {
        var last: MPVPictureInspection?
        var restarts = 0
        var native: [TimedNativeEvent] = []
        var terminatedGenerations: Set<UInt64> = []
    }
    private let trace = OSAllocatedUnfairLock(initialState: Trace())
    private let samples = AsyncStream<MPVPictureInspection>.makeStream()
    private init() {}

    static func observing(_ core: MPVBackend,
                          tap: (@Sendable (MPVPictureNativeTrace) -> Void)? = nil) async -> FirstPictureEvents {
        let recorder = FirstPictureEvents()
        await core.setPictureStateObserver { [weak recorder] value in
            guard let recorder else { return }
            recorder.trace.withLock { trace in
                trace.last = value
                if value.restartEvent { trace.restarts += 1 }
                if let event = value.nativeTrace {
                    trace.native.append(.init(event: event, uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds))
                }
                if value.result == .terminated { trace.terminatedGenerations.insert(value.generation) }
            }
            if let event = value.nativeTrace { tap?(event) }
            recorder.samples.continuation.yield(value)
        }
        return recorder
    }

    var latest: MPVPictureInspection? { trace.withLock { $0.last } }
    var restarts: Int { trace.withLock { $0.restarts } }
    var nativeEvents: [MPVPictureNativeTrace] { trace.withLock { $0.native.map(\.event) } }
    var timedNativeEvents: [TimedNativeEvent] { trace.withLock { $0.native } }
    func terminated(generation: UInt64) -> Bool { trace.withLock { $0.terminatedGenerations.contains(generation) } }
    func next(where predicate: @escaping @Sendable (MPVPictureInspection) -> Bool) async throws -> MPVPictureInspection {
        try await firstPictureNext(samples, matching: predicate)
    }
    func stop(_ core: MPVBackend) async {
        await core.setPictureStateObserver(nil)
        samples.continuation.finish()
    }
}

/// A test-only gate before the actual drawable. No CGL lock is held here; the
/// main actor can submit real seek commands while the previous frame is withheld.
final class FirstPictureDrawGate: Sendable {
    let entered = AsyncStream<Void>.makeStream()
    private struct State: Sendable { var armed = false; var timedOut = false }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let releaseGate = DispatchSemaphore(value: 0)

    func arm() { state.withLock { $0.armed = true } }
    func holdIfArmed() {
        let hold = state.withLock { value in
            let armed = value.armed; value.armed = false; return armed
        }
        guard hold else { return }
        entered.continuation.yield(()); entered.continuation.finish()
        if releaseGate.wait(timeout: .now() + 20) == .timedOut {
            state.withLock { $0.timedOut = true }
        }
    }
    func release() { releaseGate.signal() }
    var timedOut: Bool { state.withLock { $0.timedOut } }
}

enum FirstPictureSamples {
    static func core(software: Bool, now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) async throws -> MPVBackend {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var configuration = MPVBackendConfiguration(audioEnabled: false, frameWidth: 96, frameHeight: 64,
                    renderMode: software ? .software : .openGL, hardwareDecoding: false, videoQuality: .balanced, floatFramebuffer: false)
                configuration.monotonicNow = now
                continuation.resume(with: Result { try MPVBackend(configuration: configuration) })
            }
        }
    }

    static func twoColour(in folder: URL) async throws -> URL {
        let film = folder.appendingPathComponent("星环战记.mp4")
        // Frame zero is red; twenty seconds is unambiguously blue, even across the long GOP.
        try await generate(["-f", "lavfi", "-i",
            "color=c=red:s=96x64:r=5:d=30,drawbox=x=0:y=0:w=iw:h=ih:color=blue:t=fill:enable='gte(t,10)'",
            "-an", "-c:v", "libx264", "-g", "150", "-keyint_min", "150", "-sc_threshold", "0",
            "-threads:v", "1", "-pix_fmt", "yuv420p", film.path])
        return film
    }

    /// C12 only: genuinely expensive exact seeks through a single long GOP.
    /// The 60 fps changing noise defeats cheap constant-colour coding, while
    /// the red/blue center remains distinguishable. Hardware decoding is off
    /// in the test core, not simulated by delaying its commands.
    static func expensiveSeekFilm(in folder: URL) async throws -> URL {
        let film = folder.appendingPathComponent("星环战记.mp4")
        try await generate(["-f", "lavfi", "-i",
            "color=c=red:s=1280x720:r=60:d=30,drawbox=x=0:y=0:w=iw:h=ih:color=blue:t=fill:enable='gte(t,10)',noise=alls=20:allf=t+u",
            "-an", "-c:v", "libx264", "-preset", "veryfast", "-crf", "15",
            "-g", "1800", "-keyint_min", "1800", "-sc_threshold", "0",
            "-threads:v", "2", "-pix_fmt", "yuv420p", film.path])
        return film
    }

    /// Exactly N encoded frames at 25 fps, including a genuine one-frame video.
    /// Private subfolders allow both native and system cases to reuse this.
    static func shortFilm(in folder: URL, frames: Int) async throws -> URL {
        let dir = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let film = dir.appendingPathComponent("晴空物语.mp4")
        try await generate(["-f", "lavfi", "-i", "color=c=blue:s=96x64:r=25",
            "-an", "-frames:v", String(frames), "-c:v", "libx264",
            "-threads:v", "1", "-pix_fmt", "yuv420p", film.path])
        return film
    }

    static func generate(_ arguments: [String]) async throws {
        guard let ffmpeg = ArtworkTestSupport.ffmpeg else { throw ArtworkTestError.noFFmpeg }
        let run = try await BackendProcess.run(executable: ffmpeg, arguments: ["-v", "error", "-y"] + arguments)
        guard run.status == 0 else { throw ArtworkTestError.ffmpegFailed(String(decoding: run.stderr, as: UTF8.self)) }
    }
}

/// The raw demuxer has a selected stream before it can read an entire 640×480 I420 frame.
/// The writer starts with a sub-frame prefix, not EOF. All writes go through dispatch I/O;
/// the O_RDWR anchor means neither opening nor cleaning up waits for a reader on the main actor.
final class FirstPictureFIFO: Sendable {
    let url: URL
    private let channel: DispatchIO
    private let queue = DispatchQueue(label: "flayer.test.first-picture.writer")
    private let suffix: Data
    private let released = OSAllocatedUnfairLock(initialState: false)

    private init(in folder: URL, frames: Data) throws {
        url = folder.appendingPathComponent("时轨之门.mkv")
        guard mkfifo(url.path, 0o600) == 0 else { throw POSIXError(.EIO) }
        let fd = Darwin.open(url.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        channel = DispatchIO(type: .stream, fileDescriptor: fd, queue: queue) { _ in Darwin.close(fd) }
        let split = 128 * 1024  // the full first frame is 460800 bytes
        suffix = Data(frames.dropFirst(split))
        enqueue(Data(frames.prefix(split)))
    }

    static func make(in folder: URL) async throws -> FirstPictureFIFO {
        let dir = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let file = dir.appendingPathComponent("时轨之门.yuv")
        try await FirstPictureSamples.generate(["-f", "lavfi", "-i", "color=c=blue:s=640x480:r=5",
            "-an", "-frames:v", "4", "-threads:v", "1", "-pix_fmt", "yuv420p", "-f", "rawvideo", file.path])
        let frames = try Data(contentsOf: file)
        guard frames.count == 640 * 480 * 3 / 2 * 4 else { throw FirstPictureFixtureError.noFrames }
        return try FirstPictureFIFO(in: dir, frames: frames)
    }

    func configure(_ core: MPVBackend) async throws {
        for (name, value) in [("demuxer", "rawvideo"), ("demuxer-rawvideo-w", "640"), ("demuxer-rawvideo-h", "480"),
                              ("demuxer-rawvideo-mp-format", "yuv420p"), ("demuxer-rawvideo-fps", "5")] {
            try await core.setProperty(name, string: value)
        }
    }
    func restoreDemuxer(_ core: MPVBackend) async throws { try await core.setProperty("demuxer", string: "") }

    private func enqueue(_ data: Data) {
        let bytes = data.withUnsafeBytes { DispatchData(bytes: $0) }
        channel.write(offset: 0, data: bytes, queue: queue) { _, _, _ in }
    }
    func releaseFrames() {
        let first = released.withLock { used in if used { return false }; used = true; return true }
        if first { enqueue(suffix) }
    }
    func close() { channel.close(flags: .stop) }
    deinit { channel.close(flags: .stop) }
}

/// No byte exists until the native waiter is registered. Hold an O_RDWR anchor like
/// the delayed-frame fixture, so a reader opening early gets neither EOF nor a blocked
/// open. Queue more than a pipe buffer of invalid container data: write completion
/// proves a real reader consumed bytes before we close the writer and signal EOF.
final class FirstPictureBrokenInput: Sendable {
    let url: URL
    private let writer = DispatchQueue(label: "flayer.test.first-picture.broken-writer")
    private let channel: DispatchIO

    init(in folder: URL) throws {
        url = folder.appendingPathComponent("雾港的回声.mkv")
        guard mkfifo(url.path, 0o600) == 0 else { throw POSIXError(.EIO) }
        let fd = Darwin.open(url.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        channel = DispatchIO(type: .stream, fileDescriptor: fd, queue: writer) { _ in Darwin.close(fd) }
    }

    func release() {
        // EBML magic with an invalid size/contents, not a fabricated error. The
        // actual demuxer rejects this stream; no fabricated backend event is fed in.
        var malformed = Data([0x1a, 0x45, 0xdf, 0xa3, 0x00, 0x00, 0x00])
        malformed.append(Data(count: 256 * 1024))
        let bytes = malformed.withUnsafeBytes { DispatchData(bytes: $0) }
        channel.write(offset: 0, data: bytes, queue: writer) { [weak self] done, _, _ in
            if done { self?.channel.close() }
        }
    }

    func close() { channel.close(flags: .stop) }
    deinit { channel.close(flags: .stop) }
}
