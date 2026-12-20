import Foundation
import Testing

@testable import Flayer

@MainActor private final class FollowBox {
    var enabled = true
    var calls = 0
    var joined = false
    var scheduledDelays: [TimeInterval] = []
    var quality: [Bool] = []
    var listing = VodFollowListing()
    var issue: VodFollowError?
    let clock = FakeArtworkClock()
    func lookup(_ r: VodFollowRecord, _ q: Bool, _ permitted: @MainActor () -> Bool) throws -> VodFollowListing {
        guard permitted() else { throw VodFollowError.stale }
        calls += 1
        quality.append(q)
        if let issue { throw issue }
        return listing
    }
    func center(_ url: URL? = nil) -> VodDiscoveryCenter {
        let clock = self.clock
        return VodDiscoveryCenter(
            file: url, master: { self.enabled }, lookup: { r, q, a in try self.lookup(r, q, a) },
            charts: { _, _ in [] }, now: { clock.now() }, scheduling: false)
    }
}
@MainActor private final class FollowPause {
    var started = false
    private var signal: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?
    func block() async {
        started = true
        signal?.resume()
        signal = nil
        await withCheckedContinuation { waiter = $0 }
    }
    func wait() async { if !started { await withCheckedContinuation { signal = $0 } } }
    func release() {
        waiter?.resume()
        waiter = nil
    }
}

@MainActor @Suite("VOD subscription, scheduler, preferences and privacy")
struct VodDiscoveryTests {
    private func selection(_ id: UUID = UUID(), _ name: String = "main") -> VodLineSelection {
        .init(sourceID: id, vodID: "show", lineName: name, lineIndex: 0)
    }
    private func line(_ s: VodLineSelection, _ numbers: Set<Int>, _ height: Int? = nil, aligned: Set<Int>? = nil) -> VodFollowCandidate
    {
        .init(selection: s, episodes: numbers, aligned: aligned ?? numbers, height: height)
    }
    private func title(
        _ name: String = "Synthetic", _ year: Int? = 2026, _ choices: [VodLineSelection] = [],
        _ episodes: [(Int, String)] = [(1, "E1"), (2, "E2"), (3, "E3")]
    ) -> VodTitle {
        .init(
            id: "synthetic", titleKey: "mockcard", title: name, year: year,
            offers: choices.map { sel in
                let source = VodSource(id: sel.sourceID, name: "Fixture", baseURL: URL(string: "https://fixture.invalid")!)
                return .init(
                    source: source, vodID: sel.vodID, title: name, year: year,
                    lines: [
                        .init(
                            index: sel.lineIndex, name: sel.lineName,
                            episodes: episodes.map {
                                .init(number: $0.0, label: $0.1, streamURL: URL(string: "https://fixture.invalid/never.m3u8")!)
                            })
                    ], detailLoaded: true)
            })
    }
    @Test func defaultIsClosedBeforeAnyIOAndPortableTitleOnlyInput() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("follow-default")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("follow.sqlite")
        let box = FollowBox()
        let c = box.center(file)
        for f in [VodFollowFeature.subscriptions, .preferences, .upgrades, .upcoming, .calendar, .popular] { #expect(!c.isOn(f)) }
        #expect(throws: VodFollowError.disabled) { try c.subscribe(title: "Synthetic") }
        await c.checkDue()
        #expect(box.calls == 0)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        box.enabled = false
        #expect(throws: VodFollowError.disabled) { try c.setEnabled(.subscriptions, true) }
        box.enabled = true
        try c.setEnabled(.subscriptions, true)
        #expect(throws: VodFollowError.invalidInput) { try c.subscribe(title: "https://fixture.invalid/title") }
        #expect(throws: VodFollowError.disabled) { try c.subscribeUpcoming(title: "Future") }
        #expect(throws: VodFollowError.disabled) { try c.subscribe(title: "Synthetic", preferences: .init(preferredLine: "line A")) }
        #expect(throws: VodFollowError.disabled) { try c.subscribe(title: "Synthetic", preferences: .init(allowUpgrade: true)) }
        let r = try c.subscribe(title: "Synthetic", year: 2026)
        #expect(try c.subscribe(title: "Synthetic", year: 2026).id == r.id)
        #expect(try c.list().count == 1)
        #expect(throws: VodFollowError.invalidInput) { try c.setCheckInterval(hours: 0) }
    }

    @Test func upcomingPremiereSparseBackfillAndDurableIdempotentEvents() async throws {
        let box = FollowBox()
        let c = box.center()
        let s = selection()
        try c.setEnabled(.subscriptions, true)
        try c.setEnabled(.upcoming, true)
        let r = try c.subscribeUpcoming(title: "Synthetic", year: 2026)
        await c.checkDue()
        #expect(try c.list()[0].waitingForPremiere && c.pendingEvents().isEmpty)
        try c.setEnabled(.upcoming, false)
        box.clock.advance(days: 2)
        await c.checkDue()
        #expect(box.calls == 1)
        try c.setEnabled(.upcoming, true)
        box.listing = .init(lines: [line(s, [1, 3])], year: 2026, card: "key")
        await c.checkDue()
        let found = try #require(c.list().first)
        #expect(found.availableUnwatched == [1, 3] && found.missingNumbers == [2])
        #expect(try c.pendingEvents().map(\.kind) == [.firstAvailable])
        #expect(try c.pendingEvents()[0].episodes == [1, 3])
        try c.markWatched(3, for: r.id)
        try c.markWatched(1, for: r.id)
        #expect(try c.list()[0].nextEpisode == 2 && c.list()[0].watchedLater == [3])
        box.listing = .init(lines: [line(s, [1, 2, 3, 4])])
        _ = try await c.checkNow(r.id)
        _ = try await c.checkNow(r.id)
        let events = try c.pendingEvents()
        #expect(events.map(\.kind) == [.firstAvailable, .gapsFilled, .episodesAdded])
        #expect(events[1].episodes == [2] && events[2].episodes == [4])
        try c.acknowledgeEvents(Set(events.map(\.id)))
        try c.markWatched(2, for: r.id)
        #expect(try c.list()[0].watchedThrough == 3)
        #expect(try c.pendingEvents().isEmpty)
        box.listing = .init(lines: [])
        _ = try await c.checkNow(r.id)
        #expect(try c.list()[0].availableUnwatched.isEmpty && c.list()[0].knownEpisodes == [1, 2, 3, 4])
    }

    @Test func coalescesCancelsIgnoredCancellationAndNeverNotifiesAfterReenable() async throws {
        let box = FollowBox()
        let pause = FollowPause()
        let s = selection()
        let c = VodDiscoveryCenter(
            file: nil, master: { box.enabled },
            lookup: { _, _, _ in
                box.calls += 1
                await pause.block()
                return .init(lines: [self.line(s, [1])])
            }, charts: { _, _ in [] }, scheduling: false)
        try c.setEnabled(.subscriptions, true)
        let r = try c.subscribe(title: "Synthetic", year: 2026)
        let one = Task { try await c.checkNow(r.id) }
        await pause.wait()
        let two = Task {
            box.joined = true
            return try await c.checkNow(r.id)
        }
        while !box.joined { await Task.yield() }
        try c.setSubscriptionEnabled(r.id, false)
        try c.setSubscriptionEnabled(r.id, true)
        pause.release()
        await #expect(throws: VodFollowError.stale) { try await one.value }
        await #expect(throws: VodFollowError.stale) { try await two.value }
        #expect(box.calls == 1)
        #expect(try c.pendingEvents().isEmpty && c.list()[0].knownEpisodes.isEmpty)
        try c.unsubscribe(r.id)
        #expect(try c.list().isEmpty)
    }

    @Test func errorsBackoffAndOnlyDueSeriesRuns() async throws {
        let box = FollowBox()
        let c = box.center()
        try c.setEnabled(.subscriptions, true)
        try c.setCheckInterval(hours: 2)
        let r = try c.subscribe(title: "Synthetic")
        box.issue = .noSources
        await c.checkDue()
        #expect(box.calls == 1)
        #expect(try c.list()[0].nextCheck == box.clock.now().addingTimeInterval(300))
        box.clock.advance(seconds: 299)
        await c.checkDue()
        #expect(box.calls == 1)
        box.clock.advance(seconds: 1)
        await c.checkDue()
        #expect(box.calls == 2)
        #expect(try c.list()[0].failures == 2)
        box.issue = nil
        box.clock.advance(seconds: 600)
        await c.checkDue()
        #expect(box.calls == 3)
        let out = try #require(c.list().first)
        #expect(out.id == r.id && out.failures == 0 && out.nextCheck == box.clock.now().addingTimeInterval(7200))
    }

    @Test func optInUpgradeOnlyMatchesNextEpisodeWithConfirmedQualityAndPreferences() async throws {
        let box = FollowBox()
        let c = box.center()
        let old = selection()
        let hd = selection()
        let other = selection()
        try c.setEnabled(.subscriptions, true)
        try c.setEnabled(.upgrades, true)
        let r = try c.subscribe(title: "Synthetic", year: 2026, watchedThrough: 1, preferences: .init(allowUpgrade: true))
        let t = title("Synthetic", 2026, [old, hd, other])
        c.playback(title: t, episode: 1, selection: old, height: 720, finished: false)
        box.listing = .init(lines: [line(old, [1, 2], 720), line(hd, [1, 2, 3], 1080), line(other, [1, 3], 2160)])
        _ = try await c.checkNow(r.id)
        _ = try await c.checkNow(r.id)
        #expect(try c.list()[0].lastUpgrade?.height == 1080 && c.list()[0].lastUpgrade?.episode == 2)
        #expect(try c.pendingEvents().filter { $0.kind == .qualityUpgrade }.count == 1)
        #expect(c.preferredLine(for: t, episode: 2, probes: [:]) == hd)
        #expect(c.preferredLine(for: t, episode: 1, probes: [:]) == nil && c.preferredLine(for: t, episode: 3, probes: [:]) == nil)
        #expect(c.preferredLine(for: title("Synthetic", 2019, [hd]), episode: 2, probes: [:]) == nil)
        #expect(c.preferredLine(for: title("Synthetic", 2026, [old]), episode: 2, probes: [:]) == nil)
        #expect(c.preferredLine(for: title("Synthetic", 2026, [hd], [(1, "E2"), (2, "E3")]), episode: 2, probes: [:]) == nil)
        let degraded = VodLineProbeResult(selection: hd, playable: true, episodeCount: 3, resolutionHeight: 480)
        #expect(c.preferredLine(for: t, episode: 2, probes: [hd: degraded]) == nil)
        try c.setEnabled(.preferences, true)
        try c.setPreferences(.init(preferredSourceID: hd.sourceID, minimumHeight: 1080, allowUpgrade: true), for: r.id)
        _ = try await c.checkNow(r.id)
        #expect(c.preferredLine(for: t, episode: 2, probes: [:]) == hd)
        c.playback(title: t, episode: 2, selection: hd, height: 1080, finished: true)
        #expect(try c.list()[0].nextEpisode == 3 && c.list()[0].lastUpgrade == nil)
        #expect(try c.pendingEvents().filter { $0.kind == .qualityUpgrade }.isEmpty)
        try c.setEnabled(.preferences, false)
        try c.setEnabled(.upgrades, false)
        _ = try await c.checkNow(r.id)
        #expect(box.quality.last == false && c.preferredLine(for: t, episode: 3, probes: [:]) == nil)
    }

    @Test func sameDisplayNameCannotBorrowAnotherRoutesQualityAndFirstEpisodeProbeCannotProveNextEpisode() async throws {
        let box = FollowBox()
        let c = box.center()
        let old = selection()
        let hd = selection()
        let target = title()
        var other = hd
        other.vodID = "different"
        var twin = hd
        twin.lineIndex = 9
        try c.setEnabled(.subscriptions, true)
        try c.setEnabled(.upgrades, true)
        let r = try c.subscribe(title: "Synthetic", year: 2026, watchedThrough: 1, preferences: .init(allowUpgrade: true))
        c.playback(title: target, episode: 1, selection: old, height: 480, finished: false)
        box.listing = .init(lines: [line(hd, [1, 2], 1080)])
        _ = try await c.checkNow(r.id)
        for s in [other, twin] {
            let falseProof = VodLineProbeResult(selection: s, playable: true, episodeCount: 2, resolutionHeight: 2160)
            #expect(c.preferredLine(for: title("Synthetic", 2026, [s]), episode: 2, probes: [s: falseProof]) == nil)
        }
        try c.setEnabled(.preferences, true)
        try c.setPreferences(.init(preferredSourceID: other.sourceID, minimumHeight: 1080), for: r.id)
        box.listing = .init(lines: [line(other, [1, 2], nil)])
        _ = try await c.checkNow(r.id)
        let first = VodLineProbeResult(selection: other, playable: true, episodeCount: 2, resolutionHeight: 2160)
        #expect(c.preferredLine(for: title("Synthetic", 2026, [other]), episode: 2, probes: [other: first]) == nil)
        box.listing = .init(lines: [line(other, [1, 2], 1080)])
        _ = try await c.checkNow(r.id)
        #expect(c.preferredLine(for: title("Synthetic", 2026, [other]), episode: 2, probes: [:]) == other)
        box.clock.advance(days: 1)
        #expect(c.preferredLine(for: title("Synthetic", 2026, [other]), episode: 2, probes: [:]) == nil)
    }
    @Test func unlabeledPlaylistKeepsManualDisplayButNoSyntheticPositionsBecomeEpisodeEvidence() throws {
        #expect(
            VodFollowCatalog.isLegacyDisplayOrdinal("Episode 2", number: 2)
                && VodFollowCatalog.isLegacyDisplayOrdinal("第2話", number: 2))
        #expect(
            VodFollowCatalog.isLegacyDisplayOrdinal("第 2 集", number: 2) && !VodFollowCatalog.isLegacyDisplayOrdinal("E02", number: 2))
        let urls = "https://fixture.invalid/one.m3u8#https://fixture.invalid/two.m3u8"
        let lines = VodPlaylistParser.parse(playFrom: "native", playURL: urls)
        let entries = try #require(lines.first).episodes
        #expect(entries.map(\.number) == [1, 2])
        #expect(entries.allSatisfy { !$0.label.isEmpty && !$0.hasSourceLabel })
        #expect(entries.allSatisfy { VodFollowCatalog.logical($0, season: nil) == nil })
        let saved = VodPlaylistParser.serialize(lines)
        #expect(saved.playURL == urls && VodPlaylistParser.parse(playFrom: saved.playFrom, playURL: saved.playURL) == lines)
    }
    @Test func openingAnUnfinishedEpisodeNeverRecommendsReplacingItInPlace() async throws {
        let box = FollowBox()
        let c = box.center()
        let old = selection()
        let hd = selection()
        try c.setEnabled(.subscriptions, true)
        try c.setEnabled(.upgrades, true)
        let r = try c.subscribe(title: "Synthetic", year: 2026, preferences: .init(allowUpgrade: true))
        let t = title("Synthetic", 2026, [old, hd])
        c.playback(title: t, episode: 1, selection: old, height: 720, finished: false)
        box.listing = .init(lines: [line(old, [1, 2], 720), line(hd, [1, 2], 1080)])
        _ = try await c.checkNow(r.id)
        #expect(box.quality.last == true && c.preferredLine(for: t, episode: 1, probes: [:]) == nil)
        #expect(try c.list()[0].lastUpgrade?.episode == 2)
        c.playback(title: t, episode: 1, selection: old, height: 720, finished: true)
        _ = try await c.checkNow(r.id)
        #expect(c.preferredLine(for: t, episode: 2, probes: [:]) == hd)
        c.playback(title: t, episode: 2, selection: hd, height: 1080, finished: false)
        #expect(c.preferredLine(for: t, episode: 2, probes: [:]) == nil)
        #expect(try c.list()[0].lastUpgrade == nil)
    }
    @Test func automaticTimerUsesInjectedClockAndStopsWhenMasterIsTurnedOff() async throws {
        actor Tick {
            var waits = [CheckedContinuation<Void, Never>]()
            var pending: [CheckedContinuation<Void, Never>] = []
            func sleep() async throws {
                guard !Task.isCancelled else { throw CancellationError() }
                await withCheckedContinuation {
                    waits.append($0)
                    pending.forEach { $0.resume() }
                    pending.removeAll()
                }
                try Task.checkCancellation()
            }
            func ready() async { if waits.isEmpty { await withCheckedContinuation { pending.append($0) } } }
            func fire() {
                for w in waits { w.resume() }
                waits.removeAll()
            }
        }
        let x = Tick()
        let box = FollowBox()
        let clock = box.clock
        let c = VodDiscoveryCenter(
            file: nil, master: { box.enabled }, lookup: { r, q, a in try box.lookup(r, q, a) }, charts: { _, _ in [] },
            now: { clock.now() }, sleep: { _ in try await x.sleep() }, scheduling: true)
        try c.setEnabled(.subscriptions, true)
        _ = try c.subscribe(title: "Synthetic", year: 2026)
        await x.ready()
        clock.advance(seconds: 1)
        await x.fire()
        await x.ready()
        #expect(box.calls == 1)
        box.enabled = false
        c.configurationChanged()
        clock.advance(days: 1)
        await x.fire()
        await c.checkDue()
        #expect(box.calls == 1)
    }

    @Test func readPolicyChangesCancelAndDefaultFlagsAreNotASecondGate() async throws {
        let box = FollowBox()
        let c = box.center()
        let s = selection()
        var flags: Set<VodFollowFeature> = []
        c.installPolicy(read: { flags.contains($0) }, write: { f, on in if on { flags.insert(f) } else { flags.remove(f) } })
        try c.setEnabled(.subscriptions, true)
        #expect(flags == [.subscriptions] && c.isOn(.subscriptions))
        let row = try c.subscribe(title: "Synthetic", year: 2026)
        box.listing = .init(lines: [line(s, [1])])
        _ = try await c.checkNow(row.id)
        flags.remove(.subscriptions)
        c.configurationChanged()
        #expect(throws: VodFollowError.disabled) { try c.pendingEvents() }
        flags.insert(.subscriptions)
        c.configurationChanged()
        #expect(try c.pendingEvents().isEmpty)
        box.enabled = false
        c.configurationChanged()
        #expect(!c.isOn(.subscriptions))
    }

    @Test func failedManualCheckReplacesAnHourLongSleepWithTheSavedRetry() async throws {
        @MainActor func reached(_ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !condition() && ContinuousClock.now < deadline { await Task.yield() }
            return condition()
        }
        let folder = try ArtworkTestSupport.scratchFolder("follow-retry")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("follow.sqlite")
        let box = FollowBox(), sleep = FollowPause()
        let clock = box.clock
        let writer = box.center(file)
        try writer.setEnabled(.subscriptions, true)
        try writer.setCheckInterval(hours: 1)
        let row = try writer.subscribe(title: "晴空物语", year: 2026)
        box.listing = .init(lines: [line(selection(), [1])])
        _ = try await writer.checkNow(row.id)
        let reader = VodDiscoveryCenter(
            file: file, master: { box.enabled }, lookup: { r, q, a in try box.lookup(r, q, a) },
            charts: { _, _ in [] }, now: { clock.now() }, sleep: { delay in
                await MainActor.run { box.scheduledDelays.append(delay) }
                if delay == 3600 { await sleep.block() }
                throw CancellationError()
            })
        defer { sleep.release() }
        let sleeping = await reached({ sleep.started })
        try #require(sleeping && box.scheduledDelays == [3600])
        box.issue = .unavailable
        await #expect(throws: VodFollowError.unavailable) { try await reader.checkNow(row.id) }
        #expect(try reader.list().first?.nextCheck == clock.now().addingTimeInterval(300))
        _ = await reached({ box.scheduledDelays.count > 1 })
        #expect(box.scheduledDelays == [3600, 300])
    }

    @Test func followCheckConflictReloadsProgressAndRearmsAutomaticChecks() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("follow-conflict")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("follow.sqlite")
        let box = FollowBox()
        let clock = box.clock
        let writer = box.center(file)
        try writer.setEnabled(.subscriptions, true)
        let row = try writer.subscribe(title: "时轨之门", year: 2026)
        box.listing = .init(lines: [line(selection(), [1, 2])])
        let reader = VodDiscoveryCenter(
            file: file, master: { box.enabled }, lookup: { r, q, a in try box.lookup(r, q, a) },
            charts: { _, _ in [] }, now: { clock.now() }, sleep: { delay in
                await MainActor.run { box.scheduledDelays.append(delay) }
                throw CancellationError() // Record each arming without advancing the clock.
            })
        @MainActor func waitForArming(_ count: Int) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while box.scheduledDelays.count < count && ContinuousClock.now < deadline { await Task.yield() }
            try #require(box.scheduledDelays.count == count)
        }
        try await waitForArming(1)
        try writer.markWatched(1, for: row.id)
        await #expect(throws: VodFollowError.conflict) { try await reader.checkNow(row.id) }
        try await waitForArming(2)
        #expect(box.scheduledDelays == [1, 300])
        #expect(reader.checkingIDs.isEmpty && reader.lastCheckErrors.isEmpty)
        #expect(try reader.pendingEvents().isEmpty)
        #expect(try reader.list().first?.watchedThrough == 1)

        clock.advance(seconds: 300)
        await reader.checkDue()
        #expect(box.calls == 2)
        let latest = box.center(file)
        #expect(try latest.pendingEvents().map(\.episodes) == [[2]])
        #expect(try latest.list().first?.failures == 0)
    }

    @Test func independentLocalSnapshotRejectsLostUpdateAndMalformedPayloadWithoutOverwriting() throws {
        let folder = try ArtworkTestSupport.scratchFolder("follow-disk")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("follow.sqlite")
        let box = FollowBox()
        let a = box.center(file)
        try a.setEnabled(.subscriptions, true)
        let b = box.center(file)
        let r = try a.subscribe(title: "Synthetic", year: 2026)
        try a.markWatched(2, for: r.id)
        #expect(throws: VodFollowError.conflict) { try b.subscribe(title: "Other", year: 2025) }
        #expect(try b.list()[0].watchedLater == [2])
        try b.subscribe(title: "Other", year: 2025)
        let c = box.center(file)
        #expect(try c.list().count == 2)
        let db = try SQLiteDatabase(path: file.path)
        let payload = try #require(db.query("SELECT payload FROM vod_follow_snapshot").first?["payload"]?.dataValue)
        #expect(!String(decoding: payload, as: UTF8.self).contains("://"))
        try db.execute("UPDATE vod_follow_snapshot SET payload=X'7B' WHERE id=1")
        let broken = box.center(file)
        #expect(throws: VodFollowError.storage) { try broken.list() }
        #expect(throws: VodFollowError.storage) { try broken.setEnabled(.subscriptions, true) }
        #expect(try db.query("SELECT length(payload) AS size FROM vod_follow_snapshot").first?["size"]?.intValue == 1)
        db.close()
    }
}
