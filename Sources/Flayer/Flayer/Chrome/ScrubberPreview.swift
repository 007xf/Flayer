import CoreGraphics
import SwiftUI

/// The seek bar's hover picture as a plain value, so that its rules can be tested without a view.
///
/// A picture is only ever shown when it belongs to the item that is playing now; it may be a little behind the pointer
/// while the next one is fetched. Everything else shows the time alone. The state never keeps a picture across an item
/// change, a lost capability or the end of a hover, and it drops a result that arrives for an item that is gone.
struct ScrubberPreviewState {
    /// A picture together with the identity it was made for.
    struct Picture {
        let item: String
        let second: Int
        let image: CGImage
    }

    /// How far (in seconds) the hovered second may be from the picture's second before the picture is drawn dimmed.
    static let secondTolerance = 1

    private(set) var item: String
    private(set) var picture: Picture?
    private(set) var lastRequestedSecond = -1

    init(item: String = "") { self.item = item }

    /// Tells the state which item is playing. A different item clears the picture and the last requested second.
    /// Returns true when the item changed (the caller cancels its in-flight request).
    @discardableResult
    mutating func switchItem(to newItem: String) -> Bool {
        guard newItem != item else { return false }
        item = newItem
        picture = nil
        lastRequestedSecond = -1
        return true
    }

    /// Drops the picture and forgets the last requested second: the pointer left, or the source cannot make pictures.
    mutating func clear() {
        picture = nil
        lastRequestedSecond = -1
    }

    /// Whether a picture for `second` still has to be fetched; marks the second as requested when it does.
    @discardableResult
    mutating func beginRequest(second: Int) -> Bool {
        guard second != lastRequestedSecond else { return false }
        lastRequestedSecond = second
        return true
    }

    /// Stores a finished picture. `requestedFor` is the item the request was made for, captured before it started: a
    /// result for another item is dropped, and so is a request that produced no image. Returns true when it was kept.
    @discardableResult
    mutating func complete(requestedFor requestedItem: String, second: Int, image: CGImage?) -> Bool {
        guard requestedItem == item, let image else {
            if requestedItem == item { picture = nil }
            return false
        }
        picture = Picture(item: requestedItem, second: second, image: image)
        return true
    }

    /// The picture to draw at `hoveredSecond`, or nil when the card shows the time only.
    ///
    /// The latest picture of the current item stays up while the next one is fetched, so that the card keeps its height
    /// as the pointer moves; `isPictureStale(forHoveredSecond:)` tells the view to dim it meanwhile.
    func image(forHoveredSecond hoveredSecond: Int) -> CGImage? {
        guard let picture, picture.item == item else { return nil }
        return picture.image
    }

    /// Whether the picture on show is for a second more than `secondTolerance` away from the hovered one.
    func isPictureStale(forHoveredSecond hoveredSecond: Int) -> Bool {
        guard let picture, picture.item == item else { return false }
        return abs(picture.second - hoveredSecond) > Self.secondTolerance
    }
}

/// Where the preview card sits relative to the seek bar.
enum ScrubberPreviewGeometry {
    /// Free space between the bottom of the card and the top edge of the glass bar.
    static let barGap: CGFloat = 8

    /// Distance from the top of the 22 pt scrubber to the bottom of the card, given the distance from the scrubber's top
    /// to the top of the glass bar around it.
    static func clearance(barInset: CGFloat) -> CGFloat { barInset + barGap }

    /// The card's left edge relative to the scrubber's left edge. It follows the pointer and stays on the bar; a bar
    /// narrower than the card centres it instead of pushing it off one side.
    static func originX(fraction: Double, width: CGFloat, cardWidth: CGFloat) -> CGFloat {
        guard width >= cardWidth else { return (width - cardWidth) / 2 }
        return min(max(CGFloat(fraction) * width - cardWidth / 2, 0), width - cardWidth)
    }
}

/// Snapshot-only seed for the scrubber: a hover position and an optional picture, so that the offscreen renderer can
/// show the preview card. The app never sets it; with it present the scrubber starts no thumbnail request.
struct FlayerScrubberPreviewOverride {
    var fraction: Double
    var image: CGImage?
}

private struct FlayerScrubberPreviewOverrideKey: EnvironmentKey {
    static let defaultValue: FlayerScrubberPreviewOverride? = nil
}

extension EnvironmentValues {
    var flayerScrubberPreview: FlayerScrubberPreviewOverride? {
        get { self[FlayerScrubberPreviewOverrideKey.self] }
        set { self[FlayerScrubberPreviewOverrideKey.self] = newValue }
    }
}

/// The scrubber's frame in the global coordinate space of its window, so that a move inside the parent shows (read by layout tests).
struct FlayerScrubberTrackFrameKey: PreferenceKey {
    static let defaultValue: CGRect? = nil
    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) {
        if let next = nextValue() { value = next }
    }
}

/// Timeline range merging for the seek bar (spec 5.3): combines the engine's demuxer `bufferedRanges`
/// with the current item's on-disk remote cache ranges without modifying `FlayerPlayerModel.bufferedRanges`.
@MainActor
enum ScrubberTimelineRanges {
    /// Returns sorted, merged ranges in seconds for drawing over the line (`ScrubberView.loadedColor`).
    /// Ignores cache ranges when `cacheStatus.generation` does not match `itemIdentity` or when caching is non-persistent.
    static func displayedBufferedRanges(
        buffered: [ClosedRange<Double>],
        cacheStatus: RemoteCacheItemStatus,
        itemIdentity: UInt64?,
        duration: Double?
    ) -> [ClosedRange<Double>] {
        guard let itemIdentity, cacheStatus.generation == itemIdentity, cacheStatus.isPersistent else {
            return buffered
        }
        let cached = cacheStatus.timeRanges(duration: duration)
        guard !cached.isEmpty else { return buffered }
        return RemoteCacheItemStatus.merged(buffered, cached)
    }
}

/// State machine for the seek-bar hover preview bubble's short ↔ tall transition (spec section 7).
///
/// - Short -> tall: expands from `scrubPreviewShortHeight` (30) to `scrubPreviewTallHeight` (128)
///   with `FlayerMotion.quick` (0.16 s, bottom-anchored); Reduce Motion removes the animation.
/// - Tall -> short: waits 120 ms (debounce) while dimming the old picture to 50 %; if a new picture
///   arrives during the wait, swaps in place without shrinking.
/// - Item change: resets immediately to short with no animation and ignores late pictures from the old item.
@MainActor
final class ScrubberPreviewTransition: ObservableObject {
    static let shrinkDelay: TimeInterval = 0.12
    static let dimmedOpacity: Double = 0.5

    struct ScheduledTimer {
        let cancel: @MainActor () -> Void
    }

    typealias Scheduler = @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> ScheduledTimer

    @Published private(set) var item: String
    @Published private(set) var isTall = false
    @Published private(set) var displayedImage: CGImage?
    @Published private(set) var isPendingShrink = false
    /// Records the animation used for the latest transition (nil under Reduce Motion or on item change / reset).
    private(set) var lastAnimation: Animation?

    private let schedule: Scheduler
    private var shrinkTimer: ScheduledTimer?

    init(item: String = "", schedule: @escaping Scheduler = ScrubberPreviewTransition.liveScheduler) {
        self.item = item
        self.schedule = schedule
    }

    static let liveScheduler: Scheduler = { delay, action in
        let task = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Int((delay * 1000).rounded())))
            guard !Task.isCancelled else { return }
            action()
        }
        return ScheduledTimer { task.cancel() }
    }

    var bubbleHeight: CGFloat {
        isTall ? FlayerMetrics.scrubPreviewTallHeight : FlayerMetrics.scrubPreviewShortHeight
    }

    var imageOpacity: Double {
        guard displayedImage != nil else { return 0 }
        return isPendingShrink ? Self.dimmedOpacity : 1
    }

    /// Applies a resolved hover thumbnail (or `nil` for an uncached position) for `forItem`.
    /// Late results for any other item are dropped.
    func receive(image: CGImage?, forItem itemID: String, reduceMotion: Bool) {
        guard itemID == item else { return }
        if let image {
            cancelShrinkTimer()
            let wasTall = isTall
            let animation = wasTall ? nil : FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion)
            lastAnimation = animation
            withOptionalAnimation(animation) {
                isPendingShrink = false
                displayedImage = image
                isTall = true
            }
        } else if isTall {
            guard !isPendingShrink else { return }
            lastAnimation = nil
            isPendingShrink = true
            shrinkTimer = schedule(Self.shrinkDelay) { [weak self] in
                self?.finishShrink(reduceMotion: reduceMotion)
            }
        } else {
            cancelShrinkTimer()
            lastAnimation = nil
            isPendingShrink = false
            displayedImage = nil
        }
    }

    private func finishShrink(reduceMotion: Bool) {
        shrinkTimer = nil
        guard isPendingShrink else { return }
        let animation = FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion)
        lastAnimation = animation
        withOptionalAnimation(animation) {
            isPendingShrink = false
            isTall = false
            displayedImage = nil
        }
    }

    /// Item identity changed: cancels any pending shrink and resets to short immediately with no animation.
    func switchItem(to newItem: String) {
        guard newItem != item else { return }
        item = newItem
        resetWithoutAnimation()
    }

    /// Hover ended or thumbnails became unavailable: resets to short immediately with no animation.
    func resetWithoutAnimation() {
        cancelShrinkTimer()
        lastAnimation = nil
        withOptionalAnimation(nil) {
            isPendingShrink = false
            isTall = false
            displayedImage = nil
        }
    }

    private func cancelShrinkTimer() {
        shrinkTimer?.cancel()
        shrinkTimer = nil
    }

    private func withOptionalAnimation(_ animation: Animation?, _ body: () -> Void) {
        if let animation {
            withAnimation(animation, body)
        } else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction, body)
        }
    }
}
