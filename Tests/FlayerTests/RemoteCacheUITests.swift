import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import Flayer

private func makePreviewImage() -> CGImage {
    let context = CGContext(
        data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    return context.makeImage()!
}

/// Deterministic clock for testing `ScrubberPreviewTransition` debounce without real waiting.
@MainActor
private final class ManualPreviewClock {
    struct Entry {
        let id: UUID
        let deadline: TimeInterval
        let action: @MainActor () -> Void
    }

    private(set) var now: TimeInterval = 0
    private var entries: [Entry] = []
    private(set) var scheduledDelays: [TimeInterval] = []
    private(set) var cancelledCount = 0

    var scheduler: ScrubberPreviewTransition.Scheduler {
        { [weak self] delay, action in
            guard let self else { return ScrubberPreviewTransition.ScheduledTimer {} }
            let id = UUID()
            self.scheduledDelays.append(delay)
            self.entries.append(Entry(id: id, deadline: self.now + delay, action: action))
            return ScrubberPreviewTransition.ScheduledTimer { [weak self] in
                guard let self else { return }
                if let idx = self.entries.firstIndex(where: { $0.id == id }) {
                    self.entries.remove(at: idx)
                    self.cancelledCount += 1
                }
            }
        }
    }

    func advance(by delta: TimeInterval) {
        now += delta
        while let idx = entries.firstIndex(where: { $0.deadline <= now + 1e-9 }) {
            let entry = entries.remove(at: idx)
            entry.action()
        }
    }

    var pendingCount: Int { entries.count }
}

// MARK: - Section 5: Remote video cache settings

@MainActor
@Suite("Remote video cache settings UI")
struct RemoteCacheSettingsUITests {
    private static let gib = RemoteCacheSettingsDisplay.gib

    @Test func usageRowStatesFormatTextProgressAndVoiceOver() {
        FlayerL10n.$override.withValue(.zhHans) {
            let unknown = RemoteCacheSettingsDisplay(isEnabled: true, capacityBytes: 8 * Self.gib, usage: .unknown)
            #expect(unknown.usageText == "正在计算…")
            #expect(unknown.usageFraction == nil)
            #expect(unknown.usageAccessibilityLabel == "已使用，正在计算…")
            #expect(!unknown.canClear)

            let empty = RemoteCacheSettingsDisplay(isEnabled: true, capacityBytes: 8 * Self.gib, usage: .empty)
            #expect(empty.usageText == "没有缓存")
            #expect(empty.usageFraction == nil)
            #expect(empty.usageAccessibilityLabel == "已使用，没有缓存")
            #expect(!empty.canClear)

            let single = RemoteCacheSettingsDisplay(isEnabled: true, capacityBytes: 8 * Self.gib, usage: .used(bytes: 512 * 1024 * 1024, videos: 1))
            #expect(single.usageText == "\(FlayerFileFacts.memorySize(512 * 1024 * 1024)) / \(FlayerFileFacts.memorySize(8 * Self.gib)) · 1 个视频")
            #expect(single.usageAccessibilityLabel == "已使用，\(FlayerFileFacts.memorySize(512 * 1024 * 1024)) / \(FlayerFileFacts.memorySize(8 * Self.gib))，1 个视频")
            #expect(single.canClear)

            let usedBytes = FlayerRenderSurfaces.networkDefaultUsedBytes
            let used = RemoteCacheSettingsDisplay(isEnabled: true, capacityBytes: 8 * Self.gib, usage: .used(bytes: usedBytes, videos: 14))
            #expect(used.usageText == "3.2 GB / 8 GB · 14 个视频")
            #expect(used.usageAccessibilityLabel == "已使用，3.2 GB / 8 GB，14 个视频")
            #expect(used.usageFraction == Double(usedBytes) / Double(8 * Self.gib))
            #expect(abs((used.usageFraction ?? 0) - 0.4) < 0.001)
            #expect(used.canClear)

            let fullBytes = FlayerRenderSurfaces.networkFullUsedBytes
            let full = RemoteCacheSettingsDisplay(isEnabled: true, capacityBytes: 8 * Self.gib, usage: .used(bytes: fullBytes, videos: 18))
            #expect(full.usageText == "7.9 GB / 8 GB · 18 个视频")
            #expect(full.usageFraction == Double(fullBytes) / Double(8 * Self.gib))
            #expect(abs((full.usageFraction ?? 0) - 0.9875) < 0.001)
            #expect(full.canClear)

            let offEmpty = RemoteCacheSettingsDisplay(isEnabled: false, capacityBytes: 8 * Self.gib, usage: .empty)
            #expect(offEmpty.usageText == "没有缓存")
            #expect(!offEmpty.canClear)

            let offWithBytes = RemoteCacheSettingsDisplay(isEnabled: false, capacityBytes: 8 * Self.gib, usage: .used(bytes: 1_610_612_736, videos: 3))
            #expect(offWithBytes.canClear, "turning off caching does not delete cached bytes, so Clear remains enabled")
            #expect(offWithBytes.usageFraction != nil)
        }

        // English singular vs plural check
        FlayerL10n.$override.withValue(.en) {
            let usedBytes = FlayerRenderSurfaces.networkDefaultUsedBytes
            let one = RemoteCacheSettingsDisplay(isEnabled: true, capacityBytes: 8 * Self.gib, usage: .used(bytes: usedBytes, videos: 1))
            let many = RemoteCacheSettingsDisplay(isEnabled: true, capacityBytes: 8 * Self.gib, usage: .used(bytes: usedBytes, videos: 14))
            #expect(one.usageText == "3.2 GB / 8 GB · 1 video")
            #expect(many.usageText == "3.2 GB / 8 GB · 14 videos")
            #expect(one.usageAccessibilityLabel == "Used, 3.2 GB / 8 GB, 1 video")
            #expect(many.usageAccessibilityLabel == "Used, 3.2 GB / 8 GB, 14 videos")
        }
    }

    @Test func usedAndCapShareOneBinaryFormatterAcrossEveryChoiceAndCustomCap() {
        let caps: [Int64] = RemoteCacheSettingsDisplay.standardCapacityChoices + [1 * Self.gib, 64 * Self.gib, 512 * 1024 * 1024]
        for language in [FlayerL10n.Language.zhHans, .en, .de, .ru, .fr, .ja] {
            FlayerL10n.$override.withValue(language) {
                for cap in caps {
                    let full = RemoteCacheSettingsDisplay(isEnabled: true, capacityBytes: cap, usage: .used(bytes: cap, videos: 4))
                    let expectedSize = FlayerFileFacts.memorySize(cap)
                    // used == cap shows identical numbers on both sides and fraction == 1.0
                    let parts = full.usageText.components(separatedBy: " / ")
                    #expect(parts.count == 2, "\(language.rawValue) cap \(cap): \(full.usageText)")
                    let usedShown = parts[0]
                    let capShown = parts[1].components(separatedBy: " · ").first ?? ""
                    #expect(usedShown == expectedSize && capShown == expectedSize, "\(language.rawValue): \(full.usageText)")
                    #expect(full.usageFraction == 1.0)
                    // Picker label for this cap equals the cap text in the usage row
                    let pickerLabel = full.capacityItems.first(where: { $0.0 == cap })?.1
                    #expect(pickerLabel == expectedSize, "\(language.rawValue) picker \(String(describing: pickerLabel)) vs \(expectedSize)")
                    // Alert informative text uses the exact same binary size string
                    #expect(full.clearAlertInformative.contains(expectedSize), "\(language.rawValue) alert: \(full.clearAlertInformative)")
                }
            }
        }
    }

    @Test func capacityPickerOffersSpecFiveAndPreservesCustomStoredValuesUntilChanged() {
        FlayerL10n.$override.withValue(.zhHans) {
            let standard = RemoteCacheSettingsDisplay(isEnabled: true, capacityBytes: 8 * Self.gib, usage: .empty)
            #expect(standard.capacityItems.map(\.0) == [2, 4, 8, 16, 32].map { Int64($0) * Self.gib })
            #expect(standard.capacityItems.map(\.1) == ["2 GB", "4 GB", "8 GB", "16 GB", "32 GB"])

            // Stored value from backend's 1 GiB or 64 GiB choices stays visible as-is.
            let oneGB = RemoteCacheSettingsDisplay(isEnabled: true, capacityBytes: 1 * Self.gib, usage: .empty)
            #expect(oneGB.capacityItems.map(\.0) == [1, 2, 4, 8, 16, 32].map { Int64($0) * Self.gib })
            #expect(oneGB.capacityItems.first?.1 == "1 GB")

            let sixtyFourGB = RemoteCacheSettingsDisplay(isEnabled: true, capacityBytes: 64 * Self.gib, usage: .empty)
            #expect(sixtyFourGB.capacityItems.map(\.0) == [2, 4, 8, 16, 32, 64].map { Int64($0) * Self.gib })
            #expect(sixtyFourGB.capacityItems.last?.1 == "64 GB")

            // Arbitrary non-GiB byte value is formatted with FlayerFileFacts.memorySize and inserted in order.
            // The value is spelled once as Int64: inside #expect a bare integer literal is not inferred as Int64, and the
            // comparison with the Int64 item then fails although both sides print the same number.
            let customBytes: Int64 = 512 * 1024 * 1024
            let custom = RemoteCacheSettingsDisplay(isEnabled: true, capacityBytes: customBytes, usage: .empty)
            #expect(custom.capacityItems.first?.0 == customBytes)
            #expect(custom.capacityItems.first?.1 == FlayerFileFacts.memorySize(customBytes))

            // Changing to a standard choice replaces the out-of-range value.
            let controller = RemoteCacheSettingsController(
                environment: .standIn(enabled: true, capacityBytes: 64 * Self.gib, usage: .empty)
            )
            #expect(controller.display.capacityItems.count == 6)
            controller.capacityBytes = 16 * Self.gib
            #expect(controller.display.capacityItems.count == 5)
            #expect(controller.capacityBytes == 16 * Self.gib)
        }
    }

    @Test func clearFlowConfirmsClearsAndShowsNoteAndIsDisabledWhenEmpty() async {
        await FlayerL10n.$override.withValue(.zhHans) {
            // Disabled at 0
            var confirmCalls = 0
            var clearCalls = 0
            let emptyController = RemoteCacheSettingsController(environment: RemoteCacheSettingsEnvironment(
                initialEnabled: true,
                initialCapacityBytes: 8 * Self.gib,
                seededUsage: .empty,
                clearCache: { clearCalls += 1; return (0, 0) },
                confirmClear: { _, _ in confirmCalls += 1; return true }
            ))
            #expect(!emptyController.display.canClear)
            let clearedEmpty = await emptyController.requestClear()
            #expect(!clearedEmpty && confirmCalls == 0 && clearCalls == 0 && !emptyController.display.clearedNotice)

            // Cancelled alert keeps usage and shows no cleared note
            var capturedTitle = ""
            var capturedInfo = ""
            let seededBytes = FlayerRenderSurfaces.networkDefaultUsedBytes
            let cancelController = RemoteCacheSettingsController(environment: RemoteCacheSettingsEnvironment(
                initialEnabled: true,
                initialCapacityBytes: 8 * Self.gib,
                seededUsage: .used(bytes: seededBytes, videos: 14),
                clearCache: { clearCalls += 1; return (0, 0) },
                confirmClear: { title, info in capturedTitle = title; capturedInfo = info; return false }
            ))
            let cancelled = await cancelController.requestClear()
            #expect(!cancelled && clearCalls == 0)
            #expect(capturedTitle == "清除网络视频缓存？")
            #expect(capturedInfo == "将删除 3.2 GB 已缓存的视频片段。正在播放的视频不受影响；以后再打开时会重新下载。")
            #expect(cancelController.usage == .used(bytes: seededBytes, videos: 14))
            #expect(!cancelController.display.clearedNotice)

            // Accepted alert clears cache, updates usage to empty, disables button, shows note
            let acceptController = RemoteCacheSettingsController(environment: RemoteCacheSettingsEnvironment(
                initialEnabled: true,
                initialCapacityBytes: 8 * Self.gib,
                seededUsage: .used(bytes: seededBytes, videos: 14),
                clearCache: { clearCalls += 1; return (0, 0) },
                confirmClear: { _, _ in true }
            ))
            let accepted = await acceptController.requestClear()
            #expect(accepted && clearCalls == 1)
            #expect(acceptController.usage == .empty)
            #expect(!acceptController.display.canClear)
            #expect(acceptController.display.clearedNotice)
        }
    }

    @Test func asyncRefreshMovesUnknownToUsedAndBack() async {
        var returned = (bytes: Int64(2_400_000_000), videos: 6)
        let controller = RemoteCacheSettingsController(environment: RemoteCacheSettingsEnvironment(
            initialEnabled: true,
            initialCapacityBytes: 8 * Self.gib,
            seededUsage: nil,
            fetchUsage: { returned }
        ))
        #expect(controller.usage == .unknown)
        #expect(!controller.display.canClear)
        await controller.refreshOnAppear()
        #expect(controller.usage == .used(bytes: 2_400_000_000, videos: 6))
        #expect(controller.display.canClear)

        returned = (0, 0)
        await controller.refresh()
        #expect(controller.usage == .empty)
    }

    @Test func networkPaneSearchKeywordsMatchCacheQueries() {
        for query in ["缓存", "网络视频", "cache"] {
            #expect(FlayerSettingsPane.matching(query).contains(.network), "query \(query) must find .network")
            #expect(FlayerSettingsPage.matching(query).contains(.pane(.network)), "sidebar query \(query) must find .network")
        }
    }
}

// MARK: - Section 5.3: Timeline cached ranges merge

@MainActor
@Suite("Timeline cached ranges merging")
struct ScrubberTimelineRangesTests {
    @Test func cachedRangesMergeWithBufferedOnlyForMatchingPersistentGeneration() {
        let status = RemoteCacheItemStatus()
        let buffered: [ClosedRange<Double>] = [10...20, 50...60]

        // Inactive status: unchanged buffered ranges
        #expect(ScrubberTimelineRanges.displayedBufferedRanges(buffered: buffered, cacheStatus: status, itemIdentity: 7, duration: 100) == buffered)

        // Active persistent status with matching generation: merged without modifying buffered
        status.begin(generation: 7, totalLength: 1000, persistent: true)
        status.update(generation: 7, coveredRanges: [0..<50, 180..<300, 600..<650], progress: RemoteCacheProgress(bytesPresent: 220, totalLength: 1000, bytesPerSecond: 0))
        let merged = ScrubberTimelineRanges.displayedBufferedRanges(buffered: buffered, cacheStatus: status, itemIdentity: 7, duration: 100)
        #expect(merged == [0...5, 10...30, 50...65])
        #expect(buffered == [10...20, 50...60], "input buffered ranges are never mutated")

        // Generation mismatch (stale status from previous item): ignored
        #expect(ScrubberTimelineRanges.displayedBufferedRanges(buffered: buffered, cacheStatus: status, itemIdentity: 8, duration: 100) == buffered)
        #expect(ScrubberTimelineRanges.displayedBufferedRanges(buffered: buffered, cacheStatus: status, itemIdentity: nil, duration: 100) == buffered)

        // Non-persistent (history recording off): ignored
        status.begin(generation: 9, totalLength: 1000, persistent: false)
        status.update(generation: 9, coveredRanges: [0..<500], progress: RemoteCacheProgress(bytesPresent: 500, totalLength: 1000, bytesPerSecond: 0))
        #expect(ScrubberTimelineRanges.displayedBufferedRanges(buffered: buffered, cacheStatus: status, itemIdentity: 9, duration: 100) == buffered)
    }
}

// MARK: - Section 7: Hover preview transition state machine

@MainActor
@Suite("Seek-bar hover preview transition state machine")
struct ScrubberPreviewTransitionTests {
    @Test func metricsMatchSpecDimensions() {
        #expect(FlayerMetrics.scrubPreviewWidth == 180)
        #expect(FlayerMetrics.scrubPreviewShortHeight == 30)
        #expect(FlayerMetrics.scrubPreviewTallHeight == 128)
        #expect(ScrubberPreviewTransition.shrinkDelay == 0.12)
        #expect(ScrubberPreviewTransition.dimmedOpacity == 0.5)
    }

    @Test func shortToTallAnimatesWithQuickCurveAndReduceMotionRemovesAnimation() {
        let clock = ManualPreviewClock()
        let transition = ScrubberPreviewTransition(item: "item:1", schedule: clock.scheduler)
        let img = makePreviewImage()

        #expect(!transition.isTall && transition.bubbleHeight == 30 && transition.displayedImage == nil && transition.imageOpacity == 0)

        transition.receive(image: img, forItem: "item:1", reduceMotion: false)
        #expect(transition.isTall && transition.bubbleHeight == 128)
        #expect(transition.displayedImage === img && transition.imageOpacity == 1)
        #expect(transition.lastAnimation != nil, "short -> tall uses FlayerMotion.quick when Reduce Motion is off")

        // Reduce Motion removes height/fade animation
        let reduced = ScrubberPreviewTransition(item: "item:1", schedule: clock.scheduler)
        reduced.receive(image: img, forItem: "item:1", reduceMotion: true)
        #expect(reduced.isTall && reduced.displayedImage === img && reduced.lastAnimation == nil)
    }

    @Test func tallToShortWaits120MsWhileDimmingOldPictureTo50PercentThenShrinks() {
        let clock = ManualPreviewClock()
        let transition = ScrubberPreviewTransition(item: "item:1", schedule: clock.scheduler)
        let img = makePreviewImage()

        transition.receive(image: img, forItem: "item:1", reduceMotion: false)
        #expect(transition.isTall && transition.imageOpacity == 1)

        // Hover moves to uncached region -> enters 120 ms debounce, keeps old picture at 50 %
        transition.receive(image: nil, forItem: "item:1", reduceMotion: false)
        #expect(transition.isTall && transition.bubbleHeight == 128)
        #expect(transition.isPendingShrink)
        #expect(transition.displayedImage === img)
        #expect(transition.imageOpacity == 0.5)
        #expect(clock.scheduledDelays == [0.12] && clock.pendingCount == 1)

        // Another nil during debounce does not reschedule/reset the 120 ms timer
        clock.advance(by: 0.06)
        transition.receive(image: nil, forItem: "item:1", reduceMotion: false)
        #expect(clock.scheduledDelays == [0.12] && transition.isTall && transition.imageOpacity == 0.5)

        // At 119 ms still tall and dimmed
        clock.advance(by: 0.059)
        #expect(transition.isTall && transition.isPendingShrink && transition.displayedImage === img)

        // Crossing 120 ms shrinks to short with quick animation
        clock.advance(by: 0.002)
        #expect(!transition.isTall && transition.bubbleHeight == 30)
        #expect(!transition.isPendingShrink && transition.displayedImage == nil && transition.imageOpacity == 0)
        #expect(transition.lastAnimation != nil)

        // With Reduce Motion, tall -> short after 120 ms has nil animation
        let reduced = ScrubberPreviewTransition(item: "item:1", schedule: clock.scheduler)
        reduced.receive(image: img, forItem: "item:1", reduceMotion: true)
        reduced.receive(image: nil, forItem: "item:1", reduceMotion: true)
        clock.advance(by: 0.12)
        #expect(!reduced.isTall && reduced.lastAnimation == nil)
    }

    @Test func newPictureWithinDebounceWindowSwapsWithoutShrinking() {
        let clock = ManualPreviewClock()
        let transition = ScrubberPreviewTransition(item: "item:1", schedule: clock.scheduler)
        let img1 = makePreviewImage(), img2 = makePreviewImage()

        transition.receive(image: img1, forItem: "item:1", reduceMotion: false)
        transition.receive(image: nil, forItem: "item:1", reduceMotion: false)
        #expect(transition.isPendingShrink && transition.imageOpacity == 0.5)

        clock.advance(by: 0.08)
        transition.receive(image: img2, forItem: "item:1", reduceMotion: false)
        #expect(transition.isTall && transition.bubbleHeight == 128)
        #expect(!transition.isPendingShrink)
        #expect(transition.displayedImage === img2 && transition.imageOpacity == 1)
        #expect(clock.cancelledCount == 1 && clock.pendingCount == 0)

        // Advancing past original 120 ms does not shrink
        clock.advance(by: 0.2)
        #expect(transition.isTall && transition.displayedImage === img2)
    }

    @Test func itemChangeResetsToShortWithoutAnimationAndDropsOldItemPictures() {
        let clock = ManualPreviewClock()
        let transition = ScrubberPreviewTransition(item: "item:1", schedule: clock.scheduler)
        let img1 = makePreviewImage(), img2 = makePreviewImage()

        transition.receive(image: img1, forItem: "item:1", reduceMotion: false)
        transition.receive(image: nil, forItem: "item:1", reduceMotion: false)
        #expect(transition.isTall && transition.isPendingShrink && clock.pendingCount == 1)

        // Switching to a new PlaybackItemState identity resets immediately with NO animation
        transition.switchItem(to: "item:2")
        #expect(!transition.isTall && transition.bubbleHeight == 30)
        #expect(!transition.isPendingShrink && transition.displayedImage == nil)
        #expect(transition.lastAnimation == nil, "item change resets with no animation")
        #expect(clock.pendingCount == 0 && clock.cancelledCount == 1)

        // Late picture from old item is dropped
        transition.receive(image: img2, forItem: "item:1", reduceMotion: false)
        #expect(!transition.isTall && transition.displayedImage == nil)

        // Preview identity keys by PlaybackItemState.identity when present
        let model = FlayerPlayerModel()
        model.media = FlayerMediaInfo(title: "Same.mp4", sourceURL: URL(string: "https://media.example.invalid/a.mp4"), engine: .mpv, renderer: "gpu")
        #expect(ScrubberView.previewItemIdentity(itemIdentity: 10, model: model) != ScrubberView.previewItemIdentity(itemIdentity: 11, model: model))
    }

    @Test func transportBarWiringFeedsKeptPictureAndPendingOpacityToPresentation() {
        let clock = ManualPreviewClock()
        var preview = ScrubberPreviewState(item: "item:1")
        let transition = ScrubberPreviewTransition(item: "item:1", schedule: clock.scheduler)
        let img = makePreviewImage()

        // Kept picture -> tall, full opacity
        ScrubberView.applyThumbnailResult(
            preview: &preview, transition: transition, currentItem: "item:1", requestedItem: "item:1",
            second: 40, image: img, reduceMotion: false
        )
        let shown = ScrubberView.previewPresentation(
            override: nil, showsThumbnail: true, transition: transition, preview: preview, hoveredSecond: 40
        )
        #expect(shown.image === img && shown.isTall && shown.imageOpacity == 1)

        // Thumbnail preference off hides image and collapses to short
        let hiddenByPref = ScrubberView.previewPresentation(
            override: nil, showsThumbnail: false, transition: transition, preview: preview, hoveredSecond: 40
        )
        #expect(hiddenByPref.image == nil && !hiddenByPref.isTall)

        // Uncached position (image: nil) -> kept is false -> enters pending shrink with old picture at 50 % opacity
        ScrubberView.applyThumbnailResult(
            preview: &preview, transition: transition, currentItem: "item:1", requestedItem: "item:1",
            second: 80, image: nil, reduceMotion: false
        )
        let pending = ScrubberView.previewPresentation(
            override: nil, showsThumbnail: true, transition: transition, preview: preview, hoveredSecond: 80
        )
        #expect(pending.image === img && pending.isTall && pending.imageOpacity == 0.5)

        // After 120 ms debounce -> short, no image
        clock.advance(by: 0.12)
        let shrunk = ScrubberView.previewPresentation(
            override: nil, showsThumbnail: true, transition: transition, preview: preview, hoveredSecond: 80
        )
        #expect(shrunk.image == nil && !shrunk.isTall)

        // Late result after item switched -> switches both state and transition, drops old image
        ScrubberView.applyThumbnailResult(
            preview: &preview, transition: transition, currentItem: "item:1", requestedItem: "item:1",
            second: 40, image: img, reduceMotion: false
        )
        ScrubberView.applyThumbnailResult(
            preview: &preview, transition: transition, currentItem: "item:2", requestedItem: "item:1",
            second: 42, image: makePreviewImage(), reduceMotion: false
        )
        let afterSwitch = ScrubberView.previewPresentation(
            override: nil, showsThumbnail: true, transition: transition, preview: preview, hoveredSecond: 42
        )
        #expect(afterSwitch.image == nil && !afterSwitch.isTall && transition.item == "item:2")
    }
}

// MARK: - Localization tables for sections 5 & 7

@Suite("Remote cache localization tables")
struct RemoteCacheLocalizationTests {
    static let clearCaptionKey = "关闭“记录播放历史与媒体库”时不写入缓存；清除播放历史也会清除缓存。"
    static let oldClearCaptionKey = "关闭“记录播放历史”时不写入缓存；清除播放历史也会清除缓存。"
    static let historySwitchKey = "记录播放历史与媒体库"

    static let addedKeys = [
        "网络视频缓存",
        "缓存看过的网络视频",
        "把网盘和网址视频看过的部分存在这台 Mac 上，再次打开同一个文件时不必重新下载。",
        "缓存上限",
        "已使用",
        "正在计算…",
        "没有缓存",
        "%@ / %@ · 1 个视频",
        "%@ / %@ · %@ 个视频",
        "已使用，正在计算…",
        "已使用，没有缓存",
        "已使用，%@ / %@，1 个视频",
        "已使用，%@ / %@，%@ 个视频",
        "清除缓存",
        "清除缓存…",
        clearCaptionKey,
        "清除网络视频缓存？",
        "将删除 %@ 已缓存的视频片段。正在播放的视频不受影响；以后再打开时会重新下载。",
        "网络视频缓存已清除",
        "最近播放、播放位置、历史网址、预览缩略图、缓存的 AI 字幕和网络视频缓存都会被删除，收藏夹和书签保留。此操作无法撤销。",
        "缓存 网络视频 cache",
    ]

    static let removedHistoryKey = "最近播放、播放位置、历史网址、预览缩略图和缓存的 AI 字幕都会被删除，收藏夹和书签保留。此操作无法撤销。"

    @Test(arguments: ["de", "en", "es", "fr", "ja", "ko", "pt-BR", "ru", "zh-Hant"])
    func everyNewKeyIsTranslatedAndReplacedKeyIsRemovedInAllTables(language: String) throws {
        let url = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Resources/Localization/\(language).json")
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let strings = try #require(root["strings"] as? [String: String])
        #expect(strings[Self.removedHistoryKey] == nil, "\(language) still has removed history key")
        #expect(strings[Self.oldClearCaptionKey] == nil, "\(language) still has old clear caption key")
        for key in Self.addedKeys {
            let value = try #require(strings[key], "\(language) lacks \(key)")
            #expect(!value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(language) empty value for \(key)")
            #expect(FlayerLocalizationTests.specifiers(key) == FlayerLocalizationTests.specifiers(value), "\(language) placeholder mismatch for \(key)")
            if !["ja", "ko", "zh-Hant"].contains(language) {
                #expect(!FlayerLocalizationTests.hasCJK(value), "\(language) left Chinese in \(key): \(value)")
            }
        }
        // Languages with distinct singular/plural video nouns have distinct singular and plural strings.
        if ["en", "de", "es", "fr", "pt-BR"].contains(language) {
            let singular = try #require(strings["%@ / %@ · 1 个视频"])
            let plural = try #require(strings["%@ / %@ · %@ 个视频"])
            #expect(singular != plural.replacingOccurrences(of: "%@", with: "1"), "\(language) should distinguish singular and plural")
        }
    }

    @Test func clearCaptionQuotesTheRealHistorySwitchTitleInEveryLanguage() throws {
        // Source language (zh-Hans)
        #expect(Self.clearCaptionKey.contains(Self.historySwitchKey))
        // Every translation table quotes its own exact translation of the switch title
        for language in ["de", "en", "es", "fr", "ja", "ko", "pt-BR", "ru", "zh-Hant"] {
            let url = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Resources/Localization/\(language).json")
            let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            let strings = try #require(root["strings"] as? [String: String])
            let switchTitle = try #require(strings[Self.historySwitchKey], "\(language) lacks switch title")
            let caption = try #require(strings[Self.clearCaptionKey], "\(language) lacks clear caption")
            #expect(caption.contains(switchTitle), "\(language): caption '\(caption)' must quote real switch title '\(switchTitle)'")
        }
    }
}
