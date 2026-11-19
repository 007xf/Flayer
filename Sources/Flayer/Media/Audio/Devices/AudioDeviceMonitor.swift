import Foundation

/// A settled change of the default output device, or of the data source of the same device.
public struct AudioDeviceChange: Equatable, Sendable {
    public var previous: AudioDeviceReading?
    public var current: AudioDeviceReading?
    public init(previous: AudioDeviceReading?, current: AudioDeviceReading?) { self.previous = previous; self.current = current }
}

/// Watches the default output device and tells the main actor once things have settled.
///
/// A Bluetooth connect produces a burst (device list, default device, data source); every source event restarts the
/// settle timer and only the end of a quiet period reads the facts again. The change is reported only when those facts
/// differ from the last reported ones, so a device that was left and returned to within the settle time is never reported.
/// The settle time is a parameter (the notice rule of the audio UI design uses 1.5 s).
@MainActor public final class AudioDeviceMonitor {
    public typealias Sleep = @Sendable (TimeInterval) async -> Void

    /// The facts as of the last read or the last reported change. Nil when no output device could be read.
    public private(set) var current: AudioDeviceReading?
    public var onChange: (@MainActor (AudioDeviceChange) -> Void)?
    public let settleTime: TimeInterval
    public private(set) var isRunning = false

    private let source: AudioDeviceSource
    private let sleep: Sleep
    private var generation = 0
    private var pending: Task<Void, Never>?

    public init(source: AudioDeviceSource, settleTime: TimeInterval = 1.5,
                sleep: @escaping Sleep = { seconds in try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000)) }) {
        self.source = source
        self.settleTime = max(0, settleTime)
        self.sleep = sleep
    }

    deinit { source.stopListening() }

    /// Reads the current device (no change is reported for it) and starts listening.
    public func start() {
        guard !isRunning else { return }
        isRunning = true
        current = source.currentDefaultOutput()
        source.startListening { [weak self] _ in
            Task { @MainActor [weak self] in self?.sourceEvent() }
        }
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        source.stopListening()
        pending?.cancel(); pending = nil
        generation += 1
    }

    /// The facts of the output device with this UID (a device the user picked), nil when the source cannot find it.
    public func reading(forUID uid: String) -> AudioDeviceReading? { source.reading(forUID: uid) }

    /// Reads the facts now and keeps them as the current ones without reporting a change.
    @discardableResult
    public func reload() -> AudioDeviceReading? {
        current = source.currentDefaultOutput()
        return current
    }

    private func sourceEvent() {
        guard isRunning else { return }
        generation += 1
        let mine = generation
        pending?.cancel()
        let wait = settleTime, sleep = self.sleep
        pending = Task { [weak self] in
            await sleep(wait)
            guard !Task.isCancelled, let self, self.generation == mine, self.isRunning else { return }
            self.settled()
        }
    }

    private func settled() {
        let facts = source.currentDefaultOutput()
        guard facts != current else { return }
        let change = AudioDeviceChange(previous: current, current: facts)
        current = facts
        onChange?(change)
    }
}
