import Foundation
import os
import Testing
@testable import Flayer

/// Only the CMS response and the media bytes are fixtures. A real provider must choose a
/// stream from the refreshed CMS detail before it can reach the session's scripted engine.
final class OptBE3VodProtocol: URLProtocol, @unchecked Sendable {
    static var clientFixture: VodCMSClient {
        VodCMSClient(configuration: { _ in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [OptBE3VodProtocol.self]
            return configuration
        })
    }
    static let responses = OSAllocatedUnfairLock(initialState: [String: Data]())
    static let requests = OSAllocatedUnfairLock(initialState: [String: Int]())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, url.host == "fixture.invalid",
              let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "ids" })?.value,
              let data = Self.responses.withLock({ $0[id] }),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        Self.requests.withLock { $0[id, default: 0] += 1 }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

private struct OptBE3VodDrive: RemoteDriveResolving {
    let provider: VodDriveProvider
    let folder: URL
    func owns(_ url: URL) -> Bool { VodURLCodec.decode(url) != nil }
    func driveID(of url: URL) -> String? { owns(url) ? VodIdentity.driveID : nil }
    func resolve(_ source: MediaSource) async throws -> MediaSource {
        let actual = try await provider.resolve(source)
        guard actual.url.host == "fixture.invalid" else { throw URLError(.unsupportedURL) }
        let file = folder.appendingPathComponent(actual.url.lastPathComponent)
        guard FileManager.default.fileExists(atPath: file.path) else { throw URLError(.fileDoesNotExist) }
        return MediaSource(url: file, kind: .file, title: source.displayTitle)
    }
}

@MainActor @Suite("BE3: followed playback from live session to refreshed detail", .serialized)
struct OptBE3VodTests {
    @MainActor private final class Rig {
        let session: FlayerSession
        let title: VodTitle
        let preferences: FlayerPreferencesStore
        let record: VodFollowRecord
        var store: VodStore { session.vod }
        var c: PlaybackCoordinator { session.controller }
        var opens = [String]()
        var ends = [Bool]()
        var endOnOpen = true
        var advance = false
        init(_ s: FlayerSession, _ t: VodTitle, _ p: FlayerPreferencesStore, _ r: VodFollowRecord) {
            session = s; title = t; preferences = p; record = r
        }
        func wait(for condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            while !condition(), ContinuousClock.now < deadline { await Task.yield() }
            try #require(condition())
        }
        func watched(_ number: Int) throws -> Bool {
            let current = try #require(store.discovery.list().first { $0.id == record.id })
            return current.hasWatched(number)
        }
        // The session's real discovery center schedules independent periodic checks.
        // Keep its real callback, cancel only that timer before yielding to the executor.
        func stopPeriodicChecks() {
            guard let timer = Mirror(reflecting: store.discovery).descendant("timer") as? Task<Void, Never> else {
                try? store.discovery.setEnabled(.subscriptions, false)
                Issue.record("Unable to isolate the independent discovery timer.")
                return
            }
            timer.cancel()
        }
        func play(_ number: Int) async throws {
            let launched = VodFollowPlayback.Steps.live(session: session).play(title, number)
            try #require(launched)
            try await wait {
                if case .failed = c.model.phase { return true }
                return endOnOpen ? !ends.isEmpty : c.item.stage == .ready && !c.hasOpenInFlight
            }
        }
        func line(_ index: Int) -> VodLineSelection {
            let offer = title.offers[0], line = offer.lines[index]
            return VodLineSelection(sourceID: offer.source.id, vodID: offer.vodID, lineName: line.name, lineIndex: line.index)
        }
    }

    private func run(_ rows: [[String]], refreshed: [[String]]? = nil, name: String = "晴空物语",
                     _ body: @MainActor (Rig) async throws -> Void) async throws {
        let f = try HandoffCoordinatorTests.Fixture()
        defer { f.remove() }
        let provider = try VodSource(address: "https://fixture.invalid")
        let id = UUID().uuidString
        func lines(_ lists: [[String]]) -> [VodPlayLine] {
            lists.enumerated().map { i, labels in
                let episodes = labels.enumerated().map { j, label in
                    VodEpisode(number: j + 1, label: label, streamURL: URL(string: "https://fixture.invalid/\(i)-\(j).mp4")!,
                               hasSourceLabel: !label.isEmpty)
                }
                return VodPlayLine(index: i, name: "line\(i)", episodes: episodes)
            }
        }
        let title = VodTitle(
            id: id, titleKey: VodIdentity.titleKey(title: name, year: 2026), title: name, year: 2026,
            offers: [.init(source: provider, vodID: id, title: name, year: 2026, lines: lines(rows), detailLoaded: true)])
        let latest = lines(refreshed ?? rows)
        for episode in latest.flatMap(\.episodes) {
            try Data([1, 2, 3]).write(to: f.folder.appendingPathComponent(episode.streamURL.lastPathComponent))
        }
        let serialized = VodPlaylistParser.serialize(latest)
        let item: [String: Any] = [
            "vod_id": id, "vod_name": name, "vod_year": 2026,
            "vod_play_from": serialized.playFrom, "vod_play_url": serialized.playURL
        ]
        let response = try JSONSerialization.data(withJSONObject: [
            "code": 1, "page": 1, "pagecount": 1, "limit": 20, "total": 1, "list": [item]
        ])
        OptBE3VodProtocol.responses.withLock { $0[id] = response }
        defer {
            OptBE3VodProtocol.responses.withLock { $0[id] = nil }
            OptBE3VodProtocol.requests.withLock { $0[id] = nil }
        }
        let client = OptBE3VodProtocol.clientFixture
        f.store.value.vodEnabled = true
        f.store.value.persistHistory = true
        f.store.value.autoplay = true
        f.store.value.vodSources = [provider]
        let root = try FlayerUITestEnvironment.prepareRoot(in: f.folder)
        let defaults = FlayerInMemoryDefaults()
        try await FlayerUITestEnvironment.$renderRoot.withValue(root) {
            try await FlayerUITestEnvironment.$renderDefaults.withValue(defaults) {
                try await FlayerPreferencesStore.$scopedStore.withValue(f.store) {
                    let library = MediaLibrary(databaseURL: f.folder.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())
                    defer { library.close() }
                    var cfg = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: true, audioEnabled: false,
                                                               persistHistory: true, playbackRangeStorageURL: nil)
                    cfg.displayCapabilityOverride = .sdr
                    cfg.similarFiles = .selected
                    cfg.autoReuseTranscripts = false
                    let playlist = PlaylistStore(fileURL: f.folder.appendingPathComponent("playlist.json"), preferences: nil, persistHistory: true)
                    let c = PlaybackCoordinator(configuration: cfg, playlist: playlist, library: library, commandDefaults: defaults)
                    let session = FlayerSession(controller: c)
                    session.attachedPreferences = f.store
                    session.handoff = f.coordinator
                    session.vodCMSClient = client
                    let store = session.vod
                    defer { store.itemStore.close() }
                    let drive = VodDriveProvider(itemStore: store.itemStore, sources: { [provider] }, client: client)
                    c.drives = OptBE3VodDrive(provider: drive, folder: f.folder)
                    try store.discovery.setEnabled(.subscriptions, true)
                    defer { try? store.discovery.setEnabled(.subscriptions, false) }
                    let record = try store.discovery.subscribe(title: name, year: 2026)
                    let rig = Rig(session, title, f.store, record)
                    rig.stopPeriodicChecks()
                    let subscription = c.onVodSubscriptionPlayback
                    c.onVodSubscriptionPlayback = { [weak rig] url, finished, height in
                        subscription?(url, finished, height)
                        rig?.stopPeriodicChecks()
                    }
                    c.scriptedEngineOpen = { [weak rig] engine, resolved in
                        guard let r = rig, let stable = r.c.originalSource?.url else { throw URLError(.cancelled) }
                        r.opens.append(resolved.url.lastPathComponent)
                        r.c.model.media = .init(title: r.title.title, sourceURL: stable, engine: engine, renderer: "Fixture")
                        r.c.model.phase = r.endOnOpen ? .ended : .playing
                    }
                    c.onPlaybackFinished = { [weak rig] atEnd in
                        guard let r = rig else { return true }
                        r.ends.append(atEnd)
                        return !r.advance || atEnd || r.ends.count >= 2
                    }
                    do { try await body(rig) } catch {
                        await c.shutdown()
                        throw error
                    }
                    await c.shutdown()
                }
            }
        }
    }

    @Test func followChoosesOnlyTheLineCarryingOneMatch() async throws {
        try await run([["E1"], ["E2", "EP02"], ["Trailer", "E2"]]) { r in
            let decisions = r.store.decisions(for: r.title, episode: 2, honorManual: true, byFollowLabel: true)
            #expect(decisions.filter { $0.reason == .missingEpisode }.count == 2)
            #expect(decisions.filter(\.eligible).compactMap(\.line) == [r.line(2)])
            try await r.play(2)
            #expect(r.opens == ["2-1.mp4"])
            #expect(try r.watched(2))
        }
    }

    @Test func followDoesNotOverrideAManualLineThatLacksTheEpisode() async throws {
        try await run([["E1"], ["E2"]]) { r in
            _ = r.store.switchLine(r.line(0), for: r.title, reopenIfPlaying: false)
            try #require(r.store.manualSelections[r.title.titleKey] == r.line(0))
            let started = VodFollowPlayback.Steps.live(session: r.session).play(r.title, 2)
            r.session.cancelOpen()
            #expect(!started)
            #expect(r.store.playingTitle == nil)
            #expect(r.store.manualSelections[r.title.titleKey] == r.line(0))
        }
    }

    @Test func freshDetailReordersTheListBeforeTheEngineOpens() async throws {
        try await run([["Trailer", "E1", "E2"]], refreshed: [["E1", "E2"]]) { r in
            try await r.play(1)
            #expect(r.opens == ["0-0.mp4"])
            #expect(try r.watched(1))
            #expect(try !r.watched(2))
        }
    }

    @Test func ambiguousRefreshDoesNotReachTheEngineOrMarkWatched() async throws {
        try await run([["E1", "E2"]], refreshed: [["E3", "E1", "EP01"]]) { r in
            try await r.play(1)
            #expect(r.opens.isEmpty)
            #expect(try !r.watched(1))
            #expect(try !r.watched(2))
        }
    }

    @Test func manualSwitchPreservesTheStableRouteAndWatchedLabel() async throws {
        try await run([["Trailer", "E1", "E2"], ["E1", "E2"]]) { r in
            r.endOnOpen = false
            try await r.play(1)
            let stable = try #require(r.c.originalSource?.url)
            r.endOnOpen = true
            r.c.driveResolutionCache = DriveResolutionCache()
            let accepted = r.store.switchLine(r.line(1), for: r.title)
            try #require(accepted)
            try await r.wait { !r.store.isSwitchingLine && !r.ends.isEmpty }
            #expect(r.opens == ["0-1.mp4", "1-0.mp4"])
            #expect(r.c.originalSource?.url == stable)
            #expect(r.store.storedItem(for: stable)?.episodeLabel == "E1")
            #expect(try r.watched(1))
            #expect(try !r.watched(2))
        }
    }

    @Test func switchRefusesWrongNumberDespiteMatchingPosition() async throws {
        try await run([["Trailer", "E1"], ["E3", "E4"]]) { r in
            r.endOnOpen = false
            try await r.play(1)
            let stable = try #require(r.c.originalSource?.url)
            let accepted = r.store.switchLine(r.line(1), for: r.title)
            #expect(!accepted)
            try await r.wait { !r.store.isSwitchingLine }
            #expect(r.opens == ["0-1.mp4"])
            #expect(r.store.storedItem(for: stable)?.line == "line0")
        }
    }

    @Test func stalledLineSkipsAMismatchForAShorterMatchingLine() async throws {
        try await run([["Trailer", "E1"], ["E3", "E4"], ["E1"]]) { r in
            r.endOnOpen = false
            try await r.play(1)
            let stable = try #require(r.c.originalSource?.url)
            var tried = Set<VodLineSelection>()
            r.c.driveResolutionCache = DriveResolutionCache()
            let accepted = VodLinePlayback.leaveStalledLine(session: r.session, tried: &tried)
            try #require(accepted)
            try await r.wait { !r.store.isSwitchingLine }
            #expect(r.opens == ["0-1.mp4", "2-0.mp4"])
            #expect(r.store.storedItem(for: stable)?.line == "line2")
            #expect(!tried.contains(r.line(1)))
        }
    }

    @Test func failedReopenRestoresThePreviousLineAndMapping() async throws {
        try await run([["Trailer", "E1"], ["E1", "E2"]], refreshed: [["Trailer", "E1"], ["E4", "E5"]]) { r in
            r.endOnOpen = false
            try await r.play(1)
            let stable = try #require(r.c.originalSource?.url)
            r.c.driveResolutionCache = DriveResolutionCache()
            var success: Bool?
            let accepted = r.store.switchLine(r.line(1), for: r.title) { success = $0 }
            try #require(accepted)
            try await r.wait { !r.store.isSwitchingLine }
            #expect(success == false)
            #expect(r.store.storedItem(for: stable)?.line == "line0")
            #expect(r.store.manualSelections[r.title.titleKey] == nil)
            r.c.onVodSubscriptionPlayback?(stable, true, nil)
            #expect(try r.watched(1))
            #expect(try !r.watched(2))
        }
    }

    @Test func reverseOrderedNextEpisodeUsesLabelsAndMarksBoth() async throws {
        try await run([["E3", "E2", "E1"]]) { r in
            try r.preferences.setVodFeature(.autoNextEpisode, enabled: true)
            r.advance = true
            try await r.play(1)
            try #require(r.ends.first == false)
            try await r.wait { r.ends.count == 2 }
            #expect(r.opens == ["0-2.mp4", "0-1.mp4"])
            #expect(try r.watched(1))
            #expect(try r.watched(2))
            #expect(try !r.watched(3))
        }
    }

    @Test func trailerOffsetNextEpisodeIsAlsoWatchedByLabel() async throws {
        try await run([["Trailer", "E1", "E2"]]) { r in
            try r.preferences.setVodFeature(.autoNextEpisode, enabled: true)
            r.advance = true
            try await r.play(1)
            try #require(r.ends.first == false)
            try await r.wait { r.ends.count == 2 }
            #expect(r.opens == ["0-1.mp4", "0-2.mp4"])
            #expect(try r.watched(1))
            #expect(try r.watched(2))
            #expect(try !r.watched(3))
        }
    }

    @Test func noAutomaticNextWhenMissingOrAmbiguousOnTheActiveLine() async throws {
        for labels in [["E1", "E3"], ["E1", "E2", "EP02"]] {
            try await run([labels, ["E1", "E2"]]) { r in
                try r.preferences.setVodFeature(.autoNextEpisode, enabled: true)
                try await r.play(1)
                #expect(r.ends == [true])
                #expect(r.opens == ["0-0.mp4"])
                #expect(try !r.watched(2))
            }
        }
    }

    @Test func unnumberedEntriesKeepPositionForSwitchAndNext() async throws {
        try await run([["intro", "main", "outro"], ["first", "second", "last"]]) { r in
            try r.preferences.setVodFeature(.autoNextEpisode, enabled: true)
            let source = try #require(r.store.playbackSource(for: r.title, episode: 2, line: r.line(0)))
            r.endOnOpen = false
            await r.session.open(.init(source: .url(source.url))).value
            r.c.driveResolutionCache = DriveResolutionCache()
            r.endOnOpen = true
            r.advance = true
            let accepted = r.store.switchLine(r.line(1), for: r.title)
            try #require(accepted)
            try await r.wait { r.ends.count == 2 }
            #expect(r.opens == ["0-1.mp4", "1-1.mp4", "1-2.mp4"])
            #expect(try !r.watched(2))
        }
    }

    @Test func repeatedUnnumberedLabelsStillReferToTheSecondPosition() async throws {
        for automatic in [false, true] {
            try await run([["main", "main"], ["only"], ["first", "second"]]) { r in
                let source = try #require(r.store.playbackSource(for: r.title, episode: 2, line: r.line(0)))
                r.endOnOpen = false
                await r.session.open(.init(source: .url(source.url))).value
                r.c.driveResolutionCache = DriveResolutionCache()
                var tried = Set<VodLineSelection>()
                let accepted = automatic
                    ? VodLinePlayback.leaveStalledLine(session: r.session, tried: &tried)
                    : r.store.switchLine(r.line(1), for: r.title)
                #expect(accepted == automatic)
                try await r.wait { !r.store.isSwitchingLine }
                #expect(r.opens == (automatic ? ["0-1.mp4", "2-1.mp4"] : ["0-1.mp4"]))
                #expect(r.store.storedItem(for: source.url)?.episodeLabel == (automatic ? "second" : "main"))
            }
        }
    }

    @Test func stalledAndManualSwitchUseSeasonParsedFromTitle() async throws {
        for automatic in [false, true] {
            try await run([["预告", "S02E01"], ["S02E01"], ["S02E02", "S02E03"]], name: "晴空物语 第二季") { r in
                try #require(r.title.season == nil)
                try #require(VodNormalizedTitle.parse(r.title.title).season == 2)
                r.endOnOpen = false
                try await r.play(1)
                let stable = try #require(r.c.originalSource?.url)
                r.c.driveResolutionCache = DriveResolutionCache()
                var tried = Set<VodLineSelection>()
                let accepted = automatic
                    ? VodLinePlayback.leaveStalledLine(session: r.session, tried: &tried)
                    : r.store.switchLine(r.line(1), for: r.title)
                try #require(accepted)
                try await r.wait { !r.store.isSwitchingLine }
                #expect(r.opens == ["0-1.mp4", "1-0.mp4"])
                #expect(r.store.storedItem(for: stable)?.line == "line1")
                #expect(r.store.storedItem(for: stable)?.episodeLabel == "S02E01")
                #expect(!tried.contains(r.line(2)))
            }
        }
    }

    @Test func filmReminderOpensTheFilmRoute() async throws {
        for label in ["正片", "HD", "电影"] {
            try await run([[label]]) { r in
                try await r.play(1)
                #expect(r.opens == ["0-0.mp4"])
                let url = try #require(r.c.originalSource?.url)
                #expect(VodURLCodec.decode(url)?.episodeNumber == 0)
                #expect(try r.watched(1))
            }
        }
    }

    @Test func unknownSingletonIsNotAFilmReminder() async throws {
        try await run([["Trailer"]]) { r in
            let started = VodFollowPlayback.Steps.live(session: r.session).play(r.title, 1)
            r.session.cancelOpen()
            #expect(!started)
            #expect(r.store.playingTitle == nil)
        }
    }

    @Test func leavingLiveDetailAbandonsThePendingFollow() async throws {
        for replacement in [false, true] {
            try await run([["E1", "E2"]]) { r in
                // The empty source list keeps both live search and auto-probe local. Only
                // the matched card is supplied; the production detail and play steps run.
                r.preferences.value.vodSources = []
                var steps = VodFollowPlayback.Steps.live(session: r.session)
                steps.matches = { _ in [r.title] }
                let open = steps.openDetail
                var left = false
                steps.openDetail = { match in
                    let leaving = Task { @MainActor in
                        guard r.store.selectedTitle?.id == match.id else { return }
                        left = true
                        r.store.closeDetail()
                        r.preferences.value.vodSources = [match.offers[0].source]
                        if replacement {
                            var other = match
                            other.id = "second"
                            other.title = "星环战记"
                            other.titleKey = VodIdentity.titleKey(title: other.title, year: 2026)
                            await r.store.openDetail(for: other, autoProbe: false).value
                        }
                    }
                    let opened = await open(match)
                    await leaving.value
                    return opened
                }
                let result = await VodFollowPlayback.run(r.record, episode: 1, acknowledging: [], steps: steps)
                r.session.cancelOpen()
                #expect(left)
                #expect(result == .abandoned)
                #expect(r.store.playingTitle == nil)
                #expect(r.store.selectedTitle?.id == (replacement ? "second" : nil))
            }
        }
    }

    // BE4 #9. The buttons pass a line and an ordinal, not a unique logical episode.
    @Test func duplicateNumberOpensOnlyWhenTheRecordedSlotStillAgrees() async throws {
        for shifted in [false, true] {
            try await run([["01", "01"]], refreshed: [shifted ? ["E1", "E2", "E1"] : ["01", "01"]]) { r in
                let source = try #require(r.store.playbackSource(for: r.title, episode: 2, line: r.line(0)))
                await r.session.open(.init(source: .url(source.url))).value
                #expect(r.opens == (shifted ? [] : ["0-1.mp4"]))
                #expect(try !r.watched(2))
            }
        }
    }

    @Test func duplicateOnRefreshCanStillPlayTheOriginalNumberAtItsOwnSlot() async throws {
        try await run([["E1", "E2"]], refreshed: [["E1", "EP01"]]) { r in
            try await r.play(1)
            #expect(r.opens == ["0-0.mp4"])
            #expect(try r.watched(1))
            #expect(try !r.watched(2))
        }
    }

    @Test func historicalDisplayOrdinalOpensBareURLByPosition() async throws {
        try await run([["", ""]]) { r in
            let source = try #require(r.store.playbackSource(for: r.title, episode: 2, line: r.line(0)))
            var saved = try #require(r.store.storedItem(for: source.url))
            saved.episodeLabel = "Episode 2"
            try r.store.itemStore.save(saved, persistHistory: true)
            await r.session.open(.init(source: .url(source.url))).value
            #expect(r.opens == ["0-1.mp4"])
            #expect(try !r.watched(2))
        }
    }

    // BE4 #10. Only an unambiguous copy of the film label overrides the first entry.
    @Test func filmFollowsItsUniqueLabelPastANewTrailer() async throws {
        for updated in [["预告", "正片"], ["正片", "正片"], ["HD", "电影"]] {
            try await run([["正片"]], refreshed: [updated]) { r in
                try await r.play(1)
                #expect(r.opens == (updated.first == "预告" ? ["0-1.mp4"] : ["0-0.mp4"]))
                #expect(try r.watched(1))
            }
        }
    }

    // BE4 #11. The remembered name predates the current lower-case detail.
    @Test func caseOnlyRenameKeepsCurrentAndNextNumbersAcrossSwitch() async throws {
        try await run([["预告", "E1", "E2"], ["E1", "E2"]]) { r in
            try r.preferences.setVodFeature(.autoNextEpisode, enabled: true)
            r.endOnOpen = false
            let source = try #require(r.store.followPlaybackSource(for: r.title, episode: 1))
            var saved = try #require(r.store.storedItem(for: source.url))
            saved.line = "LINE0"
            try r.store.itemStore.save(saved, persistHistory: true)
            await r.session.open(.init(source: .url(source.url))).value
            #expect(r.opens == ["0-1.mp4"])
            let next = await r.session.resolveVodNextEpisode(source.url)
            #expect(next != nil)
            r.c.driveResolutionCache = DriveResolutionCache()
            let accepted = r.store.switchLine(r.line(1), for: r.title)
            try #require(accepted)
            try await r.wait { !r.store.isSwitchingLine }
            #expect(r.opens == ["0-1.mp4", "1-0.mp4"])
            #expect(r.store.storedItem(for: source.url)?.episodeLabel == "E1")
        }
    }

    @Test func missingCurrentLabelCannotFallBackToTheSlotOnSwitch() async throws {
        try await run([["预告", "E1"], ["E2", "E8"]]) { r in
            r.endOnOpen = false
            try await r.play(1)
            let stable = try #require(r.c.originalSource?.url)
            var latest = r.title
            latest.offers[0].lines[0].episodes[1].label = "E8"
            let accepted = r.store.switchLine(r.line(1), for: latest)
            #expect(!accepted)
            try await r.wait { !r.store.isSwitchingLine }
            #expect(r.opens == ["0-1.mp4"])
            #expect(r.store.storedItem(for: stable)?.episodeLabel == "E1")
            #expect(r.store.manualSelections[latest.titleKey] == nil)
        }
    }

    // BE4 #12. The second stable slot remains E1 when changing to a line without the trailer.
    @Test func nextMustNotReuseThePlayingAddressAfterLineChange() async throws {
        try await run([["预告", "E1", "E2"], ["E1", "E2"]]) { r in
            try r.preferences.setVodFeature(.autoNextEpisode, enabled: true)
            r.endOnOpen = false
            try await r.play(1)
            r.c.driveResolutionCache = DriveResolutionCache()
            let accepted = r.store.switchLine(r.line(1), for: r.title)
            try #require(accepted)
            try await r.wait { !r.store.isSwitchingLine }
            let active = try #require(r.c.originalSource)
            let before = try #require(r.store.storedItem(for: active.url))
            try #require(before.line == "line1" && before.episode == 2 && before.episodeLabel == "E1")
            r.c.library.saveResumePosition(source: active, seconds: 45, duration: 120)
            try #require(r.c.library.resumePosition(for: active) == 45)
            let next = await r.session.resolveVodNextEpisode(active.url)
            #expect(next == nil)
            #expect(next?.source() == nil)
            #expect(r.session.vodEndedNextEpisodeNumber == nil)
            #expect(r.store.storedItem(for: active.url) == before)
            #expect(r.c.library.resumePosition(for: active) == 45)
        }
    }

    @Test func missingNextReloadsTheActiveDetailOnceAndHonorsRevocation() async throws {
        try await run([["E1", "E3"]], refreshed: [["E1", "E2", "E3"]]) { r in
            try r.preferences.setVodFeature(.autoNextEpisode, enabled: true)
            r.endOnOpen = false
            try await r.play(1)
            let stable = try #require(r.c.originalSource?.url)
            let titleID = r.title.id
            let before = OptBE3VodProtocol.requests.withLock { $0[titleID, default: 0] }
            let next = await r.session.resolveVodNextEpisode(stable)
            let after = OptBE3VodProtocol.requests.withLock { $0[titleID, default: 0] }
            #expect(after == before + 1)
            #expect(next?.number == 2)
            let expected = try #require(VodIdentity.stableSource(for: r.title, episodeNumber: 2))
            #expect(r.store.storedItem(for: expected.url) == nil)
            try r.preferences.setVodFeature(.autoNextEpisode, enabled: false)
            #expect(next?.source() == nil)
            #expect(r.store.storedItem(for: expected.url) == nil)
        }
    }

    @Test func missingNextAtEOFAdvancesOnlyOnTheRefreshedActiveLine() async throws {
        try await run([["E1", "E3"], ["E2"]], refreshed: [["E1", "E3", "E2"], ["E2"]]) { r in
            try r.preferences.setVodFeature(.autoNextEpisode, enabled: true)
            r.advance = true
            try await r.play(1)
            try #require(r.ends.first == false)
            try await r.wait { r.ends.count == 2 }
            #expect(r.opens == ["0-0.mp4", "0-2.mp4"])
            #expect(try r.watched(2))
            #expect(try !r.watched(3))
        }
    }

    @Test func endedCardShowsLabelNotThePositionUsedToOpen() async throws {
        try await run([["预告", "E1", "E2"]]) { r in
            try r.preferences.setVodFeature(.autoNextEpisode, enabled: true)
            r.endOnOpen = false
            try await r.play(1)
            let stable = try #require(r.c.originalSource?.url)
            let next = try #require(await r.session.resolveVodNextEpisode(stable))
            #expect(next.number == 2)
            #expect(r.session.vodEndedNextEpisodeNumber == 2)
            let source = try #require(next.source())
            #expect(VodURLCodec.decode(source.url)?.episodeNumber == 3)
            #expect(r.store.storedItem(for: source.url)?.episodeLabel == "E2")
        }
    }

    // BE4 #13. The same detail is still selected on return. Observing only the final page misses the departure.
    @Test func leavingAndReturningDuringDetailLoadingDoesNotResumeFollow() async throws {
        for page in [HomePage.home, .recents, .drives, .cinema, .vod] {
            try await run([["E1", "E2"]]) { r in
                r.preferences.value.vodSources = []
                var steps = VodFollowPlayback.Steps.live(session: r.session)
                steps.matches = { _ in [r.title] }
                let open = steps.openDetail
                var left = false
                steps.openDetail = { match in
                    let excursion = Task { @MainActor in
                        guard r.store.selectedTitle?.id == match.id else { return }
                        left = true
                        if page == .vod {
                            // A change to the sidebar alone is not a departure.
                            r.session.ui.navigation.setSidebarHidden(true)
                        } else {
                            r.session.ui.navigation.select(page)
                            r.session.presentVod()
                        }
                    }
                    let opened = await open(match)
                    await excursion.value
                    return opened
                }
                let play = steps.play
                var attempts = 0
                steps.play = { title, number in
                    attempts += 1
                    return play(title, number)
                }
                let result = await VodFollowPlayback.run(r.record, episode: 1, acknowledging: [], steps: steps)
                r.session.cancelOpen()
                #expect(left)
                #expect(r.session.ui.navigation.route == .vod)
                #expect(result == (page == .vod ? .detail : .abandoned))
                #expect(attempts == (page == .vod ? 1 : 0))
                #expect(r.store.playingTitle == nil)
            }
        }
    }
}
