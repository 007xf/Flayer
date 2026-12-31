import SwiftUI

/// What the health mark of a source says: the success rate, or that the source is paused until it is probed again.
struct VodSourceHealthModel: Equatable {
    enum State: Equatable {
        case record(percent: Int, consecutiveFailures: Int, lastFailure: VodHealthCause?, lastFailureAt: Date?)
        case autoPaused(retryAt: Date, probing: Bool, consecutiveFailures: Int, lastFailure: VodHealthCause?, lastFailureAt: Date?)
        case playbackOnly
    }

    var state: State
    var playback: VodPlaybackFault? = nil

    /// nil when there is nothing to show: no record yet and the source is not paused.
    /// `probing` is whether the source is in `VodStore.probingSourceIDs`; the date of the last failure comes from the record (D5).
    static func make(_ h: VodSourceHealth?, probing: Bool) -> Self? {
        guard let h else { return nil }
        let lastFailureAt = h.lastFailureAt
        if let retryAt = h.retryAt {
            return .init(state: .autoPaused(retryAt: retryAt, probing: probing, consecutiveFailures: h.consecutiveFailures,
                                            lastFailure: h.lastFailure, lastFailureAt: lastFailureAt), playback: h.playback?.cause)
        }
        guard let rate = h.successRate else {
            guard let playback = h.playback else { return nil }
            return .init(state: .playbackOnly, playback: playback.cause)
        }
        return .init(state: .record(percent: Int((rate * 100).rounded()), consecutiveFailures: h.consecutiveFailures,
                                    lastFailure: h.lastFailure, lastFailureAt: lastFailureAt), playback: h.playback?.cause)
    }
}

extension VodSourceHealthModel {
    /// The model of one source as the store reports it now: its record (`sourceHealth`, empty while the health feature is off) and whether
    /// a test or a maintenance probe of it runs (`probingSourceIDs`). Reading both in a view body observes them.
    @MainActor static func make(sourceID: UUID, in store: VodStore) -> Self? {
        make(store.sourceHealth[sourceID], probing: store.probingSourceIDs.contains(sourceID))
    }
}

/// The words of a health mark, as pure functions of the model and the clock (the source manager's rows, the 影视 detail's lines and the
/// player's line panel use them alike: nothing here names the manager).
enum VodSourceHealthRules {
    /// The text in the mark.
    private static func playbackText(_ cause: VodPlaybackFault) -> String {
        switch cause {
        case .openFailure: return FL("播放失败")
        case .stall: return FL("播放卡顿")
        }
    }

    static func badgeText(_ model: VodSourceHealthModel, now: Date) -> String {
        let text: String
        switch model.state {
        case .playbackOnly: return model.playback.map(playbackText) ?? ""
        case .record(let percent, _, _, _): text = FL("成功率 \(percent)%")
        case .autoPaused(let retryAt, let probing, _, _, _):
            if probing { text = FL("已自动停用 · 正在重试…") }
            else if retryAt.timeIntervalSince(now) < 60 { text = FL("已自动停用 · 即将重试") }
            else { text = FL("已自动停用 · \(verbatim: relative(retryAt.timeIntervalSince(now)))重试") }
        }
        return [text, model.playback.map(playbackText)].compactMap { $0 }.joined(separator: " · ")
    }

    static func tone(_ model: VodSourceHealthModel) -> FlayerBadge.Tone {
        switch model.state {
        case .playbackOnly: return .warning
        case .record(_, let failures, _, _): return failures == 0 && model.playback == nil ? .neutral : .warning
        case .autoPaused: return .warning
        }
    }

    /// Independent visual facts; spoken(model:now:) remains one unchanged, complete announcement.
    static func visualMarks(_ model: VodSourceHealthModel) -> [VodSourceHealthModel] {
        guard let playback = model.playback, model.state != .playbackOnly else { return [model] }
        return [.init(state: model.state), .init(state: .playbackOnly, playback: playback)]
    }

    static func symbol(_ model: VodSourceHealthModel) -> String {
        switch model.state {
        case .playbackOnly: return "exclamationmark.circle"
        case .record(_, let failures, _, _): return failures > 0 ? "exclamationmark.triangle.fill" : "waveform.path.ecg"
        case .autoPaused: return "pause.circle"
        }
    }

    /// The line under the host: how many failures in a row and the last cause, with the time of that failure when the record has it.
    /// nil when the source has no failure in a row, or the record does not know the cause.
    static func detailLine(_ model: VodSourceHealthModel, now: Date) -> String? {
        let failures: Int, cause: VodHealthCause?, at: Date?
        switch model.state {
        case .playbackOnly: return nil
        case .record(_, let n, let c, let t): failures = n; cause = c; at = t
        case .autoPaused(_, _, let n, let c, let t): failures = n; cause = c; at = t
        }
        guard failures >= 1, let cause else { return nil }
        let causeText = causeText(cause)
        var line = failures == 1 ? FL("连续失败 1 次 · 最近失败：\(verbatim: causeText)") : FL("连续失败 \(failures) 次 · 最近失败：\(verbatim: causeText)")
        if let at { line += " · " + ago(now.timeIntervalSince(at)) }
        return line
    }

    /// What VoiceOver reads.
    static func spoken(_ model: VodSourceHealthModel, now: Date) -> String {
        switch model.state {
        case .record, .playbackOnly: return badgeText(model, now: now)
        case .autoPaused(let retryAt, let probing, _, _, _):
            let paused: String
            if probing { paused = FL("已自动停用，正在重试") }
            else if retryAt.timeIntervalSince(now) < 60 { paused = FL("已自动停用，即将重试") }
            else { paused = FL("已自动停用，\(verbatim: relative(retryAt.timeIntervalSince(now)))重试") }
            return [paused, model.playback.map(playbackText)].compactMap { $0 }.joined(separator: FL("，"))
        }
    }

    /// The tooltip and VoiceOver hint of a paused source's mark.
    static func help(_ model: VodSourceHealthModel) -> String? {
        guard case .autoPaused = model.state else { return nil }
        return FL("连续失败 3 次后自动停用 30 分钟；之后再失败，依次停用 24 小时、7 天。到时会自动重试一次，成功就恢复。")
    }

    static func causeText(_ cause: VodHealthCause) -> String {
        switch cause {
        case .timeout: return FL("超时")
        case .unreachable: return FL("连不上")
        case .refused: return FL("要求跳转，未跟随")
        case .tooLarge: return FL("返回内容过大")
        case .httpError: return FL("服务器返回错误")
        case .unsupported: return FL("不是支持的接口")
        case .malformed: return FL("返回内容看不懂")
        }
    }

    /// A length of time in its largest unit, cut off rather than rounded (a pause with 23 h 59 min left is 23小时, not 24小时), in the
    /// app's language: 3天, 23小时, 5分钟. Less than a minute is a minute.
    static func duration(_ seconds: TimeInterval) -> String {
        let total = max(Int(seconds), 60)
        let components: DateComponents
        if total >= 86400 {
            components = DateComponents(day: total / 86400)
        } else if total >= 3600 {
            components = DateComponents(hour: total / 3600)
        } else {
            components = DateComponents(minute: total / 60)
        }
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.maximumUnitCount = 1
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = FlayerL10n.locale
        formatter.calendar = calendar
        let text = formatter.string(from: components) ?? ""
        // The system formatter writes "23 小时" with a space in Chinese; the spec words it "23小时" (a contradiction of the spec with the
        // formatter, noted in the stage note). Chinese text takes no space between a number and its unit.
        return FlayerL10n.locale.language.languageCode?.identifier == "zh"
            ? text.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\u{00A0}", with: "") : text
    }

    /// A relative time expression in its largest unit, cut off rather than rounded (a pause with 23 h 59 min left is "in 23 hours",
    /// not "in 24 hours"), in the app's language. Positive values are in the future, negative values in the past.
    static func relative(_ seconds: TimeInterval) -> String {
        let sign = seconds < 0 ? -1 : 1
        let total = max(Int(abs(seconds)), 60)
        let components: DateComponents
        if total >= 86400 {
            components = DateComponents(day: sign * (total / 86400))
        } else if total >= 3600 {
            components = DateComponents(hour: sign * (total / 3600))
        } else {
            components = DateComponents(minute: sign * (total / 60))
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = FlayerL10n.locale
        formatter.unitsStyle = .full
        formatter.dateTimeStyle = .numeric
        return formatter.localizedString(from: components)
    }

    /// Whether the badge text depends on the current clock (only an auto-paused source that is not currently probing).
    static func badgeNeedsClock(_ model: VodSourceHealthModel) -> Bool {
        if case .autoPaused(_, let probing, _, _, _) = model.state { return !probing }
        return false
    }

    /// Whether either the badge or the detail line of a row depends on the current clock.
    static func rowNeedsClock(_ model: VodSourceHealthModel?) -> Bool {
        guard let model else { return false }
        if badgeNeedsClock(model) { return true }
        switch model.state {
        case .playbackOnly: return false
        case .record(_, let failures, let cause, let at), .autoPaused(_, _, let failures, let cause, let at):
            return failures >= 1 && cause != nil && at != nil
        }
    }

    /// How long ago, in words: 刚刚 for less than a minute, else a localized relative time in the past.
    static func ago(_ seconds: TimeInterval) -> String {
        seconds < 60 ? FL("刚刚") : relative(-seconds)
    }
}

/// Single `TimelineSchedule` type for both static snapshots/idle rows and live minute-ticking rows, so `TimelineView`
/// keeps one structural view identity when health state transitions between static and time-dependent states.
struct VodMinuteClockSchedule: TimelineSchedule {
    enum Mode: Equatable {
        case fixed(Date)
        case everyMinute
    }

    let mode: Mode

    init(fixed date: Date) { mode = .fixed(date) }
    init(everyMinute: Bool, fallback: Date = Date()) { mode = everyMinute ? .everyMinute : .fixed(fallback) }

    func entries(from startDate: Date, mode timelineMode: TimelineScheduleMode) -> Entries {
        switch self.mode {
        case .fixed(let date):
            return Entries(fixed: date)
        case .everyMinute:
            return Entries(periodicFrom: startDate, interval: 60)
        }
    }

    struct Entries: Sequence, IteratorProtocol {
        private let fixed: Date?
        private var yieldedFixed = false
        private var nextDate: Date
        private let interval: TimeInterval

        init(fixed date: Date) {
            self.fixed = date
            self.nextDate = date
            self.interval = 0
        }

        init(periodicFrom startDate: Date, interval: TimeInterval) {
            self.fixed = nil
            self.nextDate = startDate
            self.interval = interval
        }

        mutating func next() -> Date? {
            if let fixed {
                guard !yieldedFixed else { return nil }
                yieldedFixed = true
                return fixed
            }
            let current = nextDate
            nextDate = current.addingTimeInterval(interval)
            return current
        }
    }
}

/// The health mark of a source (the source manager's rows and the 影视 detail's lines). The words follow the clock: with no `now` the mark
/// reads the time once a minute when its state depends on the clock, while keeping one `TimelineView` structure across state transitions.
struct VodSourceHealthBadge: View {
    let model: VodSourceHealthModel
    var now: Date? = nil
    var fitsSourceRow = false

    @Environment(\.flayerReduceMotion) private var reduceMotion

    var schedule: VodMinuteClockSchedule {
        if let now { return VodMinuteClockSchedule(fixed: now) }
        return VodMinuteClockSchedule(everyMinute: VodSourceHealthRules.badgeNeedsClock(model))
    }

    var body: some View {
        TimelineView(schedule) { context in
            mark(now: context.date)
        }
    }

    private func mark(now: Date) -> some View {
        let text = VodSourceHealthRules.badgeText(model, now: now)
        let hint = VodSourceHealthRules.help(model)
        return HStack(spacing: FlayerSpace.xxs) {
            ForEach(Array(VodSourceHealthRules.visualMarks(model).enumerated()), id: \.offset) { _, mark in
                glyph(mark, now: now)
                    .flayerLayoutProbe("vod.health.mark.\(VodSourceHealthRules.symbol(mark))")
            }
        }
        .help(fitsSourceRow ? [text, hint].compactMap { $0 }.joined(separator: "\n") : hint ?? "")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(VodSourceHealthRules.spoken(model, now: now))
        .accessibilityHint(hint ?? "")
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: model)
    }

    private func glyph(_ mark: VodSourceHealthModel, now: Date) -> some View {
        let text = VodSourceHealthRules.badgeText(mark, now: now)
        let symbol = VodSourceHealthRules.symbol(mark)
        let tone = VodSourceHealthRules.tone(mark)
        let full = FlayerBadge(text: text, tone: tone, symbol: symbol)
        // Unconstrained marks always choose the original badge. Keep one view tree as health changes.
        return ViewThatFits(in: fitsSourceRow ? .horizontal : []) {
            full
            // Only used after a single mark has been given the whole row and still cannot fit.
            HStack(spacing: FlayerSpace.xxs) {
                Image(systemName: symbol).flayerFont(size: FlayerMetrics.badgeGlyph, weight: .bold)
                    .fixedSize()
                Text(verbatim: text).flayerFont(.micro).tracking(0.3).lineLimit(1).truncationMode(.tail)
            }
            .padding(.horizontal, FlayerSpace.gap).padding(.vertical, FlayerSpace.xxs)
            .frame(minHeight: FlayerMetrics.badgeHeight)
            .foregroundStyle(tone == .neutral ? AnyShapeStyle(FlayerPalette.textSecondary) : AnyShapeStyle(FlayerPalette.warningText))
            .background(Capsule().fill(tone == .neutral ? AnyShapeStyle(FlayerPalette.fillSubtle) : AnyShapeStyle(FlayerPalette.warning.opacity(FlayerBadge.tintFillOpacity))))
            .overlay(Capsule().strokeBorder(FlayerPalette.hairline, lineWidth: FlayerMetrics.hairlineWidth))
        }
    }
}

// MARK: - Sizes of the source manager 0.7.0

extension FlayerMetrics {
    /// A row with a third line (the sheet's height estimate).
    static let vodSourceSheetRowTall: CGFloat = 70
    static let vodSourceSheetSectionImport: CGFloat = 96
    static let vodSourceSheetSectionFeeds: CGFloat = 120
    static let vodSourceSheetFeedRow: CGFloat = 52
    static let vodSourceSheetHiddenRow: CGFloat = 60
    /// The column at the right end of a row: the native small switch, or the glyph of a hidden source.
    static let vodSourceMarkerWidth: CGFloat = 44
    /// The same in the settings, whose switches are larger, and in a plain system form, whose are smaller.
    static let vodSourceSettingsMarkerWidth: CGFloat = 54
    static let vodSourceSmallMarkerWidth: CGFloat = 36
    static let vodSourceImportHeight: CGFloat = 460
    static let vodSourceImportResultBase: CGFloat = 300
    static let vodSourceImportResultRow: CGFloat = 28
    static let vodSourceImportResultMin: CGFloat = 360
    static let vodSourceFeedHeight: CGFloat = 380
    static let vodSourceSettingsHeight: CGFloat = 560
    static let vodSourceIntervalPopoverWidth: CGFloat = 240
}
