import Foundation
@testable import Flayer

/// A device source with no hardware: the test decides the current device and fires events.
final class FakeAudioDeviceSource: AudioDeviceSource, @unchecked Sendable {
    private let lock = NSLock()
    private var facts: AudioDeviceReading?
    private var handler: (@Sendable (AudioDeviceEvent) -> Void)?
    private var starts = 0, stops = 0

    init(_ facts: AudioDeviceReading? = nil) { self.facts = facts }

    var current: AudioDeviceReading? {
        get { lock.withLock { facts } }
        set { lock.withLock { facts = newValue } }
    }
    var isListening: Bool { lock.withLock { handler != nil } }
    var startCount: Int { lock.withLock { starts } }
    var stopCount: Int { lock.withLock { stops } }

    func currentDefaultOutput() -> AudioDeviceReading? { current }

    /// Devices the user could pick by UID (the settings' output device), apart from the default output.
    var byUID: [String: AudioDeviceReading] {
        get { lock.withLock { pickable } }
        set { lock.withLock { pickable = newValue } }
    }
    private var pickable: [String: AudioDeviceReading] = [:]
    private var uidReadCount = 0
    /// How often a device was looked up by UID (each is a handful of synchronous CoreAudio reads in production).
    var uidReads: Int { lock.withLock { uidReadCount } }
    func reading(forUID uid: String) -> AudioDeviceReading? { lock.withLock { uidReadCount += 1; return pickable[uid] } }

    func startListening(_ handler: @escaping @Sendable (AudioDeviceEvent) -> Void) {
        lock.withLock { self.handler = handler; starts += 1 }
    }

    func stopListening() { lock.withLock { handler = nil; stops += 1 } }

    /// Delivers an event the way the real source does (from whatever thread the test is on); nothing if nobody listens.
    func emit(_ event: AudioDeviceEvent) { lock.withLock { handler }?(event) }
}

/// A settle timer the test releases by hand, so no assertion depends on the wall clock.
final class ManualSettle: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var asked: [TimeInterval] = []

    var waiting: Int { lock.withLock { waiters.count } }
    var requested: [TimeInterval] { lock.withLock { asked } }

    /// The monitor's `sleep` parameter.
    var sleeper: AudioDeviceMonitor.Sleep { { [self] seconds in await self.sleep(seconds) } }

    func sleep(_ seconds: TimeInterval) async {
        await withCheckedContinuation { continuation in
            lock.withLock { asked.append(seconds); waiters.append(continuation) }
        }
    }

    func releaseAll() {
        let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in defer { waiters = [] }; return waiters }
        all.forEach { $0.resume() }
    }
}

extension AudioDeviceReading {
    static func fake(_ uid: String, _ name: String, _ transport: AudioDeviceTransport, source: AudioDataSourceKind = .none,
                     maker: String? = nil, model: String? = nil, channels: Int = 2) -> AudioDeviceReading {
        AudioDeviceReading(uid: uid, name: name, manufacturer: maker, modelUID: nil, modelName: model,
                         transport: transport, dataSource: source, outputChannels: channels)
    }
}
