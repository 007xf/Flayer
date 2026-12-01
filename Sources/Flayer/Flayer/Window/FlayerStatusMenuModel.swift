import AppKit

/// What the menu-bar item's menu shows, as a plain value: built from the playback state, the history switch and the recent
/// items, so every row and state can be read without AppKit menus. `FlayerStatusItemController` turns it into an NSMenu.
struct FlayerStatusMenuModel: Equatable {
    /// What a row does when chosen. Every case maps onto an existing command or session function.
    enum Action: Equatable {
        /// 播放/暂停: the session's `togglePlay()` (catalogue `flayer.menu.101_0_9_0`).
        case togglePlay
        /// A catalogue command run through `session.perform` (上一个 `101_0_9_2`, 下一个 `101_0_9_3`).
        case command(String)
        /// The recent item opens through the session, as `reopenLastPlayed()` does.
        case openRecent(URL)
        /// `session.presentOpenPanel()` (catalogue `101_0_0`).
        case openFile
        /// `session.presentURL()` (catalogue `101_0_1_1`).
        case openURL
        /// 文件 › NAS 与媒体库…: `session.presentDriveBrowser()` (page when idle, panel over a video).
        case nasBrowser
        /// 窗口 › 播放器窗口: the player window comes forward.
        case showWindow
        /// `session.onShowSettings?(nil)`.
        case settings
        /// `NSApplication.terminate`: keeps the confirmation before quitting while playing.
        case quit
    }

    enum Kind: Equatable {
        case nowPlaying, idle, playPause, previous, next, recentHeader, recent, openFile, openURL, nasBrowser, showWindow, settings, quit
    }

    struct Row: Equatable {
        var kind: Kind
        var title: String
        var subtitle: String?
        var isEnabled = true
        var action: Action?
    }

    enum Entry: Equatable {
        case row(Row)
        case separator
    }

    struct Media: Equatable {
        var title: String
        var isLive: Bool
        var position: Double
        var duration: Double?
    }

    struct RecentEntry: Equatable {
        var url: URL
        var title: String
    }

    struct Input: Equatable {
        var media: Media?
        var isPlaying = false
        var previousEnabled = false
        var nextEnabled = false
        /// 记录播放历史与媒体库: off means no recent section and no title.
        var recordsHistory = true
        var recents: [RecentEntry] = []
    }

    static let maximumRecents = 5
    /// The width the menu keeps for a title, in points.
    static let titleWidth: CGFloat = 280
    static let previousCommand = "flayer.menu.101_0_9_2"
    static let nextCommand = "flayer.menu.101_0_9_3"

    var entries: [Entry]

    var rows: [Row] { entries.compactMap { if case .row(let row) = $0 { return row }; return nil } }
    func row(_ kind: Kind) -> Row? { rows.first { $0.kind == kind } }
    var recentRows: [Row] { rows.filter { $0.kind == .recent } }

    /// The accessibility value of the item: never the title. nil while nothing is open.
    static func accessibilityValue(media: Media?, isPlaying: Bool) -> String? {
        guard media != nil else { return nil }
        return isPlaying ? FL("正在播放") : FL("已暂停")
    }

    static func make(_ input: Input, measure: (String) -> CGFloat = FlayerStatusMenuModel.menuFontWidth) -> FlayerStatusMenuModel {
        var entries: [Entry] = []
        func add(_ row: Row) { entries.append(.row(row)) }

        if let media = input.media {
            add(Row(kind: .nowPlaying, title: nowPlayingTitle(media, recordsHistory: input.recordsHistory, measure: measure),
                    subtitle: detail(media), action: .showWindow))
            add(Row(kind: .playPause, title: input.isPlaying ? FL("暂停") : FL("播放"), action: .togglePlay))
            add(Row(kind: .previous, title: FL("上一个"), isEnabled: input.previousEnabled, action: .command(previousCommand)))
            add(Row(kind: .next, title: FL("下一个"), isEnabled: input.nextEnabled, action: .command(nextCommand)))
        } else {
            add(Row(kind: .idle, title: FL("没有正在播放的内容"), isEnabled: false, action: nil))
        }
        entries.append(.separator)

        // Off: the section is not built at all, and the library is not read for it.
        if input.recordsHistory, !input.recents.isEmpty {
            add(Row(kind: .recentHeader, title: FL("最近播放"), isEnabled: false, action: nil))
            for recent in input.recents.prefix(maximumRecents) {
                add(Row(kind: .recent, title: truncated(recent.title, maxWidth: titleWidth, measure: measure), action: .openRecent(recent.url)))
            }
            entries.append(.separator)
        }

        add(Row(kind: .openFile, title: FL("打开文件…"), action: .openFile))
        add(Row(kind: .openURL, title: FL("打开网址…"), action: .openURL))
        add(Row(kind: .nasBrowser, title: FL("NAS 与媒体库…"), action: .nasBrowser))
        entries.append(.separator)
        add(Row(kind: .showWindow, title: FL("显示 Flayer 窗口"), action: .showWindow))
        add(Row(kind: .settings, title: FL("设置…"), action: .settings))
        entries.append(.separator)
        add(Row(kind: .quit, title: FL("退出 Flayer"), action: .quit))
        return FlayerStatusMenuModel(entries: entries)
    }

    // MARK: Texts

    static func nowPlayingTitle(_ media: Media, recordsHistory: Bool, measure: (String) -> CGFloat) -> String {
        // The user asked that what they watch leaves no visible trace: the title is not shown, position and length still are.
        guard recordsHistory else { return FL("正在播放（标题已隐藏）") }
        let safeTitle = FlayerDisplayText.displayName(media.title)
        let title = media.isLive ? FL("直播 · \(safeTitle)") : safeTitle
        return truncated(title, maxWidth: titleWidth, measure: measure)
    }

    static func detail(_ media: Media) -> String? {
        if media.isLive { return FL("已播放 \(clock(media.position))") }
        guard let duration = media.duration, duration.isFinite, duration > 0 else { return clock(media.position) }
        return "\(clock(media.position)) / \(clock(duration))"
    }

    /// h:mm:ss with a one-digit hour (0:42:18), the shape the design shows.
    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "--:--" }
        let total = Int(seconds.rounded(.down))
        return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    // MARK: Truncation

    nonisolated static func menuFontWidth(_ text: String) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: NSFont.menuFont(ofSize: 0)]).width
    }

    /// Cuts the middle of a title that is wider than `maxWidth`: the end stays (the extension and a few characters before it, ten
    /// characters when there is no extension) and as much of the start as fits, joined by an ellipsis. Menus ignore the line-break
    /// mode, so the text itself is shortened.
    static func truncated(_ title: String, maxWidth: CGFloat, measure: (String) -> CGFloat) -> String {
        let text = FlayerDisplayText.displayName(title)
        guard measure(text) > maxWidth else { return text }
        let characters = Array(text)
        let ext = (text as NSString).pathExtension
        let tailLength = min(characters.count, ext.isEmpty || ext.count > 5 ? 10 : ext.count + 1 + 6)
        let tail = String(characters.suffix(tailLength))
        let headSource = characters.dropLast(tailLength)
        // The longest start that fits: a binary search, the measure grows with the length.
        var low = 0, high = headSource.count
        while low < high {
            let mid = (low + high + 1) / 2
            if measure(String(headSource.prefix(mid)) + "…" + tail) <= maxWidth { low = mid } else { high = mid - 1 }
        }
        let head = String(headSource.prefix(low)).trimmingCharacters(in: .whitespaces)
        return head + "…" + tail
    }
}
