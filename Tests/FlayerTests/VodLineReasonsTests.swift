import Foundation
import Testing
@testable import Flayer

@MainActor struct VodLineReasonsTests {
    private let name = "星环战记"  // l10n-ignore
    private let id = UUID()
    private var title: VodTitle { .init(id: "t", titleKey: "k-t", title: name, year: 2024, offers: []) }
    private let thresholds = VodLineThresholds(minimumHeight: 720, minimumBitrate: 1_000_000)

    private func decision(_ reason: VodLineReason, rank: Int? = nil, quality: Int? = nil, bitrate: Int? = nil) -> VodLineDecision {
        .init(sourceID: id, line: nil, eligible: rank != nil, reason: reason, rank: rank, rankScorePercent: rank == 1 ? 100 : 66.7,
              healthPercent: 92, resolutionHeight: quality, bitrate: bitrate, episodeCount: 0, fluencyBand: nil)
    }

    private func describe(_ decisions: [VodLineDecision], limits: VodLineThresholds = .none, probing: Bool = false,
                          health: Set<UUID> = []) -> VodLineReasonsModel {
        VodLineReasonRules.model(decisions, title: title, sourceNames: [id: "A"], episode: 3, thresholds: limits, isProbing: probing, healthIDs: health)
    }

    @Test func everyReasonHasText() {
        let values: [VodLineReason] = [.chosen, .manuallyPreferred, .followQualityUpgrade, .lowerRank, .sourcePlaybackFault, .timeout, .notVideo,
                                       .unreachable, .missingEpisode, .lowResolution, .lowBitrate, .qualityUnknown, .cooldown, .disabled, .unprobed, .noLines]
        let texts = values.map { VodLineReasonRules.reasonText($0, episode: 3, thresholds: thresholds) }
        #expect(!texts.contains("") && Set(texts).count == values.count)
        #expect(texts.contains(FL("缺少第 \(3) 集")))
        #expect(VodLineReasonRules.reasonText(.missingEpisode, episode: nil, thresholds: .none) == FL("没有可播放的内容"))
        let minimum = FlayerL10n.decimal("%.1f Mbps", 1.0)
        #expect(texts.contains(FL("低于最低码率 \(minimum)")))
        #expect(texts.contains(FL("低于最低清晰度 \("720p")")))
    }

    @Test func rowsSplitIntoRankedAndExcluded() {
        let m = describe([decision(.lowerRank, rank: 3), decision(.timeout), decision(.manuallyPreferred, rank: 1),
                          decision(.noLines), decision(.lowerRank, rank: 2)])
        #expect(m.ranked.map(\.rankText) == ["1", "2", "3"])
        #expect(m.ranked.map(\.style) == [.chosen, .ranked, .ranked])
        #expect(m.excluded.map(\.reason) == [FL("超时"), FL("源没有给出线路")])
        #expect(m.excluded.allSatisfy { $0.style == .excluded && $0.rankText == "–" })
        #expect(Set((m.ranked + m.excluded).map(\.id)).count == 5)
        #expect(m.ranked[0].spokenLabel.contains(FL("第 \(1) 名")))
        #expect(m.ranked[1].spokenValue.contains(FL("得分 \(67)%")))
    }

    @Test func unmeasuredLinesFollowTheRanksAndDoNotCountAsExcluded() {
        let input = [decision(.unprobed, rank: 7), decision(.lowerRank, rank: 3), decision(.timeout),
                     decision(.unprobed), decision(.chosen, rank: 1)]
        let model = describe(input)
        let waiting = FL("尚未测速")
        #expect(model.ranked.map(\.rankText) == ["1", "3", "–", "–"])
        #expect(model.ranked.suffix(2).map(\.reason) == [waiting, waiting])
        #expect(model.ranked.suffix(2).allSatisfy { $0.style == .ranked && !$0.facts.contains(FL("得分 \(67)%")) })
        #expect(model.excluded.map(\.reason) == [FL("超时")])
        let source = "A", line = FL("线路")
        #expect(model.summary == FL("已选用 \(source) · \(line)；共 \(5) 条线路，\(1) 条没有参与选择"))
        #expect(describe(input, probing: true).summary == FL("正在测速，结果会随测速更新。"))
    }

    @Test func aPreferredLineCanBeChosenFromSecondPlace() {
        let m = describe([decision(.lowerRank, rank: 1), decision(.manuallyPreferred, rank: 2)])
        #expect(m.ranked.map(\.rankText) == ["1", "2"])
        #expect(m.ranked.map(\.style) == [.ranked, .chosen])
        #expect(m.ranked.last?.reason == FL("你手动选的线路"))
    }

    @Test func summaryForms() {
        let first = decision(.chosen, rank: 1)
        let last = decision(.lowerRank, rank: 2)
        let no = decision(.unreachable)
        let source = "A", line = FL("线路")
        #expect(describe([first, last, no]).summary == FL("已选用 \(source) · \(line)；共 \(3) 条线路，\(1) 条没有参与选择"))
        #expect(describe([first, last]).summary == FL("已选用 \(source) · \(line)；共 \(2) 条线路"))
        #expect(describe([first]).summary == FL("已选用 \(source) · \(line)；只有这一条线路"))
        #expect(describe([no]).summary == FL("\(1) 条线路都没有参与选择"))
        #expect(describe([]).summary == FL("还没有可以说明的线路。"))
        #expect(describe([first], probing: true).summary == FL("正在测速，结果会随测速更新。"))
        #expect(describe([decision(.unprobed, rank: 1)]).summary == FL("正在测速，结果会随测速更新。"))
    }

    @Test func factsOmitUnknownParts() {
        #expect(VodLineReasonRules.facts(decision(.disabled)).isEmpty)
        #expect(VodLineReasonRules.facts(decision(.timeout, quality: 720)) == "720p")
        FlayerL10n.$override.withValue(.en) {
            #expect(VodLineReasonRules.bitrateText(999_999) == "999 kbps")
            #expect(VodLineReasonRules.bitrateText(1_000_000) == "1.0 Mbps")
            #expect(VodLineReasonRules.bitrateText(4_200_000) == "4.2 Mbps")
        }
        FlayerL10n.$override.withValue(.de) {
            let separator = FlayerL10n.locale.decimalSeparator ?? ","
            #expect(VodLineReasonRules.bitrateText(4_200_000) == "4\(separator)2 Mbps")
        }
        let facts = VodLineReasonRules.facts(decision(.lowerRank, rank: 2, quality: 1080, bitrate: 850_000))
        let rate = "850 kbps"
        #expect(facts == ["1080p", FL("码率 \(rate)"), FL("得分 \(67)%")].joined(separator: " · "))
    }

    @Test func healthFactOnlyWhenHealthOn() {
        let lines = [decision(.chosen, rank: 1)]
        let fact = FL("成功率 \(92)%")
        #expect(!describe(lines).ranked[0].facts.contains(fact))
        #expect(!describe(lines, health: [UUID()]).ranked[0].facts.contains(fact))
        #expect(describe(lines, health: [id]).ranked[0].facts.contains(fact))
    }

    @Test func reasonsAbsentWhenSwitchOff() throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-reasons")
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        prefs.value.vodEnabled = true
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                              playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                              library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: controller)
        prefs.attach(to: session)
        defer { session.vod.itemStore.close(); try? FileManager.default.removeItem(at: folder) }
        var data = VodDetailData(title: title)
        data.reasons = [decision(.chosen, rank: 1)]
        VodLineReasonRules.fill(&data, store: session.vod, episode: 3)
        #expect(data.reasons == nil)
        #expect(VodLineReasonRules.model(for: data) == nil)
        try prefs.setVodFeature(.sourceExplanations, enabled: true)
        VodLineReasonRules.fill(&data, store: session.vod, episode: 3)
        #expect(data.reasons != nil)
    }

    @Test func thresholdFootnoteOnlyWithThresholds() {
        let rows = [decision(.timeout)]
        #expect(describe(rows).footnotes.count == 1)
        #expect(describe(rows, limits: .init(minimumHeight: 720, minimumBitrate: 0)).footnotes.count == 2)
        #expect(describe(rows, limits: .init(minimumHeight: 0, minimumBitrate: 1)).footnotes.count == 2)
    }

    enum Gate: CaseIterable { case master, follow, preferences, upgrade, upcoming, cinema, health, reasons, cloud }

    @Test(arguments: Gate.allCases) func eachEntryPointRequiresItsSwitch(_ gate: Gate) throws {
        var p = try JSONDecoder().decode(FlayerPreferences.self, from: Data("{}".utf8))
        p.vodEnabled = true
        let features: [Gate: VodFeature] = [.follow: .seriesSubscriptions, .preferences: .subscriptionPreferences,
            .upgrade: .subscriptionUpgrades, .upcoming: .upcomingSubscriptions, .health: .sourceHealth, .reasons: .sourceExplanations, .cloud: .panSou]
        for feature in features.values { p.setVodOptIn(feature, to: true) }
        p.setLocalFeature(.cinema, to: true)
        func active(_ options: FlayerPreferences) -> Set<Gate> {
            let e = VodDetailEntryPoints(options)
            var result = Set<Gate>()
            if e.follow.follow { result.insert(.follow) }
            if e.follow.preferences { result.insert(.preferences) }
            if e.follow.upgrades { result.insert(.upgrade) }
            if e.follow.upcoming { result.insert(.upcoming) }
            if e.cinema { result.insert(.cinema) }
            if e.health { result.insert(.health) }
            if e.explanations { result.insert(.reasons) }
            if e.cloud { result.insert(.cloud) }
            return result
        }
        let all = Set(Gate.allCases).subtracting([.master])
        #expect(active(p) == all)
        if gate == .master { p.vodEnabled = false }
        else if gate == .cinema { p.setLocalFeature(.cinema, to: false) }
        else { p.setVodOptIn(try #require(features[gate]), to: false) }
        let off: Set<Gate> = gate == .master ? all : gate == .follow ? [.follow, .preferences, .upgrade, .upcoming] : [gate]
        #expect(active(p) == all.subtracting(off))
    }
}
