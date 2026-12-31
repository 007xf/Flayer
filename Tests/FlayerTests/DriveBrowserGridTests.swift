import AppKit
import Foundation
import Testing
@testable import Flayer

// Stage U2 of the drive browser: grid and list rules (spec 2.3, 2.4, 2.5, 3.2, 3.5, 4). No real waiting: the 250 ms rule runs on an injected sleeper.

private let base = "https://drive.example/dav/Shows/Deep%20Sea/S01/"

private func entry(_ name: String, _ kind: NetworkShareEntry.Kind = .media, size: Int64? = 1_000_000_000, modified: Date? = nil) -> NetworkShareEntry {
    NetworkShareEntry(url: URL(string: base + name.replacingOccurrences(of: " ", with: "%20"))!, name: name, kind: kind, size: size, modified: modified)
}

@MainActor private final class Sleeper {
    private var waiting: [CheckedContinuation<Void, Error>] = []
    private(set) var requested: [Duration] = []
    func sleep(_ duration: Duration) async throws {
        requested.append(duration)
        try await withCheckedThrowingContinuation { waiting.append($0) }
    }
    func release() { let next = waiting; waiting = []; for item in next { item.resume() } }
}

@MainActor private func yieldUntil(_ condition: () -> Bool) async throws {
    if await wait(until: condition) { return }
    throw MPVBackendError.timedOut
}

private func identity(_ name: String) -> DriveFileIdentity {
    DriveFileIdentity(source: .remote(driveID: "d"), libraryPath: base + name, size: 1, modified: nil)
}

private func request(_ name: String) -> DrivePictureRequest {
    DrivePictureRequest(identity: identity(name), source: MediaSource(url: URL(string: base + name)!))
}

// MARK: - Texts

@Suite struct DriveItemTextTests {
    @Test func aRecognisedEpisodeReadsAsItsNumberAndTitleAnythingElseAsItsFileNameWithoutExtension() {
        #expect(DriveItemText.title(name: "Deep Sea S01E03.mp4", episode: 3, episodeTitle: nil) == FL("第 \(3) 集"))
        #expect(DriveItemText.title(name: "Deep Sea S01E03.mp4", episode: 3, episodeTitle: "Pressure") == FL("第 \(3) 集") + " · Pressure")
        #expect(DriveItemText.title(name: "Deep Sea S01E03.mp4", episode: 3, episodeTitle: "  ") == FL("第 \(3) 集"))
        #expect(DriveItemText.title(name: "【S01】【01】【晨间集合】【HEVC 3840×2160P FLAC】.mkv", episode: 1, episodeTitle: nil, fallbackEpisodeTitle: "晨间集合")
                == FL("第 \(1) 集") + " · 晨间集合")
        #expect(DriveItemText.title(name: "【S01】【01】【晨间集合】【HEVC 3840×2160P FLAC】.mkv", episode: 1, episodeTitle: "Morning Assembly", fallbackEpisodeTitle: "晨间集合")
                == FL("第 \(1) 集") + " · Morning Assembly", "online episode title wins over parsed file name title")
        #expect(DriveItemText.title(name: "Lecture 12.final.mp4", episode: nil, episodeTitle: "x") == "Lecture 12.final")
        #expect(DriveItemText.baseName(".mp4") == ".mp4")
    }

    @Test func theCaptionJoinsTheSizeWithTheStateOfTheFile() {
        let size = FlayerFileFacts.size(1_900_000_000)
        #expect(DriveItemText.caption(size: 1_900_000_000, state: nil) == size)
        #expect(DriveItemText.caption(size: 1_900_000_000, state: DriveWatchState(duration: 1_440)) == size + " · " + (TitleDetailFormat.duration(seconds: 1_440) ?? ""))
        #expect(DriveItemText.caption(size: 1_900_000_000, state: DriveWatchState(watched: true, duration: 1_440)) == size + " · " + FL("已看完"))
        let progress = DriveWatchState(position: 860, duration: 1_440)
        #expect(DriveItemText.caption(size: 1_900_000_000, state: progress) == size + " · " + (HomeRules.remainingText(seconds: 580) ?? ""))
        #expect(DriveItemText.caption(size: nil, state: nil) == nil)
    }

    @Test func theListFactsLeaveOutWhatIsUnknown() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let full = DriveItemText.facts(size: 1_900_000_000, duration: 1_440, modified: date) ?? ""
        #expect(full.contains(FlayerFileFacts.size(1_900_000_000)) && full.contains(DriveItemText.modifiedText(date)) && full.components(separatedBy: " · ").count == 3)
        #expect(DriveItemText.facts(size: nil, duration: nil, modified: nil) == nil)
        #expect(DriveItemText.facts(size: 5, duration: nil, modified: nil) == FlayerFileFacts.size(5))
    }

    @Test func theThreeStatusesFollowTheWatchState() {
        #expect(DriveItemData.make(entry: entry("a.mp4"), episode: nil, episodeTitle: nil, watch: nil, folder: nil).showsUnwatchedDot)
        let progress = DriveItemData.make(entry: entry("a.mp4"), episode: nil, episodeTitle: nil, watch: DriveWatchState(position: 860, duration: 1_440), folder: nil)
        #expect(!progress.showsUnwatchedDot && progress.isResumable && (progress.progress ?? 0) > 0.59 && (progress.progress ?? 0) < 0.6)
        let watched = DriveItemData.make(entry: entry("a.mp4"), episode: nil, episodeTitle: nil, watch: DriveWatchState(watched: true), folder: nil)
        #expect(watched.isFinished && !watched.showsUnwatchedDot && watched.status == .watched)
        // A folder gets the check only when all its videos are watched, and a caption only once it was opened.
        let folder = entry("Extras", .folder, size: nil)
        #expect(DriveItemData.make(entry: folder, episode: nil, episodeTitle: nil, watch: nil, folder: nil).caption == nil)
        let known = DriveItemData.make(entry: folder, episode: nil, episodeTitle: nil, watch: nil, folder: DriveFolderFacts(videoCount: 4, allWatched: true))
        #expect(known.caption == FL("\(4) 个视频") && known.isFinished && !known.showsUnwatchedDot)
        let single = DriveItemData.make(entry: folder, episode: nil, episodeTitle: nil, watch: nil, folder: DriveFolderFacts(videoCount: 1, allWatched: false))
        #expect(single.caption == FL("1 个视频"))
        FlayerL10n.$override.withValue(.en) {
            #expect(DriveItemText.folderCaption(videoCount: 1) == "1 video")
            #expect(DriveItemText.folderCaption(videoCount: 4) == "4 videos")
        }
        #expect(DriveListRowBody.showsInlineMarkButton(isHovering: false, isFocused: true))
        #expect(DriveListRowBody.showsInlineMarkButton(isHovering: true, isFocused: false))
        #expect(!DriveListRowBody.showsInlineMarkButton(isHovering: false, isFocused: false))
    }

    @Test func theSpokenValueSaysUnwatchedForANewVideo() {
        #expect(DriveItemText.spokenValue(caption: "1 GB", state: nil).hasSuffix(FL("未看")))
        #expect(!DriveItemText.spokenValue(caption: "1 GB", state: DriveWatchState(watched: true)).contains(FL("未看")))
        // look:F5: spokenValue joins caption and state with each language's own separator, never a hard-coded ASCII ", ".
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(DriveItemText.spokenValue(caption: "1 GB", state: nil) == "1 GB，未看")
            #expect(DriveItemText.spokenValue(caption: "1 GB", state: DriveWatchState(watched: true)) == "1 GB，已看完")
            #expect(DriveItemText.spokenValue(caption: nil, state: nil) == "未看")
        }
        FlayerL10n.$override.withValue(.en) {
            #expect(DriveItemText.spokenValue(caption: "1 GB", state: nil) == "1 GB, Unwatched")
            #expect(DriveItemText.spokenValue(caption: "1 GB", state: DriveWatchState(watched: true)) == "1 GB, Watched")
        }
        FlayerL10n.$override.withValue(.ja) {
            #expect(DriveItemText.spokenValue(caption: "1 GB", state: nil) == "1 GB、" + FL("未看"))
        }
    }

    @Test func failureChipMapsOnlyReadFailuresAndVoiceOverAnnouncesChipTitle() {
        #expect(DrivePictureChip(state: .noData) == .noData)
        #expect(DrivePictureChip(state: .generated(.failed(.noData))) == .noData)
        #expect(DrivePictureChip(state: .generated(.failed(.timedOut))) == .timedOut)
        #expect(DrivePictureChip(state: .generated(.failed(.budgetExhausted))) == .budgetExhausted)
        #expect(DrivePictureChip(state: .generated(.failed(.unavailable))) == .other)
        // Non-failure generated tiles and healthy tiles show no failure chip.
        #expect(DrivePictureChip(state: .generated(.frameReadingOff)) == nil)
        #expect(DrivePictureChip(state: .generated(.failed(.notVideo))) == nil)
        #expect(DrivePictureChip(state: .generated(.failed(.metered))) == nil)
        #expect(DrivePictureChip(state: .generated(.metered)) == nil)
        #expect(DrivePictureChip(state: .generated(.waitedTooLong)) == nil)
        #expect(DrivePictureChip(state: .generated(.notRead)) == nil)
        #expect(DrivePictureChip(state: .loading) == nil)
        #expect(DrivePictureChip(state: nil) == nil)

        // VoiceOver label uses the locale's own separator, skips .noData (spoken via warning caption), and leaves healthy videos untouched.
        FlayerL10n.$override.withValue(.en) {
            #expect(DriveItemText.spokenTitle(title: "Episode 4 · Pressure", kind: .video, chip: .timedOut) == "Episode 4 · Pressure, Timed out")
            #expect(DriveItemText.spokenTitle(title: "Episode 10 · Instruments Down", kind: .video, chip: .budgetExhausted) == "Episode 10 · Instruments Down, Limit reached")
            #expect(DriveItemText.spokenTitle(title: "Episode 11 · Open Water", kind: .video, chip: .other) == "Episode 11 · Open Water, Read failed")
            #expect(DriveItemText.spokenTitle(title: "Episode 9 · Low Tide", kind: .video, chip: .noData) == nil, "no-data is spoken via caption, not repeated")
            #expect(DriveItemText.spokenTitle(title: "Episode 1 · Arrival", kind: .video, chip: nil) == nil)
            #expect(DriveItemText.spokenTitle(title: "Extras", kind: .folder, chip: nil) == "Extras, folder")
            #expect(DriveItemText.listSpokenLabel(title: "Episode 4", displayFileName: "ep4.mkv", kind: .video, chip: .timedOut) == "Episode 4, ep4.mkv, Timed out")
            #expect(DriveItemText.listSpokenLabel(title: "Episode 9", displayFileName: "ep9.mkv", kind: .video, chip: .noData) == "Episode 9, ep9.mkv")
            #expect(DriveItemText.listSpokenLabel(title: "Episode 1", displayFileName: "ep1.mkv", kind: .video, chip: nil) == "Episode 1, ep1.mkv")
        }
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(DriveItemText.spokenTitle(title: "第 4 集 · Pressure", kind: .video, chip: .timedOut) == "第 4 集 · Pressure，超时")
            #expect(DriveItemText.spokenTitle(title: "第 11 集 · Open Water", kind: .video, chip: .other) == "第 11 集 · Open Water，读取失败")
            #expect(DriveItemText.spokenTitle(title: "第 9 集 · Low Tide", kind: .video, chip: .noData) == nil)
            #expect(DriveItemText.listSpokenLabel(title: "第 4 集", displayFileName: "ep4.mkv", kind: .video, chip: .other) == "第 4 集，ep4.mkv，读取失败")
        }
    }
}

// MARK: - Clicks and selection

@Suite struct DriveClickAndSelectionTests {
    private func action(_ kind: DriveItemKind, command: Bool = false, shift: Bool = false, count: Int = 1, detail: Bool = true, open: Bool = false) -> DriveClickAction {
        DriveClickRule.action(kind: kind, command: command, shift: shift, clickCount: count, hasDetailPage: detail, mediaIsOpen: open)
    }

    @Test func theClickRuleOfTheSpec() {
        #expect(action(.folder, command: true) == .openFolder)
        #expect(action(.video) == .openDetail && action(.video, detail: false) == .play)
        #expect(action(.video, count: 2) == .play && action(.audio, count: 2) == .play)
        #expect(action(.video, command: true) == .toggleSelection && action(.video, shift: true) == .extendSelection)
        #expect(action(.subtitle) == .nothing && action(.subtitle, open: true) == .loadSubtitle)
    }

    @Test func shiftClickSelectsTheRangeInTheOrderShownAcrossAFilteredList() {
        let ids = (1...6).map { URL(string: "https://drive.example/\($0)")! }
        let shown = [ids[0], ids[2], ids[3], ids[5]]   // a filter hid 2 and 5
        var selection = DriveSelection()
        selection.toggle(ids[2])
        selection.extend(to: ids[5], in: shown)
        #expect(selection.ids == [ids[2], ids[3], ids[5]])
        selection.extend(to: ids[0], in: shown)
        #expect(selection.ids == [ids[0], ids[2]], "the anchor stays at the first item clicked")
        #expect(selection.ordered(in: shown) == [ids[0], ids[2]])
        var fresh = DriveSelection()
        fresh.extend(to: ids[3], in: shown)
        #expect(fresh.ids == [ids[3]], "no anchor: the item alone")
        selection.toggle(ids[0])
        #expect(selection.ids == [ids[2]])
        selection.prune(keeping: [ids[3]])
        #expect(selection.isEmpty)
    }

    @Test func selectAllTakesEveryShownVideoAndClearEmpties() {
        let ids = (1...3).map { URL(string: "https://drive.example/\($0)")! }
        var selection = DriveSelection()
        selection.selectAll(ids)
        #expect(selection.count == 3)
        selection.clear()
        #expect(selection.isEmpty && selection.anchor == nil)
    }
}

// MARK: - Grid geometry and the generated picture

@Suite struct DriveGridGeometryTests {
    @Test func theColumnCountAt640And1180And1920() {
        // The page's content width: window - 2 x margin (16 below 760 pt, 32 above), less the sidebar (216) from 760 pt up.
        #expect(DriveGridMetrics.columnCount(contentWidth: 640 - 32) == 3)
        #expect(DriveGridMetrics.columnCount(contentWidth: 1180 - 216 - 64) == 4)
        #expect(DriveGridMetrics.columnCount(contentWidth: 1920 - 216 - 64) == 7)
        #expect(DriveGridMetrics.columnCount(contentWidth: 100) == 1)
        #expect(DriveGridMetrics.columnCount(contentWidth: 1180 - 216 - 64, textScale: 1.6) < 4)
        // Tile title width and conditional per-row two-line reserve (look:F1, t25-fix2:S2).
        let titleWidth1180 = DriveGridMetrics.tileTitleWidth(viewportWidth: 1180 - 216, margin: 32)
        #expect(titleWidth1180 > 200 && titleWidth1180 < 220)
        #expect(!DriveGridMetrics.needsTwoTitleLines(titles: ["第 1 集 · Arrival", "第 10 集 · Instruments Down", "第 4 集 · Pressure"], titleWidth: titleWidth1180))
        #expect(DriveGridMetrics.needsTwoTitleLines(titles: ["Episode 1 · Arrival", "Episode 10 · Instruments Down"], titleWidth: titleWidth1180))
        #expect(DriveGridMetrics.needsTwoTitleLines(titles: ["第 7 集 · 雨夜值班与远海航标检修记录", "第 1 集 · 晨间集合"], titleWidth: titleWidth1180))
        #expect(!DriveGridMetrics.needsTwoTitleLines(titles: ["Episode 1", "Episode 2", "2006"], titleWidth: titleWidth1180))
        #expect(!DriveGridMetrics.needsTwoTitleLines(titles: ["Episode 10 · Instruments Down"], titleWidth: 400))

        // look:F1: 4 columns with a wrapping title ONLY at index 9 -> rows 0 and 1 stay compact, only row 2 reserves two lines.
        let twelveEpisodes = [
            "Episode 1 · Arrival", "Episode 2 · Low Light", "Episode 3 · Watch", "Episode 4 · Pressure",
            "Episode 5 · Signal", "Episode 6 · Drift", "Episode 7 · Current", "Episode 8 · Surface",
            "Episode 9 · Low Tide", "Episode 10 · Instruments Down", "Episode 11 · Open Water", "Episode 12 · Return",
        ]
        #expect(DriveGridMetrics.rowReservesSecondTitleLine(titles: twelveEpisodes, columns: 4, titleWidth: titleWidth1180)
                == [false, false, true])

        // t25-fix2:S2: when scroll content is narrower than the viewport (e.g. always-visible 15 pt scroll bar),
        // effectiveGridWidth uses the measured grid width, giving a narrower column width and triggering row reserve
        // for a title that would have fit the assumed viewport width (and dropping column count across a boundary).
        let viewportWidth: CGFloat = 1180 - 216
        let margin: CGFloat = 32
        let assumedGridWidth = DriveGridMetrics.effectiveGridWidth(measuredGridWidth: 0, viewportWidth: viewportWidth, margin: margin)
        let narrowerMeasuredGridWidth = assumedGridWidth - 15
        #expect(DriveGridMetrics.effectiveGridWidth(measuredGridWidth: narrowerMeasuredGridWidth, viewportWidth: viewportWidth, margin: margin) == narrowerMeasuredGridWidth)
        let assumedTitleWidth = DriveGridMetrics.tileTitleWidth(gridWidth: assumedGridWidth)
        let realTitleWidth = DriveGridMetrics.tileTitleWidth(gridWidth: narrowerMeasuredGridWidth)
        #expect(realTitleWidth < assumedTitleWidth)
        // At a column boundary (4*192 + 3*16 = 816), subtracting a 15 pt scrollbar drops 4 columns to 3.
        #expect(DriveGridMetrics.columnCount(contentWidth: 820) == 4)
        #expect(DriveGridMetrics.columnCount(contentWidth: 820 - 15) == 3)
        // Pick a title whose rendered width sits strictly between realTitleWidth and assumedTitleWidth (step with narrow "i").
        var candidate = "Episode 1 · "
        let font = FlayerFit.nsFont(.cardTitle, scale: 1)
        while FlayerFit.textWidth(candidate, font: font) <= realTitleWidth {
            candidate.append("i")
        }
        #expect(FlayerFit.textWidth(candidate, font: font) > realTitleWidth)
        #expect(FlayerFit.textWidth(candidate, font: font) <= assumedTitleWidth)
        #expect(DriveGridMetrics.rowReservesSecondTitleLine(titles: [candidate], columns: 4, titleWidth: assumedTitleWidth) == [false])
        #expect(DriveGridMetrics.rowReservesSecondTitleLine(titles: [candidate], columns: 4, titleWidth: realTitleWidth) == [true])
    }

    @Test func whiteTextKeepsFourPointFiveToOneOnEveryPaletteInBothContrastModes() {
        var seeds = (0..<600).map { "series-\($0)" } + ["Deep Sea", "S01", "样例剧集", "Lecture", ""]
        seeds.append(contentsOf: (0..<200).map { String(UnicodeScalar(UInt8(65 + $0 % 26))) + "\($0)" })
        var worst = Double.infinity
        for seed in seeds {
            for increased in [false, true] {
                let ground = DriveGeneratedGround.colors(seed: seed, increasedContrast: increased)
                // The label sits between the colours; the lighter of the two is the worst case.
                let lighter = DriveGeneratedGround.luminance(ground.top) > DriveGeneratedGround.luminance(ground.bottom) ? ground.top : ground.bottom
                worst = min(worst, DriveGeneratedGround.whiteContrast(over: lighter))
            }
        }
        #expect(worst >= 4.5, "worst contrast \(worst)")
        // Increase Contrast darkens.
        let normal = DriveGeneratedGround.colors(seed: "Deep Sea", increasedContrast: false), darker = DriveGeneratedGround.colors(seed: "Deep Sea", increasedContrast: true)
        #expect(DriveGeneratedGround.luminance(darker.top) < DriveGeneratedGround.luminance(normal.top))
    }

    @Test func theGeneratedLabelIsTheEpisodeTrailingNumberOrTheFirstLetterOrDigit() {
        #expect(DriveGeneratedLabel.text(title: "x", episode: 3) == FL("第 \(3) 集"))
        #expect(DriveGeneratedLabel.text(title: "  lecture 12", episode: nil) == "12")
        #expect(DriveGeneratedLabel.text(title: "Archive Clip 1201", episode: nil) == "1201")
        #expect(DriveGeneratedLabel.text(title: "  lecture", episode: nil) == "L")
        #expect(DriveGeneratedLabel.text(title: "Platform Seven (2020)", episode: nil) == "P")
        #expect(DriveGeneratedLabel.text(title: "", episode: nil) == nil)
        // Leading brackets, punctuation, symbols and emoji never become the generated label.
        #expect(DriveGeneratedLabel.text(title: "【", episode: nil) == nil)
        #expect(DriveGeneratedLabel.text(title: "[", episode: nil) == nil)
        #expect(DriveGeneratedLabel.text(title: "(", episode: nil) == nil)
        #expect(DriveGeneratedLabel.text(title: "「", episode: nil) == nil)
        #expect(DriveGeneratedLabel.text(title: "-", episode: nil) == nil)
        #expect(DriveGeneratedLabel.text(title: "_", episode: nil) == nil)
        #expect(DriveGeneratedLabel.text(title: "🎬🍿✨", episode: nil) == nil)
        #expect(DriveGeneratedLabel.text(title: "1️⃣🎬", episode: nil) == nil)
        #expect(DriveGeneratedLabel.text(title: "【字幕组】暗夜值班", episode: nil) == "暗")
        #expect(DriveGeneratedLabel.text(title: "[Group] Silent Harbor", episode: nil) == "S")
        #expect(DriveGeneratedLabel.text(title: "(2020) Platform Seven", episode: nil) == "P")
        #expect(DriveGeneratedLabel.text(title: "「章节」内容", episode: nil) == "内")
        #expect(DriveGeneratedLabel.text(title: "---_alpha", episode: nil) == "A")
        #expect(DriveGeneratedLabel.text(title: "【晨间集合】", episode: nil) == "晨")
        #expect(DriveGeneratedLabel.text(title: "【标题】【1080P】", episode: nil) == "标")
        #expect(DriveGeneratedLabel.text(title: "【S01】【标题】【1080P】", episode: nil) == "标")
        #expect(DriveGeneratedLabel.text(title: "【01】", episode: nil) == "01")
        #expect(DriveGeneratedLabel.text(title: "【01】.mkv", episode: nil) == "01")
        #expect(DriveGeneratedLabel.text(title: "【字幕组】01", episode: nil) == "01")
        #expect(DriveGeneratedLabel.text(title: "【S01】", episode: nil) == nil)
        #expect(DriveGeneratedLabel.text(title: "【1080P】", episode: nil) == nil)
        #expect(DriveGeneratedLabel.text(title: "【1080P】.mkv", episode: nil) == nil)
        #expect(DriveGeneratedLabel.text(title: "【HEVC】【FLAC】", episode: nil) == nil)
        #expect(DriveGeneratedLabel.text(title: "【A1B2C3D4】", episode: nil) == nil)
        #expect(DriveGeneratedLabel.text(title: "【12345】", episode: nil) == nil)
        // Unbalanced, mixed, nested brackets and bracketed ranges never cut a number to one digit or emit a tag (code:S4).
        #expect(DriveGeneratedLabel.text(title: "【01]", episode: nil) == "01")
        #expect(DriveGeneratedLabel.text(title: "[01", episode: nil) == "01")
        #expect(DriveGeneratedLabel.text(title: "[[01]]", episode: nil) == "01")
        #expect(DriveGeneratedLabel.text(title: "【01-02】", episode: nil) == "01")
        #expect(DriveGeneratedLabel.text(title: "(1080p", episode: nil) == nil)
        #expect(DriveGeneratedLabel.text(title: "[HEVC", episode: nil) == nil)
        // t25-fix2:N1: an unclosed leading bracket whose first word is a technical tag gives no label.
        #expect(DriveGeneratedLabel.text(title: "(1080p Movie", episode: nil) == nil)
        #expect(DriveGeneratedLabel.text(title: "[HEVC Show", episode: nil) == nil)
        // t25-fix2:N2: full-width digit runs obey the same 1-4 digit rule as ASCII digits (never cut to first digit).
        #expect(DriveGeneratedLabel.text(title: "１２３４５", episode: nil) == nil)
        #expect(DriveGeneratedLabel.text(title: "１２３４５ 电影", episode: nil) == nil)
        // CJK numeral ideographs are letters of a title, not a digit run: the label is the first character.
        #expect(DriveGeneratedLabel.text(title: "一二三体", episode: nil) == "一")
        #expect(DriveGeneratedLabel.text(title: "十二怒汉 样例", episode: nil) == "十")
        #expect(DriveGeneratedLabel.text(title: "１２ 样例", episode: nil) == "１２")
        #expect(DriveGeneratedLabel.text(title: "０１", episode: nil) == "０１")
        #expect(DriveGeneratedLabel.text(title: "０１.mkv", episode: nil) == "０１")
        #expect(DriveGeneratedLabel.text(title: "２００６", episode: nil) == "２００６")
        #expect(DriveGeneratedLabel.text(title: "3Body", episode: nil) == "3")
        #expect(DriveGeneratedLabel.text(title: "2001 Space Odyssey", episode: nil) == "2001")
        // 1 to 4 ASCII digits show the whole number as written; 5+ digits are never cut to a single digit.
        #expect(DriveGeneratedLabel.text(title: "01", episode: nil) == "01")
        #expect(DriveGeneratedLabel.text(title: "01.mkv", episode: nil) == "01")
        #expect(DriveGeneratedLabel.text(title: "1", episode: nil) == "1")
        #expect(DriveGeneratedLabel.text(title: "004", episode: nil) == "004")
        #expect(DriveGeneratedLabel.text(title: "2006", episode: nil) == "2006")
        #expect(DriveGeneratedLabel.text(title: "12345", episode: nil) == nil)
        #expect(DriveGeneratedLabel.text(title: "01", episode: 1) == FL("第 \(1) 集"))
        #expect(DriveGeneratedLabel.seed(seriesTitle: "Deep Sea", folderName: "S01") == "Deep Sea")
        #expect(DriveGeneratedLabel.seed(seriesTitle: nil, folderName: "S01") == "S01")
    }
}

// MARK: - The picture of a tile: the 250 ms rule and cancellation

@MainActor @Suite struct DriveTilePictureTests {
    private func make(_ name: String = "a.mp4", service: FakeDrivePictureService, sleeper: Sleeper, fixed: (state: DrivePictureState, image: NSImage?)? = nil) -> DriveTilePicture {
        DriveTilePicture(request: request(name), service: service, sleep: { try await sleeper.sleep($0) }, decode: { _ in NSImage(size: NSSize(width: 1, height: 1)) }, fixed: fixed)
    }

    @Test func noRequestIsMadeBeforeTheTileHasStayedVisibleFor250Ms() async throws {
        let service = FakeDrivePictureService(), sleeper = Sleeper()
        service.script(.loading, for: identity("a.mp4"))
        let tile = make(service: service, sleeper: sleeper)
        tile.appear()
        try await yieldUntil { !sleeper.requested.isEmpty }
        #expect(sleeper.requested == [.milliseconds(250)] && service.requests.isEmpty && tile.state == .loading)
        tile.disappear()
        sleeper.release()
        for _ in 0..<50 { await Task.yield() }
        #expect(service.requests.isEmpty, "a tile that left within 250 ms made no request")
    }

    @Test func aVisibleTileRequestsTakesTheFinalStateAndDecodesThePicture() async throws {
        let service = FakeDrivePictureService(), sleeper = Sleeper()
        let tile = make(service: service, sleeper: sleeper)
        tile.appear()
        try await yieldUntil { !sleeper.requested.isEmpty }
        sleeper.release()
        try await yieldUntil { tile.state.isFinal && tile.image != nil }
        guard case .picture(let picture) = tile.state else { Issue.record("not a picture: \(tile.state)"); return }
        #expect(picture.kind == .driveFrame && service.requests.count == 1)
    }

    @Test func aTileThatLeavesWhileItsReadIsQueuedIsDroppedFromTheQueue() async throws {
        let service = FakeDrivePictureService(), sleeper = Sleeper()
        service.script(.loading, for: identity("a.mp4"))
        let tile = make(service: service, sleeper: sleeper)
        tile.appear()
        try await yieldUntil { !sleeper.requested.isEmpty }
        sleeper.release()
        try await yieldUntil { service.requests.count == 1 }
        tile.disappear()
        try await yieldUntil { service.dropped == [identity("a.mp4")] }
        #expect(!tile.state.isFinal)
    }

    @Test func aFinalStateInMemoryShowsAtOnceAndNoDataIsKept() async throws {
        let service = FakeDrivePictureService(), sleeper = Sleeper()
        service.script(.noData, for: identity("b.mp4"))
        let tile = make("b.mp4", service: service, sleeper: sleeper)
        #expect(tile.state == .noData && tile.hasFailed)
        tile.appear()
        for _ in 0..<20 { await Task.yield() }
        #expect(service.requests.isEmpty && sleeper.requested.isEmpty)
    }

    @Test func aFixedStateNeverAsks() async {
        let service = FakeDrivePictureService(), sleeper = Sleeper()
        let tile = make(service: service, sleeper: sleeper, fixed: (.loading, nil))
        tile.appear()
        for _ in 0..<20 { await Task.yield() }
        #expect(service.requests.isEmpty && sleeper.requested.isEmpty && tile.state == .loading)
    }

    @Test func resetAsksAgainWhileTheTileIsOnScreen() async throws {
        let service = FakeDrivePictureService(), sleeper = Sleeper()
        service.script(.generated(.failed(.timedOut)), for: identity("a.mp4"))
        let tile = make(service: service, sleeper: sleeper)
        tile.appear()
        try await yieldUntil { tile.hasFailed || !sleeper.requested.isEmpty }
        tile.reset()
        service.script(nil, for: identity("a.mp4"))
        try await yieldUntil { sleeper.requested.count >= 1 && tile.state == .loading }
        sleeper.release()
        try await yieldUntil { tile.state.isFinal }
        #expect(service.requests.count >= 1)
    }

    @Test func disappearDropsDecodedImageAndReappearReusesCacheWithoutNewRequest() async throws {
        let service = FakeDrivePictureService(), sleeper = Sleeper()
        let cache = PosterImageCache(byteLimit: NASBrowserState.posterByteLimit)
        var decodeCalls = 0
        let tile = DriveTilePicture(request: request("a.mp4"), service: service, sleep: { try await sleeper.sleep($0) }, decode: { picture in
            let key = PosterImageKey(path: picture.cacheKey, pixelWidth: DriveFrameDecoder.pixelWidth)
            if let hit = cache.image(for: key) { return hit }
            decodeCalls += 1
            let image = NSImage(size: NSSize(width: 16, height: 9))
            cache.insert(image, cost: 16 * 9 * 4, for: key)
            return image
        })
        tile.appear()
        try await yieldUntil { sleeper.requested.count == 1 }
        sleeper.release()
        try await yieldUntil { tile.state.isFinal && tile.image != nil }
        #expect(decodeCalls == 1 && service.requests.count == 1)
        tile.disappear()
        #expect(tile.image == nil, "tile leaving the screen drops its decoded image")
        tile.appear()
        try await yieldUntil { tile.image != nil }
        #expect(decodeCalls == 1 && service.requests.count == 1, "returning tile re-takes image from the 48 MB cache")
    }

    @Test func staleTaskDoesNotClearNewTasksHandleAfterRapidReappear() async throws {
        let service = FakeDrivePictureService(), sleeper = Sleeper()
        service.script(.loading, for: identity("a.mp4"))
        let tile = make(service: service, sleeper: sleeper)
        tile.appear()
        try await yieldUntil { sleeper.requested.count == 1 }
        tile.disappear()
        tile.appear()
        try await yieldUntil { sleeper.requested.count == 2 }
        #expect(tile.isRunning)
        // Release both suspended sleepers: the first (cancelled) task finishing must not clear the second task's handle.
        sleeper.release()
        try await yieldUntil { service.requests.count == 1 }
        #expect(tile.isRunning)
        tile.disappear()
        #expect(!tile.isRunning)
    }

    @Test func provisionalWaitedTooLongStaysSubscribedAndSwapsLiveToRealFrameWithoutCountingAsFailed() async throws {
        // whole:F2 / scheduler:F2: a tile receiving provisional `.generated(.waitedTooLong)` shows the generated tile,
        // does not count as failed, stays subscribed, and swaps live to the real frame when the read finishes.
        let service = FakeDrivePictureService(), sleeper = Sleeper()
        let id = identity("slow.mp4")
        service.script(.loading, for: id)
        var finalNotifications: [DrivePictureState] = []
        let tile = DriveTilePicture(
            request: request("slow.mp4"), service: service,
            sleep: { try await sleeper.sleep($0) },
            decode: { _ in NSImage(size: NSSize(width: 16, height: 9)) },
            changed: { finalNotifications.append($0) }
        )
        tile.appear()
        try await yieldUntil { sleeper.requested.count == 1 }
        sleeper.release()
        try await yieldUntil { service.requests.count == 1 }

        service.yieldProvisional(.generated(.waitedTooLong), for: id)
        try await yieldUntil { tile.state == .generated(.waitedTooLong) }
        #expect(!tile.state.isFinal)
        #expect(!tile.hasFailed, "provisional waitedTooLong must not count as failed")
        #expect(finalNotifications.isEmpty, "provisional state must not fire final-state callback")
        #expect(tile.isRunning, "tile must stay subscribed for the real result")

        let pic = DriveFakePictures.picture(.driveFrame, seed: id.libraryPath)
        service.resolve(id, with: .picture(pic))
        try await yieldUntil { tile.state == .picture(pic) && tile.image != nil && !tile.isRunning }
        #expect(tile.state.isFinal && !tile.hasFailed)
        #expect(finalNotifications == [.picture(pic)])

        // If a tile leaves while showing `.generated(.waitedTooLong)` and its background read finishes in cache,
        // re-appearing adopts the cached picture immediately with no new request.
        let id2 = identity("slow-away.mp4")
        service.script(.loading, for: id2)
        let tile2 = make("slow-away.mp4", service: service, sleeper: sleeper)
        tile2.appear()
        try await yieldUntil { sleeper.requested.count == 2 }
        sleeper.release()
        try await yieldUntil { service.requests.count == 2 }
        service.yieldProvisional(.generated(.waitedTooLong), for: id2)
        try await yieldUntil { tile2.state == .generated(.waitedTooLong) }
        tile2.disappear()
        try await yieldUntil { service.dropped == [id2] }
        let pic2 = DriveFakePictures.picture(.driveFrame, seed: id2.libraryPath)
        service.resolve(id2, with: .picture(pic2))
        tile2.appear()
        try await yieldUntil { tile2.state == .picture(pic2) && tile2.image != nil }
        #expect(service.requests.count == 2, "returning tile adopts cached final picture without a new request")
    }

    @Test func provisionalWaitedTooLongReleasesRequestGateSlotWhileStayingSubscribed() async throws {
        // live:F6: when a tile receives provisional `.generated(.waitedTooLong)`, it releases its shared
        // `DriveRequestGate` slot so additional visible tiles (>60) can acquire the gate and reach the service,
        // while the provisional tile stays subscribed and still swaps live to its real frame when it finishes.
        let service = FakeDrivePictureService(), sleeper = Sleeper()
        let gate = DriveRequestGate(limit: 1)
        let id1 = identity("gate-1.mp4"), id2 = identity("gate-2.mp4")
        service.script(.loading, for: id1)
        service.script(.loading, for: id2)
        let tile1 = DriveTilePicture(request: request("gate-1.mp4"), service: service,
                                     sleep: { try await sleeper.sleep($0) },
                                     decode: { _ in NSImage(size: NSSize(width: 16, height: 9)) }, gate: gate)
        let tile2 = DriveTilePicture(request: request("gate-2.mp4"), service: service,
                                     sleep: { try await sleeper.sleep($0) },
                                     decode: { _ in NSImage(size: NSSize(width: 16, height: 9)) }, gate: gate)

        tile1.appear()
        try await yieldUntil { sleeper.requested.count == 1 }
        sleeper.release()
        try await yieldUntil { service.requests.count == 1 && gate.active == 1 }

        tile2.appear()
        try await yieldUntil { sleeper.requested.count == 2 }
        sleeper.release()
        try await yieldUntil { gate.waiting == 1 }
        #expect(service.requests.count == 1, "tile 2 must wait behind the 1-slot gate while tile 1 is still loading")

        // Tile 1 receives provisional `.generated(.waitedTooLong)` -> releases gate slot immediately!
        service.yieldProvisional(.generated(.waitedTooLong), for: id1)
        try await yieldUntil { tile1.state == .generated(.waitedTooLong) && service.requests.count == 2 }
        #expect(tile1.isRunning, "tile 1 stays subscribed after releasing its gate slot")
        #expect(gate.active == 1 && gate.waiting == 0, "tile 2 acquired the freed slot immediately")

        // Tile 1 still receives its real frame live!
        let pic1 = DriveFakePictures.picture(.driveFrame, seed: id1.libraryPath)
        service.resolve(id1, with: .picture(pic1))
        try await yieldUntil { tile1.state == .picture(pic1) && tile1.image != nil && !tile1.isRunning }

        // Tile 2 resolves cleanly and leaves gate completely empty (no double-release underflow).
        let pic2 = DriveFakePictures.picture(.driveFrame, seed: id2.libraryPath)
        service.resolve(id2, with: .picture(pic2))
        try await yieldUntil { tile2.state == .picture(pic2) && tile2.image != nil && !tile2.isRunning }
        #expect(gate.active == 0 && gate.waiting == 0)
    }

    @Test func returningTileShowingProvisionalWaitedTooLongDoesNotFlickerBackToLoading() async throws {
        // live:F4: a tile returning while showing `.generated(.waitedTooLong)` ignores any leading `.loading`
        // emitted on re-subscribe so the view never flickers back to the loading shimmer.
        let service = FakeDrivePictureService(), sleeper = Sleeper()
        let id = identity("no-flicker.mp4")
        service.script(.loading, for: id)
        let tile = make("no-flicker.mp4", service: service, sleeper: sleeper)

        tile.appear()
        try await yieldUntil { sleeper.requested.count == 1 }
        sleeper.release()
        try await yieldUntil { service.requests.count == 1 }
        service.yieldProvisional(.generated(.waitedTooLong), for: id)
        try await yieldUntil { tile.state == .generated(.waitedTooLong) }

        tile.disappear()
        try await yieldUntil { service.dropped == [id] }
        #expect(tile.state == .generated(.waitedTooLong))

        // Re-appear while FakeDrivePictureService still emits `.loading` first: state must stay `.waitedTooLong`!
        tile.appear()
        try await yieldUntil { sleeper.requested.count == 2 }
        sleeper.release()
        try await yieldUntil { service.requests.count == 2 }
        for _ in 0..<20 {
            #expect(tile.state == .generated(.waitedTooLong), "must not flicker back to .loading")
            await Task.yield()
        }

        let pic = DriveFakePictures.picture(.driveFrame, seed: id.libraryPath)
        service.resolve(id, with: .picture(pic))
        try await yieldUntil { tile.state == .picture(pic) && tile.image != nil }
    }

    @Test func folderPictureObeysPolicyDelayGatePrivacyAndDropsDecodedImageOnDisappear() async throws {
        let lookup = FakeDriveOnlineLookup()
        let sleeper = Sleeper()
        let gate = DriveRequestGate(limit: 1)
        let cache = PosterImageCache(byteLimit: NASBrowserState.posterByteLimit)
        let query = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Deep Sea", isFolder: true), kind: .series))
        let backdrop = DriveArtworkRef(provider: "tmdb", id: "backdrop:/deepsea.jpg")
        lookup.setOutcome(.matched(DriveLookupMatch(titleKey: "deepsea", provider: "tmdb", providerID: "1", title: "Deep Sea", year: 2023,
                                                    overview: nil, poster: nil, backdrop: backdrop, hasEpisodeStills: false)), for: query)
        var allowed = false
        let model = DriveFolderPicture(
            query: query, lookup: lookup,
            policy: { DrivePicturePolicy(persistHistory: allowed, onlineMatching: allowed) },
            sleep: { try await sleeper.sleep($0) },
            decode: { key, _ in
                let k = PosterImageKey(path: key, pixelWidth: DriveFrameDecoder.pixelWidth)
                if let hit = cache.image(for: k) { return hit }
                let img = NSImage(size: NSSize(width: 32, height: 18))
                cache.insert(img, cost: 32 * 18 * 4, for: k)
                return img
            },
            cachedImage: { cache.image(for: PosterImageKey(path: $0, pixelWidth: DriveFrameDecoder.pixelWidth)) },
            gate: gate)
        // Policy off: makes no lookup.
        model.appear()
        for _ in 0..<20 { await Task.yield() }
        #expect(sleeper.requested.isEmpty && lookup.sentQueries.isEmpty && model.image == nil && !model.isAwaited)
        // Policy on, respects 250 ms delay and shared gate.
        allowed = true
        model.appear()
        try await yieldUntil { sleeper.requested.count == 1 }
        #expect(sleeper.requested == [DriveTilePicture.visibleDelay] && lookup.sentQueries.isEmpty && model.isAwaited)
        try await gate.acquire()
        sleeper.release()
        try await yieldUntil { gate.waiting == 1 }
        #expect(lookup.sentQueries.isEmpty, "waiting behind shared 60-request gate")
        gate.release()
        try await yieldUntil { model.image != nil }
        #expect(lookup.sentQueries == [query] && lookup.fetchedImages == [backdrop] && gate.active == 0)
        try await yieldUntil { !model.isAwaited }
        // Disappear drops decoded image; reappear takes it straight back from the 48 MB cache.
        model.disappear()
        #expect(model.image == nil)
        model.appear()
        #expect(model.image != nil && lookup.sentQueries.count == 1 && lookup.fetchedImages.count == 1)
        // After cache eviction, re-fetching the resolved backdrop still obeys the 250 ms delay and shared gate.
        model.disappear()
        cache.removeAll()
        model.appear()
        try await yieldUntil { sleeper.requested.count == 2 }
        #expect(lookup.fetchedImages.count == 1, "resolved re-fetch waits for 250 ms delay")
        try await gate.acquire()
        sleeper.release()
        try await yieldUntil { gate.waiting == 1 }
        #expect(lookup.fetchedImages.count == 1, "resolved re-fetch waits behind shared gate")
        gate.release()
        try await yieldUntil { model.image != nil }
        #expect(lookup.sentQueries.count == 1 && lookup.fetchedImages.count == 2 && gate.active == 0)
        // Turning policy off clears backdrop.
        allowed = false
        model.clearForPolicyChange()
        #expect(model.image == nil)
    }

    /// Wider tiles: what is on this disk is decoded again, and nothing is fetched for a picture that is there.
    @Test func aWiderFolderIsSharpenedOnlyFromThisDisk() async throws {
        let lookup = FakeDriveOnlineLookup(), query = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Deep Sea", isFolder: true), kind: .series))
        let backdrop = DriveArtworkRef(provider: "tmdb", id: "backdrop:/deepsea.jpg"), hit = NSImage(size: NSSize(width: 64, height: 36))
        lookup.setOutcome(.matched(DriveLookupMatch(titleKey: "deepsea", provider: "tmdb", providerID: "1", title: "Deep Sea", year: 2023,
                                                    overview: nil, poster: nil, backdrop: backdrop, hasEpisodeStills: false)), for: query)
        var cached: NSImage?
        let model = DriveFolderPicture(query: query, lookup: lookup, policy: { DrivePicturePolicy(persistHistory: true, onlineMatching: true) }, sleep: { _ in },
                                       decode: { _, _ in NSImage(size: NSSize(width: 16, height: 9)) }, cachedImage: { _ in cached })
        model.appear()
        try await yieldUntil { model.image != nil && !model.isRunning }
        let first = try #require(model.image)
        #expect(lookup.fetchedImages == [backdrop])
        // The file is gone.
        model.sharpen()
        try await yieldUntil { !model.isRunning }
        #expect(lookup.fetchedImages == [backdrop] && model.image === first)
        lookup.setStoredImage(Data([1]), for: backdrop)
        model.sharpen()
        try await yieldUntil { !model.isRunning }
        #expect(lookup.fetchedImages == [backdrop] && model.image !== first && model.image != nil)
        // It leaves before the sharpening has begun, and a sharper picture is in memory.
        cached = hit
        model.sharpen()
        model.disappear()
        for _ in 0..<20 { await Task.yield() }
        #expect(model.image == nil, "out of sight it holds no picture")
    }

    /// The dark ground of a folder says that a picture may come, and for no longer than that is true.
    @Test func aFolderAwaitsAPictureOnlyUntilTheAnswerAndOnlyWhileItIsInSight() async throws {
        let query = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Deep Sea", isFolder: true), kind: .series))
        let sleeper = Sleeper(), lookup = FakeDriveOnlineLookup()
        func model(_ query: DriveLookupQuery?) -> DriveFolderPicture {
            DriveFolderPicture(query: query, lookup: lookup, policy: { DrivePicturePolicy(persistHistory: true, onlineMatching: true) },
                               sleep: { try await sleeper.sleep($0) }, decode: { _, _ in NSImage(size: NSSize(width: 16, height: 9)) })
        }
        let nameless = model(nil)
        nameless.appear()
        #expect(!nameless.isAwaited, "nobody is asked about it")

        let folder = model(query)
        #expect(!folder.isAwaited)
        folder.appear()
        #expect(folder.isAwaited)
        folder.disappear()
        #expect(!folder.isAwaited, "it has left")
        folder.appear()
        #expect(folder.isAwaited)
        folder.clearForPolicyChange()
        #expect(!folder.isAwaited, "it may not be asked for any more")
        folder.appear()
        #expect(folder.isAwaited)
        try await yieldUntil { sleeper.requested.count >= 1 }
        for _ in 0..<200 where lookup.sentQueries.isEmpty { sleeper.release(); await Task.yield() }
        try await yieldUntil { !lookup.sentQueries.isEmpty && !folder.isAwaited }
        #expect(folder.image == nil, "the answer was: none")
        folder.disappear()
        folder.appear()
        #expect(!folder.isAwaited, "and it is remembered")
    }

    /// A tile is not drawn from far fewer pixels than it has, and an ordinary one costs what it did.
    @Test func thePixelsOfAPictureFollowTheWidthOfTheTile() {
        #expect(DriveFrameDecoder.pixelWidth(drawnAt: 215) == 560 && DriveFrameDecoder.pixelWidth(drawnAt: 292) == 560)
        for scale in FlayerTextSize.allCases.map(\.scale) {
            for width in stride(from: CGFloat(480), through: 1_700, by: 4) {
                let picture = DriveGridMetrics.pictureWidth(gridWidth: width, textScale: scale)
                #expect(CGFloat(DriveFrameDecoder.pixelWidth(drawnAt: picture)) * 1.11 >= picture * 2, "\(width) at \(scale): \(picture)")
            }
        }
        let data = DriveFakePictures.block(seed: "wide", width: 1600, height: 900)
        #expect(DriveFrameDecoder.decode(data: data)?.image.width == 560)
        #expect(DriveFrameDecoder.decode(data: data, pixelWidth: DriveFrameDecoder.widePixelWidth)?.image.width == 1_184)
    }

    @Test func folderTileLookupIgnoresPlainPersonalFoldersAndAllowsRecognisedMediaFolders() async throws {
        // Plain personal folders, leading tags alone, episode counts alone, provider IDs alone, and bare season folders make no query.
        for plain in ["Photos", "Work", "Taxes", "Documents", "Extras", "John Smith", "旅行 2019",
                      "IMG_20230501", "Screen Recording 2023-05-01", "Bonus-trailer", "Season 1", "S01",
                      "[Backup] Family", "[Work] Reports", "Deep Sea 全12集", "Family [tmdb=12345]"] {
            #expect(DriveFolderLookupRule.query(forFolderName: plain, parents: []) == nil, "plain folder '\(plain)' must not be queried")
        }
        // Recognised folders with a year or season produce cleaned queries.
        let seasonWithTitle = try #require(DriveFolderLookupRule.query(forFolderName: "Deep Sea S01", parents: []))
        #expect(seasonWithTitle.title == "Deep Sea" && seasonWithTitle.kind == .series)
        let nestedSeason = try #require(DriveFolderLookupRule.query(forFolderName: "Season 1", parents: ["Deep Sea"]))
        #expect(nestedSeason.title == "Deep Sea" && nestedSeason.kind == .series)
        let filmYear = try #require(DriveFolderLookupRule.query(forFolderName: "Platform Seven (2020)", parents: []))
        #expect(filmYear.title == "Platform Seven" && filmYear.kind == .film && filmYear.year == 2020)
        let seriesWithYear = try #require(DriveFolderLookupRule.query(forFolderName: "Deep Sea (2023) 全12集", parents: []))
        #expect(seriesWithYear.title == "Deep Sea" && seriesWithYear.kind == .series && seriesWithYear.year == 2023)

        // End-to-end browse-time check: neither plain folders nor bare "Season 1" with raw-numbered files and no parents send queries.
        final class SeasonDrive: RemoteDriveProvider, @unchecked Sendable {
            let id = "webdav-privacy"
            let displayName = "Home"
            let rootFolder = RemoteDriveFolder(url: URL(string: "https://drive.example/dav/")!)
            let rootEntries = [
                NetworkShareEntry(url: URL(string: "https://drive.example/dav/Photos/")!, name: "Photos", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: URL(string: "https://drive.example/dav/Taxes/")!, name: "Taxes", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: URL(string: "https://drive.example/dav/Season%201/")!, name: "Season 1", kind: .folder, size: nil, modified: nil),
            ]
            let seasonEntries = [
                NetworkShareEntry(url: URL(string: "https://drive.example/dav/Season%201/ep1.mp4")!, name: "第01集 小明的生日.mp4", kind: .media, size: 1_000, modified: nil),
                NetworkShareEntry(url: URL(string: "https://drive.example/dav/Season%201/ep2.mp4")!, name: "第02集 公园散步.mp4", kind: .media, size: 1_000, modified: nil),
            ]
            func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] {
                folder.url.absoluteString.contains("Season") ? seasonEntries : rootEntries
            }
            func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource { MediaSource(url: entry.url) }
            func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL { throw URLError(.fileDoesNotExist) }
            func ownership(of url: URL) -> Int? { url.host == "drive.example" ? 1 : nil }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-FolderPrivacy-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let drive = SeasonDrive()
        let lookup = FakeDriveOnlineLookup()
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [drive] },
            sleep: { _ in })
        let state = NASBrowserState(environment: env, services: .fakes(lookup: lookup))
        state.refreshDrives()
        state.selectDrive("webdav-privacy")
        try await yieldUntil { !state.loading && state.files.count == 3 }
        // Browse-time path 1: folderPictureModel on Photos, Taxes, and bare Season 1 all return nil.
        for folderEntry in state.files {
            #expect(state.folderPictureModel(for: folderEntry) == nil, "no folder picture lookup for '\(folderEntry.name)'")
        }
        // Browse-time path 2: entering bare Season 1 with raw-numbered files makes no identifyFolder query.
        state.activate(state.files[2])
        try await yieldUntil { !state.loading && state.files.count == 2 }
        await state.currentLookupTask?.value
        #expect(state.currentLookupTask == nil && state.folderSeriesTitle == nil && lookup.sentQueries.isEmpty, "Season 1 with raw-numbered files and no parents must send no online query")
    }

    @Test func bracketedEpisodeFolderSendsOnlyCleanedSeriesTitleAndUsesParsedEpisodeTitleUntilOnlineWins() async throws {
        final class BracketedDrive: RemoteDriveProvider, @unchecked Sendable {
            let id = "webdav-bracketed"
            let displayName = "Quark"
            let rootFolder = RemoteDriveFolder(url: URL(string: "https://drive.example/dav/")!)
            let seriesFolder = NetworkShareEntry(url: URL(string: "https://drive.example/dav/Series/")!, name: "样例剧集", kind: .folder, size: nil, modified: nil)
            let seasonFolder = NetworkShareEntry(url: URL(string: "https://drive.example/dav/Series/S01/")!, name: "Season 1", kind: .folder, size: nil, modified: nil)
            let episodes = [
                NetworkShareEntry(url: URL(string: "https://drive.example/dav/Series/S01/ep1.mkv")!,
                                  name: "【S01】【01】【晨间集合】【HEVC 3840×2160P FLAC】.mkv", kind: .media, size: 4_000_000_000, modified: nil),
                NetworkShareEntry(url: URL(string: "https://drive.example/dav/Series/S01/ep2.mkv")!,
                                  name: "【S01】【02】【海岸巡逻】【HEVC 3840×2160P FLAC】.mkv", kind: .media, size: 4_000_000_000, modified: nil),
            ]
            func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] {
                if folder.url.absoluteString.hasSuffix("/S01/") { return episodes }
                if folder.url.absoluteString.hasSuffix("/Series/") { return [seasonFolder] }
                return [seriesFolder]
            }
            func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource { MediaSource(url: entry.url) }
            func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL { throw URLError(.fileDoesNotExist) }
            func ownership(of url: URL) -> Int? { url.host == "drive.example" ? 1 : nil }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-BracketedPrivacy-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let drive = BracketedDrive()
        let lookup = FakeDriveOnlineLookup()
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [drive] },
            sleep: { _ in })
        let state = NASBrowserState(environment: env, services: .fakes(lookup: lookup))
        state.lookupPolicy = { DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: true) }
        state.refreshDrives()
        state.selectDrive("webdav-bracketed")
        try await yieldUntil { !state.loading && state.files.count == 1 }
        state.activate(state.files[0])
        try await yieldUntil { !state.loading && state.files.count == 1 }
        state.activate(state.files[0])
        try await yieldUntil { !state.loading && state.files.count == 2 }
        await state.currentLookupTask?.value

        // Privacy: lookup query contains ONLY the folder's cleaned series title and kind — no brackets, tags or episode title.
        #expect(lookup.sentQueries.count == 1)
        let sent = try #require(lookup.sentQueries.first)
        #expect(sent.title == "样例剧集" && sent.kind == .series && sent.year == nil)
        #expect(!sent.title.contains("【") && !sent.title.contains("晨间") && !sent.title.contains("HEVC") && !sent.title.contains("3840"))

        // Tile titles show parsed episode title when no online title is known.
        let item1 = state.itemData(for: state.files[0])
        #expect(item1.episode == 1)
        #expect(item1.title == FL("第 \(1) 集") + " · 晨间集合")
        #expect(DriveGeneratedLabel.text(title: item1.title, episode: item1.episode) == FL("第 \(1) 集"))

        // Detail page episode rows follow the same rule (parsed title when offline; online title wins when present).
        let detailOut = try #require(state.detailOutput(for: state.files[0]))
        #expect(detailOut.query == sent)
        let group = try #require(detailOut.local.seasons.first)
        let offlineRows = TitleDetailEpisodes.rows(group: group, local: detailOut.local, season: nil, tmdbReady: false, missing: [])
        #expect(offlineRows.first?.title == FL("第 \(1) 集") + " · 晨间集合")
        let onlineSeason = TMDBSeasonDetails(seasonNumber: 1, name: nil, overview: nil, airDate: nil, poster: nil, episodes: [
            TMDBEpisodeDetails(number: 1, name: "Morning Assembly", overview: nil, airDate: nil, runtimeMinutes: nil, still: nil),
        ])
        let onlineRows = TitleDetailEpisodes.rows(group: group, local: detailOut.local, season: onlineSeason, tmdbReady: true, missing: [])
        #expect(onlineRows.first?.title == FL("第 \(1) 集") + " · Morning Assembly")
    }

    @Test func bracketedSeasonFolderFetchesOnlineStillsForRecognisedEpisodesWithoutLeakingFileNames() async throws {
        final class BracketedSeasonDrive: RemoteDriveProvider, @unchecked Sendable {
            let id = "webdav-bracketed-stills"
            let displayName = "Quark"
            let rootFolder = RemoteDriveFolder(url: URL(string: "https://drive.example/dav/")!)
            let seriesFolder = NetworkShareEntry(url: URL(string: "https://drive.example/dav/Series/")!, name: "样例剧集", kind: .folder, size: nil, modified: nil)
            let seasonFolder = NetworkShareEntry(url: URL(string: "https://drive.example/dav/Series/S01/")!, name: "Season 1", kind: .folder, size: nil, modified: nil)
            let episodes = [
                NetworkShareEntry(url: URL(string: "https://drive.example/dav/Series/S01/ep1.mkv")!,
                                  name: "【S01】【01】【晨间集合】【HEVC 3840×2160P FLAC】.mkv", kind: .media, size: 4_000_000_000, modified: nil),
                NetworkShareEntry(url: URL(string: "https://drive.example/dav/Series/S01/ep2.mkv")!,
                                  name: "【S01】【02】【海岸巡逻】【HEVC 3840×2160P FLAC】.mkv", kind: .media, size: 4_000_000_000, modified: nil),
                NetworkShareEntry(url: URL(string: "https://drive.example/dav/Series/S01/ep3.mkv")!,
                                  name: "【S01】【03】【灯塔值守】【HEVC 3840×2160P FLAC】.mkv", kind: .media, size: 4_000_000_000, modified: nil),
            ]
            func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] {
                if folder.url.absoluteString.hasSuffix("/S01/") { return episodes }
                if folder.url.absoluteString.hasSuffix("/Series/") { return [seasonFolder] }
                return [seriesFolder]
            }
            func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource { MediaSource(url: entry.url) }
            func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL { throw URLError(.fileDoesNotExist) }
            func ownership(of url: URL) -> Int? { url.host == "drive.example" ? 1 : nil }
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-BracketedStills-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let drive = BracketedSeasonDrive()
        let query = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "样例剧集", isFolder: true), kind: .series))
        let still1 = DriveArtworkRef(provider: "tmdb", id: "still-s01e01")
        let still2 = DriveArtworkRef(provider: "tmdb", id: "still-s01e02")
        let still3 = DriveArtworkRef(provider: "tmdb", id: "still-s01e03")
        let match = DriveLookupMatch(
            titleKey: MediaTitleParser.titleKey(title: "样例剧集", year: nil),
            provider: "tmdb", providerID: "90001", title: "样例剧集",
            year: 2024, overview: nil, poster: nil, backdrop: DriveArtworkRef(provider: "tmdb", id: "backdrop-1"),
            hasEpisodeStills: true
        )
        let lookup = FakeDriveOnlineLookup(outcomes: [query: .matched(match)])
        lookup.setEpisodes([
            DriveEpisodeStill(episode: 1, title: "晨间集合", still: still1),
            DriveEpisodeStill(episode: 2, title: "海岸巡逻", still: still2),
            DriveEpisodeStill(episode: 3, title: "灯塔值守", still: still3),
        ], providerID: match.providerID, season: 1)

        let remoteReads = DriveFakeLock(0)
        let frameCache = DriveFrameCache(directory: dir.appendingPathComponent("drive-frames", isDirectory: true))
        let pictures = LiveDrivePictureService(
            lookup: lookup, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(isMetered: false),
            remoteReader: { _, _, _ in
                remoteReads.withLock { $0 += 1 }
                return RemotePosterSampleResult(outcome: .none(reason: "should not be called when online stills succeed", candidates: []),
                                                failure: .unavailable, bytesRead: 0)
            },
            cachedBytesReader: { _, _ in nil }
        )
        let policy = DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: true)
        pictures.apply(policy)

        let listing = FakeDriveListing()
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [drive] },
            sleep: { _ in })
        let state = NASBrowserState(
            environment: env,
            services: DriveBrowserServices(listing: listing, watch: FakeDriveWatchStore(), pictures: pictures, lookup: lookup)
        )
        state.lookupPolicy = { policy }
        state.refreshDrives()
        state.selectDrive(drive.id)
        try await yieldUntil { !state.loading && state.files.count == 1 }
        state.activate(state.files[0])
        try await yieldUntil { !state.loading && state.files.count == 1 }
        state.activate(state.files[0])
        try await yieldUntil { !state.loading && state.files.count == 3 }
        await state.currentLookupTask?.value

        var models: [DriveTilePicture] = []
        for (index, file) in state.files.enumerated() {
            let model = try #require(state.pictureModel(for: file, order: index))
            #expect(model.request.title == query)
            #expect(model.request.season == 1)
            #expect(model.request.episode == index + 1)
            models.append(model)
            model.appear()
        }
        try await yieldUntil {
            models.allSatisfy {
                if case .picture(let pic) = $0.state { return pic.kind == .onlineStill }
                return false
            }
        }

        // Still lookup fetched the online still for episodes 1, 2, and 3 without hitting the remote drive.
        #expect(Set(lookup.fetchedImages) == Set([still1, still2, still3]))
        #expect(lookup.sentSeasons.allSatisfy { $0.providerID == match.providerID && $0.season == 1 })
        #expect(remoteReads.withLock { $0 } == 0)

        // Privacy still holds: every query sent contained only the folder's cleaned series title (never a file name or bracket content).
        #expect(!lookup.sentQueries.isEmpty)
        for sent in lookup.sentQueries {
            #expect(sent == query)
            #expect(!sent.title.contains("【") && !sent.title.contains(".mkv") && !sent.title.contains("晨间") && !sent.title.contains("HEVC"))
        }
    }
}

// MARK: - Marking, selection and clicks on the browser state

@MainActor @Suite struct DriveBrowserItemStateTests {
    @MainActor private struct Rig {
        let state: NASBrowserState
        let watch: FakeDriveWatchStore
        let entries: [NetworkShareEntry]
        var opened: Opened

        @MainActor final class Opened { var requests: [FlayerOpenRequest] = []; var subtitles: [URL] = [] }

        init(historyOn: Bool = true, hasDetail: Bool = false) throws {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-DriveGrid-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let opened = Opened()
            let environment = NASBrowserEnvironment(
                mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { opened.requests.append($0) },
                openItem: { _, _ in }, loadSubtitle: { opened.subtitles.append($0) },
                makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
                probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] })
            let watch = FakeDriveWatchStore()
            state = NASBrowserState(environment: environment, services: .fakes(watch: watch))
            let entries = [entry("Extras", .folder, size: nil), entry("Deep Sea S01E01.mp4"), entry("Deep Sea S01E02.mp4"), entry("Deep Sea S01E03.mp4"),
                           entry("Deep Sea S01E03.zh.srt", .subtitle, size: 60_000)]
            let root = RemoteDriveFolder(url: URL(string: "https://drive.example/dav/")!)
            state.seedForSnapshot(selection: .drive("webdav-home"), path: [.init(title: "Home", target: .remote(root)), .init(title: "S01", target: .remote(RemoteDriveFolder(url: URL(string: base)!)))],
                                  files: entries)
            state.recordsHistory = { historyOn }
            if hasDetail { state.openDetail = { _ in } }
            self.watch = watch; self.entries = entries; self.opened = opened
        }
    }

    @Test func commandAndShiftClicksBuildTheSelectionAndAPlainClickClearsIt() throws {
        let rig = try Rig()
        let videos = rig.entries.filter { $0.kind == .media }
        rig.state.click(videos[0], command: true, shift: false, clickCount: 1, in: rig.entries, mediaIsOpen: false)
        rig.state.click(videos[2], command: false, shift: true, clickCount: 1, in: rig.entries, mediaIsOpen: false)
        #expect(rig.state.itemSelection.count == 3 && rig.state.selectedEntries(in: rig.entries) == videos)
        rig.state.clearSelection()
        rig.state.selectAll(in: rig.entries)
        #expect(rig.state.itemSelection.count == 3, "⌘A takes the videos, not the folder or the subtitle file")
        rig.state.click(videos[1], command: false, shift: false, clickCount: 1, in: rig.entries, mediaIsOpen: false)
        #expect(rig.state.itemSelection.isEmpty)
    }

    @Test func aPlainClickOpensTheDetailPageWhenItExistsAndADoubleClickDoesNot() throws {
        let detail = try Rig(hasDetail: true)
        var opened: [String] = []
        detail.state.openDetail = { opened.append($0.name) }
        detail.state.click(detail.entries[1], command: false, shift: false, clickCount: 1, in: detail.entries, mediaIsOpen: false)
        #expect(detail.state.focusedID == detail.entries[1].id)
        detail.state.click(detail.entries[2], command: false, shift: false, clickCount: 2, in: detail.entries, mediaIsOpen: false)
        #expect(opened == ["Deep Sea S01E01.mp4"], "a double-click plays instead of opening the page")
    }

    @Test func markingGoesThroughTheSeamAndAFolderMarksOnlyItsDirectVideos() async throws {
        let rig = try Rig()
        let videos = rig.entries.filter { $0.kind == .media }
        rig.state.mark(Array(videos.prefix(2)) + [rig.entries[0], rig.entries[4]], watched: true)
        try await yieldUntil { !rig.watch.marks.isEmpty }
        #expect(rig.watch.marks.count == 1 && rig.watch.marks[0].paths == videos.prefix(2).map { $0.url.absoluteString } && rig.watch.marks[0].watched)
        rig.state.mark([videos[0]], watched: false)
        try await yieldUntil { rig.watch.marks.count == 2 }
        #expect(rig.watch.rows[videos[0].url.absoluteString]?.watched == false)
    }

    @Test func withHistoryOffNothingIsWrittenAndTheMenuItemIsDisabled() async throws {
        let rig = try Rig(historyOn: false)
        let videos = rig.entries.filter { $0.kind == .media }
        rig.state.mark(videos, watched: true)
        rig.state.markFolder(watched: true)
        rig.state.markVideos(inFolder: rig.entries[0], watched: true)
        for _ in 0..<100 { await Task.yield() }
        #expect(rig.watch.marks.isEmpty)
        rig.state.click(videos[0], command: true, shift: false, clickCount: 1, in: rig.entries, mediaIsOpen: false)
        #expect(!rig.state.markMenu(in: rig.entries).isEnabled)
        #expect(!DriveMarkRules.isEnabled(persistHistory: false) && DriveMarkRules.isEnabled(persistHistory: true))
    }

    @Test func theMenuItemFollowsTheSelectionOrTheFocusedVideoAndSaysWhichWayItMarks() async throws {
        let rig = try Rig()
        let videos = rig.entries.filter { $0.kind == .media }
        #expect(!rig.state.markMenu(in: rig.entries).isEnabled, "nothing focused")
        rig.state.click(videos[0], command: true, shift: false, clickCount: 1, in: rig.entries, mediaIsOpen: false)
        var menu = rig.state.markMenu(in: rig.entries)
        #expect(menu.isEnabled && menu.markWatched)
        rig.watch.setRow(DriveWatchState(watched: true), for: videos[0].url.absoluteString)
        rig.state.refreshWatchStates()
        try await yieldUntil { rig.state.watchState(of: videos[0])?.watched == true }
        menu = rig.state.markMenu(in: rig.entries)
        #expect(menu.isEnabled && !menu.markWatched, "all selected are watched: the item marks unwatched")
        rig.state.markFromMenu(in: rig.entries)
        try await yieldUntil { !rig.watch.marks.isEmpty }
        #expect(rig.watch.marks[0].watched == false)
        // Keyboard focus updates target Cmd-Shift-U to the focused video (and disable on a folder).
        rig.state.clearSelection()
        rig.state.setFocusedID(videos[2].id)
        let focusedMenu = rig.state.markMenu(in: rig.entries)
        #expect(focusedMenu.isEnabled && focusedMenu.markWatched)
        rig.state.markFromMenu(in: rig.entries)
        try await yieldUntil { rig.watch.marks.count == 2 }
        #expect(rig.watch.marks[1].paths == [videos[2].url.absoluteString])
        rig.state.setFocusedID(rig.entries[0].id)
        #expect(!rig.state.markMenu(in: rig.entries).isEnabled, "folder cannot be marked via Cmd-Shift-U")
    }

    @Test func aSubtitleClickLoadsOnlyWhileMediaIsOpen() throws {
        let rig = try Rig()
        rig.state.click(rig.entries[4], command: false, shift: false, clickCount: 1, in: rig.entries, mediaIsOpen: false)
        #expect(rig.opened.subtitles.isEmpty)
    }

    @Test func theEpisodeNumberComesFromTheNameAndItsFolders() throws {
        let rig = try Rig()
        #expect(rig.state.episode(of: rig.entries[3]) == 3)
        #expect(rig.state.episode(of: rig.entries[0]) == nil && rig.state.episode(of: rig.entries[4]) == nil)
        #expect(rig.state.itemData(for: rig.entries[3]).title == FL("第 \(3) 集"))
    }

    @Test func markVideosChecksDriveMarkResultBeforeSettingAllWatched() async throws {
        final class PartialWatchStore: DriveWatchStateStore, @unchecked Sendable {
            let result: DriveMarkResult
            init(result: DriveMarkResult) { self.result = result }
            func watchStates(for paths: [String]) async -> [String: DriveWatchState] { [:] }
            func setWatched(_ sources: [MediaSource], watched: Bool) async -> DriveMarkResult { result }
            func changes() async -> AsyncStream<Void> { AsyncStream { $0.finish() } }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-MarkResult-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let childFolder = entry("Extras", .folder, size: nil)
        let ep1 = NetworkShareEntry(url: URL(string: base + "Extras/Ep1.mp4")!, name: "Ep1.mp4", kind: .media, size: 1_000, modified: nil)
        let ep2 = NetworkShareEntry(url: URL(string: base + "Extras/Ep2.mp4")!, name: "Ep2.mp4", kind: .media, size: 1_000, modified: nil)
        let listing = FakeDriveListing(folders: [childFolder.url: [ep1, ep2]])
        let partial = PartialWatchStore(result: DriveMarkResult(marked: [ep1.url.absoluteString], notMarked: [ep2.url.absoluteString]))
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] })
        let state = NASBrowserState(environment: env, services: DriveBrowserServices(listing: listing, watch: partial, pictures: FakeDrivePictureService(), lookup: FakeDriveOnlineLookup()))
        let root = RemoteDriveFolder(url: URL(string: "https://drive.example/dav/")!)
        state.seedForSnapshot(selection: .drive("webdav-home"),
                              path: [.init(title: "Home", target: .remote(root)), .init(title: "S01", target: .remote(RemoteDriveFolder(url: URL(string: base)!)))],
                              files: [childFolder])
        state.recordsHistory = { true }
        var refusedCount = 0
        state.onMarkRefused = { refusedCount += 1 }
        state.markVideos(inFolder: childFolder, watched: true)
        try await yieldUntil { state.folderFacts[childFolder.url] != nil }
        #expect(state.folderFacts[childFolder.url] == DriveFolderFacts(videoCount: 2, allWatched: false), "partial failure must not claim allWatched")
        #expect(refusedCount == 0, "partial success does not fire total refusal notice")

        // Total refusal (marked empty, notMarked non-empty, history on) fires onMarkRefused.
        let refusedStore = PartialWatchStore(result: DriveMarkResult(marked: [], notMarked: [ep1.url.absoluteString]))
        let refusedState = NASBrowserState(environment: env, services: DriveBrowserServices(listing: listing, watch: refusedStore, pictures: FakeDrivePictureService(), lookup: FakeDriveOnlineLookup()))
        refusedState.seedForSnapshot(selection: .drive("webdav-home"),
                                     path: [.init(title: "Home", target: .remote(root)), .init(title: "S01", target: .remote(RemoteDriveFolder(url: URL(string: base)!)))],
                                     files: [ep1])
        refusedState.recordsHistory = { true }
        refusedState.onMarkRefused = { refusedCount += 1 }
        refusedState.mark([ep1], watched: true)
        try await yieldUntil { refusedCount == 1 }
    }
}
