import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// Gives the real list a fixed proposal, but returns its response, not the proposed width.
/// A fixed-width frame around the hosted child would conceal a shrink-wrapped list.
struct LibraryToolsHostedWidthProbe: Layout {
    let offeredWidth: CGFloat

    static let testWidths = [FlayerMetrics.dialogWideWidth - 2 * FlayerSpace.xl - 64,
                             FlayerMetrics.dialogWideWidth - 2 * FlayerSpace.xl]

    @MainActor static func reportedWidth(of list: some View, offered width: CGFloat) -> CGFloat {
        let probe = Self(offeredWidth: width) { list }
            .flayerTextScaleRoot().flayerHostedRoot()
        return NSHostingView(rootView: probe).fittingSize.width
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(ProposedViewSize(width: offeredWidth, height: nil)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(width: offeredWidth, height: nil))
    }
}

@MainActor
@Suite("Offline episodes sheet")
struct OfflineEpisodesSheetTests {
    // MARK: The three shapes of the lists

    @Test func nothingStoredAndNoPolicyIsOneEmptyState() {
        #expect(OfflineEpisodesSheetRules.lists(OfflineEpisodesSheetFixture.empty()) == .empty)
    }

    @Test func onlyAPolicyOrOnlyCopiesShowBothSectionsWithAHintForTheEmptyOne() {
        var policyOnly = OfflineEpisodesSheetFixture.empty()
        policyOnly.series = [OfflineEpisodesSheetFixture.series("a", "晴空物语", count: 2)] // l10n-ignore
        #expect(OfflineEpisodesSheetRules.lists(policyOnly) == .sections(showsSeries: true, showsCopies: true, seriesHint: false, copiesHint: true))
        var copiesOnly = OfflineEpisodesSheetFixture.empty()
        copiesOnly.copies = [OfflineEpisodesSheetFixture.copy(1, name: "时轨之门 第1集", bytes: 1_000)] // l10n-ignore
        #expect(OfflineEpisodesSheetRules.lists(copiesOnly) == .sections(showsSeries: true, showsCopies: true, seriesHint: true, copiesHint: false))
        #expect(OfflineEpisodesSheetRules.lists(OfflineEpisodesSheetFixture.full()) == .sections(showsSeries: true, showsCopies: true, seriesHint: false, copiesHint: false))
    }

    @Test func aRunWithoutAPolicyIsNotAnEmptyState() {
        var running = OfflineEpisodesSheetFixture.empty()
        running.running = "星环战记" // l10n-ignore
        #expect(OfflineEpisodesSheetRules.lists(running) != .empty)
    }

    @Test func theHintsAreTheSpecifiedSentences() {
        FlayerL10n.$override.withValue(.en) {
            #expect(FL("还没有存到本机的集。") == "No episodes are saved on this Mac yet.")
            #expect(FL("还没有开启离线预取的剧。在剧集详情页的“更多”菜单里选“离线预取…”。").contains("Offline Prefetch…"))
        }
    }

    // MARK: Rows

    @Test func aPinnedRowCannotBeDeletedAndADamagedRowCannotPlay() {
        let full = OfflineEpisodesSheetFixture.full()
        let pinned = full.copies[0], plain = full.copies[1], damaged = full.copies[2]
        #expect(pinned.isPinned && !OfflineEpisodesSheetRules.canDelete(pinned))
        #expect(OfflineEpisodesSheetRules.canDelete(plain) && OfflineEpisodesSheetRules.canPlay(plain))
        #expect(!damaged.isPlayable && !OfflineEpisodesSheetRules.canPlay(damaged) && OfflineEpisodesSheetRules.canDelete(damaged))
        var busy = plain; busy.isBusy = true
        #expect(!OfflineEpisodesSheetRules.canDelete(busy))
    }

    @Test func aRowIsNamedByItsLabelThenByTheLibraryThenByTheFallback() {
        #expect(OfflineEpisodesSheetRules.name(label: "时轨之门", libraryTitle: nil) == "时轨之门") // l10n-ignore
        #expect(OfflineEpisodesSheetRules.name(label: nil, libraryTitle: "星环战记 第2集") == "星环战记 第2集") // l10n-ignore
        #expect(OfflineEpisodesSheetRules.name(label: "星环战记", libraryTitle: "星环战记") == "星环战记", "the same name is not said twice") // l10n-ignore
        #expect(OfflineEpisodesSheetRules.name(label: "星环战记", libraryTitle: "第2集") == "星环战记 · 第2集") // l10n-ignore
        #expect(OfflineEpisodesSheetRules.name(label: "  ", libraryTitle: nil) == FL("未记录名称的剧"))
        #expect(OfflineEpisodesSheetRules.name(label: nil, libraryTitle: nil) == FL("未记录名称的剧"))
    }

    @Test func zeroBytesAreWrittenAsANumber() {
        #expect(!OfflineEpisodesSheetRules.bytes(0).lowercased().contains("zero"))
        #expect(OfflineEpisodesSheetRules.bytes(0) == "0 KB", "no English unit word in a Chinese line")
        #expect(OfflineEpisodesSheetRules.bytes(-5) == OfflineEpisodesSheetRules.bytes(0))
    }

    @Test func theSpaceLinesNameTheSizes() {
        let data = OfflineEpisodesSheetFixture.full()
        let used = OfflineEpisodesSheetRules.bytes(data.usedBytes), quota = OfflineEpisodesSheetRules.bytes(data.quotaBytes)
        #expect(OfflineEpisodesSheetRules.usedLine(data) == FL("已用 \(verbatim: used)，上限 \(verbatim: quota)"))
        #expect(OfflineEpisodesSheetRules.fraction(data) > 0 && OfflineEpisodesSheetRules.fraction(data) < 1)
        var unknown = data; unknown.freeBytes = nil
        #expect(OfflineEpisodesSheetRules.pinnedLine(unknown).contains("—"))
        var over = data; over.usedBytes = over.quotaBytes * 2
        #expect(OfflineEpisodesSheetRules.fraction(over) == 1)
        var none = data; none.quotaBytes = 0
        #expect(OfflineEpisodesSheetRules.fraction(none) == 0)
    }

    @Test(arguments: [FlayerL10n.Language.de, .ru])
    func positiveSizesInTheSpaceAndCopyRowsUseTheInterfaceLocale(_ language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            let fixture = OfflineEpisodesSheetFixture.full()
            let used = OfflineEpisodesSheetRules.bytes(fixture.usedBytes)
            #expect(used == FlayerFileFacts.size(Int64(fixture.usedBytes)))
            #expect(used.contains("6,2"))
            #expect(!used.contains("6.2"))
            #expect(used.contains(language == .de ? "GB" : "ГБ"))
            #expect(OfflineEpisodesSheetRules.usedLine(fixture).contains(used))
            for copy in fixture.copies {
                #expect(OfflineEpisodesSheetRules.bytes(copy.bytes) == FlayerFileFacts.size(Int64(copy.bytes)))
            }
        }
    }

    @Test(arguments: [FlayerL10n.Language.de, .ru])
    func everyOfflineListUsesOneFitAndOneSetOfActionColumns(_ language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            let fixture = OfflineEpisodesSheetFixture.full()
            let rows = fixture.copies
            let columns = OfflineEpisodesSheetRules.copyColumns(rows, scale: 1)
            let required = OfflineEpisodesSheetRules.copyInlineWidth(rows, columns: columns, scale: 1)
            let rowWidths = rows.map { OfflineEpisodesSheetRules.copyInlineWidth([$0], columns: columns, scale: 1) }
            #expect(required == rowWidths.max())
            #expect(required > (rowWidths.min() ?? 0), "The short and long rows exercise the conflicting proposals")
            #expect(columns == OfflineEpisodesSheetRules.copyColumns(Array(rows.reversed()), scale: 1))
            #expect(columns.play != nil, "Playable rows reserve a shared Play column")
            #expect(OfflineEpisodesSheetRules.copyColumns(rows.filter { !$0.isPlayable }, scale: 1).play == nil)
            #expect(columns.pin >= LibraryToolsRowFitting.compactPillWidth([FL("固定")], scale: 1))
            #expect(columns.pin >= LibraryToolsRowFitting.compactPillWidth([FL("取消固定")], scale: 1))
            #expect(LibraryToolsInlineList.candidateWidth(required: required, proposed: required - 1) == required)
            #expect(LibraryToolsInlineList.candidateWidth(required: required, proposed: required + 1) == required + 1)

            let series = fixture.series
            let seriesWidth = OfflineEpisodesSheetRules.seriesInlineWidth(series, scale: 1)
            #expect(seriesWidth == series.map { OfflineEpisodesSheetRules.seriesInlineWidth([$0], scale: 1) }.max())
            var busy = series
            busy[0].isBusy = true
            #expect(OfflineEpisodesSheetRules.seriesInlineWidth(busy, scale: 1) > seriesWidth)
        }
    }

    @Test func theActualFittingLayoutSwitchesBothRowsAtTheSameWidth() {
        func laidOutHeight(width: CGFloat) -> CGFloat {
            let list = ViewThatFits(in: .horizontal) {
                LibraryToolsInlineList(requiredWidth: 200) {
                    VStack(spacing: 0) {
                        Color.clear.frame(height: 20)
                        Color.clear.frame(height: 20)
                    }
                }
                VStack(spacing: 0) {
                    Color.clear.frame(height: 36)
                    Color.clear.frame(height: 36)
                }
            }
            return NSHostingView(rootView: list.frame(width: width)).fittingSize.height
        }

        #expect(laidOutHeight(width: 210) == 40, "Both use the inline height")
        #expect(laidOutHeight(width: 190) == 72, "Both use the stacked height, never just one row")
    }

    @Test(arguments: [FlayerL10n.Language.de, .ru])
    func copyCardFitFillsTheSheetAcrossTheWrapBoundary(_ language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            let fixture = OfflineEpisodesSheetFixture.full()
            let sheet = OfflineEpisodesSheetBody(model: OfflineEpisodesSheetModel(fixture: fixture), close: {})
            let columns = OfflineEpisodesSheetRules.copyColumns(fixture.copies, scale: 1)
            let inline = OfflineEpisodesSheetRules.copyInlineWidth(fixture.copies, columns: columns, scale: 1)
            let wrapped = floor(inline) - 1
            #expect(wrapped > columns.width && wrapped < inline)
            // Measure the painted scroll viewport, not just its child. The last two offers straddle the actual row switch.
            for offer in LibraryToolsHostedWidthProbe.testWidths + [wrapped, ceil(inline) + 1] {
                let card = sheet.copyCard(measuredHeight: FlayerLocal<CGFloat>(0), scale: 1)
                let width = LibraryToolsHostedWidthProbe.reportedWidth(of: card, offered: offer)
                #expect(abs(width - offer) <= 0.5, "The episodes card reports \(width) pt at a \(offer) pt proposal")
            }
        }
    }

    @Test(arguments: [FlayerL10n.Language.de, .ru])
    func stackedCopyRowsFillTheHostedWidth(_ language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            let fixture = OfflineEpisodesSheetFixture.full()
            #expect(!fixture.copies.isEmpty)
            let sheet = OfflineEpisodesSheetBody(model: OfflineEpisodesSheetModel(fixture: fixture), close: {})
            for offer in LibraryToolsHostedWidthProbe.testWidths {
                let width = LibraryToolsHostedWidthProbe.reportedWidth(of: sheet.stackedCopyRows, offered: offer)
                #expect(abs(width - offer) <= 0.5, "The stacked copies list reports \(width) pt at a \(offer) pt proposal")
            }
        }
    }

    @Test(arguments: [FlayerL10n.Language.de, .ru])
    func stackedSeriesRowsFillTheHostedWidth(_ language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            let fixture = OfflineEpisodesSheetFixture.full()
            #expect(!fixture.series.isEmpty)
            let sheet = OfflineEpisodesSheetBody(model: OfflineEpisodesSheetModel(fixture: fixture), close: {})
            for offer in LibraryToolsHostedWidthProbe.testWidths {
                let width = LibraryToolsHostedWidthProbe.reportedWidth(of: sheet.stackedSeriesRows, offered: offer)
                #expect(abs(width - offer) <= 0.5, "The stacked series list reports \(width) pt at a \(offer) pt proposal")
            }
        }
    }

    @Test func aBusyStoreIsExplainedAndOtherErrorsUseTheirOwnText() {
        #expect(OfflineEpisodesSheetRules.unavailableMessage(OfflineEpisodeError.busy) == FL("另一个 Flayer 正在使用离线剧集。请关闭它后重试。"))
        #expect(OfflineEpisodesSheetRules.unavailableMessage(OfflineEpisodeError.storeUnavailable) == OfflineEpisodeError.storeUnavailable.errorDescription)
        if case .unavailable(let text) = OfflineEpisodesSheetFixture.unavailable().phase { #expect(text == FL("另一个 Flayer 正在使用离线剧集。请关闭它后重试。")) }
        else { Issue.record("the fixture is not the unavailable page") }
    }

    // MARK: The model: deleting goes through the confirmation

    @MainActor private final class Calls {
        var removed: [OfflineEpisodeIdentity] = []
        var pinned: [(Bool, OfflineEpisodeIdentity)] = []
        var played: [OfflineEpisodeIdentity] = []
        var loads = 0
        var failRemove: OfflineEpisodeError?
    }

    private func model(_ calls: Calls, data: OfflineEpisodesSheetData = OfflineEpisodesSheetFixture.full(), close: @escaping () -> Void = {}) -> OfflineEpisodesSheetModel {
        let model = OfflineEpisodesSheetModel(backend: OfflineEpisodesBackend(
            load: { calls.loads += 1; return data },
            stopRunning: {}, disablePrefetch: { _ in },
            setPinned: { calls.pinned.append(($0, $1)) },
            remove: { if let error = calls.failRemove { throw error }; calls.removed.append($0) },
            play: { calls.played.append($0) },
            sleep: { _ in }), finish: close)
        return model
    }

    @Test func deletingAsksFirstAndRemovesOnlyOnConfirm() async {
        let calls = Calls()
        let sheet = model(calls)
        await sheet.load()
        let target = sheet.data.copies[1]
        sheet.askDelete(target.id)
        #expect(sheet.data.confirming == target && calls.removed.isEmpty, "the confirmation page, nothing deleted yet")
        sheet.cancelDelete()
        #expect(sheet.data.confirming == nil && calls.removed.isEmpty)
        sheet.askDelete(target.id)
        await sheet.confirmDelete()
        #expect(calls.removed == [target.identity] && sheet.data.confirming == nil)
        #expect(calls.loads >= 2, "the lists are read again after the write")
    }

    @Test func aPinnedRowDoesNotEvenAsk() async {
        let calls = Calls()
        let sheet = model(calls)
        await sheet.load()
        sheet.askDelete(sheet.data.copies[0].id)
        #expect(sheet.data.confirming == nil)
        await sheet.confirmDelete()
        #expect(calls.removed.isEmpty)
    }

    @Test func aFailedDeleteStaysOnTheRowWithItsReason() async {
        let calls = Calls()
        calls.failRemove = .pinnedOrPlaying
        let sheet = model(calls)
        await sheet.load()
        let target = sheet.data.copies[1]
        sheet.askDelete(target.id)
        await sheet.confirmDelete()
        #expect(sheet.data.copies.first { $0.id == target.id }?.error == OfflineEpisodeError.pinnedOrPlaying.errorDescription)
        #expect(sheet.data.copies.first { $0.id == target.id }?.isBusy == false)
    }

    @Test func pinningFlipsTheStateAndAPlayableRowPlaysThenClosesTheSheet() async {
        let calls = Calls()
        var closed = 0
        let sheet = model(calls, close: { closed += 1 })
        await sheet.load()
        await sheet.togglePin(sheet.data.copies[1].id)
        await sheet.togglePin(sheet.data.copies[0].id)
        #expect(calls.pinned.map(\.0) == [true, false], "a pinned row is unpinned")
        await sheet.play(sheet.data.copies[2].id)
        #expect(calls.played.isEmpty && closed == 0, "a damaged copy does not play")
        await sheet.play(sheet.data.copies[1].id)
        #expect(calls.played == [sheet.data.copies[1].identity] && closed == 1)
    }

    @Test func aStoreThatCannotBeOpenedShowsTheRetryPageThenLoads() async {
        let calls = Calls()
        var failing = true
        let sheet = OfflineEpisodesSheetModel(backend: OfflineEpisodesBackend(
            load: { if failing { throw OfflineEpisodeError.busy }; return OfflineEpisodesSheetFixture.empty() },
            stopRunning: {}, disablePrefetch: { _ in }, setPinned: { _, _ in }, remove: { _ in }, play: { _ in }, sleep: { _ in }))
        _ = calls
        await sheet.load()
        #expect(sheet.data.phase == .unavailable(OfflineEpisodesSheetRules.unavailableMessage(OfflineEpisodeError.busy)))
        failing = false
        await sheet.retry()
        #expect(sheet.data.phase == .ready)
    }

    @Test func theDeleteButtonTitlesAreTheContextKeyNotTheBareWord() {
        FlayerL10n.$override.withValue(.en) { #expect(FL("删除", context: "offline copy") == "Delete") }
        FlayerL10n.$override.withValue(.de) { #expect(FL("删除", context: "offline copy") == "Löschen") }
    }

    @Test func stopPrefetchGuardsConcurrentCallsAndQuietReloadPreservesBusyState() async {
        var disableCount = 0
        var resumeDisable: CheckedContinuation<Void, Never>?
        let initial = OfflineEpisodesSheetFixture.full()
        let seriesID = initial.series[0].id
        let sheet = OfflineEpisodesSheetModel(backend: OfflineEpisodesBackend(
            load: { initial },
            stopRunning: {},
            disablePrefetch: { _ in
                disableCount += 1
                await withCheckedContinuation { resumeDisable = $0 }
            },
            setPinned: { _, _ in },
            remove: { _ in },
            play: { _ in },
            sleep: { _ in }
        ))
        await sheet.load()

        let first = Task { await sheet.stopPrefetch(seriesID) }
        await Task.yield()
        // A second concurrent tap while busy must be ignored.
        await sheet.stopPrefetch(seriesID)
        #expect(disableCount == 1, "stopPrefetch must ignore concurrent clicks while already busy")

        // A background quiet reload while stopPrefetch is running must preserve the row's busy state.
        await sheet.load(quiet: true)
        #expect(sheet.data.series.first { $0.id == seriesID }?.isBusy == true, "quiet reload must not clear an in-flight row's busy state")

        resumeDisable?.resume()
        await first.value
        #expect(sheet.data.series.first { $0.id == seriesID }?.isBusy == false)
    }
}
