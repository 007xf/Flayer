import Foundation

enum VodSkipMark: Equatable { case introEnd, outroStart, midrollStart, midrollEnd }

enum VodSkipKind: Equatable { case intro, outro, midroll }

/// A skip point of the title's markers, as the inspector and the notices name it.
enum VodSkipPointRef: Equatable { case intro, outro, middle(Int) }

enum VodSkipRuleError: Error, Equatable { case introAfterOthers, outroBeforeOthers, midrollInsideOther, midrollEndBeforeStart, midrollLimit, notSeekable }

enum VodSkipRuleOutcome: Equatable { case write(VodSkipPoints), draft(start: Double) }

/// What the menus (播放 › 跳过 ▸ and the 影视 line menu) need to know about the skip points of the playing title.
struct VodSkipMenuState: Equatable {
    /// `allowsVod(.skipPoints)` and a 影视 item is playing.
    var isPresent = false
    /// `allowsVod(.midrollSkips)`.
    var showsMidroll = false
    var canMark = false
    /// `canMark` and a mid-roll start is waiting for its end.
    var canEndMidroll = false
    var hasPoints = false
    var isFilm = false
    var manageTitle = ""
    var clearTitle = ""
}

enum VodSkipRules {
    /// The most mid-roll segments a title keeps (the same bound as `VodSkipPoints`).
    static let midrollLimit = 64

    /// What kind of skip the backend made: the end card kind when the skip reaches the end of the episode or starts inside the outro,
    /// the intro when it lands on the intro's end point from before it, a mid-roll segment otherwise. Source seconds throughout.
    static func kind(from: Double, to: Double, isTerminal: Bool, markers: VodSkipPoints, sourceDuration: Double?) -> VodSkipKind {
        if isTerminal { return .outro }
        if let outro = markers.outroStart, from >= outro { return .outro }
        if let intro = markers.introEnd, abs(to - intro) < 0.5, from < intro { return .intro }
        return .midroll
    }

    /// Writes a mark at source second `p` into the markers, or says why it cannot be written. The checks agree with
    /// `VodSkipPoints.validated()` and give the specific reason.
    static func apply(_ mark: VodSkipMark, at p: Double, to m: VodSkipPoints, draft: Double?, canMark: Bool) -> Result<VodSkipRuleOutcome, VodSkipRuleError> {
        guard canMark, p.isFinite else { return .failure(.notSeekable) }
        switch mark {
        case .introEnd:
            guard p > 0, m.outroStart.map({ p < $0 }) ?? true, m.middle.allSatisfy({ p <= $0.start }) else { return .failure(.introAfterOthers) }
            var next = m
            next.introEnd = p
            return .success(.write(next))
        case .outroStart:
            guard p > 0, m.introEnd.map({ p > $0 }) ?? true, m.middle.allSatisfy({ p >= $0.end }) else { return .failure(.outroBeforeOthers) }
            var next = m
            next.outroStart = p
            return .success(.write(next))
        case .midrollStart:
            guard m.middle.count < midrollLimit else { return .failure(.midrollLimit) }
            guard m.introEnd.map({ p >= $0 }) ?? true, m.outroStart.map({ p < $0 }) ?? true,
                  !m.middle.contains(where: { $0.start <= p && p < $0.end }) else { return .failure(.midrollInsideOther) }
            return .success(.draft(start: p))
        case .midrollEnd:
            guard let start = draft, p > start else { return .failure(.midrollEndBeforeStart) }
            guard m.middle.count < midrollLimit else { return .failure(.midrollLimit) }
            guard m.introEnd.map({ start >= $0 }) ?? true, m.outroStart.map({ p <= $0 }) ?? true,
                  !m.middle.contains(where: { start < $0.end && $0.start < p }) else { return .failure(.midrollInsideOther) }
            var next = m
            next.middle = (m.middle + [VodMarkerInterval(start: start, end: p)]).sorted { $0.start < $1.start }
            return .success(.write(next))
        }
    }

    static func menuState(isPresent: Bool, showsMidroll: Bool, stageReady: Bool, canSeek: Bool, hasDuration: Bool, titleKey: String?,
                          episodeNumber: Int, markers: VodSkipPoints?, markersUnreadable: Bool, draft: Double?) -> VodSkipMenuState {
        let canMark = stageReady && canSeek && hasDuration && titleKey != nil && !markersUnreadable
        let film = episodeNumber == 0
        return VodSkipMenuState(
            isPresent: isPresent, showsMidroll: showsMidroll, canMark: canMark, canEndMidroll: canMark && draft != nil,
            hasPoints: markers.map { $0.introEnd != nil || $0.outroStart != nil || !$0.middle.isEmpty } ?? false,
            isFilm: film,
            manageTitle: film ? FL("管理本片跳过点…") : FL("管理本剧跳过点…"),
            clearTitle: film ? FL("清除本片跳过点") : FL("清除本剧跳过点"))
    }

    /// The state while nothing plays.
    static var menuStateWithoutFilm: VodSkipMenuState {
        menuState(isPresent: false, showsMidroll: false, stageReady: false, canSeek: false, hasDuration: false, titleKey: nil, episodeNumber: 0,
                  markers: nil, markersUnreadable: false, draft: nil)
    }

    /// The title of the undo of one kind of skip (编辑 › 撤销 and the notice).
    static func undoTitle(_ kind: VodSkipKind) -> String {
        switch kind {
        case .intro: return FL("撤销跳过片头")
        case .outro: return FL("撤销跳过片尾")
        case .midroll: return FL("撤销跳过片中段")
        }
    }

    /// The text of the notice after a skip of this kind.
    static func skippedText(_ kind: VodSkipKind) -> String {
        switch kind {
        case .intro: return FL("已跳过片头")
        case .outro: return FL("已跳过片尾")
        case .midroll: return FL("已跳过片中段")
        }
    }

    /// Why a mark could not be written.
    static func message(_ error: VodSkipRuleError) -> String {
        switch error {
        case .introAfterOthers: return FL("片头结束点必须早于片尾开始点和所有片中段。")
        case .outroBeforeOthers: return FL("片尾开始点必须晚于片头结束点和所有片中段。")
        case .midrollInsideOther: return FL("片中段不能落在片头里、片尾里或已有的片中段里。")
        case .midrollEndBeforeStart: return FL("片中段的结束点必须晚于起点。")
        case .midrollLimit: return FL("片中段最多 64 段。")
        case .notSeekable: return FL("现在不能标记：等视频可以拖动进度后再试。")
        }
    }
}
