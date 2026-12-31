import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// What the save draws and which keys reach it. Values only: no session, no search service and no QuarkFS.
@MainActor @Suite("PanSou save views", .serialized)
struct VodPanSouSaveViewTests {
    private func row(_ save: VodPanSouSaveStage?, offersSave: Bool = true) -> VodPanSouRowModel {
        var row = VodPanSouRowModel(id: URL(string: "https://pan.quark.cn/s/one")!, title: "晴空物语", detail: "", validity: .ok,
                                    isChecking: false, phase: .idle)
        row.offersSave = offersSave
        row.save = save
        return row
    }

    // U1
    @Test func theSaveButtonKeepsItsWidthAcrossItsTitlesAndLanguages() {
        for language in [FlayerL10n.Language.zhHans, .de, .ru] {
            FlayerL10n.$override.withValue(language) {
                let rows = [row(nil), row(.checking), row(.asking), row(.saving)]
                #expect(Set(rows.map(\.saveTitle)).count == 4)
                let widths = rows.map { NSHostingView(rootView: VodPanSouSaveButton(row: $0, action: {})).fittingSize.width }
                #expect(widths[0] > FlayerMetrics.rowHeight * 2)
                for width in widths { #expect(abs(width - widths[0]) < 0.5, "\(language) \(widths)") }
            }
        }
    }

    // U2
    @Test func withoutQuarkFSTheRowIsTheOneItWas() {
        let plain = row(nil, offersSave: false)
        #expect(VodPanSouRowParts.button(of: plain) == .handOff && VodPanSouRowParts.stage(of: plain) == .handOff)
        #expect(VodPanSouRowParts.menu(of: plain, canCheck: true) == [.handOff(isEnabled: true), .divider, .recheck])
        #expect(VodPanSouRowParts.menu(of: plain, canCheck: false) == [.handOff(isEnabled: true)])

        let offered = row(nil)
        #expect(VodPanSouRowParts.button(of: offered) == .save && VodPanSouRowParts.stage(of: offered) == .handOff)
        #expect(VodPanSouRowParts.menu(of: offered, canCheck: true) == [.save(isEnabled: true), .handOff(isEnabled: true), .divider, .recheck])
        let saving = row(.saving)
        #expect(VodPanSouRowParts.stage(of: saving) == .save)
        #expect(VodPanSouRowParts.menu(of: saving, canCheck: false) == [.save(isEnabled: false), .handOff(isEnabled: false)])
    }

    /// Listing a drive can take more than a minute: a wrong click in a list must not hold the user that long.
    @Test func anotherVideoOfTheListCanBeChosenWhileOneOpens() {
        func card(_ videos: Int, opening: Bool) -> VodPanSouSavedCard {
            var card = VodPanSouSavedCard(message: "")
            card.videos = (0..<videos).map { .init(id: $0, name: "\($0 + 1).mkv", detail: "") }
            card.isOpening = opening
            return card
        }
        #expect(VodPanSouRowParts.canPlay(card(1, opening: false)) && VodPanSouRowParts.canPlay(card(3, opening: false)))
        #expect(VodPanSouRowParts.canPlay(card(3, opening: true)))
        #expect(!VodPanSouRowParts.canPlay(card(1, opening: true)), "there is no other one to choose")
    }

    /// The other way is offered only where it can be taken; why 转存… cannot be clicked comes first.
    @Test func theSaveButtonNamesTheOtherWayOnlyWhereItCanBeTaken() {
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(VodPanSouRowParts.saveHint(of: row(nil))?.contains("交给夸克保存…") == true)
            var refused = row(nil)
            refused.validity = .bad
            #expect(refused.canSave && !refused.canHandOff && VodPanSouRowParts.saveHint(of: refused) == nil)
            for busy in [VodPanSouSaveStage.checking, .asking, .saving] { #expect(VodPanSouRowParts.saveHint(of: row(busy)) == nil) }
            #expect(VodPanSouRowParts.saveHint(of: row(.saved(.init(message: "")))) == "先点“知道了”")
            var waiting = row(nil)
            waiting.isSavingAnother = true
            #expect(VodPanSouRowParts.saveHint(of: waiting) == "正在转存另一个分享")
        }
    }

    // Where the buttons lead. Real clicks, at the places where their titles are drawn.

    /// The page as it is shown, not only the values it is given.
    @Test func thePageTellsThatItCameAndLeftAndPassesTheClickOnARow() async throws {
        var said: [String] = []
        var actions = VodPanSouActions()
        actions.open = { said.append("open") }
        actions.appeared = { said.append("appeared") }
        actions.left = { said.append("left") }
        actions.save = { said.append("save \($0.lastPathComponent)") }
        actions.handOff = { said.append("handOff \($0.lastPathComponent)") }
        var data = VodPanSouTabData(query: "晴空物语", phase: .results)
        data.offersSave = true
        data.rows = ["one", "two"].map { name in
            var row = VodPanSouRowModel(id: URL(string: "https://pan.quark.cn/s/\(name)")!, title: "晴空物语 \(name)", detail: "", validity: .ok,
                                        isChecking: false, phase: .idle)
            row.offersSave = true
            return row
        }
        let place = Place(), titles = Titles()
        let (window, host) = hosted(titled(Shown(place: place) {
            VodPanSouTab(data: data, actions: actions, compact: false, revision: 1, focusTabs: {})
        }, titles), width: 900, height: 600)
        defer { window.close() }
        await settle(host)
        #expect(said.sorted() == ["appeared", "open"])
        said = []
        // Each button draws its title twice, with and without the symbol, to keep its width.
        let places = titles.places(of: VodPanSouRules.saveTitle), buttons = Dictionary(grouping: places, by: \.midY).values.compactMap(\.first)
            .sorted { $0.midY < $1.midY }
        #expect(buttons.count == 2, "\(places)")
        try await click(try #require(buttons.last), in: window, host)
        try await click(try #require(buttons.first), in: window, host)
        #expect(said.filter { $0 != "appeared" } == ["save two", "save one"])
        said = []
        place.isShown = false
        await settle(host)
        #expect(said == ["left"])
    }
    @Observable final class Place { var isShown = true }
    private struct Shown<Content: View>: View {
        let place: Place
        @ViewBuilder let content: Content
        var body: some View { if place.isShown { content } }
    }

    @Test func theButtonsOfAStoppedSaveActOnTheirRow() async throws {
        var asked: [String] = []
        let stopped = row(.stopped(.init(message: "没有存", remedies: [.changeFolder, .handOff, .searchAgain])))
        var actions = VodPanSouActions()
        actions.changeSaveFolder = { asked.append("folder \($0 == stopped.id)") }
        actions.handOff = { asked.append("handOff \($0 == stopped.id)") }
        actions.searchAgain = { asked.append("search \($0 == stopped.id)") }
        actions.dismissSave = { asked.append("dismiss \($0 == stopped.id)") }
        let titles = Titles()
        let (window, host) = hosted(titled(VodPanSouSaveStageView(row: stopped, actions: actions), titles), width: 900, height: 200)
        defer { window.close() }
        await settle(host)
        for title in [FL("换个文件夹…"), VodPanSouRules.handoffTitle, FL("重新搜索"), FL("知道了")] {
            try await click(try #require(titles.places(of: title).first, "\(title)"), in: window, host)
        }
        #expect(asked == ["folder true", "handOff true", "search true", "dismiss true"])
    }

    @Test func theLookIntoAShareCanBeCancelled() async throws {
        var cancelled = 0
        var actions = VodPanSouActions()
        actions.cancelSave = { cancelled += 1 }
        let titles = Titles()
        let (window, host) = hosted(titled(VodPanSouSaveStageView(row: row(.checking), actions: actions), titles), width: 900, height: 200)
        defer { window.close() }
        await settle(host)
        try await click(try #require(titles.places(of: FL("取消")).first), in: window, host)
        #expect(cancelled == 1)
    }

    @Test func aListPlaysTheVideoThatWasClickedAndOpensToItsEnd() async throws {
        var played: [Int] = [], dismissed = 0
        var actions = VodPanSouActions()
        actions.playSaved = { played.append($1) }
        actions.dismissSave = { _ in dismissed += 1 }
        var card = VodPanSouSavedCard(message: "已转存")
        card.videos = (0..<12).map { .init(id: $0 + 100, name: "\($0 + 1).mkv", detail: "1 GB") }
        let titles = Titles()
        let (window, host) = hosted(titled(VodPanSouSaveStageView(row: row(.saved(card)), actions: actions), titles), width: 900, height: 900)
        defer { window.close() }
        await settle(host)
        #expect(titles.places(of: FL("播放")).count == 10)
        try await click(try #require(titles.places(of: FL("播放")).dropFirst(2).first), in: window, host)
        #expect(played == [102])
        try await click(try #require(titles.places(of: FL("知道了")).first), in: window, host)
        #expect(dismissed == 1)
        try await click(try #require(titles.places(of: FL("显示全部 \(12) 个")).first), in: window, host)
        #expect(titles.places(of: FL("播放")).count == 12)
    }

    // U3
    @Test func returnDoesNotSaveAndEscapeCancels() async throws {
        var answers: [VodPanSouSaveDecision?] = []
        let (window, host) = hosted(VodPanSouSaveSheetView(review: review(), finish: { answers.append($0) }),
                                    width: FlayerMetrics.handoffSheetWidth, height: 460)
        defer { window.close() }
        await settle(host)
        _ = window.performKeyEquivalent(with: try key("\r", code: 36, in: window))
        await settle(host)
        #expect(answers.isEmpty, "转存 must not be the default button")
        #expect(window.performKeyEquivalent(with: try key("\u{1b}", code: 53, in: window)))
        await settle(host)
        #expect(answers == [nil])
    }

    // U4
    @Test func theSpokenLabelsNameWhatTheyActOn() {
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(VodPanSouSaveSheet.cardLabel(title: "时轨之门") == "要转存的资源：时轨之门")
            #expect(VodPanSouSaveSheet.changeLabel == "更改保存位置")
            #expect(VodPanSouSaveStageView.playLabel("01.mkv") == "播放 01.mkv")
            let listing = VodPanSouFolderListing(location: "夸克网盘/剧集", folders: [.init(id: "a", name: "晴空物语")], reading: .done)
            #expect(VodPanSouFolderForm.arrival(listing) == "剧集，1 个文件夹")
        }
    }

    /// SwiftUI builds no accessibility tree in the headless test host, so the rows are counted by the height they take.
    @Test func aLongListShowsTenRowsUntilItIsOpened() {
        FlayerL10n.$override.withValue(.zhHans) {
            let videos = Array(0..<12)
            #expect(VodPanSouSaveStageView.listed(videos, showsAll: false) == Array(0..<10))
            #expect(VodPanSouSaveStageView.listed(videos, showsAll: true) == videos)
            @MainActor func height(_ count: Int, showsAll: Bool = false) -> CGFloat {
                var card = VodPanSouSavedCard(message: "已转存")
                card.videos = (0..<count).map { .init(id: $0, name: "\($0 + 1).mkv", detail: "1 GB") }
                let view = VodPanSouSaveStageView(row: row(.saved(card)), actions: .init(), showsAll: showsAll)
                return NSHostingView(rootView: view.frame(width: 900)).fittingSize.height
            }
            #expect(height(10) > height(9))
            #expect(abs(height(12) - height(11)) < 0.5, "past ten only the button to show the rest is added")
            #expect(height(12) > height(10))
            #expect(height(12, showsAll: true) > height(12))
            #expect(height(12, showsAll: true) > height(11, showsAll: true))
        }
    }

    // The folder window

    @Test func returnMakesTheTypedFolderAndChoosesNothing() async throws {
        var chosen = 0, created = 0
        var actions = VodPanSouFolderActions()
        actions.choose = { chosen += 1 }
        actions.create = { created += 1 }
        var listing = VodPanSouFolderListing(location: "夸克网盘", reading: .done)
        listing.newName = "晴空物语"
        #expect(!listing.canChoose && listing.canCreate)
        let (window, host) = hosted(VodPanSouFolderForm(listing: listing, actions: actions), width: FlayerMetrics.dialogWidth, height: 620)
        defer { window.close() }
        await settle(host)
        let field = try #require(textField(in: host))
        #expect(window.makeFirstResponder(field))
        await settle(host)
        let press = try key("\r", code: 36, in: window)
        if !window.performKeyEquivalent(with: press) { window.firstResponder?.keyDown(with: press) }
        await settle(host)
        #expect(created == 1 && chosen == 0)
    }

    @Test func returnChoosesTheFolderWhenNothingIsTyped() async throws {
        var chosen = 0, created = 0
        var actions = VodPanSouFolderActions()
        actions.choose = { chosen += 1 }
        actions.create = { created += 1 }
        let listing = VodPanSouFolderListing(location: "夸克网盘", reading: .done)
        let (window, host) = hosted(VodPanSouFolderForm(listing: listing, actions: actions), width: FlayerMetrics.dialogWidth, height: 620)
        defer { window.close() }
        await settle(host)
        #expect(window.performKeyEquivalent(with: try key("\r", code: 36, in: window)))
        await settle(host)
        #expect(chosen == 1 && created == 0)
    }

    /// 存到这里 waits while a name is typed. Someone who hears the window has to be told why, once, not at every letter.
    @Test func whatAMessageOfTheFolderWindowSays() {
        typealias Message = VodPanSouFolderListing.FolderMessage
        let hint = Message(text: "hint", isWarning: false), wrong = Message(text: "wrong")
        let unsure = Message(text: "unsure", isWarning: false, offersReload: true)
        #expect(VodPanSouFolderForm.spoken(hint, after: nil) == "hint")
        #expect(VodPanSouFolderForm.spoken(hint, after: wrong) == nil)
        #expect(VodPanSouFolderForm.spoken(wrong, after: nil) == "wrong" && VodPanSouFolderForm.spoken(wrong, after: hint) == "wrong")
        #expect(VodPanSouFolderForm.spoken(unsure, after: hint) == "unsure")
        #expect(VodPanSouFolderForm.spoken(nil, after: hint) == nil)
    }

    /// Folders without a name to show are there all the same: "none here" would be untrue.
    @Test func aFolderWithoutReadableNamesIsNotCalledEmpty() {
        FlayerL10n.$override.withValue(.zhHans) {
            var listing = VodPanSouFolderListing(location: "夸克网盘", reading: .done)
            #expect(VodPanSouFolderForm.emptyNote(listing) == "这里还没有文件夹。")
            #expect(VodPanSouFolderForm.arrival(listing) == "夸克网盘，0 个文件夹")
            listing.skippedNote = "有 2 个没有列出来。"
            #expect(VodPanSouFolderForm.emptyNote(listing) == "有 2 个没有列出来。")
            #expect(VodPanSouFolderForm.arrival(listing) == "夸克网盘，0 个文件夹\n有 2 个没有列出来。")
            listing.hasMore = true
            #expect(VodPanSouFolderForm.emptyNote(listing) == nil)
            listing.hasMore = false
            listing.folders = [.init(id: "1", name: "剧集")]
            #expect(VodPanSouFolderForm.emptyNote(listing) == nil)
        }
    }

    /// The field is marked and 新建 waits for a name that cannot be used, not for one whose outcome is not known.
    @Test func onlyANameThatCannotBeUsedMarksTheFieldAndHoldsTheButton() {
        func listing(_ name: String) -> VodPanSouFolderListing { .init(location: "夸克网盘", reading: .done, newName: name) }
        for name in ["a/b", " .. ", String(repeating: "a", count: 300)] {
            #expect(listing(name).isNameInvalid && !listing(name).canCreate, "\(name)")
        }
        for name in ["晴空物语 第二季", " 第一季 "] { #expect(!listing(name).isNameInvalid && listing(name).canCreate, "\(name)") }
        for name in ["", "  "] { #expect(!listing(name).isNameInvalid && !listing(name).canCreate) }
    }

    /// The list ends in the middle of a row, so that a longer one is seen to go on.
    @Test func aLongFolderListIsCutInTheMiddleOfARow() {
        for rows in [VodPanSouFolderForm.fewestRows, VodPanSouFolderForm.listRows] {
            for scale in [1, FlayerTextSize.largest.scale] {
                let shown = VodPanSouFolderForm.listHeight(rows: rows, scale: scale) / (FlayerMetrics.rowHeight * scale)
                #expect(abs(shown - shown.rounded(.down) - 0.5) < 0.01 && shown < CGFloat(rows), "\(rows) at \(scale)")
            }
        }
        var listing = VodPanSouFolderListing(location: "夸克网盘", reading: .done)
        listing.folders = (0..<20).map { .init(id: "\($0)", name: "\($0)") }
        let heights = [3, 4].map { rows in
            FlayerDialog.hostingView(width: FlayerMetrics.dialogWidth, content: VodPanSouFolderForm(listing: listing, actions: .init(), rows: rows))
                .fittingSize.height
        }
        #expect(abs(heights[1] - heights[0] - FlayerMetrics.rowHeight) < 0.5)
    }

    /// A refused passcode has to look different from the first question, until something is typed.
    @Test func aWrongPasscodeIsSaidAtTheField() {
        FlayerL10n.$override.withValue(.zhHans) {
            let first = FlayerTextDialog.pansouPasscode(wrong: false, finish: { _ in })
            let again = FlayerTextDialog.pansouPasscode(wrong: true, finish: { _ in })
            #expect(first.title == again.title && first.message == again.message)
            #expect(first.error(for: "") == nil)
            #expect(again.error(for: "") == "提取码不对，请重新输入。")
            for dialog in [first, again] {
                #expect(dialog.error(for: "ab12") == nil)
                #expect(dialog.error(for: "a b") == "提取码不能有空格，也不能太长。")
            }
            let heights = [first, again].map { FlayerDialog.hostingView(width: FlayerMetrics.dialogWidth, content: $0).fittingSize.height }
            #expect(heights[1] > heights[0] + 10, "the message is on screen when the window opens")
        }
    }

    /// The window is sized once, with two lines kept for a message: in every language each of them has to fit there.
    @Test(arguments: FlayerL10n.Language.allCases) func everyMessageOfTheFolderWindowFitsItsTwoLines(language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            for scale in [1, FlayerTextSize.largest.scale] {
                @MainActor func height(_ message: VodPanSouFolderListing.FolderMessage?) -> CGFloat {
                    var listing = VodPanSouFolderListing(location: "夸克网盘", reading: .done)
                    listing.message = message
                    let form = VodPanSouFolderForm(listing: listing, actions: .init()).environment(\.flayerTextScale, scale)
                    return FlayerDialog.hostingView(width: FlayerMetrics.widened(FlayerMetrics.dialogWidth, scale: scale), content: form)
                        .fittingSize.height
                }
                let quiet = height(nil)
                for message in Self.folderMessages {
                    #expect(abs(height(message) - quiet) < 0.5, "\(language) at \(scale): \(message.text)")
                }
            }
        }
    }

    /// Everything the window can say: what a name may be told, and the answers to a look and to a new folder.
    private static var folderMessages: [VodPanSouFolderListing.FolderMessage] {
        let refusals: [QuarkFSSaveRefusal] = [
            .destinationMissing(.ambiguousName), .destinationMissing(.notFound), .invalidRequest(field: "name"),
            .noSpace(requiredBytes: nil, freeBytes: nil), .rateLimited(retryAfterSeconds: nil), .busy(retryAfterSeconds: nil),
            .unknownCause(.journalCorrupt, httpStatus: nil, providerCode: nil),
            .shareNotSaveable(.collisionCheckIncomplete)]
        let errors = refusals.map(QuarkFSSaveError.refused) + [.notSent, .outcomeUnknown]
        let answers = errors.flatMap { error in
            [true, false].compactMap { creating -> VodPanSouFolderListing.FolderMessage? in
                switch VodPanSouSaveText.folderVerdict(error, creating: creating, size: { _ in "" }) {
                case .close: nil
                case .backToTop(let text): .init(text: text)
                case .stay(let text, let unsure): .init(text: text, offersReload: unsure)
                }
            }
        }
        let names = [String(repeating: "a", count: 300), "a/b", ".."].compactMap(VodPanSouDestination.nameProblem).map {
            VodPanSouFolderListing.FolderMessage(text: $0)
        }
        // The next page that could not be read, while it is still open what became of a new folder.
        let both = [FL("没能读到文件夹，请再试一次。"), FL("这个文件夹不见了，已回到最上层。")].compactMap {
            VodPanSouFolderListing(location: "", message: .init(text: "", offersReload: true), nextPageProblem: $0).shown
        }
        return answers + names + [.init(text: FL("先点“新建”，或清空名字。"), isWarning: false)] + both
    }

    /// Also when it fails again before the window was drawn without the sentence.
    @Test func everyFailedNextPageIsSpoken() async throws {
        let shown = ShownListing(), failure = "没能读到文件夹，请再试一次。", hint = "先点“新建”，或清空名字。"
        var said: [String] = []
        let (window, host) = hosted(ListingWindow(shown: shown) { said.append($0) }, width: FlayerMetrics.dialogWidth, height: 560)
        defer { window.close() }
        await settle(host)
        for _ in 0..<2 {
            shown.listing.nextPageProblem = nil
            shown.listing.nextPageProblem = failure
            shown.listing.nextPageFailures += 1
            await settle(host)
        }
        #expect(said == [failure, failure])
        shown.listing.nextPageProblem = nil
        shown.listing.message = .init(text: hint, isWarning: false)
        await settle(host)
        #expect(said == [failure, failure, hint])
    }
    @Observable final class ShownListing { var listing = VodPanSouFolderListing(location: "夸克网盘", reading: .done) }
    private struct ListingWindow: View {
        let shown: ShownListing
        let announce: (String) -> Void
        var body: some View { VodPanSouFolderForm(listing: shown.listing, actions: .init(), announce: announce) }
    }

    /// The page that could not be read is what the window says, in place of the message that waits behind it.
    @Test func theFailedNextPageIsDrawn() throws {
        func drawn(_ message: VodPanSouFolderListing.FolderMessage?, _ problem: String?) throws -> Data {
            let listing = VodPanSouFolderListing(location: "夸克网盘", reading: .done, message: message, nextPageProblem: problem)
            let (window, host) = hosted(VodPanSouFolderForm(listing: listing, actions: .init()), width: FlayerMetrics.dialogWidth, height: 560)
            defer { window.close() }
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return try #require(bitmap.tiffRepresentation)
        }
        let failure = "没能读到文件夹，请再试一次。", hint = VodPanSouFolderListing.FolderMessage(text: "先点“新建”，或清空名字。", isWarning: false)
        let expected = try drawn(.init(text: failure), nil)
        #expect(try drawn(nil, failure) == expected)
        #expect(try drawn(hint, failure) == expected)
        #expect(try drawn(hint, nil) != expected && drawn(nil, nil) != expected)
    }

    /// In German a line may break before “ after a Chinese word or an ellipsis. And who cannot read the Chinese names of QuarkFS's pages
    /// has to find them by their looks, so they stay in one piece.
    @Test(arguments: FlayerL10n.Language.allCases) func linesBreakNeitherBeforeAClosingQuoteNorInsideAPageName(language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            let folder = "夸克网盘/剧集/晴空物语"
            let obstacles: [QuarkFSSaveObstacle] = [.notInstalled, .tooOld, .versionNotSupported, .notRunning, .restartRequired, .disabled, .enabledUnavailable]
            let texts = obstacles.map(VodPanSouSaveText.text) + Self.folderMessages.map(\.text)
                + [VodPanSouSaveText.connectionIsOff, VodPanSouSaveText.connectionNeeded, VodPanSouSaveText.wasSaved(to: folder), VodPanSouSaveText.saved(to: folder)]
            let closing: Set<Character> = language == .de ? ["“"] : ["”", "»", "」", "』"]
            let pages = [.zhHans, .zhHant].contains(language) ? [] : ["组件与账号", "连接概览", "播放器转存"]
            for text in texts {
                let setter = CTFramesetterCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 12)]))
                for width in stride(from: 180.0, through: 520, by: 4) {
                    let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: 1000), transform: nil)
                    let lines = CTFrameGetLines(CTFramesetterCreateFrame(setter, CFRange(), path, nil)) as? [CTLine] ?? []
                    let shown = lines.map { line in
                        let range = CTLineGetStringRange(line)
                        return (text as NSString).substring(with: NSRange(location: range.location, length: range.length)).replacing("\u{2060}", with: "")
                    }
                    let isCut = pages.contains { page in shown.joined().ranges(of: page).count != shown.joined(separator: "\n").ranges(of: page).count }
                    guard isCut || shown.contains(where: { $0.first.map(closing.contains) ?? false }) else { continue }
                    Issue.record("\(language) at \(width): \(shown)")
                    break
                }
            }
        }
    }

    /// The path is as long as the user's folders are deep, and the window is sized for one line of it.
    @Test(arguments: FlayerL10n.Language.allCases) func theRememberedFolderTakesOneLine(language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            for scale in [1, FlayerTextSize.largest.scale] {
                let heights = [nil, "夸克网盘", "夸克网盘/剧集", "夸克网盘/" + Array(repeating: "晴空物语", count: 30).joined(separator: "/")].map { path in
                    var listing = VodPanSouFolderListing(location: "夸克网盘", reading: .done)
                    listing.remembered = path
                    let form = VodPanSouFolderForm(listing: listing, actions: .init()).environment(\.flayerTextScale, scale)
                    return FlayerDialog.hostingView(width: FlayerMetrics.widened(FlayerMetrics.dialogWidth, scale: scale), content: form)
                        .fittingSize.height
                }
                #expect(heights[1] > heights[0] + 10 && heights[2] == heights[1] && heights[3] == heights[1], "\(language) at \(scale): \(heights)")
            }
        }
    }

    /// "Files: 12 files" says it twice.
    @Test(arguments: FlayerL10n.Language.allCases) func theCountOfFilesDoesNotRepeatItsLabel(language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            let label = FL("文件数")
            for value in [FL("\(12) 个"), FL("至少 \(500) 个")] { #expect(!value.localizedCaseInsensitiveContains(label), "\(label): \(value)") }
        }
    }

    /// The window cannot scroll: on a small screen the list gives up rows, so that 存到这里 stays in sight.
    @Test func theFolderListGivesUpRowsOnASmallScreen() {
        let listing = VodPanSouFolderListing(location: "夸克网盘", reading: .done)
        @MainActor func height(_ rows: Int) -> CGFloat {
            FlayerDialog.hostingView(width: FlayerMetrics.dialogWidth, content: VodPanSouFolderForm(listing: listing, actions: .init(), rows: rows))
                .fittingSize.height
        }
        let full = height(VodPanSouFolderForm.listRows)
        #expect(VodPanSouFolderForm.listRows(for: listing, screenHeight: full) == VodPanSouFolderForm.listRows)
        let fewer = VodPanSouFolderForm.listRows(for: listing, screenHeight: full - 40)
        #expect(fewer == VodPanSouFolderForm.listRows - 2 && height(fewer) <= full - 40)
        #expect(VodPanSouFolderForm.listRows(for: listing, screenHeight: 100) == VodPanSouFolderForm.fewestRows)
    }

    @Test func theFolderScrollViewportEndsAtTheBoxBottomAndFirstRowKeepsTopPadding() async throws {
        var listing = VodPanSouFolderListing(location: "夸克网盘", reading: .done)
        listing.folders = (0..<20).map { .init(id: "f\($0)", name: "晴空物语 \($0)") }
        let probe = Titles()
        let (window, host) = hosted(titled(VodPanSouFolderForm(listing: listing, actions: .init()), probe),
                                    width: FlayerMetrics.dialogWidth, height: 640)
        defer { window.close() }
        await settle(host)
        let box = try #require(probe.rect(of: "vodPanSou.folderBox"))
        let viewport = try #require(probe.rect(of: "vodPanSou.folderViewport"))
        let firstRow = try #require(probe.rect(of: "vodPanSou.folderRow.f0"))
        #expect(abs(viewport.maxY - box.maxY) < 0.5, "scroll viewport \(viewport) should end at box bottom \(box)")
        #expect(abs(viewport.minY - box.minY) < 0.5, "scroll viewport \(viewport) should start at box top \(box)")
        #expect(abs((firstRow.minY - box.minY) - FlayerSpace.sm) < 0.5, "first row \(firstRow) should keep \(FlayerSpace.sm)pt top padding inside box \(box)")
        #expect(abs((firstRow.minX - box.minX) - FlayerSpace.sm) < 0.5, "first row \(firstRow) should keep \(FlayerSpace.sm)pt leading padding inside box \(box)")

        // Loading, error and empty states keep their distance to the box edge.
        for reading in [VodPanSouFolderListing.Reading.busy, .failed("读取失败"), .done] {
            let stateProbe = Titles()
            let stateListing = VodPanSouFolderListing(location: "夸克网盘", reading: reading)
            let (stateWindow, stateHost) = hosted(titled(VodPanSouFolderForm(listing: stateListing, actions: .init()), stateProbe),
                                                  width: FlayerMetrics.dialogWidth, height: 640)
            defer { stateWindow.close() }
            await settle(stateHost)
            let stateBox = try #require(stateProbe.rect(of: "vodPanSou.folderBox"))
            let stateContent = try #require(stateProbe.rect(of: "vodPanSou.folderState"))
            #expect(abs((stateContent.minY - stateBox.minY) - FlayerSpace.sm) < 0.5, "\(reading)")
            #expect(abs((stateContent.minX - stateBox.minX) - FlayerSpace.sm) < 0.5, "\(reading)")
        }
    }

    @Test func closingTheFolderSheetWithoutCancelStopsItsInFlightRead() async throws {
        _ = NSApplication.shared
        let service = PanSaveServiceFake()
        let readStarted = PanSaveGate<Void>()
        var cancelledOnResume = false
        var readResumed = false
        var readResumedWaiter: CheckedContinuation<Void, Never>?
        service.onFolders = { parent, page in
            if page == 1 {
                await readStarted.wait()
                cancelledOnResume = Task.isCancelled
                readResumed = true
                readResumedWaiter?.resume()
                readResumedWaiter = nil
            }
            return .panFixture(parent: parent, page: page, names: [], more: true)
        }
        var panel: NSPanel?
        var panelWaiter: CheckedContinuation<NSPanel, Never>?
        let root = try VodPanSouDestination.root(accountID: "account-1")
        let dialog = Task {
            await VodPanSouFolderSheet.choose(root: root, remembered: nil, service: service, window: nil, presented: { shown in
                panel = shown
                panelWaiter?.resume(returning: shown)
                panelWaiter = nil
            })
        }
        let shownPanel: NSPanel = if let panel {
            panel
        } else {
            await withCheckedContinuation { panelWaiter = $0 }
        }
        await readStarted.reached()
        #expect(service.calls == [.folders("0", 1)])

        shownPanel.close()
        let result = await dialog.value
        #expect(result == .cancelled)

        readStarted.open(())
        if !readResumed {
            await withCheckedContinuation { readResumedWaiter = $0 }
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(cancelledOnResume, "closing the folder dialog must cancel its in-flight read task")
        #expect(service.calls == [.folders("0", 1)], "must not continue fetching subsequent pages after close")
    }

    // MARK: Hosting

    private func review() -> VodPanSouSaveReview {
        .init(title: "晴空物语", subtitle: "夸克网盘分享", fileCount: "12 个", totalSize: "8 GB", location: "夸克网盘/剧集", freeSpace: "100 GB")
    }

    private final class KeyWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    private func hosted<Content: View>(_ view: Content, width: CGFloat, height: CGFloat) -> (NSWindow, NSView) {
        let bounds = NSRect(x: 0, y: 0, width: width, height: height)
        let window = KeyWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view.flayerTextScaleRoot().flayerHostedRoot())
        host.sizingOptions = []
        host.frame = bounds
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    /// Where the titles of the buttons are drawn, from the top left corner.
    private final class Titles {
        private var drawn: [String: [CGRect]] = [:]
        func note(_ id: String, _ place: CGRect) { drawn[id, default: []].append(place) }
        func places(of title: String) -> [CGRect] {
            var places: [CGRect] = []
            for place in drawn["flayer.pill.label.\(title)"] ?? [] where !place.isEmpty && !places.contains(place) { places.append(place) }
            return places.sorted { $0.midY < $1.midY }
        }
        func rect(of id: String) -> CGRect? { drawn[id]?.last(where: { !$0.isEmpty }) }
    }

    private func titled(_ view: some View, _ titles: Titles) -> some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) { view }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .coordinateSpace(name: "flayerLayoutProbe")
            .environment(\.flayerLayoutProbe) { titles.note($0, $1) }
    }

    /// SwiftUI answers a click only in a window that is shown; this one is shown far outside every screen.
    private func click(_ place: CGRect, in window: NSWindow, _ host: NSView) async throws {
        if !window.isVisible {
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderBack(nil)
        }
        let point = NSPoint(x: place.midX, y: host.bounds.height - place.midY)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                             pressure: type == .leftMouseDown ? 1 : 0)))
        }
        await settle(host)
    }

    private func settle(_ host: NSView) async {
        for _ in 0..<2 {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async {
                    host.layoutSubtreeIfNeeded()
                    done.resume()
                }
            }
        }
    }

    private func key(_ characters: String, code: UInt16, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                      context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
                                      keyCode: code))
    }

    private func textField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { textField(in: $0) }.first
    }
}
