import Foundation

/// Classic command identifiers, as used in the menus, the language tables and the
/// command-line documentation. Used by menus, hotkeys and
/// the extension host event bus.
public enum CommandID: String, CaseIterable, Codable {
    // File / open
    case open = "ID_BASE_OPEN"
    case popupOpen = "CMD_POPUPMENU_OPEN"
    case openURL = "CMD_POPUPMENU_FAVORITE"
    case closeMedia = "ID_CLOSE_MEDIA"
    case exit = "ID_APP_EXIT"
    // Playback
    case playPause = "ID_PLAY_PAUSE"
    case stop = "ID_STOP"
    case playSpeedUp = "ID_PLAY_SPEED_UP"
    case playSpeedDown = "ID_PLAY_SPEED_DOWN"
    case resetSpeed = "ID_PLAY_RESET_SPEED"
    case seekForward = "ID_SEEK_FORWARD"
    case seekBackward = "ID_SEEK_BACKWARD"
    case nextFile = "ID_PLAY_NEXT"
    case prevFile = "ID_PLAY_PREV"
    case repeatMode = "ID_REPEAT"
    case abRepeat = "ID_AB_REPEAT"
    case shuffle = "ID_SHUFFLE"
    // Volume / audio
    case volumeUp = "ID_VOLUME_UP"
    case volumeDown = "ID_VOLUME_DOWN"
    case mute = "ID_MUTE"
    case audioTrack = "CMD_POPUPMENU_AUDIO"
    case audioEqualizer = "ID_AUDIO_EQUALIZER"
    case normalize = "ID_AUDIO_NORMALIZE"
    // Video
    case fullscreen = "ID_FULLSCREEN"
    case fullScreenFit = "ID_FULL_FIT_SCREEN"
    case videoTrack = "CMD_POPUPMENU_VIDEO"
    case aspectRatio = "CMD_POPUPMENU_RATIO"
    case panscan = "CMD_POPUPMENU_PANSCAN"
    case deinterlace = "ID_DEINTERLACE"
    case resolution = "CMD_POPUPMENU_SIZE"
    case filters = "CMD_POPUPMENU_FILTER"
    case visual = "CMD_POPUPMENU_VISUAL"
    // Subtitles
    case caption = "CMD_POPUPMENU_CAPTION"
    case loadSubtitle = "ID_LOAD_SUBTITLE"
    case saveSubtitle = "ID_SAVE_SUBTITLE"
    case subtitleSync = "ID_SUBTITLE_SYNC"
    case subtitleDelayPlus = "ID_SUBITITLE_DELAY_PLUS"
    case subtitleDelayMinus = "ID_SUBITITLE_DELAY_MINUS"
    case subtitleStyle = "ID_SUBTITLE_STYLE"
    // Capture / broadcast
    case snapshot = "ID_CAPTURE"
    case capture = "ID_CAPTURE_VIDEO"
    case broadcast = "CMD_POPUPMENU_BROADCAST"
    case broadcastList = "ID_BROADCAST_LIST_WINDOW"
    case broadcastTool = "ID_BROADCAST_TOOL_WINDOW"
    case tv = "CMD_POPUPMENU_TV"
    case dvd = "CMD_POPUPMENU_DVD"
    case chat = "ID_CHAT_WINDOW"
    // UI / windows
    case playlistWindow = "ID_PLAYLIST_WINDOW"
    case controlBox = "ID_CONTROL_BOX_WINDOW"
    case skin = "CMD_POPUPMENU_SKIN"
    case playInfo = "ID_PLAYINFO_WINDOW"
    case options = "ID_OPTION_WINDOW"
    case etc = "CMD_POPUPMENU_ETC"
    // Help / system
    case homePage = "ID_OPEN_HOME_PAGE"
    case checkUpdates = "ID_CHECK_FOR_UPDATE"
    case about = "ID_APP_ABOUT"
    case login = "ID_LOGIN_MENU"
    case play = "CMD_POPUPMENU_PLAY"

    @MainActor public var title: String { Localization.shared.t("cmd.\(rawValue)") }
}