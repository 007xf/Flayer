import Foundation
import SwiftUI
import Testing
@testable import Flayer

@MainActor @Suite("T5: follow list and early subscriptions")
struct VodFollowListTests {
    private typealias Rules = VodFollowListRules
    private typealias Sample = VodFollowSamples

    private func preferences(except disabled: String = "") -> FlayerPreferences {
        var prefs = FlayerPreferences()
        prefs.vodEnabled = disabled != "master"
        for flag in [VodFeature.seriesSubscriptions, .upcomingSubscriptions, .subscriptionPreferences,
                     .subscriptionUpgrades, .creatorSubscriptions] {
            prefs.setVodOptIn(flag, to: flag.rawValue != disabled)
        }
        prefs.setLocalFeature(.cinema, to: disabled != "cinema")
        return prefs
    }

    private func event(_ record: VodFollowRecord, _ kind: VodFollowEvent.Kind, _ episodes: [Int], age: Double = 0) -> VodFollowEvent {
        let change = VodFollowUpgrade(episode: 2, sourceID: UUID(), line: "A", height: 1080)
        return .init(id: UUID(), subscriptionID: record.id, kind: kind, episodes: episodes,
                     upgrade: kind == .qualityUpgrade ? change : nil, createdAt: Sample.date.addingTimeInterval(-age))
    }

    private func rows(_ records: [VodFollowRecord], events: [VodFollowEvent] = [],
                      except disabled: String = "") -> [VodFollowRowModel] {
        Rules.rows(records: records, events: events, checking: [], errors: [:],
                   availability: VodPageAvailability(preferences(except: disabled)), now: Sample.date)
    }

    @Test(arguments: ["allOn", "master", "seriesSubscriptions", "subscriptionPreferences",
                      "subscriptionUpgrades", "upcomingSubscriptions", "creatorSubscriptions", "cinema"],
          [FlayerL10n.Language.zhHans, .de, .ru])
    func removingASwitchRemovesOnlyItsEntries(disabled: String, language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            let prefs = preferences(except: disabled)
            let access = VodPageAvailability(prefs)
            let a = Sample.record(Sample.first, known: [1, 4])
            var b = Sample.record(Sample.second, known: [], watched: 0)
            b.isUpcoming = true
            let upgrade = event(a, .qualityUpgrade, [])
            let result = rows([b, a], events: [upgrade], except: disabled)
            let follow = disabled != "master" && disabled != "seriesSubscriptions"
            let upcoming = follow && disabled != "upcomingSubscriptions"
            let permitsQuality = follow && disabled != "subscriptionUpgrades"
            let permitsPrefs = follow && disabled != "subscriptionPreferences"
            let creators = disabled != "master" && disabled != "creatorSubscriptions"
            #expect(access.follow == follow)
            #expect(access.upcoming == upcoming)
            #expect(access.creators == creators)
            #expect(result.contains { $0.group == .waiting } == upcoming)
            #expect(result.contains { $0.id == a.id } == follow)
            #expect(result.contains { $0.eventIDs.contains(upgrade.id) } == permitsQuality)
            let commands = Rules.menu(a, hasEvents: true, checking: true, availability: access).flatMap { $0 }
            #expect(commands.contains(.stopCheck) == follow)
            #expect(commands.contains(.preferences) == (permitsPrefs || permitsQuality))
            let rowMenus = result.flatMap { $0.menu }.flatMap { $0 }
            #expect(rowMenus.contains(.unsubscribe) == follow)
            #expect(rowMenus.contains(.ignore) == permitsQuality)
            #expect(CreatorFollowRules.canOfferCinema(prefs) == (creators && disabled != "cinema"))
            let numbers = Rules.episodeList([2, 3], limit: 4)
            let localizedGap = FL("缺第 \(numbers) 集")
            let gap = result.contains { $0.subtitle.contains(localizedGap) }
            #expect(gap == permitsPrefs)
            if language == .zhHans { #expect(localizedGap == "缺第 2、3 集") } // l10n-ignore
        }
    }

    @Test func groupsOrderAndVisibleMembership() {
        let a = Sample.record(Sample.first), b = Sample.record(Sample.second)
        let c = Sample.record(Sample.third), d = Sample.record(Sample.fourth)
        var early = VodFollowRecord(id: UUID(), title: Sample.next, year: nil, season: 2,
                                    subscribedAt: Sample.date.addingTimeInterval(-100), watchedThrough: 0,
                                    preferences: .init(), nextCheck: Sample.date)
        var recent = Sample.record(Sample.last, known: [], watched: 0)
        var paused = Sample.record(Sample.later)
        early.isUpcoming = true
        recent.isUpcoming = true
        paused.enabled = false
        let events = [event(b, .episodesAdded, [2], age: 1), event(a, .episodesAdded, [2], age: 2),
                      event(a, .gapsFilled, [3]), event(paused, .episodesAdded, [3])]
        let order = rows([paused, b, early, a, d, recent, c], events: events)
        let active = [c, d].sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        let expected = [a.id, b.id] + active.map(\.id) + [recent.id, early.id, paused.id]
        #expect(order.map(\.id) == expected)
        #expect(order.map(\.group) == [.updated, .updated, .active, .active, .waiting, .waiting, .paused])
        #expect(order[0].eventIDs == Set([events[1].id, events[2].id]))
        #expect(order[6].eventIDs.isEmpty)
        #expect(order[6].playEpisode == nil)
        recent.knownEpisodes = [1]
        #expect(rows([early, recent], except: "upcomingSubscriptions").map(\.id) == [recent.id])
    }

    @Test func subtitlesOrderLimitsAndSpokenValues() {
        FlayerL10n.$override.withValue(.zhHans) {
            var record = VodFollowRecord(id: UUID(), title: Sample.first, year: 2024, season: 2,
                                         subscribedAt: Sample.date, watchedThrough: 2, preferences: .init(), nextCheck: Sample.date)
            record.resolvedYear = 2026
            record.knownEpisodes = [1, 2, 4, 6]
            let addition = event(record, .episodesAdded, [6, 4, 6])
            let value = Rules.subtitle(record, events: [addition], error: nil,
                                       availability: VodPageAvailability(preferences()), checking: true)
            #expect(String(value.text.characters) == "2026 · 第 2 季 · 第 4、6 集已更新 · 看到第 2 集 · 已更新到第 6 集 · 缺第 3、5 集") // l10n-ignore
            #expect(value.spoken.hasPrefix("正在检查… · 第 4、6 集已更新")) // l10n-ignore
            record.knownEpisodes = [1, 2, 8]
            #expect(rows([record])[0].subtitle.hasSuffix("缺 5 集")) // l10n-ignore
            #expect(Rules.eventText(event(record, .episodesAdded, [2, 3, 4, 5])) == "新增 4 集") // l10n-ignore
            #expect(Rules.eventText(event(record, .firstAvailable, [1])) == "已开播") // l10n-ignore
            #expect(Rules.eventText(event(record, .gapsFilled, [5, 3])) == "补上了第 3、5 集") // l10n-ignore
            #expect(Rules.eventText(event(record, .qualityUpgrade, [])) == "第 2 集有更清晰的线路（1080p）") // l10n-ignore
            let failure = Rules.subtitle(record, events: [], error: .unavailable,
                                         availability: VodPageAvailability(preferences()), checking: false)
            #expect(String(failure.text.characters) == "2026 · 第 2 季 · 检查失败：影视源暂时没有回应，请稍后重试。") // l10n-ignore
        }
    }

    @Test func playChoosesAnUnseenEpisodeBeforeAnUpgradeAndNeverInventsOne() {
        var r = Sample.record(Sample.first, known: [1, 2, 3, 4, 5])
        r.watchedLater = [3]
        let upgrade = event(r, .qualityUpgrade, [])
        for kind in [VodFollowEvent.Kind.firstAvailable, .episodesAdded, .gapsFilled] {
            #expect(Rules.playEpisode(r, events: [upgrade, event(r, kind, [5, 3, 1, 4])]) == 4)
        }
        #expect(Rules.playEpisode(r, events: [upgrade]) == 2)
        #expect(Rules.playEpisode(r, events: []) == 2)
        #expect(Rules.playEpisode(r, events: [event(r, .episodesAdded, [1, 3])]) == nil)
        r.lastAvailableEpisodes = []
        #expect(Rules.playEpisode(r, events: []) == nil)
    }

    @Test func allMenuCombinations() {
        var item = Sample.record(Sample.first)
        var a = VodPageAvailability(preferences())
        for upgrades in [true, false] {
            for preferences in [true, false] {
                a.followPreferences = preferences
                a.followUpgrades = upgrades
                let commands = Rules.menu(item, hasEvents: true, checking: false, availability: a)
                var first = [VodFollowListMenuItem.check]
                if upgrades || preferences { first.append(.preferences) }
                first += [.markWatched(2), .ignore, .search]
                #expect(commands == [first, [.pause], [.unsubscribe]])
            }
        }
        item.knownEpisodes = [1, 3]
        #expect(Rules.menu(item, hasEvents: false, checking: true, availability: a) == [[.stopCheck, .search], [.pause], [.unsubscribe]])
        item.enabled = false
        #expect(Rules.menu(item, hasEvents: false, checking: false, availability: a) == [[.search], [.resume], [.unsubscribe]])
    }

    @Test func tenErrorsDistinguishRowReloadFromActionAndPluralForms() {
        let all: [VodFollowError] = [.disabled, .invalidInput, .notFound, .ambiguous, .noSources,
                                     .unavailable, .stale, .storage, .conflict, .limit]
        for reason in all {
            #expect((Rules.rowMessage(for: reason) == nil) == (reason == .disabled || reason == .stale))
            #expect((Rules.message(for: reason) == nil) == (reason == .disabled))
        }
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(Rules.listSummary(count: 0, updated: 0) == nil)
            #expect(Rules.listSummary(count: 1, updated: 1) == "1 部在追更 · 1 部有更新") // l10n-ignore
            #expect(Rules.listSummary(count: 3, updated: 1) == "3 部在追更 · 1 部有更新") // l10n-ignore
            #expect(Rules.listSummary(count: 1, updated: 0) == "1 部在追更 · 0 部有更新") // l10n-ignore
            #expect(Rules.listSummary(count: 3, updated: 2) == "3 部在追更 · 2 部有更新") // l10n-ignore
            #expect(Rules.footer(hours: 1).hasPrefix("每 1 小时")) // l10n-ignore
            #expect(Rules.footer(hours: 6).hasPrefix("每 6 小时")) // l10n-ignore
        }
    }

    @Test func cancellingFollowUsesTheDetailDialogAndKeepsTheListCallbacks() throws {
        try FlayerL10n.$override.withValue(.zhHans) {
            var answers: [Bool?] = []
            let form = VodUnsubscribeConfirmation(title: Sample.first) { answers.append($0) }
            let shared = try #require(form.body as? VodUnfollowDialogContent)
            let frame = try #require(shared.body as? FlayerDialogFrame<EmptyView>)
            #expect(frame.title == VodFollowRules.confirmTitle(Sample.first))
            #expect(frame.message == "不再检查这部剧的新集，首页也不再显示它的剧集更新。播放记录不受影响。") // l10n-ignore
            #expect(frame.isDestructive)
            #expect(answers.isEmpty)
            frame.onCancel()
            frame.onConfirm()
            #expect(answers == [nil, true])
        }
    }

    @Test func onlyAnExistingEarlyFollowUsesTheInformationTone() throws {
        let existing = try #require(VodUpcomingForm.feedback(issues: [:], error: nil, existing: true, title: Sample.third))
        #expect(existing.text == VodUpcomingRules.outcome(for: nil, existing: true, title: Sample.third))
        #expect(existing.tone == .info)
        #expect(existing.symbol == "info.circle")

        let draft = VodUpcomingDraft(title: Sample.third, year: "3000", visited: [.year])
        let issues = VodUpcomingRules.visibleIssues(draft)
        let invalid = try #require(VodUpcomingForm.feedback(issues: issues, error: nil, existing: true, title: draft.title))
        let failure = try #require(VodUpcomingForm.feedback(issues: [:], error: .storage, existing: false, title: draft.title))
        #expect(invalid.text == issues[.year])
        #expect(failure.text == Rules.message(for: .storage))
        for warning in [invalid, failure, FlayerFormMessage(text: failure.text)] {
            #expect(warning.tone == .warning)
            #expect(warning.symbol == "exclamationmark.triangle.fill")
        }
        let idle = VodUpcomingForm.feedback(issues: [:], error: nil, existing: false, title: draft.title)
        #expect(idle == nil)
    }

    @Test func validateEarlyFollowAndServerErrors() throws {
        for text in ["", " \t", "https://feed.invalid/", "://", "a\\b", "a\nb"] {
            #expect(VodUpcomingRules.validate(.init(title: text))[.title] != nil)
        }
        for year in ["1899", "2101", "+2027", "2027a", "2.0", "99999999999999999999999999"] {
            #expect(VodUpcomingRules.validate(.init(title: Sample.first, year: year))[.year] != nil)
        }
        for season in ["-1", "100", "3x", "1.5", "+1", " "] {
            #expect(VodUpcomingRules.validate(.init(title: Sample.first, season: season))[.season] != nil)
        }
        for values in [("1900", "0"), ("2100", "99"), ("", "")] {
            let draft = VodUpcomingDraft(title: "  " + Sample.third + "\n", year: values.0, season: values.1)
            #expect(VodUpcomingRules.canSubmit(draft))
            let parsed = try #require(VodUpcomingRules.parsed(draft))
            #expect(parsed.0 == Sample.third)
            #expect(parsed.1 == Int(values.0))
            #expect(parsed.2 == Int(values.1))
        }
        #expect(!VodUpcomingRules.canSubmit(.init()))
        #expect(VodUpcomingRules.outcome(for: nil, existing: false, title: Sample.first) == nil)
        #expect(VodUpcomingRules.outcome(for: nil, existing: true, title: Sample.first)?.contains(Sample.first) == true)
        for error in [VodFollowError.limit, .storage, .conflict, .invalidInput] {
            #expect(VodUpcomingRules.outcome(for: error, existing: false, title: Sample.first) == Rules.message(for: error))
        }
        FlayerL10n.$override.withValue(.zhHans) {
            let problem = VodUpcomingRules.outcome(for: .invalidInput, existing: false, title: Sample.next)
            #expect(problem == "片名里写的季和“季”一栏不一致。") // l10n-ignore
        }
    }

    @Test func emptyEarlyFollowTitleDisablesSaveWithoutAnErrorLabel() {
        for title in ["", " \t", "\n"] {
            let draft = VodUpcomingDraft(title: title, visited: [.title])
            #expect(!VodUpcomingRules.canSubmit(draft))
            #expect(VodUpcomingRules.visibleIssues(draft)[.title] == nil)
        }
        let bad = VodUpcomingDraft(title: "https://feed.invalid/", visited: [.title])
        #expect(!VodUpcomingRules.canSubmit(bad))
        #expect(VodUpcomingRules.visibleIssues(bad)[.title] != nil)
        let valid = VodUpcomingDraft(title: Sample.first, visited: [.title])
        #expect(VodUpcomingRules.canSubmit(valid))
        #expect(VodUpcomingRules.visibleIssues(valid)[.title] == nil)
    }

    @Test func saveEarlyFollowTwiceThenPremierePauseAndRemove() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: file) }
        let database = file.appendingPathComponent("subscriptions.sqlite")
        let selection = VodLineSelection(sourceID: UUID(), vodID: "series", lineName: "A", lineIndex: 0)
        let found = VodFollowCandidate(selection: selection, episodes: [1, 3], aligned: [1, 3])
        let center = VodDiscoveryCenter(file: database, master: { true }, lookup: { _, _, allowed in
            guard allowed() else { throw VodFollowError.stale }
            return .init(lines: [found], year: 2026, card: "fixture")
        }, charts: { _, _ in [] }, scheduling: false)
        try center.setEnabled(.subscriptions, true)
        try center.setEnabled(.upcoming, true)
        let draft = VodUpcomingDraft(title: Sample.third, year: "2026")
        let first = try VodUpcomingRules.save(draft, in: center)
        let duplicate = try VodUpcomingRules.save(draft, in: center)
        #expect(!first.existing)
        #expect(duplicate.existing && duplicate.id == first.id)
        #expect(throws: VodFollowError.invalidInput) {
            _ = try VodUpcomingRules.save(.init(title: Sample.next, season: "3"), in: center)
        }
        let access = VodPageAvailability(preferences())
        func snapshot() -> VodFollowListData {
            VodFollowListLive.snapshot(discovery: center, availability: access, noSources: true)
        }
        #expect(snapshot().rows.map(\.group) == [.waiting])
        #expect(snapshot().noSources)
        #expect(snapshot().intervalHours == 6)
        #expect(VodFollowListLive.snapshot(discovery: center, availability: .init(), noSources: true).rows.isEmpty)
        try center.setSubscriptionEnabled(first.id, false)
        #expect(snapshot().rows.map(\.group) == [.paused])
        try center.setSubscriptionEnabled(first.id, true)
        _ = try await center.checkNow(first.id)
        let premiere = try #require(snapshot().rows.first)
        #expect(premiere.group == .updated)
        #expect(premiere.eventIDs.count == 1)
        #expect(premiere.playEpisode == 1)
        #expect(try center.pendingEvents().count == 1)
        try center.unsubscribe(first.id)
        #expect(snapshot().rows.isEmpty)
        #expect(try center.pendingEvents().isEmpty)
        let reopened = VodDiscoveryCenter(file: database, master: { true }, lookup: { _, _, _ in .init() },
                                          charts: { _, _ in [] }, scheduling: false)
        #expect(try reopened.list().isEmpty)
        #expect(try reopened.pendingEvents().isEmpty)
    }

    /// Exercise a real session, library, navigation and detail. For nonzero cardinalities the sole
    /// substitution is the match list: FlayerSession constructs its own private catalog client.
    @Test(arguments: [0, 1, 2])
    func realSessionLandsOnDetailOnlyForOneMatch(count: Int) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: root.appendingPathComponent("playlist.json")),
                                             library: library)
        let session = FlayerSession(controller: controller)
        let prefs = FlayerPreferencesStore(fileURL: root.appendingPathComponent("preferences.json"))
        prefs.value = preferences()
        prefs.attach(to: session)
        session.ui.vodPageMode = .follow
        let record = Sample.record(Sample.first)
        try #require(session.vod.enabledSources.isEmpty)
        if count == 0 {
            await VodFollowPlayback.open(record, episode: nil, acknowledging: [], session: session)
        } else {
            let pool = (0..<count).map { VodTitle(id: "id\($0)", titleKey: "k\($0)", title: record.title, year: record.year, offers: []) }
            var steps = VodFollowPlayback.Steps.live(session: session)
            steps.matches = { active in pool.filter { VodFollowCatalog.matches($0, active) } }
            let outcome = await VodFollowPlayback.run(record, episode: nil, acknowledging: [], steps: steps)
            #expect(outcome == (count == 1 ? .detail : .results))
        }
        #expect(session.ui.navigation.route.page == .vod)
        #expect(session.ui.vodPageMode == .search)
        #expect(session.vod.lastSubmittedQuery == record.title)
        #expect(session.vod.selectedTitle?.title == (count == 1 ? record.title : nil))
        #expect(!session.hasMedia)
    }

    @Test func focusRequestPreservesRowIDAndCanTargetMoreButton() {
        let id = UUID()
        let rowReq = VodFollowFocusRequest()
        rowReq.id = id
        #expect(rowReq.id == id && rowReq.target == .row(id))
        let moreReq = VodFollowFocusRequest()
        moreReq.target = .more(id)
        #expect(moreReq.id == id && moreReq.target == .more(id))
        let empty = VodFollowFocusRequest()
        #expect(empty.id == nil && empty.target == nil)
    }

    @Test func followListLiveHasNoOpenTaskBookkeeping() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: root.appendingPathComponent("playlist.json")),
                                             library: library)
        let session = FlayerSession(controller: controller)
        let labels = Mirror(reflecting: VodFollowListLive(session: session)).children.compactMap(\.label)
        #expect(!labels.contains("_openTask"), "VodFollowListLive must not keep unused openTask bookkeeping")
        #expect(labels.contains("_presentingSheet"), "VodFollowListLive must keep the guard against a second dialog")
    }

    @Test func cancelledUnsubscribeDialogMovesFocusToMoreOnlyWhenInvokedFromMoreMenu() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: root.appendingPathComponent("playlist.json")),
                                             library: library)
        let session = FlayerSession(controller: controller)
        let prefs = FlayerPreferencesStore(fileURL: root.appendingPathComponent("preferences.json"))
        prefs.value = preferences()
        prefs.attach(to: session)
        let record = try session.vod.discovery.subscribe(title: Sample.first, year: 2025, watchedThrough: 1)
        let availability = VodPageAvailability(prefs.value)
        let row = try #require(VodFollowListLive.snapshot(discovery: session.vod.discovery, availability: availability, noSources: true).rows.first)
        let live = VodFollowListLive(session: session)

        func runAndCancel(fromMore: Bool) async throws {
            let task = Task { @MainActor in
                await live.perform(.unsubscribe, row, fromMore: fromMore)
            }
            for _ in 0..<20 where FlayerDialog.frontDialogWindow == nil {
                await Task.yield()
                _ = RunLoop.main.run(mode: .default, before: .distantPast)
            }
            let panel = try #require(FlayerDialog.frontDialogWindow, "unsubscribe dialog panel should open")
            panel.close()
            await task.value
        }

        // From row ⌘⌫ or context menu (fromMore == false): focus stays where it was.
        try await runAndCancel(fromMore: false)
        #expect(VodFollowFocusRequest.current(session).target == nil)

        // From the "…" button's menu (fromMore == true): focus returns to "…".
        try await runAndCancel(fromMore: true)
        #expect(VodFollowFocusRequest.current(session).target == .more(record.id))
    }

    @Test func popoverFocusReturnRespectsProgrammaticCloseClicksAndOtherFocus() async throws {
        _ = NSApplication.shared
        let anchor = HomeMenuAnchor()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let otherWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
                                   styleMask: [.titled], backing: .buffered, defer: false)
        let anchorHost = NSHostingView(rootView: HomeMenuAnchorView(anchor: anchor).frame(width: 28, height: 28))
        anchorHost.frame = NSRect(x: 10, y: 10, width: 28, height: 28)
        let textField = NSTextField(frame: NSRect(x: 60, y: 10, width: 160, height: 24))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        container.addSubview(anchorHost)
        container.addSubview(textField)
        window.contentView = container

        func drain() async {
            container.layoutSubtreeIfNeeded()
            anchorHost.layoutSubtreeIfNeeded()
            for _ in 0..<2 {
                await withCheckedContinuation { cont in DispatchQueue.main.async { cont.resume() } }
            }
        }
        await drain()

        let escEvent = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                     windowNumber: window.windowNumber, context: nil,
                                                     characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                                     isARepeat: false, keyCode: 53))
        let clickEvent = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 80, y: 20),
                                                         modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                         context: nil, eventNumber: 1, clickCount: 1, pressure: 1))

        // 1. Esc dismiss with nothing else focused: returns focus to the trigger button.
        do {
            _ = window.makeFirstResponder(window)
            var isOpen = true
            var restored = 0
            let binding = anchor.popoverPresentation(
                isPresented: Binding(get: { isOpen }, set: { isOpen = $0 }),
                hasOtherFocus: { false },
                currentEvent: { escEvent },
                keyWindow: { window },
                isAppActive: { false },
                restoreFocus: { restored += 1 }
            )
            binding.wrappedValue = false
            await drain()
            #expect(restored == 1, "Esc dismissal when nothing else took focus must return focus to the button")
        }

        // 2. App closed the popover directly (mutating state without calling the popover binding setter): no focus return.
        do {
            _ = window.makeFirstResponder(window)
            var isOpen = true
            var restored = 0
            _ = anchor.popoverPresentation(
                isPresented: Binding(get: { isOpen }, set: { isOpen = $0 }),
                currentEvent: { escEvent },
                keyWindow: { window },
                isAppActive: { false },
                restoreFocus: { restored += 1 }
            )
            isOpen = false
            await drain()
            #expect(restored == 0, "app-closed popover must not move focus to the button")
        }

        // 3. User closed the popover by clicking another control (pointer click): no focus return.
        do {
            _ = window.makeFirstResponder(window)
            var isOpen = true
            var restored = 0
            let binding = anchor.popoverPresentation(
                isPresented: Binding(get: { isOpen }, set: { isOpen = $0 }),
                currentEvent: { clickEvent },
                keyWindow: { window },
                isAppActive: { false },
                restoreFocus: { restored += 1 }
            )
            binding.wrappedValue = false
            await drain()
            #expect(restored == 0, "clicking another control to close a popover must not pull focus back to the button")
        }

        // 4. Another AppKit control (e.g. a text field) took firstResponder: no focus return.
        do {
            #expect(window.makeFirstResponder(textField))
            var isOpen = true
            var restored = 0
            let binding = anchor.popoverPresentation(
                isPresented: Binding(get: { isOpen }, set: { isOpen = $0 }),
                currentEvent: { escEvent },
                keyWindow: { window },
                isAppActive: { false },
                restoreFocus: { restored += 1 }
            )
            binding.wrappedValue = false
            await drain()
            #expect(restored == 0, "must not steal focus when another control became first responder")
        }

        // 5. Another SwiftUI control in the focus scope already holds focus: no focus return.
        do {
            _ = window.makeFirstResponder(window)
            var isOpen = true
            var restored = 0
            let binding = anchor.popoverPresentation(
                isPresented: Binding(get: { isOpen }, set: { isOpen = $0 }),
                hasOtherFocus: { true },
                currentEvent: { escEvent },
                keyWindow: { window },
                isAppActive: { false },
                restoreFocus: { restored += 1 }
            )
            binding.wrappedValue = false
            await drain()
            #expect(restored == 0, "must not steal focus when another SwiftUI control took focus")
        }

        // 6. Another window became key (e.g. Settings opened): no focus return.
        do {
            _ = window.makeFirstResponder(window)
            var isOpen = true
            var restored = 0
            let binding = anchor.popoverPresentation(
                isPresented: Binding(get: { isOpen }, set: { isOpen = $0 }),
                currentEvent: { escEvent },
                keyWindow: { otherWindow },
                isAppActive: { false },
                restoreFocus: { restored += 1 }
            )
            binding.wrappedValue = false
            await drain()
            #expect(restored == 0, "must not return focus when another window is key")
        }

        // 7. Hosted VodSourceFeedsSection programmatic close keeps focus undisturbed.
        let feedRow = VodSourceFeedRow(id: UUID(), address: "https://example.invalid/feed.json", host: "example.invalid",
                                       intervalDays: 1, lastSuccess: nil, lastFailure: nil, nextCheck: Date().addingTimeInterval(3600),
                                       memberCount: 1, isRefreshing: false, note: nil)
        let interval = FlayerLocal<UUID?>(feedRow.id)
        final class FocusSpy: @unchecked Sendable { var feedFocus: VodSourceFocusTarget? }
        let spy = FocusSpy()
        struct FeedHarness: View {
            @ObservedObject var interval: FlayerLocal<UUID?>
            let row: VodSourceFeedRow
            let spy: FocusSpy
            @FocusState private var focus: VodSourceFocusTarget?
            var body: some View {
                VodSourceFeedsSection(feeds: [row], now: Date(),
                                      intervalFeed: Binding(get: { interval.value }, set: { interval.value = $0 }),
                                      focus: $focus)
                    .onChange(of: focus) { _, new in spy.feedFocus = new }
            }
        }
        let host = NSHostingView(rootView: FeedHarness(interval: interval, row: feedRow, spy: spy)
            .frame(width: 520, height: 240).flayerTextScaleRoot().flayerHostedRoot())
        host.frame = NSRect(origin: .zero, size: CGSize(width: 520, height: 240))
        let hostWindow = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        hostWindow.contentView = host
        for _ in 0..<2 { host.layoutSubtreeIfNeeded(); await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } } }
        interval.value = nil
        for _ in 0..<2 { host.layoutSubtreeIfNeeded(); await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } } }
        #expect(spy.feedFocus != .feedMore(feedRow.id))
    }
}
