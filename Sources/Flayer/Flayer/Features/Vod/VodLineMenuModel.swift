import Foundation

// The pure rules of the player's line menu and of the messages a line switch shows (UI spec 1.4): whether the menu belongs to what plays,
// its label, its items, which choice does what, and the four OSD texts. No views and no store: the menu draws what these say.

/// What the menu needs of a line: its names and what is known of how it measured.
struct VodMenuLine: Equatable {
    var selection: VodLineSelection
    var name: String
    var quality: String?
    var isPlayable: Bool
}

struct VodMenuSection: Equatable, Identifiable {
    var id: String { sourceName + "|" + (lines.first.map { "\($0.selection.sourceID)" } ?? "") }
    /// The name the menu shows: the source's, with 已自动停用 behind it while the source is cooling down.
    var sourceName: String
    var lines: [VodMenuLine]
    /// The source is resting after failures (its lines cannot be chosen).
    var isCoolingDown = false
}

/// What the menu holds beyond the lines: 为什么选这条线路…, and 跳过 ▸ with its state. The default holds neither (the 0.6.2 menu).
struct VodLineMenuExtras: Equatable {
    /// 为什么选这条线路… exists.
    var showsReasons = false
    var reasonsEnabled = false
    /// nil = 跳过 ▸ does not exist.
    var skip: VodSkipMenuState?
}

/// A line as the messages name it.
struct VodLineName: Equatable {
    var source: String
    var line: String
}

/// One item of the menu.
struct VodMenuItem: Equatable, Identifiable {
    enum Kind: Equatable {
        case automatic
        case line(VodLineSelection)
        case detail
    }

    var id: String
    var kind: Kind
    var title: String
    var isEnabled: Bool
}

struct VodLineMenuModel: Equatable {
    /// The label on the transport bar.
    var label: String
    /// A line switch is reopening the video.
    var isSwitching: Bool
    var automatic: VodMenuItem
    var sections: [(name: String, items: [VodMenuItem])]
    var detail: VodMenuItem
    var extras = VodLineMenuExtras()

    static func == (lhs: VodLineMenuModel, rhs: VodLineMenuModel) -> Bool {
        lhs.label == rhs.label && lhs.isSwitching == rhs.isSwitching && lhs.automatic == rhs.automatic && lhs.detail == rhs.detail
            && lhs.extras == rhs.extras
            && lhs.sections.count == rhs.sections.count
            && zip(lhs.sections, rhs.sections).allSatisfy { $0.name == $1.name && $0.items == $1.items }
    }
}

/// What stands in the OSD after a line switch.
enum VodLineSwitchOutcome: Equatable {
    /// The player moved on by itself because the video stalled.
    case automatic(VodLineName)
    case manual(VodLineName)
    case nothingToSwitchTo
    /// The switch was refused or did not work: the old line goes on.
    case failed(VodLineName)
}

enum VodLineMenuRules {
    static let tick = " ✓"

    /// The menu belongs to what plays when it is a 影视 item.
    static func isVodPlayback(url: URL?) -> Bool { url?.scheme?.lowercased() == VodURLCodec.scheme }

    /// The lines of a title as the menu lists them, one section per offer in configured order. A source in `cooling` keeps its section
    /// (named with 已自动停用) and its lines, which cannot be chosen.
    static func sections(of title: VodTitle, probes: [VodLineSelection: VodLineProbeResult], cooling: Set<UUID> = []) -> [VodMenuSection] {
        title.offers.compactMap { offer in
            let lines = VodDetailRules.playableLines(offer).map { line -> VodMenuLine in
                let selection = VodDetailRules.selection(offer, line)
                let result = probes[selection]
                return VodMenuLine(selection: selection, name: VodDetailRules.lineName(line),
                                   quality: VodDetailRules.quality(height: result?.resolutionHeight), isPlayable: result?.canAttemptPlayback != false)
            }
            guard !lines.isEmpty else { return nil }
            let resting = cooling.contains(offer.source.id)
            return VodMenuSection(sourceName: resting ? FL("\(verbatim: offer.source.name) · 已自动停用") : offer.source.name, lines: lines,
                                  isCoolingDown: resting)
        }
    }

    /// The sources that rest after failures: a cooldown level and a retry time that has not come yet. Empty when the source health switch
    /// is off.
    static func cooling(health: [UUID: VodSourceHealth], now: Date, allowed: Bool) -> Set<UUID> {
        guard allowed else { return [] }
        return Set(health.compactMap { id, value in value.cooldownLevel > 0 && (value.retryAt.map { $0 > now } ?? false) ? id : nil })
    }

    /// What the menu holds beyond the lines. 为什么选这条线路… needs `showsExplanations`; it is enabled while the store still holds the
    /// title. 跳过 ▸ is there when the skip menu state says it is present.
    static func extras(showsExplanations: Bool, hasTitle: Bool, skip: VodSkipMenuState) -> VodLineMenuExtras {
        VodLineMenuExtras(showsReasons: showsExplanations, reasonsEnabled: showsExplanations && hasTitle, skip: skip.isPresent ? skip : nil)
    }

    /// The line that plays now: the one the item's own record names when the title has it (the record is what the player opened), else the
    /// store's choice.
    static func current(title: VodTitle, record: VodItemRecord?, chosen: VodLineSelection?) -> VodLineSelection? {
        if let record {
            for offer in title.offers where offer.source.id == record.sourceID && offer.vodID == record.vodID {
                if let line = VodDetailRules.playableLines(offer).first(where: { $0.name == record.line }) {
                    return VodDetailRules.selection(offer, line)
                }
            }
        }
        return chosen
    }

    static func name(of selection: VodLineSelection?, in title: VodTitle?) -> VodLineName? {
        guard let selection, let title, let found = VodDetailRules.resolve(selection, in: title) else { return nil }
        return VodLineName(source: found.offer.source.name, line: VodDetailRules.lineName(found.line))
    }

    /// `示例源 A · 线路 1`.
    static func nameText(_ name: VodLineName) -> String { FL("\(verbatim: name.source) · \(verbatim: name.line)") }

    /// `线路 1 · 1080p`, or the name alone when the height is not known.
    static func itemTitle(_ line: VodMenuLine, isCurrent: Bool) -> String {
        let base = line.quality.map { FL("\(verbatim: line.name) · \(verbatim: $0)") } ?? line.name
        return base + (isCurrent ? tick : "")
    }

    /// The menu for a title that plays. `current` is the line that plays, `manual` the hand-picked one (nil: automatic).
    static func model(title: VodTitle, probes: [VodLineSelection: VodLineProbeResult], current: VodLineSelection?, manual: VodLineSelection?,
                      isSwitching: Bool, cooling: Set<UUID> = [], extras: VodLineMenuExtras = VodLineMenuExtras()) -> VodLineMenuModel {
        let automatic = manual == nil
        let label: String
        if isSwitching { label = FL("正在换线路…") }
        else if let named = name(of: current, in: title) { label = nameText(named) }
        else { label = FL("换线路") }
        let sections = sections(of: title, probes: probes, cooling: cooling).map { section in
            (name: section.sourceName, items: section.lines.map { line in
                VodMenuItem(id: "\(line.selection.sourceID)|\(line.selection.vodID)|\(line.selection.lineIndex)|\(line.selection.lineName)",
                            kind: .line(line.selection), title: itemTitle(line, isCurrent: !automatic && manual == line.selection),
                            isEnabled: line.isPlayable && !section.isCoolingDown)
            })
        }
        return VodLineMenuModel(
            label: label, isSwitching: isSwitching,
            automatic: VodMenuItem(id: "auto", kind: .automatic, title: FL("自动") + (automatic ? tick : ""), isEnabled: true),
            sections: sections,
            detail: VodMenuItem(id: "detail", kind: .detail, title: FL("在详情页里选…"), isEnabled: true), extras: extras)
    }

    /// The menu of an item whose title the store no longer holds (it was opened from 最近播放): the line its record names, and the way
    /// to the detail layer.
    static func recordOnlyModel(record: VodItemRecord?, sourceName: String?, isSwitching: Bool,
                                extras: VodLineMenuExtras = VodLineMenuExtras()) -> VodLineMenuModel {
        let label: String
        if isSwitching { label = FL("正在换线路…") }
        else if let record, let sourceName {
            let line = record.line.trimmingCharacters(in: .whitespacesAndNewlines)
            label = line.isEmpty ? sourceName : nameText(VodLineName(source: sourceName, line: line))
        } else { label = FL("换线路") }
        return VodLineMenuModel(
            label: label, isSwitching: isSwitching,
            automatic: VodMenuItem(id: "auto", kind: .automatic, title: FL("自动") + tick, isEnabled: false),
            sections: [], detail: VodMenuItem(id: "detail", kind: .detail, title: FL("在详情页里选…"), isEnabled: true), extras: extras)
    }

    // MARK: Choosing

    /// What a choice in the menu does.
    enum Choice: Equatable {
        /// Nothing: it is the choice that already stands.
        case ignore
        /// Switch the line and reopen the video at its position.
        case switchLine(VodLineSelection?)
        /// Only remember the choice: it is the line that plays already.
        case pin(VodLineSelection)
    }

    static func choice(_ selection: VodLineSelection?, current: VodLineSelection?, manual: VodLineSelection?) -> Choice {
        guard let selection else { return manual == nil ? .ignore : .switchLine(nil) }
        if manual == selection { return .ignore }
        if current == selection { return .pin(selection) }
        return .switchLine(selection)
    }

    // MARK: Messages

    /// What a refused or finished switch says: the line it moved to, or the line that plays on.
    static func outcome(accepted: Bool, now: VodLineName?, before: VodLineName?) -> VodLineSwitchOutcome {
        if accepted, let now { return .manual(now) }
        if let before { return .failed(before) }
        return .nothingToSwitchTo
    }

    /// The OSD text and symbol of an outcome.
    static func osd(_ outcome: VodLineSwitchOutcome) -> (text: String, symbol: String) {
        let swirl = "arrow.triangle.2.circlepath"
        switch outcome {
        case .automatic(let name): return (FL("卡住了，已换到 \(verbatim: name.source) · \(verbatim: name.line)"), swirl)
        case .manual(let name): return (FL("已换到 \(verbatim: name.source) · \(verbatim: name.line)"), swirl)
        case .nothingToSwitchTo: return (FL("没有别的线路可以换了"), "exclamationmark.triangle")
        case .failed(let name): return (FL("换线路没成功，继续用 \(verbatim: name.source) · \(verbatim: name.line)"), swirl)
        }
    }
}
