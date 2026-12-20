import Foundation
import os
import Testing
@testable import Flayer

@Suite("VOD handoff: durable routing, privacy, retry, stall eligibility")
@MainActor struct VodBackendHandoffTests {
    private nonisolated func firstWithinTimeout<T: Sendable>(_ stream: AsyncStream<T>) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { for await value in stream { return value }; return nil }
            group.addTask { try? await Task.sleep(for: .seconds(5)); return nil }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result
        }
    }

    private func title(_ a: VodSource, _ b: VodSource, base: URL) -> VodTitle {
        func offer(_ source: VodSource, _ id: String, _ count: Int) -> VodOffer {
            VodOffer(source: source, vodID: id, title: "晴空物语", year: 2024, lines: [
                VodPlayLine(index: 0, name: "line", episodes: (1...count).map {
                    VodEpisode(number: $0, label: "E\($0)", streamURL: base.appendingPathComponent("\(id)/\($0).mp4"))
                })
            ], detailLoaded: true)
        }
        return VodTitle(id: "m:fixture", titleKey: VodIdentity.titleKey(title: "晴空物语", year: 2024),
                        title: "晴空物语", year: 2024, offers: [offer(a, "1", 2), offer(b, "2", 1)])
    }

    @Test func shortAlternateNeverOverwritesOtherEpisodeAndFreshProviderReopensEachWithItsProgress() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-episode-proof")
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = try LoopbackHTTPServer { req in
            let id = req.query["ids"] == "2" ? "2" : "1"
            let host = req.header("host") ?? "127.0.0.1"
            let playlist = (1...(id == "1" ? 2 : 1)).map { "E\($0)$http://\(host)/\(id)/\($0).mp4" }.joined(separator: "#")
            return .json(["code":1,"page":1,"pagecount":1,"limit":20,"total":1,
                          "list":[["vod_id":id,"vod_name":"晴空物语","vod_play_from":"line","vod_play_url":playlist]]])
        }
        let base = try await server.start()
        defer { server.stop() }
        let a = VodSource(name: "示例源 A", baseURL: base.appendingPathComponent("a"))
        let b = VodSource(name: "示例源 B", baseURL: base.appendingPathComponent("b"))
        let t = title(a, b, base: base), selections = VodDetailRules.allSelections(t)
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        prefs.value.vodEnabled = true; prefs.value.persistHistory = true; prefs.value.vodSources = [a,b]
        let db = folder.appendingPathComponent("lib.sqlite")
        let registry = RemoteDriveRegistry()
        let lib = MediaLibrary(databaseURL: db, drives: registry)
        defer { lib.close() }
        var playing: URL?
        var seen: [(URL,Double?)] = []
        let gate = AsyncStream<Void>.makeStream()
        let store = VodStore(preferences:{prefs}, library:lib, currentPlaybackURL:{playing}, currentPlaybackPosition:{31},
                             reopen:{ url,pos in seen.append((url,pos)); return Task { for await _ in gate.stream {} } })
        defer { store.itemStore.close() }
        store.register(in: registry)
        let one = try #require(store.playbackSource(for: t, episode: 1, line: selections[0]))
        let two = try #require(store.playbackSource(for: t, episode: 2, line: selections[0]))
        for (source, pos) in [(one,31.0),(two,42.0)] {
            let resume = try #require(MediaPersistence.resumeSource(source))
            lib.notePlaybackOpened(source: source, resumeSource: resume)
            lib.saveResumePosition(source: resume, seconds: pos, duration: 600)
        }
        playing = one.url
        let completed = AsyncStream<Bool>.makeStream()
        #expect(store.switchLine(selections[1], for: t) { ok in completed.continuation.yield(ok); completed.continuation.finish() })
        #expect(store.storedItem(for: one.url)?.sourceID == b.id)
        let pre = VodItemStore(databaseURL: db, readOnly: true)
        #expect(pre.record(forPath: one.url.absoluteString)?.sourceID == a.id, "Unconfirmed candidate is session-only")
        pre.close()
        gate.continuation.finish()
        #expect(await firstWithinTimeout(completed.stream) == true)
        #expect(seen.count == 1 && seen[0].0 == one.url && seen[0].1 == 31)
        let fresh = VodItemStore(databaseURL: db, readOnly: true)
        defer { fresh.close() }
        let provider = VodDriveProvider(itemStore: fresh, sources: { [a,b] }, client: VodCMSClient(timeout: 2))
        let reopenedRegistry = RemoteDriveRegistry()
        reopenedRegistry.setProviders([provider], for: .vod)
        let reopenedLibrary = MediaLibrary(databaseURL: db, drives: reopenedRegistry)
        defer { reopenedLibrary.close() }
        #expect(try await reopenedRegistry.resolve(one).url.path == "/2/1.mp4")
        #expect(try await reopenedRegistry.resolve(two).url.path == "/1/2.mp4")
        let oneRow = try #require(reopenedLibrary.item(for: one.url))
        let twoRow = try #require(reopenedLibrary.item(for: two.url))
        #expect(oneRow.id != twoRow.id)
        #expect(oneRow.resumePosition == 31)
        #expect(twoRow.resumePosition == 42)
        #expect(fresh.choice(for: t.titleKey) == selections[1])
        #expect(store.playbackSource(for: t, episode: 2)?.url == two.url, "A shorter manual preference cannot strand a watched episode")
        try store.itemStore.delete(paths: [one.url.absoluteString,two.url.absoluteString])
        #expect(fresh.choice(for: t.titleKey) == nil)
    }

    @Test func failedReopenRestoresOriginalWithoutPinningAutomaticChoiceOrChangingPrivateHistory() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-rollback")
        defer { try? FileManager.default.removeItem(at: folder) }
        let base = URL(string:"https://a.example.invalid")!
        let a = VodSource(name:"A",baseURL:base), b = VodSource(name:"B",baseURL:URL(string:"https://b.example.invalid")!)
        let t = title(a,b,base:base), picks = VodDetailRules.allSelections(t)
        let prefs = FlayerPreferencesStore(fileURL:folder.appendingPathComponent("prefs.json"))
        prefs.value.vodEnabled = true; prefs.value.vodSources = [a,b]; prefs.value.persistHistory = true
        let db = folder.appendingPathComponent("lib.sqlite"), lib = MediaLibrary(databaseURL:db)
        defer { lib.close() }
        var playing: URL?, opens = 0, observations = [(URL,Double?)]()
        let store = VodStore(preferences:{prefs}, library:lib, currentPlaybackURL:{playing}, currentPlaybackPosition:{0},
                             reopenOutcome:{ _ in opens > 1 }, reopen:{ url,pos in opens += 1; observations.append((url,pos)); return Task {} })
        defer { store.itemStore.close() }
        let original = try #require(store.playbackSource(for:t, episode:1, line:picks[0]))
        playing = original.url; prefs.value.persistHistory = false
        let result = AsyncStream<Bool>.makeStream()
        #expect(store.switchLine(picks[1],for:t,automaticFallback:true) { ok in result.continuation.yield(ok); result.continuation.finish() })
        #expect(await firstWithinTimeout(result.stream) == false)
        #expect(opens == 2 && observations.allSatisfy { $0.0 == original.url && $0.1 == 0 })
        #expect(store.itemStore.sessionCount == 0 && store.itemStore.record(forPath: original.url.absoluteString)?.sourceID == a.id)
        #expect(store.itemStore.choice(for: t.titleKey) == nil && store.isAutomaticSelection(forTitleKey:t.titleKey))
        #expect(store.itemStore.persistedRecords().map(\.sourceID) == [a.id])
    }

    @Test func retryTargetsOnlyTheFailedSourceOnItsActualPageAndAdvancesOnlyOnSuccess() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-retry-page")
        defer { try? FileManager.default.removeItem(at: folder) }
        let events = OSAllocatedUnfairLock(initialState: [(String,String)]())
        let fail = OSAllocatedUnfairLock(initialState: true)
        let server = try LoopbackHTTPServer { req in
            let page = req.query["pg"] ?? "1"
            let id = req.path.hasPrefix("/b/") ? "b" : "a"
            events.withLock { $0.append((id,page)) }
            if (id == "b" || page == "2") && fail.withLock({$0}) { return .text("busy", status: 503) }
            return .json(["code":1,"page":Int(page)!,"pagecount":2,"limit":20,"total":2,
                          "list":[["vod_id":id+page,"vod_name":"时轨之门"+page,"vod_year":2024]]])
        }
        let base = try await server.start()
        defer { server.stop() }
        let prefs = FlayerPreferencesStore(fileURL:folder.appendingPathComponent("prefs.json"))
        prefs.value.vodEnabled = true
        let a = VodSource(name:"A",baseURL:base.appendingPathComponent("a")), b = VodSource(name:"B",baseURL:base.appendingPathComponent("b"))
        prefs.value.vodSources = [a,b]
        let lib = MediaLibrary(databaseURL:folder.appendingPathComponent("lib.sqlite")); defer { lib.close() }
        let store = VodStore(preferences:{prefs},library:lib,client:VodCMSClient(timeout:2)); defer { store.itemStore.close() }
        await store.search("时轨").value
        #expect(store.searchFailures.map(\.source.id) == [b.id] && store.queriedSourceCount == 2)
        fail.withLock { $0=false }
        let count = events.withLock { $0.count }
        let retryOne = store.retryFailedSources()
        #expect(store.searchingSourceCount == 1)
        await retryOne.value
        #expect(events.withLock { Array($0.dropFirst(count)).map { $0.0+":"+$0.1 } } == ["b:1"])
        fail.withLock { $0=true }
        await store.loadMore().value
        #expect(store.currentPage == 1 && store.searchFailures.count == 2)
        fail.withLock { $0=false }
        let last = events.withLock { $0.count }
        await store.retryFailedSources().value
        #expect(events.withLock { Array($0.dropFirst(last)).map { $0.1 } } == ["2","2"])
        #expect(store.currentPage == 2 && !store.hasMoreResults && store.searchFailures.isEmpty)
    }

    @Test func disabledStoreMakesZeroRequestsEvenWhenSettingsAndStaleCardsAlreadyExist() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-disabled")
        defer { try? FileManager.default.removeItem(at: folder) }
        let n = OSAllocatedUnfairLock(initialState:0)
        let server = try LoopbackHTTPServer { _ in n.withLock { $0 += 1 }; return .notFound }
        let base = try await server.start(); defer { server.stop() }
        let prefs = FlayerPreferencesStore(fileURL:folder.appendingPathComponent("prefs.json"))
        let a = VodSource(name:"A",baseURL:base), b = VodSource(name:"B",baseURL:base.appendingPathComponent("b"))
        prefs.value.vodSources = [a,b]
        let registry = RemoteDriveRegistry(), lib = MediaLibrary(databaseURL:folder.appendingPathComponent("lib.sqlite"))
        defer { lib.close() }
        let store = VodStore(preferences:{prefs},library:lib,client:VodCMSClient(timeout:1)); defer { store.itemStore.close() }
        store.register(in:registry)
        let t = title(a,b,base:base)
        await store.search("时轨").value; await store.retryFailedSources().value; await store.loadMore().value
        await store.openDetail(for:t).value; await store.probeLines(for:t).value
        #expect(await store.testSource(id:a.id).value == nil)
        await store.testAllSources().value
        #expect(n.withLock {$0} == 0 && registry.providers.isEmpty && !store.isTestingAnySource && store.selectedTitle == nil)
    }

    @Test func probingButtonUsesOnlyAnUnfailedRouteThatCarriesTheRequestedEpisode() {
        let base = URL(string:"https://a.example.invalid")!
        let a = VodSource(name:"A",baseURL:base), b = VodSource(name:"B",baseURL:URL(string:"https://b.example.invalid")!)
        let t = title(a,b,base:base), selections = VodDetailRules.allSelections(t)
        var data = VodDetailData(title:t); data.chosen = selections[0]; data.isProbing = true
        data.probes[selections[0]] = VodLineProbeResult(selection:selections[0],playable:false,episodeCount:2,failure:.unreachable)
        #expect(VodDetailRules.isPlayable(episode:1,data), "the as-yet unmeasured B carries episode one")
        #expect(!VodDetailRules.isPlayable(episode:2,data), "only the failed A has the second episode")
        data.probes[selections[1]] = VodLineProbeResult(selection:selections[1],playable:false,episodeCount:1,failure:.timeout)
        #expect(!VodDetailRules.isPlayable(episode:1,data), "do not reselect a failed line even before the probe task returns")
    }

    @Test func startupPauseSeekExhaustionAndOtherEpisodeAreNotContinuousStalls() {
        var state = VodStallEligibility()
        func observe(path: URL, phase: FlayerPhase, active: Bool) -> Bool {
            state.update(path:path, phase:phase, active:active)
        }
        let one = URL(string:"flayer-vod://title/k/1/media/one")!, two = URL(string:"flayer-vod://title/k/2/media/two")!
        #expect(!observe(path:one,phase:.buffering(progress:nil),active:true))
        #expect(!observe(path:one,phase:.playing,active:true))
        #expect(observe(path:one,phase:.buffering(progress:nil),active:true))
        state.noAlternatives()
        #expect(!observe(path:one,phase:.buffering(progress:nil),active:true))
        _ = observe(path:one,phase:.playing,active:true)
        state.afterSeek()
        #expect(!observe(path:one,phase:.buffering(progress:nil),active:true))
        _ = observe(path:one,phase:.playing,active:true)
        #expect(!observe(path:one,phase:.buffering(progress:nil),active:false))
        _ = observe(path:one,phase:.paused,active:false)
        #expect(!observe(path:one,phase:.buffering(progress:nil),active:true))
        _ = observe(path:one,phase:.playing,active:true)
        #expect(!observe(path:two,phase:.buffering(progress:nil),active:true))
    }
}
