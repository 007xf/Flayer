import SwiftUI

extension FlayerMetrics {
    static let vodReasonFactsMinWidth: CGFloat = 220
}

struct VodLineThresholds: Equatable {
    var minimumHeight: Int
    var minimumBitrate: Int
    static let none = Self(minimumHeight: 0, minimumBitrate: 0)
}

struct VodLineReasonRow: Equatable, Identifiable {
    enum Style: Equatable { case chosen, ranked, excluded }
    var id: String
    var rankText: String
    var title: String
    var facts: String
    var reason: String
    var style: Style
    var spokenLabel: String
    var spokenValue: String
}

struct VodLineReasonsModel: Equatable {
    var summary: String
    var ranked: [VodLineReasonRow]
    var excluded: [VodLineReasonRow]
    var footnotes: [String]
}

/// Project D7 from the same decisions as playback. Never infer a rank from speed, or report the default score of an untested source.
enum VodLineReasonRules {
    static func bitrateText(_ bits: Int) -> String {
        if bits < 1_000_000 { return "\(bits / 1_000) kbps" }
        return FlayerL10n.decimal("%.1f Mbps", Double(bits) / 1_000_000)
    }

    static func reasonText(_ reason: VodLineReason, episode: Int?, thresholds: VodLineThresholds) -> String {
        switch reason {
        case .chosen: return FL("已选用")
        case .manuallyPreferred: return FL("你手动选的线路")
        case .followQualityUpgrade: return FL("追更：下一集改用更清晰的线路")
        case .lowerRank: return FL("排名靠后")
        case .sourcePlaybackFault: return FL("这个源播放时出过故障")
        case .unprobed: return FL("尚未测速")
        case .timeout: return FL("超时")
        case .notVideo: return FL("地址不是视频")
        case .unreachable: return FL("连不上")
        case .missingEpisode:
            if let episode, episode > 0 { return FL("缺少第 \(episode) 集") }
            return FL("没有可播放的内容")
        case .lowResolution:
            guard let quality = VodDetailRules.quality(height: thresholds.minimumHeight) else { return FL("画质未知，无法确认是否达到最低要求") }
            return FL("低于最低清晰度 \(quality)")
        case .lowBitrate: return FL("低于最低码率 \(bitrateText(thresholds.minimumBitrate))")
        case .qualityUnknown: return FL("画质未知，无法确认是否达到最低要求")
        case .cooldown: return FL("源已自动停用")
        case .disabled: return FL("源已停用")
        case .noLines: return FL("源没有给出线路")
        }
    }

    static func facts(_ d: VodLineDecision, showsHealth: Bool = false) -> String {
        var words: [String] = []
        if let quality = VodDetailRules.quality(height: d.resolutionHeight) { words.append(quality) }
        if let bitrate = d.bitrate, bitrate > 0 { words.append(FL("码率 \(bitrateText(bitrate))")) }
        if let band = d.fluencyBand, let rating = VodFluencyRating(rawValue: band) { words.append(VodDetailRules.fluencyText(rating)) }
        if d.requiresPlaybackVerification { words.append(FL("待播放验证")) }
        if showsHealth { words.append(FL("成功率 \(d.healthPercent)%")) }
        if d.episodeCount > 0 { words.append(FL("\(d.episodeCount) 集")) }
        if d.eligible, d.reason != .unprobed, d.rankScorePercent.isFinite { words.append(FL("得分 \(Int(min(100, max(0, d.rankScorePercent)).rounded()))%")) }
        return words.joined(separator: " · ")
    }

    static func model(_ decisions: [VodLineDecision], title: VodTitle, sourceNames: [UUID: String], episode: Int?,
                      thresholds: VodLineThresholds, isProbing: Bool, healthIDs: Set<UUID> = []) -> VodLineReasonsModel {
        var names = sourceNames
        for offer in title.offers { names[offer.source.id] = offer.source.name }
        func labels(_ d: VodLineDecision) -> (String, String?) {
            let name = names[d.sourceID] ?? FL("源")
            guard let line = d.line else { return (name, nil) }
            if let resolved = VodDetailRules.resolve(line, in: title) { return (name, VodDetailRules.lineName(resolved.line)) }
            return (name, line.lineName.isEmpty ? FL("线路 \(line.lineIndex + 1)") : line.lineName)
        }
        func row(index: Int, decision d: VodLineDecision) -> VodLineReasonRow {
            let (name, lineName) = labels(d)
            let label = [name, lineName].compactMap { $0 }.joined(separator: " · ")
            let reason = reasonText(d.reason, episode: episode, thresholds: thresholds)
            let details = facts(d, showsHealth: healthIDs.contains(d.sourceID))
            let rank = d.eligible && d.reason != .unprobed ? d.rank : nil
            let style: VodLineReasonRow.Style = switch d.reason {
            case .chosen, .manuallyPreferred, .followQualityUpgrade: .chosen
            case .lowerRank, .sourcePlaybackFault, .unprobed: .ranked
            case .timeout, .notVideo, .unreachable, .missingEpisode, .lowResolution, .lowBitrate,
                 .qualityUnknown, .cooldown, .disabled, .noLines: .excluded
            }
            let spoken = rank.map { FL("第 \($0) 名") + ", " + label } ?? label
            return .init(id: "\(d.sourceID):\(index)", rankText: rank.map(String.init) ?? "–", title: label,
                         facts: details, reason: reason, style: style, spokenLabel: spoken,
                         spokenValue: [details, reason].filter { !$0.isEmpty }.joined(separator: ", "))
        }

        let ranked = decisions.enumerated().filter { $0.element.eligible && $0.element.reason != .unprobed }
            .sorted { ($0.element.rank ?? .max) < ($1.element.rank ?? .max) }
        let unmeasured = decisions.enumerated().filter { $0.element.reason == .unprobed }
        let excluded = decisions.enumerated().filter { !$0.element.eligible && $0.element.reason != .unprobed }
        let count = decisions.count
        let summary: String
        if decisions.isEmpty {
            summary = FL("还没有可以说明的线路。")
        } else if isProbing || (ranked.isEmpty && !unmeasured.isEmpty) {
            summary = FL("正在测速，结果会随测速更新。")
        } else if let best = ranked.first?.element {
            let (source, label) = labels(best)
            let line = label ?? FL("线路")
            if count == 1 { summary = FL("已选用 \(source) · \(line)；只有这一条线路") }
            else if excluded.isEmpty { summary = FL("已选用 \(source) · \(line)；共 \(count) 条线路") }
            else { summary = FL("已选用 \(source) · \(line)；共 \(count) 条线路，\(excluded.count) 条没有参与选择") }
        } else {
            summary = FL("\(count) 条线路都没有参与选择")
        }
        var footnotes = [FL("只列出给出这部片或明确出错的源；没有这部片的源不会出现在这里。")]
        if !decisions.isEmpty, thresholds.minimumHeight > 0 || thresholds.minimumBitrate > 0 {
            footnotes.append(FL("最低清晰度与最低码率在设置的“影视 › 源功能”里修改。"))
        }
        return .init(summary: summary, ranked: (ranked + unmeasured).map { row(index: $0.offset, decision: $0.element) },
                     excluded: excluded.map { row(index: $0.offset, decision: $0.element) }, footnotes: footnotes)
    }

    static func episode(_ data: VodDetailData) -> Int? {
        VodDetailRules.kind(data.title) == .series ? VodDetailRules.seriesPlayEpisode(data) : nil
    }

    static func model(for data: VodDetailData, episode: Int? = nil) -> VodLineReasonsModel? {
        guard let decisions = data.reasons else { return nil }
        return model(decisions, title: data.title, sourceNames: data.reasonSourceNames, episode: episode ?? self.episode(data),
                     thresholds: data.thresholds, isProbing: data.isProbing, healthIDs: Set(data.sourceHealth.compactMap { $0.value.successRate == nil ? nil : $0.key }))
    }

    @MainActor static func fill(_ data: inout VodDetailData, store: VodStore, episode: Int?) {
        data.reasons = try? store.explainLines(for: data.title, episode: episode)
        guard data.reasons != nil else { return }
        let options = store.supplyOptions
        data.thresholds = .init(minimumHeight: options.minimumHeight, minimumBitrate: options.minimumBitrate)
        for source in store.sourceRowsForDisplay { data.reasonSourceNames[source.id] = source.name }
    }
}

/// Both the detail and the panel above a video draw this exact value-only view.
struct VodLineReasonsSection: View {
    let model: VodLineReasonsModel
    let expanded: Bool
    let toggle: () -> Void
    var style = VodSectionStyle.panel
    @Environment(\.flayerIncreaseContrast) private var contrast
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @StateObject private var summaryHover = FlayerLocal(false)

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xs) {
            summaryRow
            if expanded {
                VStack(alignment: .leading, spacing: 0) {
                    group(FL("可用的线路"), rows: model.ranked, first: true)
                    group(FL("排除的线路"), rows: model.excluded, first: model.ranked.isEmpty)
                    ForEach(model.footnotes, id: \.self) { note in
                        Text(note).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textTertiary)
                            .fixedSize(horizontal: false, vertical: true).padding(.top, FlayerSpace.xs)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(isRoom ? 0 : FlayerSpace.md)
                .padding(.leading, isRoom ? RoomMetrics.lineGlyphWidth : 0)
                .background { if !isRoom { RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).fill(FlayerPalette.quietFill) } }
                .overlay {
                    if contrast, !isRoom { RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).strokeBorder(FlayerPalette.hairline, lineWidth: 1) }
                }
                .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
        }
    }

    private var isRoom: Bool { style == .room }
    private var titleStyle: FlayerTextStyle { isRoom ? .roomLine : .rowLabel }
    private var captionStyle: FlayerTextStyle { isRoom ? .roomCaption : .cardCaption }

    /// This row alone allows a second summary line; the shared FlayerRow keeps its one-line subtitle.
    private var summaryRow: some View {
        let title = FL("为什么选这条线路")
        return Button {
            withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)) { toggle() }
        } label: {
            summaryLabel(title)
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
        .onHover { summaryHover.value = $0 }
        .flayerFullText(model.summary)
        .accessibilityLabel(title)
        .accessibilityValue(model.summary + ", " + (expanded ? FL("已展开") : FL("已收起")))
    }

    private func summaryLabel(_ title: String) -> some View {
        let hover = hoverOverride ?? summaryHover.value
        let fill = hover && !isRoom ? AnyShapeStyle(FlayerPalette.quietFill) : AnyShapeStyle(Color.clear)
        return HStack(spacing: FlayerSpace.control) {
            Image(systemName: "questionmark.circle")
                .font(.flayerGlyph(FlayerMetrics.rowSymbolSize)).foregroundStyle(FlayerPalette.textSecondary)
                .frame(width: isRoom ? RoomMetrics.lineGlyphWidth - FlayerSpace.control : FlayerMetrics.rowGlyph, height: FlayerMetrics.rowGlyph, alignment: isRoom ? .leading : .center)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                Text(title).flayerFont(titleStyle).foregroundStyle(FlayerPalette.textPrimary)
                    .lineLimit(1).truncationMode(.middle)
                Text(model.summary).flayerFont(captionStyle).foregroundStyle(FlayerPalette.textSecondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, FlayerSpace.xs)
            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                .flayerFont(captionStyle).foregroundStyle(FlayerPalette.textSecondary).accessibilityHidden(true)
        }
        .padding(.horizontal, isRoom ? 0 : FlayerSpace.control)
        .padding(.vertical, isRoom ? FlayerSpace.gap : FlayerSpace.xxs)
        .frame(maxWidth: .infinity, minHeight: FlayerMetrics.rowHeightTwoLines, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous).fill(fill))
        .background { if hover, isRoom { RoomBeam(strength: RoomPalette.hoverBeam).padding(.leading, -RoomMetrics.beamLead) } }
        .contentShape(Rectangle())
    }

    @ViewBuilder private func group(_ heading: String, rows: [VodLineReasonRow], first: Bool) -> some View {
        if !rows.isEmpty {
            // The card already supplies the outer inset. Only a later group needs the header's own top gap.
            if isRoom {
                Text(heading).flayerFont(.roomCategory).foregroundStyle(FlayerPalette.textPrimary).accessibilityAddTraits(.isHeader)
                    .padding(.top, first ? FlayerSpace.xs : FlayerSpace.lg).padding(.bottom, FlayerSpace.xs)
            } else {
                FlayerSectionHeader(title: heading).padding(.top, first ? -FlayerMetrics.groupLabelTop : 0)
            }
            ForEach(rows) { row in
                HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
                    Text(row.rankText).flayerFont(.headline).monospacedDigit().foregroundStyle(FlayerPalette.textSecondary)
                        .frame(width: FlayerSpace.xl, alignment: isRoom ? .leading : .trailing)
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
                            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                                name(row)
                                facts(row)
                            }.frame(minWidth: FlayerMetrics.vodReasonFactsMinWidth, idealWidth: FlayerMetrics.vodReasonFactsMinWidth,
                                    maxWidth: .infinity, alignment: .leading)
                            reason(row).fixedSize(horizontal: true, vertical: false)
                        }
                        VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                            name(row)
                            reason(row)
                            facts(row)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.vertical, FlayerSpace.gap)
                .accessibilityElement(children: .combine).accessibilityLabel(row.spokenLabel).accessibilityValue(row.spokenValue)
            }
        }
    }

    private func name(_ row: VodLineReasonRow) -> some View {
        Text(row.title).flayerFont(titleStyle).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.middle)
            .flayerFullText(row.title)
    }

    @ViewBuilder private func facts(_ row: VodLineReasonRow) -> some View {
        if !row.facts.isEmpty {
            Text(row.facts).flayerFont(captionStyle).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func reason(_ row: VodLineReasonRow) -> some View {
        switch row.style {
        case .chosen:
            ViewThatFits(in: .horizontal) {
                FlayerBadge(text: row.reason, tone: .neutral)
                    .flayerLayoutProbe("vod.line.reason.badge.\(row.id)")
                Text(row.reason).flayerFont(captionStyle).foregroundStyle(FlayerPalette.textPrimary).fixedSize(horizontal: false, vertical: true)
            }
        case .excluded:
            Label {
                Text(row.reason).foregroundStyle(FlayerPalette.warningText)
                    .flayerLayoutProbe("vod.line.reason.warning.\(row.id)")
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(FlayerPalette.warning)
            }
            .flayerFont(captionStyle).fixedSize(horizontal: false, vertical: true)
        case .ranked:
            Text(row.reason).flayerFont(captionStyle).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Player adapter. A panel snapshot can use init(fixture:initiallyExpanded:) even without a session.
/// The frozen live initializer also accepts a detail snapshot with the same title key, never falling through to a live store.
struct VodLineReasonsSectionLive: View {
    private let current: @MainActor () -> VodLineReasonsModel?
    private let initiallyExpanded: Bool
    private let itemKey: String?
    @StateObject private var expanded = FlayerLocal<Bool?>(nil)

    init(session: FlayerSession, title: VodTitle, episode: Int, initiallyExpanded: Bool) {
        self.initiallyExpanded = initiallyExpanded
        itemKey = "\(title.titleKey)|\(episode)"
        current = {
            let number: Int? = episode > 0 && VodDetailRules.kind(title) == .series ? episode : nil
            if let fixture = session.snapshotVodDetail {
                guard fixture.data.title.titleKey == title.titleKey else { return nil }
                return VodLineReasonRules.model(for: fixture.data, episode: number)
            }
            guard session.snapshotVodLineMenu == nil else { return nil }
            let prefs = (session.attachedPreferences ?? .shared).value
            guard prefs.allowsVod(.sourceExplanations) else { return nil }
            let store = session.vod
            var data = VodDetailData(title: title)
            data.isProbing = store.isProbingLines && store.selectedTitle?.titleKey == title.titleKey
            if prefs.allowsVod(.sourceHealth) { data.sourceHealth = store.sourceHealth }
            VodLineReasonRules.fill(&data, store: store, episode: number)
            return VodLineReasonRules.model(for: data, episode: number)
        }
    }

    init(fixture: VodLineReasonsModel, initiallyExpanded: Bool) {
        self.initiallyExpanded = initiallyExpanded
        itemKey = nil
        current = { fixture }
    }

    var body: some View {
        if let model = current() {
            VodLineReasonsSection(model: model, expanded: expanded.value ?? initiallyExpanded) {
                expanded.value = !(expanded.value ?? initiallyExpanded)
            }
            .onChange(of: initiallyExpanded) { expanded.value = nil }
            .onChange(of: itemKey) { expanded.value = nil }
            .onDisappear { expanded.value = nil }
        }
    }
}
