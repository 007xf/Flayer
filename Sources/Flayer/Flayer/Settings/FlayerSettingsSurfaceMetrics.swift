import SwiftUI

// Metrics of the settings, the utility panels, the accounts pane and its notice, the sign-in window and About. They
// live in one file so that the surfaces of this group share their numbers; views use these names and carry no loose number.

extension FlayerRadius {
    /// The box behind a subtitle in the style preview: the preview plate's radius less the plate's padding.
    static let previewCue: CGFloat = control - FlayerSpace.xs
}

extension FlayerPalette {
    /// Links of the About window: the system link colour, which keeps its contrast where the accent does not.
    static let linkTint = Color(nsColor: .linkColor)
}

extension FlayerMetrics {
    // MARK: Settings

    /// The column of the categories: at least this wide, at most `settingsColumnMaxWidth`; a longer name takes a second line.
    static let settingsColumnWidth: CGFloat = 176
    static let settingsColumnMaxWidth: CGFloat = 250
    static let settingsColumnGap: CGFloat = 44
    static let settingsCategoryRow: CGFloat = 36
    /// The categories stand a little lower than the page's title, whose capitals are taller.
    static let settingsColumnTop: CGFloat = RoomMetrics.pageTop + 6
    /// The pop-up of the categories in a narrow window, under the top row; the rows scroll away below it.
    static let settingsPopupTop: CGFloat = 76
    static let settingsPopupBottom: CGFloat = 108
    static let settingsPopupGap: CGFloat = 10
    /// The title of a tool window: space above it, and below it before the grouped form.
    static let settingsPaneTitleTop: CGFloat = 20
    static let settingsPaneTitleBottom: CGFloat = 2
    /// Lines the title of a tool window up with the text inside its cards, past the card margin and its content padding.
    static let settingsPaneInset: CGFloat = settingsCardInset + FlayerSpace.control
    /// The smart playlist title follows the text of the list below, rather than a grouped form.
    static let smartPlaylistTitleInset: CGFloat = FlayerSpace.sm + FlayerSpace.control
    /// The side margin of the cards of a grouped form (the tool windows).
    static let settingsCardInset: CGFloat = 20
    static let settingsKeyChordMinWidth: CGFloat = 110
    /// The label column of the shader chain summary rows.
    static let settingsShaderLabelColumn: CGFloat = 44
    static let settingsSliderMaxWidth: CGFloat = 320
    /// The least room a custom label of an action row (the update status) keeps beside the buttons before the row stacks.
    static let settingsActionLabelMinWidth: CGFloat = 140
    /// The least width the path of a folder row (保存位置, 下载文件夹) keeps beside its buttons before the row takes a second line.
    static let settingsFolderPathMinWidth: CGFloat = 96
    /// Progress bar width under the 已使用 label in Settings › 网络 › 网络视频缓存 (spec 5.1).
    static let remoteCacheBarMaxWidth: CGFloat = 220

    // MARK: Subtitle style preview

    static let subtitlePreviewHeight: CGFloat = 110
    static let subtitlePreviewCuePaddingH: CGFloat = 8
    static let subtitlePreviewCuePaddingV: CGFloat = 2

    // MARK: Utility panels

    /// A labelled field inside a grouped form: the label column and the width of a short field (an episode number).
    static let utilityLabelColumn: CGFloat = 84
    static let utilityShortFieldWidth: CGFloat = 120
    /// The window size of each utility panel, one in every state (the content scrolls when it is taller).
    static let utilityOnlineSubtitlesSize = CGSize(width: 620, height: 520)
    static let utilityTranscriptionSize = CGSize(width: 560, height: 520)
    static let utilityDandanplaySize = CGSize(width: 580, height: 600)
    /// The smallest each panel can be resized to: what it was before the panels were redesigned (0.8 x 0.7 of 620x520, 560x460,
    /// 580x560), independent of the larger default size above.
    static let utilityOnlineSubtitlesMinimum = CGSize(width: 496, height: 364)
    /// The transcription panel is 480 wide at least (it was 448): the engine pop-up stacks full width there and a pop-up title is never wrapped, so
    /// the longest engine name of the ten languages (Japanese, 390 points) has to fit it. Its minimum height is 460 pt so the title, the scrolling form
    /// and the pinned run bar (action row plus capped status block) always fit together without the bar covering the form.
    static let utilityTranscriptionMinimum = CGSize(width: 480, height: 460)
    /// Horizontal inset of the transcription panel's pinned bottom bar: matches the content edge of a grouped-form row (card inset + row inset),
    /// so step markers align with the 文件 / 引擎 labels above and trailing buttons align with row trailing edges.
    static let transcriptionRunBarInset: CGFloat = 30
    static let utilityDandanplayMinimum = CGSize(width: 464, height: 392)

    // MARK: Accounts pane, notice and sign-in window

    static let accountsNoticeWidth: CGFloat = 520
    /// The sheet is as tall as its content, between these two.
    static let accountsNoticeMinHeight: CGFloat = 360
    static let accountsNoticeMaxHeight: CGFloat = 900
    /// Left free of the screen's visible height (title bar, dock, a gap) when the sheet grows to its content.
    static let accountsNoticeScreenMargin: CGFloat = 60
    static let accountsPickerMaxWidth: CGFloat = 260
    /// One minimum width for the button of every account row (登录 / 退出登录), so that both edges line up from row to row: the
    /// wider of the two titles in the compact capsule's font at the text scale, plus the capsule's padding.
    static func accountRowButtonMinWidth(textScale: CGFloat) -> CGFloat {
        let font = FlayerFit.nsFont(.cardCaption, scale: textScale, emphasized: true)
        let widest = [FL("登录"), FL("退出登录")].map { FlayerFit.textWidth($0, font: font) }.max() ?? 0
        return widest + 2 * FlayerMetrics.chipPadding
    }
    /// The column of the symbols in the browser sign-in notice: wider than the widest symbol, so all five texts start at one x.
    static func noticeGlyphWidth(textScale: CGFloat) -> CGFloat { 20 * textScale }
    static let loginStripHeight: CGFloat = 44
    /// The load progress bar on the bottom edge of the sign-in window's address strip.
    static let loginProgressHeight: CGFloat = 2
    static let loginPanelMaxWidth: CGFloat = 400

    // MARK: About

    /// Wide enough for the longest sentence (the licence line) on one line.
    static let aboutWidth: CGFloat = 440
    static let aboutMark: CGFloat = firstLaunchMark
    /// The wordmark is set at the height of this type size (the large optical cut).
    static let aboutWordmarkType: CGFloat = 40
    static let aboutTop: CGFloat = 36
    static let aboutBottom: CGFloat = 28
    static let aboutTextMaxWidth: CGFloat = aboutWidth - 2 * FlayerSpace.xl
}
