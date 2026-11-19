import Foundation

/// The state of the first-time notice about online poster matching, and its two actions. The notice itself is drawn on
/// the home screen.
extension FlayerPreferencesStore {
    /// The notice is shown while matching is on and the user has not answered it.
    var showsOnlinePosterNotice: Bool { value.onlinePosterMatching && !value.onlinePosterNoticeDismissed }

    /// The notice's "keep on" button: matching stays on and the notice is not shown again.
    func keepOnlinePosterMatching() { value.onlinePosterNoticeDismissed = true }

    /// The notice's "turn off" button: matching goes off (no request from now on) and the notice is not shown again.
    func turnOffOnlinePosterMatching() {
        value.onlinePosterMatching = false
        value.onlinePosterNoticeDismissed = true
    }
}
