import Foundation
import Testing
@testable import Flayer

@MainActor @Suite struct PosterNoticeWordingTests {
    @Test func relatedCardKeepsTheActualUnavailableReasonAndAction() throws {
        let root = URL(fileURLWithPath: "/v/时轨之门", isDirectory: true)
        let main = TitleDetailFile(id: 1, url: root.appendingPathComponent("S01E01.mkv"),
                                   title: "S01E01.mkv", season: 1, episode: 1)
        let episode = TitleDetailFile(id: 2, url: root.appendingPathComponent("0/S01E01.mkv"),
                                      title: "S01E01.mkv", season: 1, episode: 1)
        let group = TitleDetailRelatedSeries(key: "0", folderName: "0", compositeKey: "series0", compositeTitle: "星环战记",
                                             tmdbSeriesID: "101", folderURL: root.appendingPathComponent("0"), episodes: [episode])
        let local = TitleDetailLocal(titleKey: "series", displayTitle: "时轨之门", year: nil, kind: .series,
                                     files: [main], relatedSeries: [group], fileExists: { _ in true })
        let states: [TitleDetailEnrichment<TMDBTitleDetails>] = [
            .none(.matchingOff), .none(.historyOff), .none(.noticeUnanswered), .none(.isolated), .unavailable
        ]
        for state in states {
            let card = try #require(TitleDetailCard.presentation(local: local, tmdb: nil, enrichment: nil, seasonData: [:],
                selectedGroup: .related(key: "0"), selectedFilm: nil, filmMatch: nil, filmDetails: nil,
                relatedEnrichments: ["0": state], missing: [], drives: RemoteDriveRegistry()))
            #expect(card.overviewArea == TitleDetailCard.overviewArea(state))
        }
    }

    @Test func historyOffNeverAsksForAConsentThatCannotStartMatching() async throws {
        let rig = try HomeLibraryRig(label: "off")
        defer { rig.finish() }
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
        let home = FlayerHomeService(library: rig.library, preferences: prefs, online: nil,
                                     builder: HomeModelBuilder(fileExists: { _ in true }), drives: RemoteDriveRegistry(), isPassive: true)
        defer { home.model.reader.close() }
        try rig.insert("晴空物语 (2020).mkv", daysAgo: 1, position: 9) // l10n-ignore
        await home.model.refreshAndWait()
        let title = try #require(home.model.model.allTitles.first)
        for rawOn in [true, false] {
            prefs.value.persistHistory = false
            prefs.value.onlinePosterMatching = rawOn
            var result: TitleDetailEnrichment<TMDBTitleDetails>?
            for await value in home.titleDetail.titleDetails(for: title) { result = value }
            #expect(result == .none(rawOn ? .historyOff : .matchingOff))
        }
    }

    @Test func cinemaDisclosesItsOwnSourceWhileTheEnrichmentControlHasItsOwnWarning() {
        var p = FlayerPreferences()
        p.vodEnabled = true
        p.setLocalFeature(.cinema, to: true)
        p.cinema.onlineEnrichment = true
        #expect(!p.allowsOnlinePosterMatching)
        #expect(VodSettingsHelpTexts.cinemaOnlineArtworkNote(p) == FL("影院在线补全时，也会把来源里影片清理后的片名发送给“在线匹配海报”所列的服务，不发送路径或未处理的文件名。"))
        #expect(VodFeatureSettingsRules.enrichmentWarning(p) == FL("确认在线匹配海报提示后，才会发送片名。"))
    }
}
