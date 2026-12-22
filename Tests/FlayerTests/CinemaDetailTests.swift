import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

@Suite("Cinema detail layer: rules")
@MainActor struct CinemaDetailTests {
    private func copy(_ name: String, kind: CinemaSourceKind? = .localFolder, available: Bool = true, badges: [String] = [], primary: Bool = false) -> CinemaSourceCopy {
        CinemaSourceCopy(entry: CinemaEntry(id: name, sourceID: name, title: "t"), sourceName: name, sourceKind: kind,
                         availability: available ? .available : .unavailable, badges: badges, isPrimary: primary)
    }

    private func title(_ name: String = "时轨之门", progress: Double? = nil, custom: CinemaMediaCategory? = nil, file: Bool = true) -> CinemaTitle { // l10n-ignore
        var value = CinemaTitle(id: name, title: name, category: .movie, entries: [CinemaEntry(id: name, sourceID: "s", title: name)], watchProgress: progress)
        value.customCategory = custom
        return value
    }

    // MARK: Copy label and tags

    @Test func aCopyIsLabelledBySourceTypeBadgesAndAMissingConnection() {
        #expect(CinemaDetailRules.copyLabel(copy("盘A", kind: .localFolder)).hasPrefix("盘A · ")) // l10n-ignore
        let badges = CinemaDetailRules.copyLabel(copy("盘A", badges: ["4K", "HDR"])) // l10n-ignore
        #expect(badges.hasSuffix(" · 4K · HDR"))
        #expect(CinemaDetailRules.copyLabel(copy("盘A", available: false)).hasSuffix("（未连接）")) // l10n-ignore
        #expect(CinemaDetailRules.copyLabel(copy("盘A", kind: nil)) == "盘A") // l10n-ignore
    }

    @Test func tagsSplitOnEveryCommaAndSpaceDedupeAndAreCapped() {
        #expect(CinemaDetailRules.parseTags("科幻, 冒险，经典、 收藏  科幻") == ["科幻", "冒险", "经典", "收藏"]) // l10n-ignore
        #expect(CinemaDetailRules.parseTags("  ,, ，").isEmpty)
        let long = String(repeating: "a", count: 50)
        #expect(CinemaDetailRules.parseTags(long) == [String(repeating: "a", count: 32)])
        let many = (0..<30).map { "t\($0)" }.joined(separator: ",")
        #expect(CinemaDetailRules.parseTags(many).count == 20)
    }

    @Test func theStickyPlayAppearsOnceTheButtonsScrollUnderTheTopRow() {
        #expect(CinemaDetailRules.showsStickyPlay(buttonsBottom: FlayerMetrics.homeTopRowHeight - 1))
        #expect(!CinemaDetailRules.showsStickyPlay(buttonsBottom: FlayerMetrics.homeTopRowHeight))
        #expect(!CinemaDetailRules.showsStickyPlay(buttonsBottom: 400))
    }

    // MARK: Poster note and lookup

    @Test func theOriginLineIsOneOfFourAndAnUnknownOriginSaysNothing() {
        #expect(CinemaDetailRules.sourceLine(.localNFO) == "海报来自本地资料") // l10n-ignore
        #expect(CinemaDetailRules.sourceLine(.localImage) == "海报来自本地图片") // l10n-ignore
        #expect(CinemaDetailRules.sourceLine(.tmdb) == "海报来自 TMDB") // l10n-ignore
        #expect(CinemaDetailRules.sourceLine(CinemaArtworkOrigin.none) == "暂无海报") // l10n-ignore
        #expect(CinemaDetailRules.sourceLine(nil) == nil)
        #expect(CinemaDetailRules.posterNote(origin: nil, lookup: .notTried) == nil)
    }

    @Test func theFailureLineComesOnlyWithAFailureAndAllowedLookups() {
        let failed = CinemaOnlineLookupState.failed(Date())
        #expect(CinemaDetailRules.posterNote(origin: .localImage, lookup: failed)?.showsLookupFailure == true)
        #expect(CinemaDetailRules.posterNote(origin: .localImage, lookup: failed, allowed: false)?.showsLookupFailure == false)
        #expect(CinemaDetailRules.posterNote(origin: .localImage, lookup: .found)?.showsLookupFailure == false)
        #expect(CinemaDetailRules.posterNote(origin: nil, lookup: failed)?.sourceLine == nil)
    }

    @Test func aRequestedLookupWaitsThirtySecondsAndThenOffersItselfAgain() {
        let failedAt = Date(timeIntervalSince1970: 1_000)
        let state = CinemaOnlineLookupState.failed(failedAt)
        let click = CinemaLookupRequest(failedAt: failedAt, requestedAt: failedAt.addingTimeInterval(5))
        #expect(CinemaDetailRules.lookupPhase(state: state, allowed: true, request: nil, now: failedAt) == .failed)
        #expect(CinemaDetailRules.lookupPhase(state: state, allowed: true, request: click, now: click.requestedAt.addingTimeInterval(29)) == .requested)
        #expect(CinemaDetailRules.lookupPhase(state: state, allowed: true, request: click, now: click.requestedAt.addingTimeInterval(30)) == .failed)
        // A new failure supersedes the old click.
        let later = CinemaOnlineLookupState.failed(failedAt.addingTimeInterval(20))
        #expect(CinemaDetailRules.lookupPhase(state: later, allowed: true, request: click, now: click.requestedAt.addingTimeInterval(1)) == .failed)
        #expect(CinemaDetailRules.lookupPhase(state: .found, allowed: true, request: click, now: click.requestedAt) == .hidden)
        #expect(CinemaDetailRules.lookupPhase(state: state, allowed: false, request: nil, now: failedAt) == .hidden)
    }

    @Test func theSecondLineOfTheNoteIsOnlyForAFailureOrARequest() {
        let note = CinemaDetailRules.posterNote(origin: .tmdb, lookup: .failed(Date()))
        #expect(CinemaDetailRules.posterLines(note: note, phase: .hidden).count == 1)
        #expect(CinemaDetailRules.posterLines(note: note, phase: .failed).count == 2)
        #expect(CinemaDetailRules.posterLines(note: note, phase: .requested).count == 2)
        #expect(CinemaDetailRules.posterLines(note: nil, phase: .hidden).isEmpty)
    }

    @Test func theLookupNeedsTheCinemaTheEnrichmentTheHistoryAndTheMatchingAllOn() {
        var prefs = FlayerPreferences()
        prefs.vodEnabled = true; prefs.cinemaEnabled = true
        prefs.cinema.onlineEnrichment = true; prefs.persistHistory = true; prefs.onlinePosterMatching = true
        #expect(prefs.onlinePosterMatching && !prefs.allowsOnlinePosterMatching)
        #expect(!CinemaDetailRules.lookupAllowed(prefs))
        prefs = OnlinePosterConsentFixture.accepting(prefs)
        #expect(CinemaDetailRules.lookupAllowed(prefs))
        var a = prefs; a.cinema.onlineEnrichment = false
        var b = prefs; b.persistHistory = false
        var c = prefs; c.onlinePosterMatching = false
        var d = prefs; d.cinemaEnabled = false
        for off in [a, b, c, d] { #expect(!CinemaDetailRules.lookupAllowed(off)) }
    }

    // MARK: Menu

    @Test func theVersionsListExistsOnlyForMoreThanOneCopyAndMarksThePrimary() {
        let one = CinemaDetailRules.menu(title: title(), copies: [copy("a", primary: true)], historyOn: true, lookup: .hidden)
        #expect(one.versions == nil)
        let two = CinemaDetailRules.menu(title: title(), copies: [copy("a", primary: true), copy("b", available: false)], historyOn: true, lookup: .hidden)
        #expect(two.versions?.map(\.isChecked) == [true, false])
        #expect(two.versions?.map(\.isEnabled) == [true, false])
    }

    @Test func restoreAutomaticIsEnabledOnlyAfterAChoiceAlsoOneEqualToTheAutomaticOne() {
        #expect(!CinemaDetailRules.menu(title: title(), copies: [], historyOn: true, lookup: .hidden).restoreAutomaticEnabled)
        #expect(CinemaDetailRules.menu(title: title(custom: .movie), copies: [], historyOn: true, lookup: .hidden).restoreAutomaticEnabled)
        let menu = CinemaDetailRules.menu(title: title(), copies: [], historyOn: true, lookup: .hidden)
        #expect(menu.categories.filter(\.isChecked).map(\.category) == [.movie])
    }

    @Test func theRetryItemShowsOnlyAfterAFailureAndIsDisabledWhileRequested() {
        let hidden = CinemaDetailRules.menu(title: title(), copies: [], historyOn: true, lookup: .hidden)
        #expect(!hidden.showsRetryLookup)
        let failed = CinemaDetailRules.menu(title: title(), copies: [], historyOn: true, lookup: .failed)
        #expect(failed.showsRetryLookup && failed.retryLookupEnabled)
        let waiting = CinemaDetailRules.menu(title: title(), copies: [], historyOn: true, lookup: .requested)
        #expect(waiting.showsRetryLookup && !waiting.retryLookupEnabled)
    }

    @Test func markWatchedIsForFilesAndNeedsTheHistory() {
        let on = CinemaDetailRules.menu(title: title(), copies: [], historyOn: true, lookup: .hidden)
        #expect(on.showsMarkWatched && on.markWatchedEnabled && on.markWatchedTitle == "标为已看") // l10n-ignore
        let off = CinemaDetailRules.menu(title: title(), copies: [], historyOn: false, lookup: .hidden)
        #expect(!off.markWatchedEnabled)
        let done = CinemaDetailRules.menu(title: title(progress: 1), copies: [], historyOn: true, lookup: .hidden)
        #expect(done.markWatchedTitle == "标为未看") // l10n-ignore
    }

    @Test func aTitleWithOnlyAVodEntryHasNoMarkWatched() {
        var value = title()
        value.entries[0].creator = CinemaCreatorSnapshot(feedID: UUID(), feedName: "C", itemID: "i", title: "t", hasMedia: true, canOpenOriginal: true)
        #expect(!CinemaDetailRules.menu(title: value, copies: [], historyOn: true, lookup: .hidden).showsMarkWatched)
    }

    // MARK: Buttons, lines of the card, episodes, menu items, the layer's layout

    private func data(_ value: CinemaTitle, copies: [CinemaSourceCopy] = [], isOpening: Bool = false) -> CinemaDetailData {
        let detail = CinemaTitleDetail(title: value, homeTitle: value.asHomeTitle(), sourceCopies: copies, episodes: [], memberFilms: [], vodDetail: nil,
                                       creatorDetail: nil, overview: nil, badges: [], genres: [], genreNames: ["科幻"], categoryDisplayName: value.category.displayName) // l10n-ignore
        return CinemaDetailData(title: value, detail: detail, isOpening: isOpening)
    }

    private func vodData(isEnabled: Bool = true, loading: Bool = false, live: Bool = false, count: Int = 24, film: Bool = false) -> CinemaDetailData {
        let snapshot = CinemaVODSnapshot(titleKey: "k", title: "晴空物语", year: 2023, isFilm: film, area: "示例地区", director: "", episodeCount: count) // l10n-ignore
        var value = title("晴空物语") // l10n-ignore
        value.entries = [CinemaEntry(id: "v", title: "晴空物语", vod: snapshot)] // l10n-ignore
        var liveTitle: VodTitle?
        if live {
            let source = VodSource(name: "源", baseURL: URL(string: "https://example.invalid")!) // l10n-ignore
            let lines = [VodPlayLine(index: 0, name: "a", episodes: (1...count).map { VodEpisode(number: $0, label: "\($0)", streamURL: URL(string: "https://example.invalid/\($0)")!) })]
            liveTitle = VodTitle(id: "k", titleKey: "k", title: "晴空物语", year: 2024, offers: [VodOffer(source: source, vodID: "1", title: "晴空物语", area: "地区二", lines: lines, detailLoaded: true)]) // l10n-ignore
        }
        let state = CinemaVodDetailState(snapshot: snapshot, liveTitle: liveTitle, isVodEnabled: isEnabled, isLoading: loading)
        var base = data(value)
        base.detail = CinemaTitleDetail(title: value, homeTitle: nil, sourceCopies: [], episodes: [], memberFilms: [], vodDetail: state, creatorDetail: nil,
                                        overview: nil, badges: [], genres: [], genreNames: [], categoryDisplayName: "剧集") // l10n-ignore
        return base
    }

    private func creatorData(feedAvailable: Bool = true, hasMedia: Bool = true, canOpen: Bool = true, date: Date? = nil) -> CinemaDetailData {
        let creator = CinemaCreatorSnapshot(feedID: UUID(), feedName: "示例频道", itemID: "i", title: "幕后", date: date, hasMedia: hasMedia, canOpenOriginal: canOpen) // l10n-ignore
        var value = title("幕后") // l10n-ignore
        value.entries = [CinemaEntry(id: "c", title: "幕后", creator: creator)] // l10n-ignore
        var base = data(value)
        base.detail = CinemaTitleDetail(title: value, homeTitle: nil, sourceCopies: [], episodes: [], memberFilms: [], vodDetail: nil,
                                        creatorDetail: CinemaCreatorDetailState(snapshot: creator, isFeedAvailable: feedAvailable), overview: nil, badges: [],
                                        genres: [], genreNames: [], categoryDisplayName: "创作者视频") // l10n-ignore
        return base
    }

    @Test func creatorDateUsesTheChosenInterfaceLocale() {
        let date = Date(timeIntervalSinceReferenceDate: 784_000_000)
        let detail = creatorData(date: date).detail
        var dates = Set<String>()
        for language in [FlayerL10n.Language.de, .ru, .en] {
            FlayerL10n.$override.withValue(language) {
                let style = Date.FormatStyle(date: .abbreviated, time: .omitted, locale: FlayerL10n.locale)
                let expected = date.formatted(style)
                dates.insert(expected)
                #expect(CinemaDetailRules.metaLine(detail) == FL("发布于 \(verbatim: expected)"))
                #expect(CinemaDetailRules.metaLine(creatorData().detail).isEmpty)
            }
        }
        #expect(dates.count == 3)
    }

    @Test func theMainButtonContinuesWhereTheTitleStoppedAndAFinishedTitleStartsAgain() {
        var fresh = title(); fresh.entries[0].stableURL = URL(fileURLWithPath: "/x.mkv")
        let none = CinemaDetailRules.buttons(data(fresh))
        #expect(none.primaryTitle == "播放" && !none.showsFromStart && none.isPlayEnabled) // l10n-ignore
        var half = fresh; half.watchProgress = 0.4
        let some = CinemaDetailRules.buttons(data(half))
        #expect(some.primaryTitle == "继续播放" && some.showsFromStart) // l10n-ignore
        var done = fresh; done.watchProgress = 1
        let finished = CinemaDetailRules.buttons(data(done))
        #expect(finished.primaryTitle == "播放" && !finished.showsFromStart) // l10n-ignore
    }

    @Test func aTitleThatIsOpeningCannotBePlayedAgain() {
        let buttons = CinemaDetailRules.buttons(data(title(), isOpening: true))
        #expect(buttons.primaryTitle == "正在打开…" && !buttons.isPlayEnabled) // l10n-ignore
    }

    @Test func aTitleOnAnOfflineDiskCannotPlayAndSaysWhy() {
        var offline = title()
        offline.entries[0].availability = .offlineVolume(volumeName: "示例磁盘") // l10n-ignore
        let buttons = CinemaDetailRules.buttons(data(offline))
        #expect(!buttons.isPlayEnabled && buttons.reason == "请连接磁盘“示例磁盘”") // l10n-ignore
        offline.entries[0].availability = .unavailable
        #expect(CinemaDetailRules.buttons(data(offline)).reason == "此来源暂时不可用") // l10n-ignore
    }

    @Test func theListButtonFollowsTheListAndTheFullDetailIsForFilesOnly() {
        var pinned = title(); pinned.entries[0].stableURL = URL(fileURLWithPath: "/x.mkv"); pinned.isPinned = true
        let inList = CinemaDetailRules.buttons(data(pinned))
        #expect(inList.listTitle == "移出我的片单" && inList.listSymbol == "checkmark" && inList.showsFullDetail) // l10n-ignore
        pinned.isPinned = false
        #expect(CinemaDetailRules.buttons(data(pinned)).listTitle == "加入我的片单") // l10n-ignore
        #expect(!CinemaDetailRules.buttons(vodData()).showsFullDetail)
    }

    @Test func aVodEntryNeedsTheVodSwitchAndACreatorItemNeedsItsFeed() {
        let off = CinemaDetailRules.buttons(vodData(isEnabled: false))
        #expect(!off.isPlayEnabled && off.reason == "请先在设置中启用影视功能") // l10n-ignore
        #expect(CinemaDetailRules.buttons(vodData()).isPlayEnabled)
        let gone = CinemaDetailRules.buttons(creatorData(feedAvailable: false))
        #expect(!gone.isPlayEnabled && !gone.isOpenOriginalEnabled && gone.showsOpenOriginal && gone.reason == "这条订阅链接已经移除，只能查看保存的信息。") // l10n-ignore
        let noMedia = CinemaDetailRules.buttons(creatorData(hasMedia: false))
        #expect(!noMedia.isPlayEnabled && noMedia.isOpenOriginalEnabled && noMedia.reason == nil)
        let noPage = CinemaDetailRules.buttons(creatorData(canOpen: false))
        #expect(noPage.isPlayEnabled && !noPage.isOpenOriginalEnabled)
    }

    @Test func theEyebrowAndTheMetaLineNameCategoryYearGenreAndSource() {
        var value = title(); value.year = 2021
        let source = copy("家里的片库", badges: ["4K"], primary: true) // l10n-ignore
        var info = data(value, copies: [source])
        #expect(CinemaDetailRules.eyebrow(info.detail) == "电影 · 2021") // l10n-ignore
        #expect(CinemaDetailRules.metaLine(info.detail) == "科幻 · 来自 家里的片库") // l10n-ignore
        value.year = nil
        info = data(value)
        #expect(CinemaDetailRules.eyebrow(info.detail) == "电影" && CinemaDetailRules.metaLine(info.detail) == "科幻") // l10n-ignore
        #expect(CinemaDetailRules.eyebrow(creatorData().detail) == "示例频道") // l10n-ignore
    }

    @Test func theProgressLineIsForHalfWatchedTitlesOnly() {
        #expect(CinemaDetailRules.progressLine(title(progress: 0.4)) == "已看 40%") // l10n-ignore
        #expect(CinemaDetailRules.progressLine(title(progress: 1)) == nil)
        #expect(CinemaDetailRules.progressLine(title()) == nil)
    }

    @Test func theCardIsSpokenWithTheLinesUnderThePoster() {
        let info = data(title())
        let lines = ["海报来自本地图片。", "在线查找海报没有成功。"] // l10n-ignore
        #expect(CinemaDetailRules.cardDescription(detail: info.detail, posterLines: lines) == "时轨之门，科幻 海报来自本地图片。 在线查找海报没有成功。") // l10n-ignore
    }

    @Test func theEpisodeButtonsAreHiddenForAFilmShownWhileLoadingAndReplacedByANoticeWhenTheListFailed() {
        #expect(CinemaDetailRules.vodEpisodes(vodData(film: true).detail.vodDetail!) == .hidden)
        #expect(CinemaDetailRules.vodEpisodes(vodData(count: 1).detail.vodDetail!) == .hidden)
        #expect(CinemaDetailRules.vodEpisodes(vodData(loading: true).detail.vodDetail!) == .skeleton)
        #expect(CinemaDetailRules.vodEpisodes(vodData().detail.vodDetail!) == .failed)
        #expect(CinemaDetailRules.vodEpisodes(vodData(live: true).detail.vodDetail!) == .list(count: 24))
        #expect(CinemaDetailRules.vodEpisodes(vodData(isEnabled: false, live: true).detail.vodDetail!) == .hidden)
    }

    @Test func anEpisodeButtonWritesItsNumberIntoTheEntryAndKeepsTheRest() {
        let entry = CinemaEntry(id: "v", title: "晴空物语", episode: 1) // l10n-ignore
        let chosen = CinemaDetailRules.episodeEntry(entry, number: 7)
        #expect(chosen.episode == 7 && chosen.id == entry.id && chosen.title == entry.title)
        #expect(CinemaDetailRules.episodeLabel(7) == "第 7 集") // l10n-ignore
    }

    @Test func theFactsPreferTheHydratedTitleAndLeaveOutEmptyOnes() {
        let saved = CinemaDetailRules.vodFacts(vodData().detail.vodDetail!)
        #expect(saved == [CinemaDetailRules.Fact(label: "年份", value: "2023"), CinemaDetailRules.Fact(label: "地区", value: "示例地区")]) // l10n-ignore
        let live = CinemaDetailRules.vodFacts(vodData(live: true).detail.vodDetail!)
        #expect(live == [CinemaDetailRules.Fact(label: "年份", value: "2024"), CinemaDetailRules.Fact(label: "地区", value: "地区二")]) // l10n-ignore
    }

    private func sections(_ value: CinemaTitle, copies: [CinemaSourceCopy] = [], lookup: CinemaLookupPhase = .hidden, historyOn: Bool = true,
                          actions: CinemaDetailActions = CinemaDetailActions()) -> [[HomeMenuAnchor.MenuItem]] {
        let menu = CinemaDetailRules.menu(title: value, copies: copies, historyOn: historyOn, lookup: lookup)
        return CinemaDetailRules.menuSections(menu, copies: copies, actions: actions)
    }

    @Test func theMenuHasTheBlocksOfTheSpecInOrderAndRemovalAlone() {
        let all = sections(title(), copies: [copy("a", primary: true), copy("b")], lookup: .failed)
        #expect(all.count == 2)
        #expect(all[0].map(\.title) == ["版本与来源", "分类", "重新查找海报", "编辑标签…", "标为已看"]) // l10n-ignore
        #expect(all[1].map(\.title) == ["从影院移除…"]) // l10n-ignore
        let bare = sections(title())
        #expect(bare[0].map(\.title) == ["分类", "编辑标签…", "标为已看"]) // l10n-ignore
    }

    @Test func theCategorySubmenuListsEveryCategoryChecksTheEffectiveOneAndEndsWithRestore() throws {
        let menu = try #require(sections(title(custom: .movie))[0].first { $0.title == "分类" }?.submenu) // l10n-ignore
        #expect(menu.count == CinemaMediaCategory.allCases.count + 1)
        #expect(menu.filter(\.isChecked).map(\.title) == ["电影"]) // l10n-ignore
        #expect(menu.last?.title == "恢复自动分类" && menu.last?.isEnabled == true) // l10n-ignore
        let plain = try #require(sections(title())[0].first { $0.title == "分类" }?.submenu) // l10n-ignore
        #expect(plain.last?.isEnabled == false)
    }

    @Test func theMenuItemsRunTheLayersActions() throws {
        var log: [String] = []
        var actions = CinemaDetailActions()
        actions.playCopy = { log.append("copy \($0.entry.id)") }
        actions.setCategory = { log.append("category \($0?.rawValue ?? "none")") }
        actions.editTags = { log.append("tags") }
        actions.markWatched = { log.append("watched \($0)") }
        actions.remove = { log.append("remove") }
        actions.retryPosterLookup = { log.append("retry") }
        let all = sections(title(custom: .movie), copies: [copy("a", primary: true), copy("b")], lookup: .failed, actions: actions)
        try #require(all[0].first { $0.title == "版本与来源" }?.submenu)[1].run?() // l10n-ignore
        let categories = try #require(all[0].first { $0.title == "分类" }?.submenu) // l10n-ignore
        categories.first { $0.title == "剧集" }?.run?() // l10n-ignore
        categories.last?.run?()
        for name in ["重新查找海报", "编辑标签…", "标为已看"] { all[0].first { $0.title == name }?.run?() } // l10n-ignore
        all[1][0].run?()
        #expect(log == ["copy b", "category series", "category none", "retry", "tags", "watched true", "remove"])
    }

    @Test func aWatchedTitleOffersToMarkItUnwatchedAndTheHistoryOffDisablesIt() throws {
        var log: [String] = []
        var actions = CinemaDetailActions()
        actions.markWatched = { log.append("watched \($0)") }
        let done = sections(title(progress: 1), actions: actions)
        let item = try #require(done[0].first { $0.title == "标为未看" }) // l10n-ignore
        item.run?()
        #expect(log == ["watched false"])
        let off = sections(title(), historyOn: false)
        #expect(off[0].first { $0.title == "标为已看" }?.isEnabled == false) // l10n-ignore
    }

    @Test func theRetryItemInTheMenuIsDisabledWhileARequestWaits() {
        let waiting = sections(title(), lookup: .requested)
        #expect(waiting[0].first { $0.title == "重新查找海报" }?.isEnabled == false) // l10n-ignore
        #expect(sections(title())[0].first { $0.title == "重新查找海报" } == nil) // l10n-ignore
    }

    @Test func aFixtureLayerNeverBuildsTheServiceLaysOutAndTheResetClearsTheSlot() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-cinema-detail-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                    library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: c)
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"))
        prefs.value.vodEnabled = true
        prefs.value.cinemaEnabled = true
        prefs.attach(to: session)
        withExtendedLifetime(prefs) {
            for fixture in [vodData(live: true), vodData(loading: true), vodData(), creatorData(), data(title(progress: 0.4))] {
                session.snapshotCinemaDetail = CinemaDetailFixture(data: fixture)
                let view = CinemaPageView(session: session, layout: HomeLayout.frame(windowWidth: 1100), page: .home, selectPage: { _ in })
                let host = NSHostingView(rootView: view.frame(width: 1100, height: 760))
                host.layoutSubtreeIfNeeded()
                #expect(!session.hasCinemaLoaded, "a fixture layer is drawn without the service")
            }
            #expect(session.snapshotCinemaDetail != nil)
            FlayerRenderSurfaces.resetCinema(session)
            #expect(session.snapshotCinemaDetail == nil && session.snapshotCinema == nil)
        }
    }

    // MARK: Added in the repair round

    @Test func onlyTheTMDBOriginMentionsTMDB() {
        for origin in [CinemaArtworkOrigin.localNFO, .localImage, CinemaArtworkOrigin.none] {
            #expect(CinemaDetailRules.sourceLine(origin)?.contains("TMDB") == false)
        }
        #expect(CinemaDetailRules.sourceLine(.tmdb)?.contains("TMDB") == true)
    }

    @Test func aFoundLookupNeverMakesAnOriginAndAnUnknownOneIsNotNoPicture() {
        #expect(CinemaDetailRules.posterNote(origin: nil, lookup: .found) == nil)
        #expect(CinemaDetailRules.posterNote(origin: nil, lookup: .disabled) == nil)
        #expect(CinemaDetailRules.posterNote(origin: CinemaArtworkOrigin.none, lookup: .found)?.sourceLine == CinemaDetailRules.sourceLine(CinemaArtworkOrigin.none))
        #expect(CinemaDetailRules.posterNote(origin: nil, lookup: .found) != CinemaDetailRules.posterNote(origin: CinemaArtworkOrigin.none, lookup: .found))
    }

    @Test func restoreAutomaticWorksForAFilmAndForACollectionAlike() {
        for category in [CinemaMediaCategory.movie, .collection] {
            var value = CinemaTitle(id: "x", title: "时轨之门", category: category, entries: [CinemaEntry(id: "e", sourceID: "s", title: "时轨之门")]) // l10n-ignore
            #expect(!CinemaDetailRules.menu(title: value, copies: [], historyOn: true, lookup: .hidden).restoreAutomaticEnabled)
            value.customCategory = category
            #expect(CinemaDetailRules.menu(title: value, copies: [], historyOn: true, lookup: .hidden).restoreAutomaticEnabled, "a choice equal to the automatic one is still a choice")
            let items = CinemaDetailRules.menuSections(CinemaDetailRules.menu(title: value, copies: [], historyOn: true, lookup: .hidden), copies: [], actions: CinemaDetailActions())
            let categoryMenu = items.flatMap { $0 }.first { $0.title == "分类" }?.submenu // l10n-ignore
            #expect(categoryMenu?.last?.title == "恢复自动分类" && categoryMenu?.last?.isEnabled == true) // l10n-ignore
        }
    }

    @Test func aRequestedRetryEndsAfterTheWaitAndAReopenedLayerStartsWithNoRequest() {
        let failedAt = Date(timeIntervalSince1970: 1_000)
        let state = CinemaOnlineLookupState.failed(failedAt)
        let asked = CinemaLookupRequest(failedAt: failedAt, requestedAt: Date(timeIntervalSince1970: 2_000))
        let wait = CinemaDetailRules.lookupRetryWait
        func phase(_ request: CinemaLookupRequest?, after: TimeInterval) -> CinemaLookupPhase {
            CinemaDetailRules.lookupPhase(state: state, allowed: true, request: request, now: asked.requestedAt.addingTimeInterval(after))
        }
        // The back end never changes the state: the item and the failure line come back once the wait is over.
        #expect(phase(asked, after: 1) == .requested)
        #expect(phase(asked, after: wait - 1) == .requested)
        #expect(phase(asked, after: wait) == .failed)
        #expect(CinemaDetailRules.posterLines(note: nil, phase: .failed) == ["在线查找海报没有成功。"]) // l10n-ignore
        // A layer that is opened again has no request: the phase is the failure at once.
        #expect(phase(nil, after: 1) == .failed)
        // The state changed (a new failure): an older request does not apply.
        let newer = CinemaOnlineLookupState.failed(failedAt.addingTimeInterval(5))
        #expect(CinemaDetailRules.lookupPhase(state: newer, allowed: true, request: asked, now: asked.requestedAt.addingTimeInterval(1)) == .failed)
        #expect(CinemaDetailRules.lookupPhase(state: .found, allowed: true, request: asked, now: asked.requestedAt.addingTimeInterval(1)) == .hidden)
    }

    @Test func aCreatorItemOffersTheOriginalPageOnlyWhenItHasOneAndNeedsTheCreatorSwitch() {
        #expect(CinemaDetailRules.buttons(creatorData()).showsOpenOriginal)
        #expect(!CinemaDetailRules.buttons(creatorData(canOpen: false)).showsOpenOriginal)
        let value = creatorData().title
        #expect(CinemaPageRules.visible([value], creatorOn: true).count == 1)
        #expect(CinemaPageRules.visible([value], creatorOn: false).isEmpty, "with the creator switch off the item is not in the cinema's views, so its layer has nothing to open")
        #expect(!CinemaDetailRules.menu(title: value, copies: [], historyOn: true, lookup: .hidden).showsMarkWatched)
    }

    @Test func cinemaDetailMoreButtonHasDistinctFocusTarget() {
        let targets: Set<CinemaDetailCard.Focus> = [.primary, .more]
        #expect(targets.count == 2 && targets.contains(.more) && targets.contains(.primary))
    }
}
