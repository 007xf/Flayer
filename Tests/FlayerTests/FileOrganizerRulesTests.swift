import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

@Suite("File organizer rules")
struct FileOrganizerRulesTests {
    private typealias Rules = FileOrganizerRules

    // MARK: Enumeration

    @Test func theListingSkipsHiddenItemsPackagesLinksTheQuarantineAndOtherFiles() throws {
        let f = try OrganizerFixture()
        try f.put("A.mkv"); try f.put("Season/B.mkv"); try f.put("Season/B.zh.srt"); try f.put("note.txt"); try f.put(".hidden.mkv")
        try f.fm.createDirectory(at: f.url(OrganizerFS.trash), withIntermediateDirectories: true)
        try f.put(OrganizerFS.trash + "/Q.mkv")
        try f.fm.createDirectory(at: f.url("Pack.app"), withIntermediateDirectories: true)
        try f.put("Pack.app/Inner.mkv")
        try f.fm.createDirectory(at: f.url(".Secret"), withIntermediateDirectories: true)
        try f.put(".Secret/S.mkv")
        try f.fm.createSymbolicLink(at: f.url("Link.mkv"), withDestinationURL: f.url("A.mkv"))
        let found = Rules.listing(root: f.root, recursive: true)
        #expect(found.files.map(\.path) == ["A.mkv", "Season/B.mkv", "Season/B.zh.srt"])
        #expect(found.folders == ["Season"])
        #expect(!found.isTruncated && found.allowsFolders)
    }

    @Test func aSourceThatIsNotRecursiveListsItsTopLevelOnly() throws {
        let f = try OrganizerFixture()
        try f.put("A.mkv"); try f.put("Season/B.mkv")
        let found = Rules.listing(root: f.root, recursive: false)
        #expect(found.files.map(\.path) == ["A.mkv"])
        #expect(found.folders.isEmpty && !found.allowsFolders)
    }

    // MARK: Plan

    private func file(_ path: String) -> Rules.File { .init(path: path) }

    private var episodes: Rules.Listing {
        Rules.Listing(files: [file("Season/Gate E01.mkv"), file("Season/Gate E02.mkv"), file("Season/Gate E02.zh.srt"), file("Season/Gate E02.en.srt"),
                              file("Ring 1.mp4"), file("Stray.srt")])
    }

    @Test func renamingKeepsTheFolderAndTheExtension() {
        let plan = Rules.plan(listing: episodes, checked: ["Ring 1.mp4"], stems: ["Ring 1.mp4": "Ring 01"], destination: .original, followsSubtitles: true)
        #expect(plan == [.init(from: "Ring 1.mp4", to: "Ring 01.mp4", followsVideo: nil)])
    }

    @Test func movingToAFolderKeepsTheName() {
        let plan = Rules.plan(listing: episodes, checked: ["Ring 1.mp4"], stems: [:], destination: .folder("Season"), followsSubtitles: true)
        #expect(plan == [.init(from: "Ring 1.mp4", to: "Season/Ring 1.mp4", followsVideo: nil)])
    }

    @Test func aFollowingSubtitleTakesTheNewNameInPlaceOfTheOldPrefix() {
        let plan = Rules.plan(listing: episodes, checked: ["Season/Gate E02.mkv"], stems: ["Season/Gate E02.mkv": "Gate 2"], destination: .original, followsSubtitles: true)
        #expect(plan.map(\.from) == ["Season/Gate E02.mkv", "Season/Gate E02.zh.srt", "Season/Gate E02.en.srt"])
        #expect(plan.map(\.to) == ["Season/Gate 2.mkv", "Season/Gate 2.zh.srt", "Season/Gate 2.en.srt"])
        #expect(plan.dropFirst().allSatisfy { $0.followsVideo == "Season/Gate E02.mkv" })
        #expect(Rules.rows(of: episodes, followsSubtitles: true).map(\.path) == ["Season/Gate E01.mkv", "Season/Gate E02.mkv", "Ring 1.mp4", "Stray.srt"])
    }

    @Test func subtitlesThatDoNotFollowAreRowsOfTheirOwn() {
        #expect(Rules.rows(of: episodes, followsSubtitles: false).count == 6)
        let plan = Rules.plan(listing: episodes, checked: ["Season/Gate E02.mkv"], stems: ["Season/Gate E02.mkv": "Gate 2"], destination: .original, followsSubtitles: false)
        #expect(plan.map(\.from) == ["Season/Gate E02.mkv"])
    }

    @Test func aRowThatChangesNothingIsLeftOut() {
        #expect(Rules.plan(listing: episodes, checked: ["Ring 1.mp4"], stems: [:], destination: .original, followsSubtitles: true).isEmpty)
        #expect(Rules.plan(listing: episodes, checked: ["Ring 1.mp4"], stems: ["Ring 1.mp4": "  Ring 1 "], destination: .original, followsSubtitles: true).isEmpty)
    }

    @Test func aSubtitleBelongsToTheVideoWithTheLongerNameAndNeverToAPrefix() {
        let listing = Rules.Listing(files: [file("A.mkv"), file("AB.mkv"), file("AB.srt"), file("A.zh.srt"), file("AC.srt")])
        #expect(listing.companions(of: file("AB.mkv")).map(\.path) == ["AB.srt"])
        #expect(listing.companions(of: file("A.mkv")).map(\.path) == ["A.zh.srt"])
        #expect(Rules.rows(of: listing, followsSubtitles: true).map(\.path) == ["A.mkv", "AB.mkv", "AC.srt"])
    }

    @Test func theQuarantinePlanTakesTheFollowingSubtitlesToo() {
        let plan = Rules.quarantinePlan(listing: episodes, checked: ["Season/Gate E02.mkv"], followsSubtitles: true)
        #expect(plan.map(\.from) == ["Season/Gate E02.mkv", "Season/Gate E02.zh.srt", "Season/Gate E02.en.srt"])
        #expect(plan.allSatisfy { $0.to == nil })
    }

    // MARK: Validation

    @Test func theFirstProblemFollowsTheOrderOfTheForm() {
        let two: [Rules.Planned] = [.init(from: "a.mkv", to: "x.mkv", followsVideo: nil), .init(from: "b.mkv", to: "X.mkv", followsVideo: nil)]
        #expect(Rules.firstProblem(names: ["a", ""], plan: two) == .emptyName)
        #expect(Rules.firstProblem(names: ["a/b", ".c"], plan: two) == .illegalCharacter)
        #expect(Rules.firstProblem(names: ["a:b"], plan: []) == .illegalCharacter)
        #expect(Rules.firstProblem(names: [".c", "d"], plan: two) == .leadingDot)
        #expect(Rules.firstProblem(names: ["a", "b"], plan: two) == .duplicateTargets(2))
        let many = (0..<129).map { Rules.Planned(from: "f\($0).mkv", to: "g\($0).mkv", followsVideo: nil) }
        #expect(Rules.firstProblem(names: ["a"], plan: many) == .tooManyFiles)
        #expect(Rules.firstProblem(names: ["a", "b"], plan: Array(many.prefix(128))) == nil)
    }

    @Test func aNameWithOnlySpacesIsEmptyAndTargetsCompareWithoutCaseOrAccentForm() {
        #expect(Rules.problem(inName: "   ") == .emptyName)
        let composed = "\u{00E9}.mkv", decomposed = "e\u{0301}.MKV"
        let plan: [Rules.Planned] = [.init(from: "a", to: composed, followsVideo: nil), .init(from: "b", to: decomposed, followsVideo: nil)]
        #expect(Rules.duplicateCount(plan) == 2)
    }

    @Test func theTextsOfTheProblemsAreTheOnesOfTheSpec() {
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(Rules.Problem.emptyName.text == "名称不能为空")
            #expect(Rules.Problem.illegalCharacter.text == "名称里不能有“/”或“:”")
            #expect(Rules.Problem.leadingDot.text == "名称不能以“.”开头")
            #expect(Rules.Problem.duplicateTargets(3).text == "有 3 个文件会得到同一个名称")
            #expect(Rules.Problem.tooManyFiles.text == "一次最多整理 128 个文件")
        }
    }

    // MARK: Time

    @MainActor @Test func historyDecidesAtTheWidestRowAndOnlyUnfinishedHistoryMakesDoneSecondary() {
        let history = FileOrganizerFixture.history(focusUnfinished: true).history
        guard case .loaded(let rows) = history else {
            Issue.record("The fixture has no history rows")
            return
        }
        guard let unfinished = rows.first(where: { $0.isUnfinished }) else {
            Issue.record("The fixture has no unfinished record")
            return
        }
        let complete = rows.filter { !$0.isUnfinished }
        #expect(!complete.isEmpty)
        #expect(OrganizerHistoryPresentation.doneStyle(history) == .secondary)
        #expect(OrganizerHistoryPresentation.doneStyle(.loaded(complete)) == .prominent)
        #expect(OrganizerHistoryPresentation.doneStyle(.loaded([])) == .prominent)
        #expect(OrganizerHistoryPresentation.doneStyle(.loading) == .prominent)
        #expect(OrganizerHistoryPresentation.doneStyle(.failed("test")) == .prominent)
        #expect(OrganizerHistoryPresentation.actionTitle(unfinished, busy: false) == FL("继续处理"))

        for language in [FlayerL10n.Language.de, .ru] {
            FlayerL10n.$override.withValue(language) {
                let required = OrganizerHistoryPresentation.inlineWidth(rows, scale: 1)
                let single = rows.map { OrganizerHistoryPresentation.inlineWidth([$0], scale: 1) }
                #expect(required == single.max(), "The widest row decides for every history action")
                #expect(required > (single.min() ?? 0), "This fixture exercises unequal row widths")
                #expect(OrganizerHistoryPresentation.inlineWidth(rows, scale: 1.5) > required)
                #expect(OrganizerHistoryPresentation.inlineWidth(Array(rows.reversed()), scale: 1) == required)
            }
        }
    }

    @MainActor @Test(arguments: [FlayerL10n.Language.de, .ru])
    func stackedHistoryRowsFillTheHostedWidth(_ language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            let model = FileOrganizerFixture.history(focusUnfinished: true)
            guard case .loaded(let rows) = model.history, !rows.isEmpty else {
                Issue.record("The fixture has no history rows")
                return
            }
            let page = OrganizerHistoryPage(model: model)
            for offer in LibraryToolsHostedWidthProbe.testWidths {
                let width = LibraryToolsHostedWidthProbe.reportedWidth(of: page.historyRows(rows, inline: false), offered: offer)
                #expect(abs(width - offer) <= 0.5, "The stacked history list reports \(width) pt at a \(offer) pt proposal")
            }
        }
    }

    @MainActor @Test(arguments: [FlayerL10n.Language.de, .ru])
    func quarantinePreviewFitsItsUncutActionsBeforeAndAfterWrapping(_ language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            let page = OrganizerPreviewPage(model: FileOrganizerFixture.quarantinePreview())
            @MainActor func pill(_ title: String) -> CGSize {
                let button = FlayerPillButton(title: title) {}.fixedSize().flayerTextScaleRoot().flayerHostedRoot()
                return NSHostingView(rootView: button).fittingSize
            }
            @MainActor func measured(_ offer: CGFloat) -> CGSize {
                let probe = LibraryToolsHostedWidthProbe(offeredWidth: offer) {
                    HStack(spacing: FlayerSpace.sm) { page.quarantineButtons }
                }
                return NSHostingView(rootView: probe.flayerTextScaleRoot().flayerHostedRoot()).fittingSize
            }

            let back = pill(FL("返回修改")), cancel = pill(FL("取消")), move = pill(FL("移到隔离区"))
            let gap = FlayerSpace.sm
            let pair = cancel.width + gap + move.width
            let narrow = max(back.width, pair) + gap
            let wide = back.width + pair + 3 * gap
            #expect(back.height > 0 && narrow < back.width + pair)
            let inline = measured(wide)
            #expect(abs(inline.height - max(back.height, cancel.height, move.height)) <= 1)
            // The real dialog and a narrower offer, plus a width that fits the pair but never all three.
            for offer in LibraryToolsHostedWidthProbe.testWidths + [narrow] {
                let size = measured(offer)
                #expect(abs(size.width - offer) <= 1)
                if offer < back.width + pair {
                    #expect(size.height >= back.height + gap + max(cancel.height, move.height) - 1,
                            "At \(offer) pt, one row would truncate a quarantine action in \(language)")
                }
            }
        }
    }

    @MainActor @Test(arguments: [FlayerL10n.Language.zhHans, .de])
    func quarantinePreviewBackButtonTextStartsAtTheContentEdge(_ language: FlayerL10n.Language) throws {
        try FlayerL10n.$override.withValue(language) {
            final class Frames: @unchecked Sendable { var values: [String: CGRect] = [:] }
            let frames = Frames()
            let width = FlayerMetrics.dialogWideWidth
            let page = OrganizerPreviewPage(model: FileOrganizerFixture.quarantinePreview())
                .frame(width: width)
                .coordinateSpace(name: "flayerLayoutProbe")
                .environment(\.flayerLayoutProbe) { id, rect in frames.values[id] = rect }
                .flayerTextScaleRoot()
                .flayerHostedRoot()
            let host = NSHostingView(rootView: page)
            let fitting = host.fittingSize
            host.frame = NSRect(origin: .zero, size: CGSize(width: width, height: max(fitting.height, 480)))
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                _ = RunLoop.main.run(mode: .default, before: .distantPast)
            }

            let content = try #require(frames.values["organizer.preview.content"])
            let backLabel = try #require(frames.values["flayer.pill.label.\(FL("返回修改"))"])
            #expect(content.width > 0 && backLabel.width > 0)
            #expect(abs(backLabel.minX - content.minX) <= 1.0,
                    "\(language): back button text starts at \(backLabel.minX) pt instead of content edge \(content.minX) pt")
        }
    }

    @Test func theValidityTextRoundsMinutesUpAndSaysLessThanOneMinute() {
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(Rules.validityText(secondsLeft: 300) == "5 分钟内有效")
            #expect(Rules.validityText(secondsLeft: 240) == "4 分钟内有效")
            #expect(Rules.validityText(secondsLeft: 61) == "2 分钟内有效")
            #expect(Rules.validityText(secondsLeft: 60) == "1 分钟内有效")
            #expect(Rules.validityText(secondsLeft: 59) == "不到 1 分钟内有效")
            #expect(Rules.validityText(secondsLeft: 0) == "不到 1 分钟内有效")
        }
    }

    // MARK: Entry

    @Test func theRowIsOfferedOnlyForOnlineLocalSourcesWithTheSwitchesOn() {
        var on = FlayerPreferences()
        on.vodEnabled = true; on.cinemaEnabled = true; on.fileOrganizerEnabled = true
        func source(_ kind: CinemaSourceKind, online: Bool = true) -> CinemaSource { CinemaSource(kind: kind, name: "n", path: "/x", isOnline: online) }
        #expect(Rules.isOffered(for: source(.localFolder), preferences: on))
        #expect(Rules.isOffered(for: source(.removableVolume), preferences: on))
        #expect(!Rules.isOffered(for: source(.localFolder, online: false), preferences: on))
        for kind in [CinemaSourceKind.mountedShare, .webDAV, .quarkFS, .oneDrive, .googleDrive] {
            #expect(!Rules.isOffered(for: source(kind), preferences: on), "\(kind)")
        }
        let switches: [WritableKeyPath<FlayerPreferences, Bool>] = [\.vodEnabled, \.cinemaEnabled, \.fileOrganizerEnabled]
        for key in switches {
            var p = on
            p[keyPath: key] = false
            #expect(!Rules.isOffered(for: source(.localFolder), preferences: p))
        }
    }
}
