import SwiftUI

// What the pages of big rows share (最近播放 and the folders of a drive): columns, the row, and a film that comes onto the ground when the
// pointer or the keyboard rests on its row.

extension RoomMetrics {
    /// The head of a group of rows (今天), and the room above every group but the first.
    static let rowGroupHead: CGFloat = 40
    static let rowGroupGap: CGFloat = 10
    /// Between a page's title and what follows it.
    static let pageTitleGap: CGFloat = 6
    /// The columns of a row, at least; the text of the longest row makes them wider.
    static let rowTitleWidth: CGFloat = 206
    static let rowTitleWidthNarrow: CGFloat = 176
    static let rowFactWidth: CGFloat = 154
    static let rowFactWidthNarrow: CGFloat = 140
    static let rowColumnGap: CGFloat = 16
    /// Between a page's words with their caption and its first line.
    static let wordsBodyGap: CGFloat = 20
}

// MARK: - Rules

/// The columns of a page of big rows. They are as wide as their longest text needs, within limits, so that a name is cut only when the
/// window has no room for it. When the facts do not fit beside the names they go under them. Pure.
struct RoomRowColumns: Equatable {
    var title: CGFloat
    var facts: [CGFloat]
    /// The facts stand on a line of their own under the title.
    var stacked: Bool

    static func fit(titles: [String], facts: [[String]], available: CGFloat, textScale: CGFloat, minimumTitle: CGFloat, minimumFact: CGFloat) -> RoomRowColumns {
        let scale = max(textScale, 1), gap = RoomMetrics.rowColumnGap
        let titleFont = FlayerFit.nsFont(.roomFolder, scale: textScale), factFont = FlayerFit.nsFont(.roomCaption, scale: textScale)
        let longest = (titles.map { FlayerFit.textWidth($0, font: titleFont) }.max() ?? 0).rounded(.up) + gap
        let columns = facts.map { max(($0.map { FlayerFit.textWidth($0, font: factFont) }.max() ?? 0).rounded(.up) + gap, minimumFact * scale) }
        let room = available - columns.reduce(0, +)
        let least = minimumTitle * scale
        guard room >= least else { return RoomRowColumns(title: available, facts: columns, stacked: true) }
        return RoomRowColumns(title: min(max(longest, least), room), facts: columns, stacked: false)
    }
}

extension View {
    /// The top row of a page that a title page can lie over. While it is covered it says nothing: when both come on screen at once (the
    /// person returns to a page with its title page open) the order they report in is not the order they lie in.
    func roomBar<Row: View>(_ items: RoomBarItems, covered: Bool, @ViewBuilder standalone: () -> Row) -> some View {
        overlay(alignment: .top) {
            if !covered { Color.clear.frame(height: 0).roomBar(items, standalone: standalone) }
        }
    }
}

/// A pointer or the keyboard resting on a row: after `FlayerMotion.groundDwell` the row's film goes onto the ground. Passing over rows
/// does nothing, and leaving a row in time takes it back.
@MainActor
final class RoomDwell: ObservableObject {
    private var task: Task<Void, Never>?
    private(set) var pending: AnyHashable?

    func rest(on id: AnyHashable, after delay: TimeInterval = FlayerMotion.groundDwell, _ perform: @escaping @MainActor () -> Void) {
        guard pending != id else { return }
        task?.cancel()
        pending = id
        task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.pending = nil
            perform()
        }
    }

    func leave(_ id: AnyHashable) {
        guard pending == id else { return }
        cancel()
    }

    func cancel() { task?.cancel(); task = nil; pending = nil }
}

// MARK: - Views

/// Return with ⌘ plays; the rows of a `RoomBeamList` get one closure for every press.
enum RoomRowKey {
    /// Return and the Enter key of the number pad.
    static let returnKeys: Set<UInt16> = [36, 76]

    static func isPlay(_ event: NSEvent?) -> Bool {
        guard let event, event.type == .keyDown else { return false }
        return returnKeys.contains(event.keyCode) && event.modifierFlags.contains(.command)
    }
}

/// A big line: a name, and facts beside it in columns (under it where there is no room).
struct RoomRow: View {
    let title: String
    let facts: [String]
    let columns: RoomRowColumns
    let spoken: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if columns.stacked {
                    VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                        name
                        let line = facts.filter { !$0.isEmpty }.joined(separator: " · ")
                        if !line.isEmpty {
                            Text(line).flayerFont(.roomCaption).monospacedDigit().foregroundStyle(FlayerPalette.textSecondary)
                                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, FlayerSpace.sm)
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        name.padding(.trailing, RoomMetrics.rowColumnGap).frame(width: columns.title, alignment: .leading)
                        ForEach(Array(facts.enumerated()), id: \.offset) { index, fact in
                            Text(fact).flayerFont(.roomCaption).monospacedDigit().foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
                                .frame(width: columns.facts[index], alignment: .leading)
                                .flayerLayoutProbe("room.row.fact.\(index)." + title)
                        }
                    }
                }
            }
            .padding(.leading, RoomMetrics.beamLead)
            .frame(maxWidth: .infinity, minHeight: RoomMetrics.folderHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(RoomMetrics.beamRadius))).focusEffectDisabled()
        .help(spoken)
        .accessibilityLabel(spoken)
    }

    private var name: some View {
        Text(FlayerDisplayText.sanitized(title)).flayerFont(.roomFolder).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.middle)
    }
}

/// Goes after `.roomBeamRow`: says when the pointer or the keyboard comes to rest on the row and when it leaves, gives the row the
/// keyboard focus once, and keeps a row the arrows reach inside the window.
struct RoomRowRest: ViewModifier {
    let id: String
    let rest: () -> Void
    let leave: () -> Void
    var takesFocus = false
    /// The focus has been given.
    var taken: () -> Void = {}

    @StateObject private var frame = FlayerLocal(RoomRowPlace())
    @Environment(\.roomBeam) private var list
    @Environment(\.homeWallScroll) private var scroll

    private final class RoomRowPlace { var rect = CGRect.zero }

    func body(content: Content) -> some View {
        let place = frame.value
        content
            .onHover { $0 ? rest() : leave() }
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(HomeWallGeometry.space)) }, action: { place.rect = $0 })
            .task(id: takesFocus) {
                guard takesFocus else { return }
                list?.focus?.wrappedValue = AnyHashable(id)
                taken()
            }
            .onChange(of: list?.focused == AnyHashable(id)) { _, focused in
                guard focused else { return leave() }
                rest()
                guard let scroll, let anchor = Self.anchor(for: place.rect, viewport: scroll.viewportHeight) else { return }
                scroll.scrollTo(id, anchor)
            }
    }

    /// Where a row that is not wholly in sight has to go: under the top row, or above the window's lower edge. Pure.
    static func anchor(for rect: CGRect, viewport: CGFloat) -> UnitPoint? {
        guard rect.height > 0, viewport > RoomMetrics.pageTop + rect.height else { return nil }
        let bottom = viewport - RoomMetrics.margin, travel = viewport - rect.height
        if rect.minY < RoomMetrics.pageTop { return UnitPoint(x: 0, y: RoomMetrics.pageTop / travel) }
        if rect.maxY > bottom { return UnitPoint(x: 0, y: (bottom - rect.height) / travel) }
        return nil
    }
}
