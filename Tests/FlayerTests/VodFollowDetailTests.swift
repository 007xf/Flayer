import Foundation
import Testing
@testable import Flayer

// The follow button of the 影视 detail card: which state the third slot is in, what its menu and status line say, the preferences popover's
// rules, and what the buttons do to a real follow store. No window opens and nothing touches the network.

private let sourceA = VodSource(name: "示例源 A", baseURL: URL(string: "https://a.example.invalid")!, enabled: true)  // l10n-ignore

private func line(_ index: Int, episodes: Int) -> VodPlayLine {
    VodPlayLine(index: index, name: "线路\(index + 1)", episodes: (0..<episodes).map { i in  // l10n-ignore
        VodEpisode(number: i + 1, label: "\(i + 1)", streamURL: URL(string: "https://v.example.invalid/\(index)/\(i + 1).m3u8")!)
    })
}

private func title(_ name: String, year: Int? = nil, season: Int? = nil, episodes: Int = 12) -> VodTitle {
    let offers = episodes > 0
        ? [VodOffer(source: sourceA, vodID: "v-\(name)", title: name, year: year, lines: [line(0, episodes: episodes)], detailLoaded: true)]
        : []
    return VodTitle(id: "m:\(name)", titleKey: "k-\(name)", title: name, year: year, season: season, offers: offers)
}

private func record(_ name: String, year: Int? = nil, season: Int? = nil, watched: Int = 0,
                    at date: Date = Date(timeIntervalSince1970: 1_750_000_000)) -> VodFollowRecord {
    VodFollowRecord(id: UUID(), title: name, year: year, season: season, subscribedAt: date, watchedThrough: watched, preferences: .init(), nextCheck: date)
}

private let allOn = VodFollowSwitches(follow: true, preferences: true, upgrades: true, upcoming: true)

private func model(_ t: VodTitle, records: [VodFollowRecord] = [], switches: VodFollowSwitches = allOn, checking: Set<UUID> = [],
                   note: VodFollowNote? = nil) -> VodFollowButtonModel? {
    VodFollowRules.model(title: t, data: VodDetailData(title: t), records: .success(records), switches: switches, checking: checking, note: note)
}

@MainActor private func liveStore() throws -> (store: VodStore, folder: URL) {
    let folder = try ArtworkTestSupport.scratchFolder("vod-follow-detail")
    let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
    prefs.value.vodEnabled = true
    try prefs.setVodFeature(.seriesSubscriptions, enabled: true)
    let library = MediaLibrary(databaseURL: folder.appendingPathComponent("lib.sqlite"))
    let store = VodStore(preferences: { prefs }, library: library, automaticSourceMaintenance: false)
    return (store, folder)
}

@Suite("影视 detail: the follow button")
@MainActor struct VodFollowDetailTests {
    private static let everyError: [VodFollowError] = [.disabled, .invalidInput, .notFound, .ambiguous, .noSources, .unavailable, .stale, .storage, .conflict, .limit]

    @Test func noPlayableLinesKeepTheReminderAndWarningWithoutAnEpisode() {
        for sample in [VodDetailSample.upcoming, .waitingPremiere] {
            guard case .detail(let fixture) = sample.presentation() else {
                Issue.record("Expected a title detail fixture for \(sample.rawValue)")
                continue
            }
            let data = fixture.data
            #expect(VodDetailRules.allSelections(data.title).isEmpty)
            #expect(!VodDetailRules.showsEpisodes(data))
            #expect(VodDetailRules.targetEpisode(data) == nil)
            #expect(VodDetailRules.eyebrow(data.title).isEmpty)
            #expect(VodDetailRules.cardLabel(data.title) == data.title.title)
            #expect(data.follow?.kind == (sample == .upcoming ? .offerUpcoming : .waitingPremiere))
            #expect(VodDetailRules.usingLine(data) == .unavailable)
            let button = VodDetailRules.buttons(data)
            #expect(button.primary == VodPlayAction(title: FL("播放"), episode: 0, startTime: 0))
            #expect(button.secondary == nil && !button.isEnabled)
            #expect(VodLineReasonRules.episode(data) == 1, "keep the prior explanation lookup argument")
            let dated = title(data.title.title, year: 2026, episodes: 0)
            #expect(VodDetailRules.eyebrow(dated) == "2026")
            let explicitSeries = title(data.title.title, year: 2026, season: 2, episodes: 0)
            #expect(VodDetailRules.eyebrow(explicitSeries) == FL("剧集 · \(2026)"))
            #expect(!VodDetailRules.showsEpisodes(VodDetailData(title: explicitSeries)))
            let undatedSeries = title(data.title.title, season: 2, episodes: 0)
            #expect(VodDetailRules.eyebrow(undatedSeries) == FL("剧集", context: "series"))
        }
        let playable = VodDetailData(title: title("Playable"))
        #expect(VodDetailRules.showsEpisodes(playable))
    }

    @Test func recoveredHealthFixtureUsesTheSameNeutralToneAsSourceManagement() throws {
        let now = Date()
        for sample in [VodDetailSample.follow, .reasonsOpen, .reasonsProbing] {
            guard case .detail(let fixture) = sample.presentation() else {
                Issue.record("Expected a title detail fixture for \(sample.rawValue)")
                continue
            }
            let source = try #require(fixture.data.chosen?.sourceID)
            let model = try #require(VodSourceHealthModel.make(fixture.data.sourceHealth[source],
                                                              probing: fixture.data.probingSourceIDs.contains(source)))
            #expect(VodSourceHealthRules.badgeText(model, now: now) == FL("成功率 \(96)%"))
            #expect(VodSourceHealthRules.tone(model) == .neutral)
            let failed = try #require(fixture.data.sourceHealth.first { $0.key != source })
            let failureModel = try #require(VodSourceHealthModel.make(failed.value, probing: false))
            #expect(VodSourceHealthRules.tone(failureModel) == .warning)
        }
    }

    @Test func followStatusHasTwoEqualSmallGapsWithoutChangingTheStatuslessLayout() {
        let following = VodFollowButtonModel(kind: .following, recordID: UUID(), titleName: "Sample")
        let offer = VodFollowButtonModel(kind: .follow, recordID: nil, titleName: "Sample")
        #expect(VodFollowRules.statusLine(following) != nil)
        #expect(VodDetailRules.followStatusGap == FlayerSpace.sm)
        #expect(VodDetailRules.usingLineTopGap(after: following) == VodDetailRules.followStatusGap)
        #expect(VodFollowRules.statusLine(offer) == nil)
        #expect(VodDetailRules.usingLineTopGap(after: offer) == FlayerSpace.md)
        #expect(VodDetailRules.usingLineTopGap(after: nil) == FlayerSpace.md)
    }

    // MARK: 1-2 The record and what was watched

    @Test func recordMatchesByNormalizedTitleYearAndSeason() {
        let early = Date(timeIntervalSince1970: 1_700_000_000), late = Date(timeIntervalSince1970: 1_750_000_000)
        let plain = record("时轨之门", at: late), dated = record("时轨之门", year: 2022, at: early)  // l10n-ignore
        #expect(VodFollowRules.record(for: title("时轨之门", year: 2022), in: [plain, dated])?.id == dated.id)  // l10n-ignore
        #expect(VodFollowRules.record(for: title("时轨之门", year: 2023), in: [plain, dated])?.id == plain.id, "a record with no year still matches")  // l10n-ignore
        #expect(VodFollowRules.record(for: title("时轨之门", year: 2023), in: [dated]) == nil, "a record that names another year is not this title")  // l10n-ignore
        #expect(VodFollowRules.record(for: title("时轨之门"), in: [plain])?.id == plain.id)  // l10n-ignore
        let second = record("星环战记", season: 2)  // l10n-ignore
        #expect(VodFollowRules.record(for: title("星环战记", season: 2), in: [second])?.id == second.id)  // l10n-ignore
        #expect(VodFollowRules.record(for: title("星环战记", season: 1), in: [second]) == nil)  // l10n-ignore
        #expect(VodFollowRules.record(for: title("晴空物语"), in: [second]) == nil)  // l10n-ignore
    }

    @Test func watchedThroughIsContiguous() {
        var watch = VodTitleWatchSummary.empty
        watch.watchedEpisodes = [1, 2, 3, 5]
        #expect(VodFollowRules.watchedThrough(watch) == 3)
        watch.watchedEpisodes = []
        #expect(VodFollowRules.watchedThrough(watch) == 0)
        watch.watchedEpisodes = [2]
        #expect(VodFollowRules.watchedThrough(watch) == 0)
    }

    // MARK: 3 The four states and the line

    @Test func buttonKindForEachState() throws {
        let series = title("星环战记")  // l10n-ignore
        // Not followed: 追更.
        let follow = try #require(model(series))
        #expect(follow.kind == .follow && VodFollowRules.buttonTitle(follow) == FL("追更", context: "按钮") && VodFollowRules.buttonSymbol(follow) == "bell")
        #expect(VodFollowRules.statusLine(follow) == nil && VodFollowRules.menu(follow).isEmpty)
        // Followed: 追更中, with the episode seen and the menu.
        let following = try #require(model(series, records: [record("星环战记", watched: 3)]))  // l10n-ignore
        #expect(following.kind == .following && VodFollowRules.buttonTitle(following) == FL("追更中") && VodFollowRules.buttonSymbol(following) == "bell.fill")
        #expect(VodFollowRules.statusLine(following)?.text == FL("已看到第 \(3) 集") && VodFollowRules.statusLine(following)?.isWarning == false)
        #expect(VodFollowRules.menu(following).map { $0.map(\.kind) } == [[.preferences, .checkNow], [.unfollow]])
        let fresh = try #require(model(series, records: [record("星环战记")]))  // l10n-ignore
        #expect(VodFollowRules.statusLine(fresh)?.text == FL("还没有看过"))
        // Nothing to play yet: 开播提醒.
        let unaired = title("雾港的回声", episodes: 0)  // l10n-ignore
        let offer = try #require(model(unaired))
        #expect(offer.kind == .offerUpcoming && VodFollowRules.buttonTitle(offer) == FL("开播提醒") && VodFollowRules.buttonSymbol(offer) == "bell")
        #expect(VodFollowRules.statusLine(offer) == nil)
        // Waiting for the premiere: 等待开播, and with 提前追更 off the record reads 追更中 with the reason.
        var waiting = record("雾港的回声")  // l10n-ignore
        waiting.isUpcoming = true
        let premiere = try #require(model(unaired, records: [waiting]))
        #expect(premiere.kind == .waitingPremiere && VodFollowRules.buttonTitle(premiere) == FL("等待开播"))
        #expect(VodFollowRules.statusLine(premiere)?.text == FL("开播后会在首页提醒你。"))
        var noUpcoming = allOn
        noUpcoming.upcoming = false
        let blocked = try #require(model(unaired, records: [waiting], switches: noUpcoming))
        #expect(blocked.kind == .following && blocked.upcomingSwitchOff)
        #expect(VodFollowRules.statusLine(blocked)?.text == FL("“提前追更未开播的剧”已关闭，开播前不会检查这部剧。"))
        #expect(VodFollowRules.menu(blocked)[0].first { $0.kind == .checkNow }?.isEnabled == false, "nothing is checked before the premiere while the switch is off")
        // Paused.
        var paused = record("星环战记", watched: 2)  // l10n-ignore
        paused.enabled = false
        let stopped = try #require(model(series, records: [paused]))
        #expect(stopped.kind == .following && stopped.isPaused)
        #expect(VodFollowRules.statusLine(stopped)?.text == FL("已暂停追更。可以在“影视 › 追更”里继续。"))
        // The records cannot be read: the button is there, disabled in the view, with a warning.
        let unreadable = try #require(VodFollowRules.model(title: series, data: VodDetailData(title: series), records: .failure(.storage),
                                                           switches: allOn, checking: [], note: nil))
        #expect(unreadable.isUnreadable && unreadable.kind == .follow)
        #expect(VodFollowRules.statusLine(unreadable)?.text == FL("无法读取追更记录。") && VodFollowRules.statusLine(unreadable)?.isWarning == true)
    }

    @Test func theStatusLineKeepsItsOrder() throws {
        let series = title("星环战记")  // l10n-ignore
        let rec = record("星环战记", watched: 1)  // l10n-ignore
        // A failure comes first, then a check in progress, then a finished check.
        let failed = try #require(model(series, records: [rec], checking: [rec.id], note: .checkFailed(.unavailable)))
        #expect(VodFollowRules.statusLine(failed)?.text == FL("无法检查：\(verbatim: VodFollowListRules.message(for: .unavailable) ?? "")"))
        #expect(VodFollowRules.statusLine(failed)?.isWarning == true)
        let checking = try #require(model(series, records: [rec], checking: [rec.id], note: .checked(newEpisodes: [2])))
        #expect(VodFollowRules.statusLine(checking)?.text == FL("正在检查新集…") && VodFollowRules.statusLine(checking)?.showsSpinner == true)
        #expect(VodFollowRules.menu(checking)[0].first { $0.kind == .checkNow } == VodFollowMenuItem(kind: .checkNow, title: FL("正在检查…"), isEnabled: false))
        let checked = try #require(model(series, records: [rec], note: .checked(newEpisodes: [])))
        #expect(VodFollowRules.statusLine(checked)?.text == FL("检查完成，没有新集。"))
        // A failed follow shows on the button that did not follow; a failure of the preferences is for the popover and not the line.
        let notFollowed = try #require(model(series, note: .followFailed(.limit)))
        #expect(VodFollowRules.statusLine(notFollowed)?.text == FL("无法追更：\(verbatim: VodFollowListRules.message(for: .limit) ?? "")"))
        let prefsFailed = try #require(model(series, records: [rec], note: .prefsFailed(.storage)))
        #expect(VodFollowRules.statusLine(prefsFailed)?.text == FL("已看到第 \(1) 集"))
        // `disabled` has no words: the entry is gone, nothing is shown.
        let gone = try #require(model(series, records: [rec], note: .checkFailed(.disabled)))
        #expect(VodFollowRules.statusLine(gone)?.text == FL("已看到第 \(1) 集"))
    }

    // MARK: 4 The switches

    @Test func followAbsentWhenSwitchesOff() {
        let series = title("星环战记"), unaired = title("雾港的回声", episodes: 0)  // l10n-ignore
        #expect(model(series, switches: .off) == nil)
        // The follow switch off: no other switch brings the button back.
        #expect(model(series, switches: VodFollowSwitches(follow: false, preferences: true, upgrades: true, upcoming: true)) == nil)
        #expect(model(unaired, switches: VodFollowSwitches(follow: false, preferences: true, upgrades: true, upcoming: true)) == nil)
        // A film that has lines is not followed.
        #expect(model(title("晴空物语", episodes: 1)) == nil)  // l10n-ignore
        // 开播提醒 needs its own switch: without it an unaired title offers a plain 追更 (it is read as a series).
        var noUpcoming = allOn
        noUpcoming.upcoming = false
        #expect(model(unaired, switches: noUpcoming)?.kind == .follow)
        // The records of a store that is off cannot be read: nothing is drawn.
        #expect(VodFollowRules.model(title: series, data: VodDetailData(title: series), records: .failure(.disabled), switches: allOn, checking: [], note: nil) == nil)
        // The switches come from the preferences, each with its parent and the master.
        var p = try! JSONDecoder().decode(FlayerPreferences.self, from: Data("{}".utf8))
        p.vodEnabled = true
        p.setVodOptIn(.subscriptionPreferences, to: true)
        p.setVodOptIn(.upcomingSubscriptions, to: true)
        #expect(VodFollowSwitches(p) == .off, "the children alone do nothing while the parent is off")
        p.setVodOptIn(.seriesSubscriptions, to: true)
        #expect(VodFollowSwitches(p) == VodFollowSwitches(follow: true, preferences: true, upgrades: false, upcoming: true))
        p.vodEnabled = false
        #expect(VodFollowSwitches(p) == .off)
    }

    // MARK: 5 The menu

    @Test func menuItemsFollowSwitches() throws {
        let series = title("星环战记")  // l10n-ignore
        let rec = record("星环战记")  // l10n-ignore
        func items(_ switches: VodFollowSwitches, checking: Set<UUID> = []) throws -> [[VodFollowMenuItem.Kind]] {
            VodFollowRules.menu(try #require(model(series, records: [rec], switches: switches, checking: checking))).map { $0.map(\.kind) }
        }
        let neither = VodFollowSwitches(follow: true, preferences: false, upgrades: false, upcoming: false)
        #expect(try items(neither) == [[.checkNow], [.unfollow]])
        #expect(try items(VodFollowSwitches(follow: true, preferences: true, upgrades: false, upcoming: false)) == [[.preferences, .checkNow], [.unfollow]])
        #expect(try items(VodFollowSwitches(follow: true, preferences: false, upgrades: true, upcoming: false)) == [[.preferences, .checkNow], [.unfollow]])
        let busy = VodFollowRules.menu(try #require(model(series, records: [rec], checking: [rec.id])))
        #expect(busy[0].last == VodFollowMenuItem(kind: .checkNow, title: FL("正在检查…"), isEnabled: false))
        #expect(VodFollowRules.menu(try #require(model(series, records: [rec])))[1] == [VodFollowMenuItem(kind: .unfollow, title: FL("取消追更…"))])
    }

    // MARK: 6-7 Words

    @Test func everyFollowErrorHasDistinctMessage() {
        let messages = Self.everyError.compactMap { VodFollowListRules.message(for: $0) }
        #expect(messages.count == 9 && Set(messages).count == 9 && messages.allSatisfy { !$0.isEmpty })
        #expect(VodFollowListRules.message(for: .disabled) == nil)
        for error in Self.everyError where error != .disabled {
            let failed = VodFollowRules.statusLine(VodFollowButtonModel(kind: .follow, recordID: nil, titleName: "x", note: .followFailed(error)))
            #expect(failed?.isWarning == true && failed?.text.isEmpty == false, "\(error)")
        }
    }

    @Test func checkedTextListsAtMostFive() {
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(VodFollowRules.checkedText(newEpisodes: []) == "检查完成，没有新集。")  // l10n-ignore
            #expect(VodFollowRules.checkedText(newEpisodes: [5]) == "检查完成：有新的第 5 集。")  // l10n-ignore
            #expect(VodFollowRules.checkedText(newEpisodes: [6, 5]) == "检查完成：有新的第 5、6 集。")  // l10n-ignore
            #expect(VodFollowRules.checkedText(newEpisodes: [5, 6, 7, 8, 9]) == "检查完成：有新的第 5、6、7、8、9 集。")  // l10n-ignore
            #expect(VodFollowRules.checkedText(newEpisodes: [5, 6, 7, 8, 9, 10]) == "检查完成：有新的第 5、6、7、8、9 集等。")  // l10n-ignore
            #expect(VodFollowRules.confirmTitle("星环战记") == "取消追更“星环战记”？")  // l10n-ignore
        }
    }

    // MARK: 8-9 What the buttons do to the store

    @Test func unfollowNeedsConfirmation() async throws {
        let (store, folder) = try liveStore()
        defer { store.itemStore.close(); try? FileManager.default.removeItem(at: folder) }
        let rec = try store.discovery.subscribe(title: "星环战记", watchedThrough: 1)  // l10n-ignore
        var asked: [String] = []
        let no = VodFollowDialogAnswers(confirmUnfollow: { name, _ in asked.append(name); return false }, confirmCinemaRemove: { _, _ in false })
        let cancelled = await VodFollowOperations.unfollow(id: rec.id, name: rec.title, store: store, window: nil, dialogs: no)
        #expect(cancelled == .cancelled && asked == ["星环战记"])  // l10n-ignore
        #expect(try store.discovery.list().map(\.id) == [rec.id], "the answer 取消 writes nothing")
        let yes = VodFollowDialogAnswers(confirmUnfollow: { _, _ in true }, confirmCinemaRemove: { _, _ in false })
        let done = await VodFollowOperations.unfollow(id: rec.id, name: rec.title, store: store, window: nil, dialogs: yes)
        #expect(done == .done)
        #expect(try store.discovery.list().isEmpty)
        let again = await VodFollowOperations.unfollow(id: rec.id, name: rec.title, store: store, window: nil, dialogs: yes)
        #expect(again == .failed(.notFound), "a record that is gone says so")
    }

    @Test func subscribeFromDetailStoresWatchedThrough() throws {
        let (store, folder) = try liveStore()
        defer { store.itemStore.close(); try? FileManager.default.removeItem(at: folder) }
        var watch = VodTitleWatchSummary.empty
        watch.watchedEpisodes = [1, 2, 4]
        let series = title("星环战记", year: 2024)  // l10n-ignore
        #expect(VodFollowOperations.follow(title: series, watch: watch, store: store) == nil)
        let stored = try #require(try store.discovery.list().first)
        #expect(stored.watchedThrough == 2 && stored.title == "星环战记" && stored.year == 2024)  // l10n-ignore
        #expect(VodFollowRules.record(for: series, in: [stored])?.id == stored.id)
        // A second press finds the same record and reports nothing.
        #expect(VodFollowOperations.follow(title: series, watch: watch, store: store) == nil)
        #expect(try store.discovery.list().count == 1)
        // Something the store refuses comes back as its error, for the line to show.
        #expect(VodFollowOperations.follow(title: title("  "), watch: .empty, store: store) == .invalidInput)
    }

    @Test func aFailedCheckIsReportedAndPreferencesNeedTheirSwitch() async throws {
        let (store, folder) = try liveStore()
        defer { store.itemStore.close(); try? FileManager.default.removeItem(at: folder) }
        let rec = try store.discovery.subscribe(title: "时轨之门")  // l10n-ignore
        // No source is on: the check fails with the store's own error, which the line turns into words.
        let note = await VodFollowOperations.check(id: rec.id, store: store)
        guard case .checkFailed = note else { Issue.record("expected a failed check, got \(note)"); return }
        // The preference switches are off in this store: changing a source or a height is refused, and the popover shows why.
        #expect(VodFollowOperations.setPreferences(.init(minimumHeight: 1080), id: rec.id, store: store) == .disabled)
        #expect(VodFollowOperations.setPreferences(.init(), id: rec.id, store: store) == nil, "writing the values that are there changes nothing")
    }

    // MARK: 10-13 The preferences popover

    private func prefsModel(_ current: VodFollowPreferences = .init(), choices: Bool = true, upgrade: Bool = true, sources: [VodFollowPreferencesModel.Source] = [],
                            lines: [String]? = []) -> VodFollowPreferencesModel {
        VodFollowPreferencesModel(current: current, showsChoices: choices, showsUpgrade: upgrade, sources: sources, lineNames: lines, failure: nil)
    }

    @Test func restoredKeepsLockedParts() {
        let source = UUID()
        let saved = VodFollowPreferences(preferredSourceID: source, preferredLine: "线路1", minimumHeight: 1080, allowUpgrade: true)  // l10n-ignore
        #expect(VodFollowPreferencesRules.restored(prefsModel(saved)) == .init())
        #expect(VodFollowPreferencesRules.restored(prefsModel(saved, upgrade: false))
            == .init(preferredSourceID: nil, preferredLine: nil, minimumHeight: 0, allowUpgrade: true), "the upgrade switch is off: its value stays")
        #expect(VodFollowPreferencesRules.restored(prefsModel(saved, choices: false))
            == .init(preferredSourceID: source, preferredLine: "线路1", minimumHeight: 1080, allowUpgrade: false))  // l10n-ignore
        #expect(VodFollowPreferencesRules.restored(prefsModel(saved, choices: false, upgrade: false)) == saved)
        #expect(!VodFollowPreferencesRules.hasContent(prefsModel(choices: false, upgrade: false)))
    }

    @Test func unavailableSavedSourceStillListed() {
        let live = VodFollowPreferencesModel.Source(id: UUID(), name: "示例源 A")  // l10n-ignore
        let gone = UUID()
        var model = prefsModel(.init(preferredSourceID: gone), sources: [live])
        var items = VodFollowPreferencesRules.sourceItems(model)
        #expect(items.map(\.title) == [FL("不限", context: "偏好源"), "示例源 A", FL("\(verbatim: FL("原来的源"))（不可用）")] && items.last?.id == gone)  // l10n-ignore
        model.unavailableSourceName = "示例源 B"  // l10n-ignore
        items = VodFollowPreferencesRules.sourceItems(model)
        #expect(items.last?.title == FL("\(verbatim: "示例源 B")（不可用）"))  // l10n-ignore
        // A source that is there is listed once, and 不限 is nil.
        model = prefsModel(.init(preferredSourceID: live.id), sources: [live])
        items = VodFollowPreferencesRules.sourceItems(model)
        #expect(items.count == 2 && items[0].id == nil && items[1].id == live.id)
        // The line the title does not have is still listed, as typed.
        let lines = VodFollowPreferencesRules.lineItems(prefsModel(.init(preferredLine: "蓝光"), lines: ["线路1"]))  // l10n-ignore
        #expect(lines.map(\.title) == [FL("不限", context: "偏好线路"), "线路1", "蓝光"] && lines.first?.name == nil)  // l10n-ignore
        #expect(VodFollowPreferencesRules.lineItems(prefsModel(lines: nil)).isEmpty, "the field form has no list")
    }

    @Test func oddSavedHeightListed() {
        #expect(VodFollowPreferencesRules.heightValues(prefsModel(.init(minimumHeight: 1080))) == [0, 720, 1080, 2160])
        #expect(VodFollowPreferencesRules.heightValues(prefsModel(.init(minimumHeight: 900))) == [0, 720, 1080, 2160, 900])
        #expect(VodFollowPreferencesRules.heightTitle(900) == "900p" && VodFollowPreferencesRules.heightTitle(2160) == "4K")
        #expect(VodFollowPreferencesRules.heightTitle(720) == "720p" && VodFollowPreferencesRules.heightTitle(0) == FL("不限", context: "最低清晰度"))
        #expect(!VodFollowPreferencesRules.showsHeightNote(prefsModel()))
        #expect(VodFollowPreferencesRules.showsHeightNote(prefsModel(.init(minimumHeight: 1080))))
        #expect(!VodFollowPreferencesRules.showsHeightNote(prefsModel(.init(minimumHeight: 1080), choices: false)))
    }

    @Test func unrestrictedChoicesUseTheirOwnKeysInAllNineTables() throws {
        let keys = ["不限|偏好源", "不限|偏好线路", "不限|最低清晰度"]  // l10n-ignore
        let fixture = prefsModel()
        func renderedChoices() -> [String?] {
            [VodFollowPreferencesRules.sourceItems(fixture).first?.title,
             VodFollowPreferencesRules.lineItems(fixture).first?.title,
             VodFollowPreferencesRules.heightTitle(0)]
        }
        for language in FlayerL10n.Language.allCases where !language.usesSourceText {
            let file = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Resources/Localization/\(language.rawValue).json")
            let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            let table = try #require(json["strings"] as? [String: String])
            let expected = try keys.map { key in try #require(table[key], "\(language.rawValue): \(key)") }
            #expect(expected.allSatisfy { !$0.isEmpty })
            FlayerL10n.$override.withValue(language) {
                let values = renderedChoices()
                #expect(values == expected.map(Optional.some), "runtime lookups agree with all three scoped entries")
                if language == .ru {
                    #expect(values == ["Любой", "Любая", "Любое"], "masculine source, feminine line, neuter quality")
                    #expect(Set(values.compactMap { $0 }).count == 3)
                }
            }
        }
    }

    @Test func lineFieldValidation() {
        #expect(VodFollowPreferencesRules.cleanLine("") == .empty && VodFollowPreferencesRules.cleanLine("  \n ") == .empty)
        #expect(VodFollowPreferencesRules.cleanLine("  蓝光  ") == .line("蓝光"))  // l10n-ignore
        #expect(VodFollowPreferencesRules.cleanLine("https://x.example.invalid/a") == .invalid)
        #expect(VodFollowPreferencesRules.cleanLine("a//b") == .invalid)
        #expect(VodFollowPreferencesRules.cleanLine("a\u{7}b") == .invalid)
        #expect(VodFollowPreferencesRules.cleanLine(String(repeating: "a", count: 100)) == .line(String(repeating: "a", count: 100)))
        #expect(VodFollowPreferencesRules.cleanLine(String(repeating: "a", count: 101)) == .invalid)
        // 34 characters of three bytes each pass the 100-byte rule by count and fail it by size.
        #expect(VodFollowPreferencesRules.cleanLine(String(repeating: "线", count: 34)) == .invalid)  // l10n-ignore
        #expect(VodFollowPreferencesRules.cleanLine(String(repeating: "线", count: 33)) == .line(String(repeating: "线", count: 33)))  // l10n-ignore
        #expect(VodFollowPreferencesRules.failureText(.storage) == FL("无法保存追更偏好：\(verbatim: FL("无法读写追更记录。"))"))
        #expect(VodFollowPreferencesRules.failureText(.disabled) == nil)
    }
}
