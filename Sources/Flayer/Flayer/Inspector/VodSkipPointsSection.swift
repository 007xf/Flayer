import SwiftUI

/// The control for a feature is omitted altogether unless both its opt-in and its parents allow it.
struct PlayerInspectorGates: Equatable {
    let skipPoints: Bool
    let midroll: Bool
    let anime4K: Bool
    let seriesTracks: Bool
    let subtitleSync: Bool
    let smartPlaylists: Bool

    init(_ preferences: FlayerPreferences) {
        skipPoints = preferences.allowsVod(.skipPoints)
        midroll = preferences.allowsVod(.midrollSkips)
        anime4K = preferences.allowsVod(.anime4K)
        seriesTracks = preferences.allowsLocal(.seriesTracks)
        subtitleSync = preferences.allowsLocal(.subtitleSync)
        smartPlaylists = preferences.allowsLocal(.smartPlaylists)
    }

    @MainActor init(session: FlayerSession) {
        self.init((session.attachedPreferences ?? .shared).value)
    }
}

struct VodSkipPointsData: Equatable {
    enum Phase: Equatable { case notVod, unreadable, ready }

    struct Row: Equatable, Identifiable {
        var id: String
        var ref: VodSkipPointRef?
        var title: String
        var detail: String
        /// Source seconds. Map through the current rendition only as the user jumps.
        var seekTime: Double?
        var isDraft: Bool { ref == nil }
        var isMidroll: Bool {
            if case .some(.middle(_)) = ref { return true }
            return false
        }
    }

    var phase: Phase
    let isFilm: Bool
    var rows: [Row]
    var showsMidroll: Bool
    var persistenceNote: String?
    var menu: VodSkipMenuState

    var title: String { isFilm ? FL("本片跳过点") : FL("本剧跳过点") }
    var clearAccessibilityLabel: String { isFilm ? FL("清除本片跳过点") : FL("清除本剧跳过点") }
    var canClear: Bool { phase == .ready && rows.contains { !$0.isDraft } }
}

extension VodSkipRules {
    /// Keep the stored indexes, even though the identity of an interval in the list must survive an earlier interval's removal.
    static func data(markers: VodSkipPoints?, unreadable: Bool, isVod: Bool, episodeNumber: Int,
                     draft: Double?, showsMidroll: Bool, isPersistent: Bool, menu: VodSkipMenuState) -> VodSkipPointsData {
        let phase: VodSkipPointsData.Phase = !isVod ? .notVod : unreadable ? .unreadable : .ready
        var result = VodSkipPointsData(phase: phase, isFilm: isVod && episodeNumber == 0,
                                       rows: [], showsMidroll: showsMidroll, persistenceNote: nil, menu: menu)
        guard phase == .ready else { return result }
        if !isPersistent { result.persistenceNote = FL("播放历史已关闭，跳过点只保存到退出 Flayer 为止。") }
        if let end = markers?.introEnd {
            result.rows.append(.init(id: "intro", ref: .intro, title: FL("片头"), detail: FL("到 \(FlayerFormat.time(end))"), seekTime: end))
        }
        if let start = markers?.outroStart {
            result.rows.append(.init(id: "outro", ref: .outro, title: FL("片尾"), detail: FL("从 \(FlayerFormat.time(start)) 起"),
                                     seekTime: max(0, start - 5)))
        }
        guard showsMidroll else { return result }
        for (index, interval) in (markers?.middle ?? []).enumerated() {
            // A time range has no words. Only Chinese keys belong in the translation tables (player §17).
            let range = "\(FlayerFormat.time(interval.start))–\(FlayerFormat.time(interval.end))"
            result.rows.append(.init(id: "middle-\(interval.start)-\(interval.end)", ref: .middle(index),
                                     title: FL("片中段"), detail: range, seekTime: interval.end))
        }
        if let draft {
            result.rows.append(.init(id: "draft", ref: nil, title: FL("片中段"),
                                     detail: FL("起点 \(FlayerFormat.time(draft))，等待结束点"), seekTime: nil))
        }
        return result
    }
}

struct VodSkipPointsActions {
    var mark: (VodSkipMark) -> Void = { _ in }
    var remove: (VodSkipPointRef) -> Void = { _ in }
    var discardDraft: () -> Void = {}
    var clear: () -> Void = {}
    var seek: (Double) -> Void = { _ in }
    var retry: () -> Void = {}

    func removeAction(for row: VodSkipPointsData.Row) -> () -> Void {
        guard let ref = row.ref else { return discardDraft }
        return { remove(ref) }
    }

    // Dispatch overrides let the inspector tests observe calls even while the T7 actions are frozen stubs.
    @MainActor static func live(session: FlayerSession, onRemove: ((VodSkipPointRef) -> Void)? = nil,
                                onSeek: ((Double) -> Void)? = nil) -> Self {
        let removePoint = onRemove ?? { ref in session.removeVodSkipPoint(ref) }
        let seekTo = onSeek ?? { seconds in session.controller.seek(.absolute(seconds)) }
        // A context menu can outlive an item, its opt-in or the list whose indexes its buttons carry.
        let source = session.model.media?.sourceURL
        let state = session.ui.vodPlayback
        let generation = session.controller.generation
        let showsMidroll = PlayerInspectorGates(session: session).midroll
        let stillCurrent: @MainActor () -> Bool = {
            let now = session.ui.vodPlayback
            let gates = PlayerInspectorGates(session: session)
            return generation == session.controller.generation && source == session.model.media?.sourceURL
                && VodLineMenuRules.isVodPlayback(url: source)
                && state.itemIdentity == now.itemIdentity && state.titleKey == now.titleKey
                && state.markers == now.markers && state.midrollDraftStart == now.midrollDraftStart
                && state.markersUnreadable == now.markersUnreadable && gates.skipPoints && gates.midroll == showsMidroll
        }
        return .init(mark: { mark in
            guard stillCurrent() else { return }
            if mark == .midrollStart || mark == .midrollEnd {
                guard showsMidroll else { return }
            }
            session.markVodSkip(mark)
        }, remove: { ref in
            guard stillCurrent() else { return }
            if case .middle = ref, !showsMidroll { return }
            removePoint(ref)
        }, discardDraft: {
            guard stillCurrent(), showsMidroll else { return }
            session.ui.vodPlayback.midrollDraftStart = nil
        }, clear: {
            guard stillCurrent() else { return }
            session.clearVodSkipPoints()
        }, seek: { seconds in
            guard stillCurrent() else { return }
            seekTo(seconds)
        }, retry: {
            guard stillCurrent() else { return }
            session.refreshVodSkipMarkers()
        })
    }
}

struct VodSkipPointsFixture { var data: VodSkipPointsData }

extension FlayerSession {
    private static let inspectorSkipFixture = FlayerSessionSlotKey<VodSkipPointsFixture>("player-inspector.skipPoints")

    var snapshotVodSkipPoints: VodSkipPointsFixture? {
        get { slots.value(for: Self.inspectorSkipFixture) }
        set { slots.set(newValue, for: Self.inspectorSkipFixture) }
    }
}

struct VodSkipPointsSectionLive: View {
    let session: FlayerSession

    var body: some View {
        let gates = PlayerInspectorGates(session: session)
        if gates.skipPoints {
            if let fixture = session.snapshotVodSkipPoints {
                VodSkipPointsBody(data: fixture.data)
            } else {
                let state = session.ui.vodPlayback
                let isVod = VodLineMenuRules.isVodPlayback(url: session.model.media?.sourceURL)
                let data = VodSkipRules.data(markers: state.markers, unreadable: state.markersUnreadable, isVod: isVod,
                                             episodeNumber: state.episodeNumber, draft: state.midrollDraftStart,
                                             showsMidroll: gates.midroll, isPersistent: state.isPersistent,
                                             menu: isVod ? session.vodSkipMenuState() : .init())
                VodSkipPointsBody(data: data, actions: .live(session: session))
            }
        }
    }
}

struct VodSkipPointsBody: View {
    let data: VodSkipPointsData
    var actions = VodSkipPointsActions()
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
            FlayerSectionHeader(title: data.title, trailing: data.canClear ? AnyView(
                FlayerPillButton(title: FL("清除"), style: .ghost, size: .compact, action: actions.clear)
                    .accessibilityLabel(data.clearAccessibilityLabel)) : nil)
                .inspectorEntryProbe(.skipPoints)
            switch data.phase {
            case .notVod:
                caption(FL("播放影视时可以在这里设置和管理跳过点。"))
            case .unreadable:
                FlayerInlineNotice(text: FL("无法读取本剧跳过点。"), actions: [FlayerNoticeAction(title: FL("重试")) { actions.retry() }],
                                   status: .error, compact: true)
            case .ready:
                if let note = data.persistenceNote { InspectorStatusLine(text: note, prefixed: false) }
                if data.rows.isEmpty { caption(FL("还没有跳过点。播放到片头结束或片尾开始的位置，点下面的按钮即可。")) }
                ForEach(data.rows) { row in
                    if row.isDraft || row.isMidroll {
                        entry(row).inspectorEntryProbe(.midrollRow)
                    } else {
                        entry(row)
                    }
                }
                InspectorChipFlow {
                    marker(FL("片头到这里"), mark: .introEnd)
                    marker(FL("片尾从这里"), mark: .outroStart)
                    if data.showsMidroll {
                        marker(FL("片中段从这里开始"), mark: .midrollStart).inspectorEntryProbe(.midrollStart)
                        marker(FL("片中段到这里结束"), mark: .midrollEnd).inspectorEntryProbe(.midrollEnd)
                    }
                }
                .padding(.vertical, FlayerSpace.xs)
            }
        }
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.rows)
    }

    private func caption(_ text: String) -> some View {
        Text(text).flayerFont(.caption)
            .foregroundStyle(FlayerPalette.OnVideo.textSecondary(increasedContrast: increaseContrast))
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func entry(_ row: VodSkipPointsData.Row) -> some View {
        let remove = actions.removeAction(for: row)
        let label = FL("移除这个跳过点")
        let accessory = Button(action: remove) {
            Image(systemName: "minus.circle").foregroundStyle(FlayerPalette.textTertiary)
                .frame(minWidth: 22, minHeight: 22).contentShape(Rectangle())
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .circle)).focusEffectDisabled()
        .help(label).accessibilityLabel(label).accessibilityHint(row.title)
        if let time = row.seekTime {
            let jump = FL("跳到这里")
            FlayerRow(title: row.title, subtitle: row.detail, symbol: "forward.end.fill") {
                actions.seek(time)
            } accessory: { accessory }
            .secondarySubtitle()
            .contextMenu {
                Button(jump) { actions.seek(time) }
                Button(label, action: remove)
            }
            .help(jump).accessibilityLabel(row.title).accessibilityValue(row.detail).accessibilityHint(jump)
            .accessibilityAction(named: Text(label), remove)
        } else {
            // The draft has no destination. Keep its remove button enabled and separately focusable.
            HStack(spacing: FlayerSpace.xs) {
                FlayerRow(title: row.title, subtitle: row.detail, symbol: "ellipsis") {}
                    .secondarySubtitle().disabled(true).accessibilityRemoveTraits(.isButton)
                    .accessibilityLabel(row.title).accessibilityValue(row.detail)
                accessory
            }
            .padding(.trailing, FlayerSpace.control)
        }
    }

    private func marker(_ title: String, mark: VodSkipMark) -> some View {
        let enabled = data.menu.canMark && (mark != .midrollEnd || data.menu.canEndMidroll)
        let reason = data.menu.canMark ? FL("先选“片中段从这里开始”") : FL("现在不能标记：等视频可以拖动进度后再试。")
        let chip = InspectorChip(title: title, symbol: nil, isEnabled: enabled, disabledReason: reason) { actions.mark(mark) }
        return FlayerPillButton(title: title, style: .secondary, size: .compact, isEnabled: enabled, action: chip.action)
            .inspectorChipHelp(chip)
    }
}
