import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite("VOD catalogue measurements and playback health in the shipping presentation")
struct VodPlaybackHealthPresentationTests {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    @Test func lineFactsRequireACatalogueSample() throws {
        let id = UUID()
        var data = VodDetailData(title: .init(id: "fixture", titleKey: "fixture", title: "晴空物语", year: 2025, offers: [])) // l10n-ignore
        var health = VodSourceHealth()
        health.recordPlayback(.stall)
        for hasSample in [false, true] {
            if hasSample { health.record(nil, at: now) }
            data.sourceHealth[id] = health
            data.reasons = [.init(sourceID: id, line: nil, eligible: true, reason: .chosen, rank: 1,
                                  rankScorePercent: 100, healthPercent: health.rankPercent,
                                  resolutionHeight: nil, bitrate: nil, episodeCount: 0, fluencyBand: nil)]
            let row = try #require(VodLineReasonRules.model(for: data)?.ranked.first)
            let rate = FL("成功率 \(health.rankPercent)%")
            #expect(row.facts.contains(rate) == hasSample)
            #expect(row.spokenValue.contains(rate) == hasSample)
        }
    }

    @Test func visibleAndSpokenBadgeCarryTheSameFacts() {
        let record = VodSourceHealthModel(state: .record(percent: 75, consecutiveFailures: 0,
                                                          lastFailure: nil, lastFailureAt: nil))
        let only = VodSourceHealthModel(state: .playbackOnly, playback: .openFailure)
        #expect(VodSourceHealthRules.spoken(record, now: now) == FL("成功率 \(75)%"))
        #expect(VodSourceHealthRules.spoken(only, now: now) == FL("播放失败"))
        var markedRecord = record
        markedRecord.playback = .openFailure
        let recorded = VodSourceHealthRules.spoken(markedRecord, now: now)
        #expect(recorded.contains(FL("成功率 \(75)%")) && recorded.contains(FL("播放失败")))
        #expect(recorded == VodSourceHealthRules.badgeText(markedRecord, now: now))
        for (probing, delay) in [(true, 600.0), (false, 10.0), (false, 600.0)] {
            let paused = VodSourceHealthModel(state: .autoPaused(retryAt: now.addingTimeInterval(delay),
                probing: probing, consecutiveFailures: 3, lastFailure: .timeout, lastFailureAt: now))
            let withoutFault = VodSourceHealthRules.spoken(paused, now: now)
            #expect(!withoutFault.isEmpty && !withoutFault.contains(FL("播放卡顿")))
            if probing { #expect(withoutFault == FL("已自动停用，正在重试")) }
            if !probing && delay < 60 { #expect(withoutFault == FL("已自动停用，即将重试")) }
            if !probing && delay >= 60 {
                let relative = VodSourceHealthRules.relative(delay)
                #expect(withoutFault.contains(relative) && VodSourceHealthRules.badgeText(paused, now: now).contains(relative))
            }
            var combined = paused
            combined.playback = .stall
            let spoken = VodSourceHealthRules.spoken(combined, now: now)
            #expect(spoken.contains(withoutFault) && spoken.contains(FL("播放卡顿")))
            #expect(VodSourceHealthRules.badgeText(combined, now: now).contains(FL("播放卡顿")))
        }
    }

    @Test func persistedHealthReadsBothCurrentAndOlderData() throws {
        let legacy = try JSONDecoder().decode(VodSourceHealth.self, from: Data(#"{"successes":4,"failures":2}"#.utf8))
        #expect(legacy.successes == 4 && legacy.failures == 2 && legacy.playback == nil)
        let r1 = Data(#"{"successes":4,"failures":2,"playback":{"cause":"stall","count":2}}"#.utf8)
        let saved = try JSONDecoder().decode(VodSourceHealth.self, from: r1)
        #expect(saved.playback == .init(cause: .stall, count: 2))
        var fresh = VodSourceHealth()
        fresh.record(.timeout, at: now)
        fresh.recordPlayback(.openFailure)
        fresh.recordPlayback(.stall)
        for value in [legacy, saved, fresh] {
            let data = try JSONEncoder().encode(value)
            #expect(try JSONDecoder().decode(VodSourceHealth.self, from: data) == value)
        }
    }

    @Test func aPausedSourceShowsItsPauseAndPlaybackFaultAsTwoMarksButSpeaksOneValue() {
        let pause = VodSourceHealthModel.State.autoPaused(retryAt: now.addingTimeInterval(23 * 3600),
            probing: false, consecutiveFailures: 3, lastFailure: .timeout, lastFailureAt: now)
        for fault: VodPlaybackFault in [.openFailure, .stall] {
            let combined = VodSourceHealthModel(state: pause, playback: fault)
            var row = VodSourceRow(id: UUID(), name: "A", host: "example.invalid", enabled: true,
                                   outcome: .none, canMoveUp: false, canMoveDown: false, health: combined)
            let expected: [VodSourceRowBadge] = [.health(.init(state: pause)),
                                                  .health(.init(state: .playbackOnly, playback: fault))]
            #expect(VodSourceManagerSections.displayBadges(for: row) == expected)
            #expect(row.spokenBadges(now: now) == [VodSourceHealthRules.spoken(combined, now: now)])
            row.network = .active
            row.adult = .shown
            #expect(VodSourceManagerSections.displayBadges(for: row) == expected + [.network(active: true)])
            #expect(row.spokenBadges(now: now).count == 3)
        }
    }

    @Test func anOversizedCompoundSourceBadgeFitsWithoutResizingOtherItems() {
        let host = CGSize(width: 98, height: 14)
        let badge = CGSize(width: 480, height: 18)
        let short = CGSize(width: 50, height: 18)
        let wrapped = VodSourceDetailLayout.frames([host, badge, short], available: 370, flexibleBadges: [1])
        #expect(wrapped.count == 3)
        #expect(wrapped[0].width == host.width && wrapped[1].minY > wrapped[0].minY)
        #expect(wrapped[1].width == 370 && wrapped[1].maxX <= 370)
        #expect(wrapped[2].width == short.width && wrapped[2].minY > wrapped[1].minY)
        let roomy = VodSourceDetailLayout.frames([host, badge], available: 640, flexibleBadges: [1])
        #expect(roomy[1].width == badge.width && roomy[1].midY == roomy[0].midY)
        #expect(VodSourceDetailLayout.frames([host, short], available: 35)[1].width == short.width)
        // Wrap at the boundary between the two marks rather than cutting off the second fact.
        let pause = CGSize(width: 260, height: 18), fault = CGSize(width: 145, height: 18)
        let sizes = [host, pause, fault]
        let together = VodSourceDetailLayout.frames(sizes, available: 540, flexibleBadges: [1, 2])
        #expect(together[0].midY == together[1].midY && together[1].midY == together[2].midY)
        let below = VodSourceDetailLayout.frames(sizes, available: 450, flexibleBadges: [1, 2])
        #expect(below[1].minY > below[0].minY && below[1].midY == below[2].midY)
        let stacked = VodSourceDetailLayout.frames(sizes, available: 370, flexibleBadges: [1, 2])
        #expect(stacked[2].minY > stacked[1].minY && stacked[2].minX == stacked[1].minX)
        #expect(stacked[1].size == pause && stacked[2].size == fault && stacked.allSatisfy { $0.maxX <= 370 })
    }

    @Test func playbackHealthComparisonIsInTheRenderRegistry() {
        #expect(FlayerRenderSurfaces.vodSources.contains { $0.name == "vod-sources-panel-playback-health" })
    }
}
