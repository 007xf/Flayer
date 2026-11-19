import Foundation
import IOKit.ps

// Small protocols around the outside world (clock, power, the player) so the controller can be tested with fakes.

struct PictureEffectTimer {
    let cancel: () -> Void
}

/// Monotonic time and one-shot timers.
@MainActor protocol PictureEffectScheduling: AnyObject {
    var now: TimeInterval { get }
    func schedule(after seconds: TimeInterval, _ work: @escaping @MainActor () -> Void) -> PictureEffectTimer
}

@MainActor final class LivePictureEffectScheduler: PictureEffectScheduling {
    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    func schedule(after seconds: TimeInterval, _ work: @escaping @MainActor () -> Void) -> PictureEffectTimer {
        let task = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            if !Task.isCancelled { work() }
        }
        return PictureEffectTimer(cancel: { task.cancel() })
    }
}

struct PictureEffectPowerState: Equatable, Sendable {
    var lowPowerMode = false
    var thermal: PictureEffectThermal = .nominal
    var onBattery = false
}

@MainActor protocol PictureEffectPowerSource: AnyObject {
    var state: PictureEffectPowerState { get }
    var gpuClass: PictureEffectGPUClass { get }
    /// Calls the handler whenever Low Power Mode, the thermal state or the power source changes.
    func startObserving(_ handler: @escaping @MainActor () -> Void)
    func stopObserving()
}

/// Low Power Mode and thermal state from ProcessInfo (with their notifications), battery from IOKit power sources.
@MainActor final class SystemPictureEffectPower: PictureEffectPowerSource {
    private var tokens: [NSObjectProtocol] = []
    private var source: CFRunLoopSource?
    private var box: Unmanaged<PowerBox>?

    /// The C callback reaches the main queue through this box, which stays alive until `stopObserving`.
    private final class PowerBox: @unchecked Sendable {
        let fire: @Sendable () -> Void
        init(_ fire: @escaping @Sendable () -> Void) { self.fire = fire }
    }

    var state: PictureEffectPowerState {
        let info = ProcessInfo.processInfo
        let thermal: PictureEffectThermal
        switch info.thermalState {
        case .nominal: thermal = .nominal
        case .fair: thermal = .fair
        case .serious: thermal = .serious
        case .critical: thermal = .critical
        @unknown default: thermal = .nominal
        }
        return PictureEffectPowerState(lowPowerMode: info.isLowPowerModeEnabled, thermal: thermal, onBattery: Self.isOnBattery())
    }

    var gpuClass: PictureEffectGPUClass {
        #if arch(arm64)
        return .appleSilicon
        #else
        return .other
        #endif
    }

    static func isOnBattery() -> Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() as String? else { return false }
        return type == kIOPSBatteryPowerValue
    }

    func startObserving(_ handler: @escaping @MainActor () -> Void) {
        stopObserving()
        let center = NotificationCenter.default
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification] {
            tokens.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { handler() } })
        }
        let box = Unmanaged.passRetained(PowerBox { DispatchQueue.main.async { MainActor.assumeIsolated { handler() } } })
        self.box = box
        let callback: IOPowerSourceCallbackType = { context in
            guard let context else { return }
            Unmanaged<PowerBox>.fromOpaque(context).takeUnretainedValue().fire()
        }
        if let created = IOPSNotificationCreateRunLoopSource(callback, box.toOpaque())?.takeRetainedValue() {
            source = created
            CFRunLoopAddSource(CFRunLoopGetMain(), created, .defaultMode)
        }
    }

    func stopObserving() {
        tokens.forEach(NotificationCenter.default.removeObserver)
        tokens = []
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode); CFRunLoopSourceInvalidate(source) }
        source = nil
        box?.release(); box = nil
    }
}

/// What the controller knows about the open media from the player's model.
struct PictureEffectMedia: Equatable, Sendable {
    var sourceURL: URL?
    var width: Int?
    var height: Int?
    var frameRate: Double?
    var isHDR = false
    var bitDepth: Int?
    var codec: String?
    var isLive = false
    var isAudioOnly = false
    var duration: Double?
    /// Size of a local file in bytes.
    var fileSize: Int64?
    var isNetworkSource: Bool { sourceURL.map { !$0.isFileURL } ?? false }
}

struct PictureEffectPlayback: Equatable, Sendable {
    /// Playing normally: not paused, buffering, ended or loading.
    var isPlaying = false
    var rate = 1.0
    var position = 0.0
}

/// The player as the controller sees it. Production: `CoordinatorPictureEffectHost`; tests use a fake.
@MainActor protocol PictureEffectHost: AnyObject {
    /// mpv with OpenGL rendering is the active engine and media is loaded.
    var supportsEffects: Bool { get }
    /// Identity of the mpv core, so a new core resets what was written to the old one.
    var coreIdentity: ObjectIdentifier? { get }
    var qualityCeiling: Int { get }
    var media: PictureEffectMedia? { get }
    var playback: PictureEffectPlayback { get }
    /// A numeric mpv property read on demand; nil when unknown.
    func number(_ property: String) async -> Double?
    func flag(_ property: String) async -> Bool?
    /// Pixels the video occupies on screen.
    func outputSize() async -> (width: Double, height: Double)?
    /// Writes what changed: the shader list (from the controller's `shaderOverride`) and/or the scaler and
    /// deband options of `plan`; with a nil plan the user's own state returns. Reports shaders that failed.
    func apply(_ plan: PictureEffectPlan?, shaders: Bool, options: Bool) async -> [FlayerVideoCommandService.ShaderFailure]
    func notify(_ text: String)
    /// Calls the handler when the playback phase, speed or engine changes.
    func observePlayback(_ handler: @escaping @MainActor () -> Void)
    /// Calls the handler when the picture's pixel size changes.
    func observeOutputSize(_ handler: @escaping @MainActor () -> Void)
    func stopObserving()
    /// True while the picture is actually being drawn: a minimised or covered window stops drawing, and mpv then counts
    /// dropped frames that are not the shaders' fault.
    var isVideoBeingDrawn: Bool { get }
}

extension PictureEffectHost {
    var isVideoBeingDrawn: Bool { true }
}
