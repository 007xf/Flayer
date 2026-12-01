import Foundation

/// Shared text of the first-time notice about online poster matching (drawn on the home screen and the drive browser).
enum FlayerOnlinePosterNotice {
    static var text: String {
        FL("Flayer 会把已播放视频、在「NAS 与媒体库」中浏览的文件夹以及在其中打开详情页的视频的标题发给 Bangumi、TVmaze 和 TMDB 来查找海报和剧照，不发送文件路径。")
    }
}

/// The state of the first-time notice about online poster matching, and its two actions. The notice itself is drawn on
/// the home screen and at the top of the drive browser.
extension FlayerPreferencesStore {
    /// The notice is shown while matching is on and the user has not answered the current version.
    var showsOnlinePosterNotice: Bool { value.onlinePosterMatching && !value.onlinePosterNoticeAcknowledged }

    /// The notice's "keep on" button: matching stays on and this notice version is not shown again.
    func keepOnlinePosterMatching() {
        value.onlinePosterNoticeVersion = FlayerPreferences.currentOnlinePosterNoticeVersion
        value.onlinePosterNoticeDismissed = true
    }

    /// The notice's "turn off" button: matching goes off (no request from now on) and this notice version is not shown again.
    func turnOffOnlinePosterMatching() {
        value.onlinePosterMatching = false
        value.onlinePosterNoticeVersion = FlayerPreferences.currentOnlinePosterNoticeVersion
        value.onlinePosterNoticeDismissed = true
    }
}
