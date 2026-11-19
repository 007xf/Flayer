import Foundation

/// Why the output situation may have changed. The source does not say what the change was: the reader re-reads
/// the facts and compares.
public enum AudioDeviceEvent: Equatable, Sendable {
    case defaultDeviceChanged
    case deviceListChanged
    /// The built-in device's data source moved (headphone jack plugged or unplugged).
    case dataSourceChanged
}

/// The one door to the audio hardware for the device monitor. The real implementation is `CoreAudioDeviceSource`;
/// tests use a fake. Methods are callable from any thread; the handler is called on an arbitrary thread.
public protocol AudioDeviceSource: AnyObject, Sendable {
    /// The facts of the current default output device, nil when there is none or CoreAudio does not answer.
    func currentDefaultOutput() -> AudioDeviceReading?
    /// Starts delivering events. A second call replaces the handler. Nothing is delivered before this call.
    func startListening(_ handler: @escaping @Sendable (AudioDeviceEvent) -> Void)
    /// Removes every listener. Safe to call twice, and from `deinit`.
    func stopListening()
    /// The facts of the output device with this UID (a device the user picked in the settings), nil when there is
    /// none. Sources that cannot look a device up by UID answer nil.
    func reading(forUID uid: String) -> AudioDeviceReading?
}

extension AudioDeviceSource {
    public func reading(forUID uid: String) -> AudioDeviceReading? { nil }
}
