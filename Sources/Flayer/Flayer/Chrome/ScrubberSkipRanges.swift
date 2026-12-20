import SwiftUI

/// A stretch of the timeline the series skips by itself, in the player's time.
struct ScrubberSkipSpan: Equatable {
    enum Kind: Equatable { case intro, outro, middle }
    var kind: Kind
    var start: Double
    var end: Double
}

enum ScrubberSkipRanges {
    /// The spans the timeline marks: the intro `[0, introEnd)`, each mid-roll segment, the outro `[outroStart, sourceDuration)`, in the
    /// player's time (`playerTime` turns a source second into one; the identity without an ad-edited rendition). Nothing without a known
    /// duration; an intro that reaches the end of the episode is not skipped by the backend and is not drawn; a segment or an outro that
    /// does not fit the episode likewise.
    static func spans(markers: VodSkipPoints?, sourceDuration: Double?, playerTime: (Double) -> Double) -> [ScrubberSkipSpan] {
        guard let markers, let duration = sourceDuration, duration.isFinite, duration > 0 else { return [] }
        var list: [ScrubberSkipSpan] = []
        func add(_ kind: ScrubberSkipSpan.Kind, _ from: Double, _ to: Double) {
            let start = playerTime(from), end = playerTime(to)
            if end > start { list.append(ScrubberSkipSpan(kind: kind, start: start, end: end)) }
        }
        if let intro = markers.introEnd, intro > 0, intro < duration { add(.intro, 0, intro) }
        for interval in markers.middle where interval.end > interval.start && interval.end <= duration { add(.middle, interval.start, interval.end) }
        if let outro = markers.outroStart, outro < duration { add(.outro, outro, duration) }
        return list.sorted { $0.start < $1.start }
    }

    /// 片头（自动跳过） and the like for a time on the timeline inside a span: the start counts, the end does not.
    static func label(at time: Double, spans: [ScrubberSkipSpan]) -> String? {
        guard let span = spans.first(where: { $0.start <= time && time < $0.end }) else { return nil }
        switch span.kind {
        case .intro: return FL("片头（自动跳过）")
        case .outro: return FL("片尾（自动跳过）")
        case .middle: return FL("片中段（自动跳过）")
        }
    }

    /// The kinds in the order they come on the timeline, each named once per span, for VoiceOver.
    static func kindNames(spans: [ScrubberSkipSpan]) -> [String] {
        spans.map { span in
            switch span.kind {
            case .intro: return FL("片头")
            case .outro: return FL("片尾")
            case .middle: return FL("片中段")
            }
        }
    }
}

/// The exact one-line content measured by the hover card, including both insets. The time takes precedence if the label must truncate.
struct ScrubberPreviewTimeLine: View {
    let time: Double
    let label: String?

    var body: some View {
        HStack(spacing: FlayerSpace.gap) {
            Text(FlayerFormat.time(time)).flayerFont(.time).foregroundStyle(FlayerPalette.textPrimary)
                .fixedSize(horizontal: true, vertical: false)
            if let label {
                Text(label).flayerFont(.caption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
            }
        }
        .padding(.horizontal, FlayerSpace.xs)
    }
}

/// Measure the rendered line with the actual language and text scale. The floating overlay never enlarges the timeline itself.
struct ScrubberHoverCardLayout: Layout {
    let fraction: Double
    let trackWidth: CGFloat
    /// Bounds of the window in the timeline's coordinate space (the track need not be centred).
    let window: CGRect?
    let hasSkipLabel: Bool

    func width(ideal: CGFloat) -> CGFloat {
        let standard = FlayerMetrics.scrubPreviewWidth
        let desired = hasSkipLabel ? min(max(standard, ceil(ideal)), FlayerMetrics.scrubSkipPreviewMaxWidth) : standard
        return min(desired, window?.width ?? desired)
    }

    func origin(cardWidth: CGFloat) -> CGFloat {
        let x = ScrubberPreviewGeometry.originX(fraction: fraction, width: trackWidth, cardWidth: cardWidth)
        guard let window else { return x }
        return max(window.minX, min(x, window.maxX - cardWidth))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let card = subviews.first else { return .zero }
        let w = width(ideal: hasSkipLabel ? card.sizeThatFits(.unspecified).width : 0)
        return CGSize(width: w, height: card.sizeThatFits(.init(width: w, height: nil)).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.minX + origin(cardWidth: bounds.width), y: bounds.minY),
                              anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

/// The thin band under the track that shows what the series skips by itself. Read only: it takes no hit and VoiceOver is told another way.
struct ScrubberSkipRangesLayer: View {
    let spans: [ScrubberSkipSpan]
    /// The length of the timeline in the player's time, as the scrubber uses it.
    let duration: Double?
    let width: CGFloat
    /// The height of the track now (it grows under the pointer; the band moves down with it).
    let track: CGFloat
    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    var body: some View {
        ForEach(Array(spans.enumerated()), id: \.offset) { _, span in
            if let box = ScrubberGeometry.span(from: span.start, to: span.end, duration: duration, width: width) {
                Capsule().fill(FlayerPalette.skipRange(increasedContrast: increaseContrast))
                    .frame(width: max(2, box.width), height: FlayerMetrics.scrubSkipBandHeight)
                    .offset(x: box.x, y: track / 2 + FlayerMetrics.scrubSkipBandGap + FlayerMetrics.scrubSkipBandHeight / 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}
