import Foundation
import os
import Testing
@testable import Flayer

/// The real session builds the stable URL, and a second read via the drive must replay the intended
/// stream. Only the CMS response and the player clock are fixtures; no server or player is started.
@MainActor @Suite("Final B: online video playback, queue and switches", .serialized)
struct FinBVodTests {
    private func line(_ title: VodTitle, _ index: Int) -> VodLineSelection {
        let offer = title.offers[0], entry = offer.lines[index]
        return .init(sourceID: offer.source.id, vodID: offer.vodID, lineName: entry.name, lineIndex: entry.index)
    }

    private func play(_ session: FlayerSession, _ title: VodTitle, slot: Int, on index: Int = 0) throws -> MediaSource {
        let source = try #require(session.vod.playbackSource(for: title, episode: slot, line: line(title, index)))
        let c = session.controller
        c.adoptOpenedItemForTesting(source)
        c.model.media = .init(title: title.title, sourceURL: source.url, engine: .mpv, renderer: "Fixture")
        c.model.phase = .playing
        c.model.duration = 100
        c.model.capabilities.canSeek = true
        session.vodPlaybackItemChanged()
        return source
    }

    private func run(_ labels: [[String]], names: [String]? = nil, upgrade: Bool = false,
                     _ body: @MainActor (FlayerSession, FlayerPreferencesStore, VodTitle, VodDriveProvider) async throws -> Void) async throws {
        let f = try HandoffCoordinatorTests.Fixture()
        defer { f.remove() }
        let provider = try VodSource(address: "https://fixture.invalid")
        let id = UUID().uuidString, name = "晴空物语"
        let from = (names ?? labels.indices.map { "line\($0)" }).joined(separator: "$$$")
        let urls = labels.enumerated().map { i, row in
            row.enumerated().map { j, label in
                (label.isEmpty ? "" : label + "$") + "https://fixture.invalid/\(i)-\(j).mp4"
            }.joined(separator: "#")
        }.joined(separator: "$$$")
        let lines = VodPlaylistParser.parse(playFrom: from, playURL: urls)
        let title = VodTitle(id: id, titleKey: VodIdentity.titleKey(title: name, year: 2026), title: name, year: 2026,
                             offers: [.init(source: provider, vodID: id, title: name, year: 2026, lines: lines, detailLoaded: true)])
        let entry: [String: Any] = ["vod_id": id, "vod_name": name, "vod_year": 2026, "vod_play_from": from, "vod_play_url": urls]
        let response = try JSONSerialization.data(withJSONObject: [
            "code": 1, "page": 1, "pagecount": 1, "limit": 20, "total": 1, "list": [entry]
        ])
        OptBE3VodProtocol.responses.withLock { $0[id] = response }
        defer {
            OptBE3VodProtocol.responses.withLock { $0[id] = nil }
            OptBE3VodProtocol.requests.withLock { $0[id] = nil }
        }
        let p = f.store
        p.value.vodEnabled = true
        p.value.persistHistory = false
        p.value.vodSources = [provider]
        let root = try FlayerUITestEnvironment.prepareRoot(in: f.folder)
        let defaults = FlayerInMemoryDefaults()
        try await OfflineEpisodeDisk.$injectedIO.withValue(.init(trash: { _ in throw URLError(.unsupportedURL) })) {
            try await FlayerUITestEnvironment.$renderRoot.withValue(root) {
                try await FlayerUITestEnvironment.$renderDefaults.withValue(defaults) {
                    try await FlayerPreferencesStore.$scopedStore.withValue(p) {
                        let library = MediaLibrary(databaseURL: f.folder.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())
                        defer { library.close() }
                        let notifier = FinBNotifier()
                        if upgrade {
                            let high = line(title, 1)
                            let seed = VodDiscoveryCenter(
                                file: library.databaseURL.appendingPathExtension("vod-follow.sqlite"), master: { true },
                                lookup: { _, _, _ in
                                    .init(lines: [.init(selection: high, episodes: [1, 2], aligned: [1, 2], height: 1080)])
                                }, charts: { _, _ in [] }, scheduling: false)
                            seed.installFollowNotifier(notifier)
                            try seed.setEnabled(.subscriptions, true)
                            try seed.setEnabled(.upgrades, true)
                            let subscription = try seed.subscribe(title: name, year: 2026, watchedThrough: 1, preferences: .init(allowUpgrade: true))
                            seed.playback(title: title, episode: 1, selection: line(title, 0), height: 720, finished: false)
                            _ = try await seed.checkNow(subscription.id)
                            try p.setVodFeature(.seriesSubscriptions, enabled: true)
                            try p.setVodFeature(.subscriptionUpgrades, enabled: true)
                        }
                        let queue = PlaylistStore(fileURL: f.folder.appendingPathComponent("playlist.json"), preferences: nil, persistHistory: false)
                        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false,
                                                                          persistHistory: false, playbackRangeStorageURL: nil),
                                                    playlist: queue, library: library, commandDefaults: defaults)
                        c.scriptedEngineOpen = { _, _ in throw URLError(.cancelled) }
                        let s = FlayerSession(controller: c)
                        s.attachedPreferences = p
                        s.handoff = f.coordinator
                        s.followNotifier = notifier
                        s.vodCMSClient = OptBE3VodProtocol.clientFixture
                        s.vodLineProbe = VodProbe(configuration: { _ in
                            let configuration = URLSessionConfiguration.ephemeral
                            configuration.protocolClasses = [OptBE3VodProtocol.self]
                            return configuration
                        })
                        s.vod.automaticMaintenance = false
                        s.vod.discovery.installFollowNotifier(notifier)
                        defer { s.vod.itemStore.close() }
                        (Mirror(reflecting: s.vod.discovery).descendant("timer") as? Task<Void, Never>)?.cancel()
                        let drive = VodDriveProvider(itemStore: s.vod.itemStore, sources: { [provider] }, client: OptBE3VodProtocol.clientFixture)
                        do { try await body(s, p, title, drive) } catch { await c.shutdown(); throw error }
                        #expect(f.system.actions.isEmpty)
                        await c.shutdown()
                    }
                }
            }
        }
    }

    @Test func v8TurningTheMasterOffClosesTheLinePanelButNotPlayback() async throws {
        try await run([["E1", "E2"]]) { s, p, t, _ in
            p.attach(to: s)
            let source = try play(s, t, slot: 1)
            #expect(VodLinePlayback.menuModel(session: s) != nil)
            s.openVodLinePanel(showingReasons: true)
            #expect(s.ui.overlay == .vodDetail)
            p.value.vodEnabled = false
            #expect(s.controller.originalSource?.url == source.url)
            #expect(s.model.phase == .playing)
            #expect(VodLinePlayback.menuModel(session: s) == nil)
            #expect(s.ui.overlay != .vodDetail)
            #expect(!s.ui.vodPlayback.linePanelShowsReasons)
            VodLinePlayback.openDetail(session: s)
            #expect(s.ui.overlay != .vodDetail)
        }
    }

    func exerciseMergedPreferenceImport() async throws {
        try await run([["E1", "E2"]]) { s, p, t, _ in
            p.attach(to: s)
            let directory = s.controller.library.databaseURL.deletingLastPathComponent()
            let transfer = directory.appendingPathComponent("fixture-profile.json")
            let donor = FlayerPreferencesStore(fileURL: directory.appendingPathComponent("fixture-donor.json"),
                                                mediaServerTokens: MemoryMediaServerTokenStore())
            let baseline = p.value
            donor.value = baseline
            p.value.vodEnabled = false
            donor.value.vodEnabled = true
            try donor.export(to: transfer)
            try p.importFile(transfer)
            #expect(!p.value.vodEnabled)

            p.value = baseline
            p.value.vodEnabled = true
            let source = try play(s, t, slot: 1)
            s.openVodLinePanel(showingReasons: true)
            try #require(s.ui.overlay == .vodDetail && s.ui.vodPlayback.linePanelShowsReasons)
            s.vodPendingUndo.marker = (UUID(), .clear)
            s.vodPendingUndo.skip = (UUID(), .intro)
            donor.value.vodEnabled = false
            try donor.export(to: transfer)
            try p.importFile(transfer)
            #expect(!p.value.vodEnabled)
            #expect(s.ui.overlay != .vodDetail)
            #expect(!s.ui.vodPlayback.linePanelShowsReasons)
            #expect(s.vodPendingUndo.marker == nil)
            #expect(s.vodPendingUndo.skip == nil)
            #expect(s.controller.originalSource?.url == source.url)
        }
    }

    @Test func p3RealSourceLabelsThatLookGeneratedRemainAuthoritative() async throws {
        for row in [["Episode 3", "Episode 2", "Episode 1"], ["第 3 集", "第 2 集", "第 1 集"]] {
            try await run([row]) { s, p, t, drive in
                try p.setVodFeature(.autoNextEpisode, enabled: true)
                let current = try play(s, t, slot: 2)
                let candidate = await s.resolveVodNextEpisode(current.url)
                let next = try #require(candidate)
                #expect(next.number == 3)
                #expect(next.position == 1)
                let media = try #require(next.source())
                let actual = try await drive.resolve(media)
                #expect(actual.url.lastPathComponent == "0-0.mp4")
            }
        }
    }

    @Test func p3NeverAnnounceTwoAndOpenThree() async throws {
        for row in [["Episode 1", "Episode 3"], ["", "第 3 集"]] {
            try await run([row]) { s, p, t, _ in
                try p.setVodFeature(.autoNextEpisode, enabled: true)
                let current = try play(s, t, slot: 1)
                let next = await s.resolveVodNextEpisode(current.url)
                #expect(next == nil)
            }
        }
    }

    @Test func v1DuplicateAndMissingNamesReplayTheSelectedLineAfterRefetch() async throws {
        for names in [["same", "same", "unique"], ["", "", "unique"], ["", ""], ["unique", ""], ["", "same", "same", "#1"]] {
            try await run(Array(repeating: ["E1", "E2"], count: names.count), names: names) { s, _, t, drive in
                let lines = t.offers[0].lines
                #expect(lines.count == names.count)
                #expect(Set(lines.map(\.name)).count == names.count)
                #expect(!lines.contains { $0.name.isEmpty })
                guard lines.count == names.count else { return }
                for i in names.indices where !names[i].isEmpty && names.filter({ $0 == names[i] }).count == 1 {
                    #expect(lines[i].name == names[i])
                }
                let source = try play(s, t, slot: 2, on: 1)
                let actual = try? await drive.resolve(source)
                #expect(actual?.url.lastPathComponent == "1-1.mp4")
            }
        }
    }

    @Test func p2SeriesMarksStayOnProgrammeClockAcrossDifferentBreaks() async throws {
        for editFirst in [false, true] {
            try await run([["E1", "E2"]]) { s, p, t, _ in
                try p.setVodFeature(.skipPoints, enabled: true)
                try p.setVodFeature(.hlsEdits, enabled: true)
                let origin = try #require(URL(string: "https://fixture.invalid"))
                let lease = VodHLSPlaybackLease(
                    url: origin, rendition: .init(disposition: .edited, parts: [
                        .init(playlist: Data(), duration: 10, sourceStart: 0, firstSequence: 0),
                        .init(playlist: Data(), duration: 90, sourceStart: 25, firstSequence: 2)
                    ], skippedSegments: 1, sourceDuration: 115),
                    rule: try VodHLSRules(authorizedOrigin: origin), routes: [], folder: nil, server: RemoteCacheHTTPServer())
                let c = s.controller
                _ = try play(s, t, slot: 1)
                c.vodHLSLease = editFirst ? lease : nil
                c.model.position = 20
                s.markVodSkip(.introEnd)
                c.model.position = 80
                s.markVodSkip(.outroStart)
                let saved = try s.vodPlayback.profiles.markers(for: t.titleKey)
                #expect(saved == .init(introEnd: 20, outroStart: 80))
                _ = try play(s, t, slot: 2)
                c.vodHLSLease = editFirst ? nil : lease
                c.model.position = 5
                c.play()
                c.sampleVodPlayback()
                #expect(s.vodPlayback.pendingSkipUndo?.to == 20)
                // The same programme marker maps to source time only when opening an edited stream again.
                #expect(s.vodSourceSeconds(atPlayerTime: 20) == (editFirst ? 20 : 35))
                s.vodPlayback.cancelSkipUndo()
                c.model.position = 68
                c.sampleVodPlayback()
                #expect(s.vodPlayback.pendingSkipUndo == nil)
                c.model.position = 80
                c.sampleVodPlayback()
                #expect(s.vodPlayback.pendingSkipUndo?.from == 80)
                #expect(s.vodPlayback.pendingSkipUndo?.to == 100)
            }
        }
    }

    @Test func p2TheTwoSwitchesRemainIndependent() async throws {
        try await run([["E1", "E2"]]) { s, p, t, _ in
            _ = try play(s, t, slot: 1)
            let c = s.controller
            c.play()
            for enabled in [false, true] {
                try p.setVodFeature(.hlsEdits, enabled: enabled)
                c.model.position = 20
                s.markVodSkip(.introEnd)
                c.model.position = 5
                c.sampleVodPlayback()
                #expect(!s.vodSkipMenuState().isPresent)
                #expect(s.vodPlayback.pendingSkipUndo == nil)
            }
            try p.setVodFeature(.hlsEdits, enabled: false)
            try p.setVodFeature(.skipPoints, enabled: true)
            c.model.position = 20
            s.markVodSkip(.introEnd)
            _ = try play(s, t, slot: 2)
            c.model.position = 5
            c.sampleVodPlayback()
            #expect(s.vodPlayback.pendingSkipUndo?.to == 20)
        }
    }

    @Test func p4NextEpisodeAcceptsAConfirmedUpgradeButNotOverAManualChoice() async throws {
        for pinned in [false, true] {
            try await run([["E1", "E2"], ["E1", "E2"]], upgrade: true) { s, p, t, drive in
                try p.setVodFeature(.autoNextEpisode, enabled: true)
                let source = try play(s, t, slot: 1)
                let promotion = try #require(s.vod.subscriptionRecommendation(for: t, episode: 2))
                #expect(promotion.isUpgrade && promotion.line == line(t, 1))
                if pinned { s.vod.switchLine(line(t, 0), for: t, reopenIfPlaying: false) }
                let next = await s.resolveVodNextEpisode(source.url)
                let media = try #require(next?.source())
                let actual = try await drive.resolve(media)
                #expect(actual.url.lastPathComponent == (pinned ? "0-1.mp4" : "1-1.mp4"))
            }
        }
    }

    @Test func p5StallsDoNotOverrideAnUnmetHeightOrBitrateFloor() async throws {
        for height in [false, true] {
            try await run([["E1", "E2"], ["E1", "E2"]]) { s, p, t, _ in
                if height { p.value.vodSupply.options.minimumHeight = 1080 }
                else { p.value.vodSupply.options.minimumBitrate = 1_000_000 }
                _ = try play(s, t, slot: 1)
                #expect(s.vod.chosenLine(for: t, episode: 1) == nil)
                s.controller.drives = RemoteDriveRegistry()
                var tried = Set<VodLineSelection>()
                let accepted = VodLinePlayback.leaveStalledLine(session: s, tried: &tried)
                if accepted { s.cancelOpen() }
                #expect(!accepted)
                #expect(!tried.contains(line(t, 1)))
            }
        }
    }

    @Test func v9QueueAndQuickSearchHideOnlineRowsWithoutRenumbering() async throws {
        try await run([["E1", "E2"]]) { s, p, t, _ in
            let media = try play(s, t, slot: 1)
            let queue = s.controller.playlist
            queue.onRequestPlay = nil
            let root = s.controller.library.databaseURL.deletingLastPathComponent()
            queue.append(contentsOf: [.init(url: root.appendingPathComponent("A.mp4"), kind: .file),
                                      media, .init(url: root.appendingPathComponent("B.mp4"), kind: .file)])
            let inspector = PlaylistTab(session: s, playlist: queue)
            let search = QuickSearchState()
            search.scope = .playing
            let original = queue.items.map(\.url)
            #expect(original.count == 3)
            #expect(inspector.visibleRows(matching: "").map(\.offset) == [0, 1, 2])
            #expect(search.results(session: s).count == 3)
            p.value.vodEnabled = false
            #expect(inspector.visibleRows(matching: "").map(\.offset) == [0, 2])
            let rows = search.results(session: s)
            #expect(inspector.visibleRows(matching: "B").map(\.offset) == [2])
            #expect(rows.count == 2)
            rows.last?.action(s)
            #expect(queue.currentIndex == 2)
            #expect(queue.items.map(\.url) == original)
            p.value.vodEnabled = true
            #expect(search.results(session: s).count == 3)
        }
    }
}
