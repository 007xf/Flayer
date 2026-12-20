import AppKit
import SwiftUI

/// What a menu item or button of the cinema adds or removes.
enum CinemaTarget {
    case vod(VodTitle, offer: VodOffer?)
    case creator(CreatorFeedListing, CreatorItemListing)
    case localFile(URL), localFolder(URL)
    case remoteFile(driveID: String, entry: NetworkShareEntry)
    case remoteFolder(driveID: String, url: URL, itemID: String?, name: String?)
}

/// What the entry points of 添加到影院 decide, as pure functions (spec 4.4, 4.7).
enum CinemaAddRules {
    /// The button and the menu items exist only with the cinema switched on (and its 影视 master switch); a creator's item also needs
    /// the creator switch.
    static func isOffered(_ target: CinemaTarget, preferences: FlayerPreferences) -> Bool {
        guard preferences.allowsLocal(.cinema) else { return false }
        if case .creator = target { return preferences.allowsVod(.creatorSubscriptions) }
        return true
    }

    /// The button of a detail card (影视 detail): the cinema switch alone.
    static func isButtonShown(preferences: FlayerPreferences) -> Bool { preferences.allowsLocal(.cinema) }

    static func title(isInCinema: Bool) -> String { isInCinema ? FL("从影院移除…") : FL("添加到影院") }

    static func help(isInCinema: Bool) -> String { isInCinema ? FL("已在影院。点一下从影院移除…") : FL("添加到影院") }

    /// The question asked before anything leaves the cinema (spec 2.5, 3.2.4, 4.5). A folder is a source and says so.
    static func removalPrompt(name: String, isSource: Bool) -> CinemaRemovalPrompt {
        if isSource {
            return CinemaRemovalPrompt(title: FL("移除来源“\(verbatim: name)”？"), symbol: "exclamationmark.triangle",
                                       message: FL("来源里的影片会从影院里移除。磁盘或网盘上的文件和播放记录都会保留，之后可以重新添加这个来源。"),
                                       confirmTitle: FL("移除来源"))
        }
        return CinemaRemovalPrompt(title: FL("从影院移除“\(verbatim: name)”？"), symbol: "trash",
                                   message: FL("原文件不会被删除。扫描到的影片可以在“已移除的影片”里恢复，手动添加的影片需要重新添加。"),
                                   confirmTitle: FL("从影院移除"))
    }

    /// 无法添加到影院：… and 无法从影院移除：…, shown as an OSD.
    static func failureText(adding: Bool, error: Error) -> String {
        let reason = error.localizedDescription
        return adding ? FL("无法添加到影院：\(verbatim: reason)") : FL("无法从影院移除：\(verbatim: reason)")
    }
}

/// The text of a removal question.
struct CinemaRemovalPrompt: Equatable {
    var title: String
    var symbol: String
    var message: String
    var confirmTitle: String
}

/// Asks the removal question. The application opens a dialog on the player window; a test puts its own answer in.
@MainActor
final class CinemaRemovalConfirmer {
    var confirm: (CinemaRemovalPrompt) async -> Bool

    init(confirm: @escaping (CinemaRemovalPrompt) async -> Bool) { self.confirm = confirm }

    /// The dialog: the confirming button is the destructive one, Return answers with 取消, Esc cancels.
    static func dialog(window: NSWindow?) -> (CinemaRemovalPrompt) async -> Bool {
        { prompt in
            let answer: Bool? = await FlayerDialog.run(window: window ?? NSApp.keyWindow ?? NSApp.mainWindow) { finish in
                FlayerDialogFrame(title: prompt.title, symbol: prompt.symbol, message: prompt.message, confirmTitle: prompt.confirmTitle,
                                  isDestructive: true, onCancel: { finish(false) }, onConfirm: { finish(true) }) { EmptyView() }
            }
            return answer == true
        }
    }
}

/// The icon button of a detail card that adds the title to the cinema or removes it.
struct CinemaAddButton: View {
    let isInCinema: Bool
    var isBusy = false
    let action: () -> Void

    /// The button exists only with the cinema switched on (and its 影视 master switch).
    static func isShown(preferences: FlayerPreferences) -> Bool { CinemaAddRules.isButtonShown(preferences: preferences) }

    var body: some View {
        FlayerIconButton(symbol: isInCinema ? "checkmark" : "plus", label: CinemaMenuItems.title(isInCinema: isInCinema),
                         isOn: isInCinema, isEnabled: !isBusy, tint: FlayerPalette.OnImage.text, action: action)
            .background(Circle().fill(FlayerPalette.OnVideo.solidPanel))
            .flayerFamilyRoot(.onVideo)
            .accessibilityValue(isInCinema ? FL("已在影院") : "")
            .help(CinemaAddRules.help(isInCinema: isInCinema))
    }
}

/// The context-menu items every entry point shares.
enum CinemaMenuItems {
    static func title(isInCinema: Bool) -> String { CinemaAddRules.title(isInCinema: isInCinema) }

    @MainActor private static func preferences(of session: FlayerSession) -> FlayerPreferences { (session.attachedPreferences ?? FlayerPreferencesStore.shared).value }

    /// A SwiftUI context-menu button. Nothing when the cinema (or, for a creator's item, the creator switch) is off.
    @MainActor @ViewBuilder static func button(_ target: CinemaTarget, session: FlayerSession) -> some View {
        if CinemaAddRules.isOffered(target, preferences: preferences(of: session)) {
            Button(title(isInCinema: session.cinemaContains(target))) { Task { await session.cinemaToggle(target) } }
        }
    }

    /// The same item for an AppKit menu; nil when it is not offered.
    @MainActor static func menuItem(_ target: CinemaTarget, session: FlayerSession) -> HomeMenuAnchor.MenuItem? {
        guard CinemaAddRules.isOffered(target, preferences: preferences(of: session)) else { return nil }
        return HomeMenuAnchor.MenuItem(title: title(isInCinema: session.cinemaContains(target))) { Task { await session.cinemaToggle(target) } }
    }
}
