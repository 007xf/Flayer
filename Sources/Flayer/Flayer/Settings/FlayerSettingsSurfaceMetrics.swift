import SwiftUI

// Metrics of the settings window, the utility panels, the accounts pane and its notice, the sign-in window and About. They
// live in one file so that the surfaces of this group share their numbers; views use these names and carry no loose number.

extension FlayerRadius {
    /// The box behind a subtitle in the style preview: the preview plate's radius less the plate's padding.
    static let previewCue: CGFloat = control - FlayerSpace.xs
}

extension FlayerMetrics {
    // MARK: Settings window

    static let settingsSidebarMinWidth: CGFloat = 200
    static let settingsSidebarIdealWidth: CGFloat = 220
    static let settingsSidebarMaxWidth: CGFloat = 300
    /// The search field's side margins in the sidebar and the space between the rows.
    static let settingsSidebarInset: CGFloat = 12
    static let settingsSidebarRowGap: CGFloat = 2
    /// The soft top edge of the scrolled sidebar list.
    static let settingsSidebarFadeHeight: CGFloat = 14
    /// A pane's title: space above it, and below it before the grouped form.
    static let settingsPaneTitleTop: CGFloat = 20
    static let settingsPaneTitleBottom: CGFloat = 2
    /// The plate behind a pane's title keeps the form's own side margin (the grouped form insets its rows by 20).
    static let settingsPaneInset: CGFloat = 26
    /// The fixed form above the command list: rows of about 37.5 pt for the key switches and their notes, the mouse and
    /// trackpad section and the section headers (the hold-arrow switch and its note added two rows to the old 300 pt).
    static let settingsKeyListHeight: CGFloat = 375
    /// The command list's side padding: the grouped form insets its cards by 20, the inset list draws its row stripes 10 inside
    /// its own edge (E6).
    static let settingsKeyListSideInset: CGFloat = 10
    /// The side margin of the grouped form's cards; the command toolbar keeps it, so that its field and button end on the card edges.
    static let settingsCardInset: CGFloat = 20
    /// A row's text starts on the content edge of the cards (their text sits 10 inside the card, the row's 6 inside its stripe).
    static let settingsKeyRowLeading: CGFloat = 4
    static let settingsKeyChordMinWidth: CGFloat = 110
    /// The label column of the shader chain summary rows.
    static let settingsShaderLabelColumn: CGFloat = 44
    static let settingsSliderMaxWidth: CGFloat = 320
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
