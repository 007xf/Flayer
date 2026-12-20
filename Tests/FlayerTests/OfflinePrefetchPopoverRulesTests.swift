import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite("Offline prefetch popover")
struct OfflinePrefetchPopoverRulesTests {
    private let titleKey = "fixture-series"

    private func prefs(on: Bool = true, servers: [FlayerWebDAVServer]? = nil) -> FlayerPreferences {
        var value = FlayerPreferences()
        value.vodEnabled = true
        value.offlinePrefetchEnabled = on
        value.webDAVServers = servers ?? [FlayerWebDAVServer(name: "Home WebDAV", baseURL: URL(string: "https://dav.example.com/dav")!, userName: "fixture")]
        return value
    }

    // MARK: Where the menu item exists

    @Test func theItemIsOfferedForASeriesAtASavedWebDAVServer() {
        let episode = URL(string: "https://dav.example.com/dav/Series/E01.mp4")!
        #expect(OfflinePrefetchPopoverRules.isOffered(preferences: prefs(), kind: .series, episodeURL: episode))
    }

    @Test func theItemIsAbsentForEveryOtherCase() {
        let episode = URL(string: "https://dav.example.com/dav/Series/E01.mp4")!
        #expect(!OfflinePrefetchPopoverRules.isOffered(preferences: prefs(), kind: .film, episodeURL: episode))
        #expect(!OfflinePrefetchPopoverRules.isOffered(preferences: prefs(), kind: .other, episodeURL: episode))
        #expect(!OfflinePrefetchPopoverRules.isOffered(preferences: prefs(), kind: .series, episodeURL: URL(fileURLWithPath: "/fixture/E01.mp4")), "a local file")
        #expect(!OfflinePrefetchPopoverRules.isOffered(preferences: prefs(), kind: .series, episodeURL: nil))
        #expect(!OfflinePrefetchPopoverRules.isOffered(preferences: prefs(servers: []), kind: .series, episodeURL: episode), "a server that is not saved")
        #expect(!OfflinePrefetchPopoverRules.isOffered(preferences: prefs(), kind: .series, episodeURL: URL(string: "https://other.example.org/dav/E01.mp4")!))
        #expect(!OfflinePrefetchPopoverRules.isOffered(preferences: prefs(on: false), kind: .series, episodeURL: episode), "offline prefetch is off")
        var noMaster = prefs(); noMaster.vodEnabled = false
        #expect(!OfflinePrefetchPopoverRules.isOffered(preferences: noMaster, kind: .series, episodeURL: episode), "the master switch is off")
        let pikPak = FlayerWebDAVServer(name: "PikPak", baseURL: URL(string: FlayerWebDAVServer.pikPakAddress)!, userName: "fixture")
        #expect(!OfflinePrefetchPopoverRules.isOffered(preferences: prefs(servers: [pikPak]), kind: .series, episodeURL: pikPak.baseURL.appendingPathComponent("E01.mp4")))
    }

    // MARK: The picture a state gives

    private func base(count: Int = 2, stored: Int = 0) -> OfflinePrefetchPopoverRules.Base {
        var base = OfflinePrefetchPopoverRules.Base(serverName: "Home WebDAV")
        base.phase = .ready; base.count = count; base.storedCount = stored
        return base
    }

    private func job(selected: Int = 2, done: Int = 0, running: Bool = true, skipped: [OfflineEpisodeError] = [], failure: OfflineEpisodeError? = nil,
                     key: String? = nil) -> OfflineEpisodesController.Job {
        var job = OfflineEpisodesController.Job(id: UUID(), titleKey: key ?? titleKey)
        job.selected = selected; job.done = done; job.isRunning = running; job.skipped = skipped; job.failure = failure
        return job
    }

    @Test func eachStateGivesItsStatusLine() {
        let rules = OfflinePrefetchPopoverRules.self
        #expect(rules.data(base(), job: nil, titleKey: titleKey, busyElsewhere: false).status == .none)
        #expect(rules.data(base(stored: 3), job: nil, titleKey: titleKey, busyElsewhere: false).status == .stored(3))
        #expect(rules.data(base(), job: job(done: 0), titleKey: titleKey, busyElsewhere: false).status == .running(current: 1, total: 2))
        #expect(rules.data(base(), job: job(done: 1), titleKey: titleKey, busyElsewhere: false).status == .running(current: 2, total: 2))
        #expect(rules.data(base(), job: job(done: 2), titleKey: titleKey, busyElsewhere: false).status == .running(current: 2, total: 2), "never past the last")
        let partial = rules.data(base(), job: job(done: 2, running: false, skipped: [.quota]), titleKey: titleKey, busyElsewhere: false).status
        #expect(partial == .partial(count: 1, reason: OfflineEpisodeError.quota.errorDescription ?? ""))
        let failed = rules.data(base(), job: job(selected: 0, running: false, failure: .transferFailed), titleKey: titleKey, busyElsewhere: false).status
        #expect(failed == .partial(count: 1, reason: OfflineEpisodeError.transferFailed.errorDescription ?? ""))
        #expect(rules.data(base(stored: 1), job: job(done: 2, running: false), titleKey: titleKey, busyElsewhere: false).status == .stored(1), "a clean run leaves the stored count")
    }

    @Test func anotherSeriesRunningOrTheBusyAnswerGivesTheBusyLine() {
        let rules = OfflinePrefetchPopoverRules.self
        #expect(rules.data(base(), job: job(key: "another"), titleKey: titleKey, busyElsewhere: false).status == .busy)
        #expect(rules.data(base(), job: nil, titleKey: titleKey, busyElsewhere: true).status == .busy)
        #expect(rules.data(base(), job: job(running: false, key: "another"), titleKey: titleKey, busyElsewhere: false).status == .none, "a run of another series that ended says nothing here")
    }

    @Test func theNotAllowedAndUnsupportedPagesComeFromThePhase() {
        var notAllowed = base(); notAllowed.phase = .notAllowed
        #expect(OfflinePrefetchPopoverRules.data(notAllowed, job: nil, titleKey: titleKey, busyElsewhere: false).phase == .notAllowed)
        var unsupported = base(); unsupported.phase = .unsupported("reason")
        #expect(OfflinePrefetchPopoverRules.data(unsupported, job: nil, titleKey: titleKey, busyElsewhere: false).phase == .unsupported("reason"))
        #expect(OfflinePrefetchPopoverFixture.notAllowed().phase == .notAllowed && OfflinePrefetchPopoverFixture.unsupported().status == .none)
    }

    @Test func theTextsOfTheStatusesAndTheCountLabel() {
        #expect(OfflinePrefetchPopoverRules.text(.none) == nil)
        #expect(OfflinePrefetchPopoverRules.text(.stored(3)) == FL("已存到本机 \(3) 集"))
        #expect(OfflinePrefetchPopoverRules.text(.running(current: 1, total: 2)) == FL("正在存到本机：第 \(1) / \(2) 集"))
        #expect(OfflinePrefetchPopoverRules.text(.partial(count: 1, reason: "r")) == FL("有 \(1) 集没有存成：\(verbatim: "r")"))
        #expect(OfflinePrefetchPopoverRules.text(.busy) == FL("另一部剧正在预取，完成后再开始这部。"))
        #expect(OfflinePrefetchPopoverRules.countLabel(0) == FL("不预取后面的集"))
        #expect(OfflinePrefetchPopoverRules.countLabel(-1) == FL("不预取后面的集"))
        #expect(OfflinePrefetchPopoverRules.countLabel(5) == FL("预取后面 \(5) 集"))
        FlayerL10n.$override.withValue(.en) {
            #expect(OfflinePrefetchPopoverRules.countLabel(5) == "Prefetch upcoming episodes: 5")
            #expect(OfflinePrefetchPopoverRules.text(.running(current: 1, total: 2)) == "Saving to this Mac: episode 1 of 2")
        }
    }

    @Test(arguments: [FlayerL10n.Language.zhHans, .de, .ru])
    func partialAndUnsupportedUseSeparateSentencesWithTheRightStop(_ language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            let stop = language == .zhHans ? "。" : "."
            let quota = OfflineEpisodeError.quota.errorDescription ?? ""
            let unsupported = OfflineEpisodeError.unsupported.errorDescription ?? ""
            let partial = OfflinePrefetchPopoverRules.partialLines(count: 2, reason: quota)
            let unavailable = OfflinePrefetchPopoverRules.unsupportedLines(reason: unsupported)
            #expect(!quota.isEmpty && !unsupported.isEmpty)
            #expect(partial.heading == FL("有 \(2) 集没有存成。"))
            #expect(unavailable.heading == FL("这部剧暂时不能离线预取。"))
            #expect(partial.heading.hasSuffix(stop) && unavailable.heading.hasSuffix(stop))
            #expect(!partial.heading.contains(quota))
            #expect(!unavailable.heading.contains(unsupported))
            // The Chinese source descriptions have no punctuation; these two translations already do.
            #expect(partial.reason == (language == .zhHans ? quota + stop : quota))
            #expect(unavailable.reason == (language == .zhHans ? unsupported + stop : unsupported))
            #expect(OfflinePrefetchPopoverRules.partialLines(count: 2, reason: "reason").reason == "reason" + stop)
            #expect(OfflinePrefetchPopoverRules.partialLines(count: 2, reason: "reason" + stop).reason == "reason" + stop)
            #expect(OfflinePrefetchPopoverRules.unsupportedLines(reason: "  \n").reason == nil)
        }
    }

    @Test func aPolicyKeepsCaptionsOnlyWithEpisodesToFetch() {
        #expect(OfflinePrefetchPopoverRules.policy(count: 0, includesCaptions: true) == OfflineEpisodePolicy(nextCount: 0, includeSelectedCaptions: false))
        #expect(OfflinePrefetchPopoverRules.policy(count: 3, includesCaptions: true) == OfflineEpisodePolicy(nextCount: 3, includeSelectedCaptions: true))
        #expect(OfflinePrefetchPopoverRules.policy(count: 99, includesCaptions: false).nextCount == 12)
        #expect(OfflinePrefetchPopoverRules.policy(count: -4, includesCaptions: false).nextCount == 0)
    }

    // MARK: The model: the debounce and the retain call

    @MainActor private final class Calls {
        var policies: [OfflineEpisodePolicy] = []
        var retains = 0
        /// Whether a run of the series is going or failed (what the controller tells the model).
        var restart = false
        var stops = 0
        var fail: OfflineEpisodeError?
    }

    private func model(_ calls: Calls, loaded: OfflinePrefetchPopoverRules.Loaded = .ready(policy: OfflineEpisodePolicy(), stored: 0)) -> OfflinePrefetchPopoverModel {
        OfflinePrefetchPopoverModel(serverName: "Home WebDAV", backend: OfflinePrefetchBackend(
            load: { loaded },
            setPolicy: { policy in
                if let error = calls.fail { throw error }
                calls.policies.append(policy)
            },
            retain: { calls.retains += 1 },
            needsRestart: { calls.restart },
            stop: { calls.stops += 1 },
            sleep: { _ in }))
    }

    @Test func loadingTheModelShowsThePolicyOrTheReason() async {
        let calls = Calls()
        let ready = model(calls, loaded: .ready(policy: OfflineEpisodePolicy(nextCount: 2, includeSelectedCaptions: true), stored: 3))
        #expect(ready.base.phase == .loading)
        await ready.start()
        #expect(ready.base.phase == .ready && ready.base.count == 2 && ready.base.includesCaptions && ready.base.storedCount == 3 && !ready.base.skeletonVisible)
        let denied = model(calls, loaded: .notAllowed)
        await denied.start()
        #expect(denied.base.phase == .notAllowed)
        let unsupported = model(calls, loaded: .unsupported("why"))
        await unsupported.start()
        #expect(unsupported.base.phase == .unsupported("why"))
    }

    @Test func manyStepsWriteOnlyTheLastCountAndRetainOnceFromZero() async {
        let calls = Calls()
        let popover = model(calls)
        await popover.start()
        popover.setCount(1); popover.setCount(2); popover.setCount(3)
        #expect(popover.base.count == 3, "the new count shows at once")
        await popover.settled()
        #expect(calls.policies == [OfflineEpisodePolicy(nextCount: 3, includeSelectedCaptions: false)], "the debounce commits only the last value")
        #expect(calls.retains == 1)
    }

    @Test func aLaterChangeRetainsOnlyWhenARunWentOnOrFailedAndZeroNever() async {
        let calls = Calls()
        let popover = model(calls)
        await popover.start()
        popover.setCount(2); await popover.settled()
        popover.setCount(4); await popover.settled()
        #expect(calls.policies.map(\.nextCount) == [2, 4] && calls.retains == 1, "from none to some retains once; an idle series is not fetched again (3.4)")
        calls.restart = true
        popover.setCount(5); await popover.settled()
        #expect(calls.policies.map(\.nextCount) == [2, 4, 5] && calls.retains == 2, "a going run was ended by the policy, or the last run failed (3.3): try again")
        popover.setCount(0); await popover.settled()
        #expect(calls.policies.map(\.nextCount) == [2, 4, 5, 0] && calls.retains == 2, "zero never retains")
        popover.setCount(0); await popover.settled()
        #expect(calls.policies.count == 4, "the same count writes nothing")
        calls.restart = false
        popover.setCount(1); await popover.settled()
        #expect(calls.retains == 3, "the step from zero retains again")
    }

    @Test func theCaptionSwitchIsWrittenWithTheCount() async {
        let calls = Calls()
        let popover = model(calls, loaded: .ready(policy: OfflineEpisodePolicy(nextCount: 2), stored: 0))
        await popover.start()
        popover.setIncludesCaptions(true); await popover.settled()
        #expect(calls.policies == [OfflineEpisodePolicy(nextCount: 2, includeSelectedCaptions: true)] && calls.retains == 0, "an idle series is not fetched for a caption switch")
    }

    @Test func aFailedWriteGivesTheOldCountBackAndSaysWhy() async {
        let calls = Calls()
        calls.fail = .storeUnavailable
        let popover = model(calls, loaded: .ready(policy: OfflineEpisodePolicy(nextCount: 1), stored: 0))
        await popover.start()
        popover.setCount(5); await popover.settled()
        #expect(popover.base.count == 1 && popover.base.writeError == OfflineEpisodeError.storeUnavailable.errorDescription)
        #expect(calls.retains == 0)
        popover.setCount(2)
        #expect(popover.base.writeError == nil, "the next step clears the message")
    }

    @Test func stopGoesToTheBackend() {
        let calls = Calls()
        model(calls).stop()
        #expect(calls.stops == 1)
    }
}
