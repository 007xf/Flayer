import AVFoundation
import AppKit
import Foundation
import Testing
@testable import Flayer

@Suite("Controls stay truthful as media and queue change", .serialized)
@MainActor
struct PlaybackControlContinuityTests {
    private func command(_ name: String, in runtime: CommandCatalogRuntime) throws -> FlayerCommandID {
        .init(rawValue: try #require(runtime.catalog.records.first { $0.action?.name == name }).id)
    }

    private func menuItem(_ id: FlayerCommandID, in menu: NSMenu) -> NSMenuItem? {
        for entry in menu.items {
            if (entry.representedObject as? String) == id.rawValue { return entry }
            if let child = entry.submenu, let match = menuItem(id, in: child) { return match }
        }
        return nil
    }

    @Test func abToggleMenuRemembersOnlyItsOwnPlaybackGeneration() throws {
        // Command-line test hosts can start without NSApp; real NSMenu actions then disappear.
        _ = NSApplication.shared
        let c = CatalogFixtureController(), r = CommandCatalogRuntime(controller: c, catalog: try CommandCatalog())
        var generation = "one"; r.mediaIdentity = { generation }
        let id = try command("toggleAB", in: r)
        let menu = CommandCatalogMenuBuilder.makeMenu(catalog: r.catalog, runtime: r)
        let item = try #require(menuItem(id, in: menu))
        let validator = try #require(item.target as? NSMenuItemValidation)
        #expect(validator.validateMenuItem(item))
        // Invoke the real NSMenu target/action, rather than a second test-only forwarding path.
        let actualMenu = try #require(item.menu)
        actualMenu.performActionForItem(at: actualMenu.index(of: item)); #expect(c.model.abLoop == .init())
        actualMenu.performActionForItem(at: actualMenu.index(of: item)); #expect(c.model.abLoop == .init(start: 0.5, end: 2))
        r.perform(id)
        // Even reopening the exact same URL is a new open, not a resume of transient toggle state.
        generation = "two"
        #expect(!validator.validateMenuItem(item))
        r.perform(id); #expect(c.model.abLoop == .init())
    }

    @Test func explicitlyClearingOrRemarkingDoesNotResurrectOldABPoints() throws {
        let c = CatalogFixtureController(), r = CommandCatalogRuntime(controller: c, catalog: try CommandCatalog())
        let toggle = try command("toggleAB", in: r)
        r.perform(toggle); r.perform(try command("clearAB", in: r))
        #expect(r.state(of: toggle)?.isEnabled == false)
        c.model.abLoop = .init(start: 5, end: 10); r.perform(toggle)
        c.model.position = 7; r.perform(try command("markA", in: r))
        #expect(r.state(of: toggle)?.isEnabled == false)
        r.perform(toggle); #expect(c.model.abLoop == .init(start: 7, end: nil))
    }

    @Test func subtitleToggleRestoresLocalTrackButNeverReusesAnotherFilesRawID() throws {
        let c = CatalogFixtureController(), r = CommandCatalogRuntime(controller: c, catalog: try CommandCatalog())
        var gen = "first"; r.mediaIdentity = { gen }
        let toggle = try command("toggleSubtitles", in: r), off = try command("subtitleOff", in: r)
        let id1 = FlayerTrackID(kind: .subtitle, raw: "1"), id2 = FlayerTrackID(kind: .subtitle, raw: "2")
        c.model.selectedTracks[.subtitle] = id2
        r.perform(off); r.perform(toggle); #expect(c.model.selectedTracks[.subtitle] == id2)
        r.perform(toggle)
        gen = "second"
        c.model.tracks = [.init(id: id1, title: "Current default", isDefault: true), .init(id: id2, title: "Different commentary")]
        r.perform(toggle); #expect(c.model.selectedTracks[.subtitle] == id1)
    }

    @Test func removedSubtitleTrackIsNeverSentBackToTheEngine() throws {
        let c = CatalogFixtureController(), r = CommandCatalogRuntime(controller: c, catalog: try CommandCatalog())
        let toggle = try command("toggleSubtitles", in: r)
        let disappearing = FlayerTrackID(kind: .subtitle, raw: "9"), staying = FlayerTrackID(kind: .subtitle, raw: "4")
        c.model.tracks = [.init(id: disappearing, title: "Old"), .init(id: staying, title: "New")]
        c.model.selectedTracks[.subtitle] = disappearing
        r.perform(toggle); c.model.tracks.removeFirst(); r.perform(toggle)
        #expect(c.model.selectedTracks[.subtitle] == staying)
        r.perform(toggle); c.model.tracks = []
        #expect(r.state(of: toggle)?.isEnabled == false)
    }

    @Test func nextAndPreviousMenuFollowShuffleHistoryAndRepeatBoundaries() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = PlaylistStore(fileURL: folder.appendingPathComponent("queue.json"), preferences: nil, persistHistory: false)
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")); defer { library.close() }
        let c = CatalogFixtureController(), r = CommandCatalogRuntime(controller: c, catalog: try CommandCatalog())
        r.playlistServices = .init(playlist: store, library: library, currentSource: { store.currentItem })
        let next = try command("playlistNext", in: r), prev = try command("playlistPrevious", in: r)
        let a = MediaSource(url: folder.appendingPathComponent("a.mp4")), b = MediaSource(url: folder.appendingPathComponent("b.mp4"))
        #expect(r.state(of: next)?.isEnabled == false)
        store.load(sources: [a, b]); #expect(r.state(of: prev)?.isEnabled == false)
        store.setCurrent(b); #expect(r.state(of: next)?.isEnabled == false)
        store.repeatMode = .all; #expect(r.state(of: next)?.isEnabled == true)
        store.repeatMode = .none; store.shuffleEnabled = true
        #expect(r.state(of: next)?.isEnabled == true)
        // Two entries make every shuffle hop deterministic without a seeded RNG.
        r.perform(next); #expect(store.currentItem?.id == a.id)
        #expect(r.state(of: prev)?.isEnabled == true)
        r.perform(prev); #expect(store.currentItem?.id == b.id)
        _ = await wait { c.requests.count >= 2 }
        #expect(c.requests.count == 2)
        r.shutdown()
    }

    @Test func shuffleBackKeepsMediaIdentityAfterInsertingRows() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = PlaylistStore(fileURL: folder.appendingPathComponent("queue.json"), preferences: nil, persistHistory: false)
        let a = MediaSource(url: folder.appendingPathComponent("a.mkv")), b = MediaSource(url: folder.appendingPathComponent("b.mkv"))
        store.load(sources: [a,b]); store.shuffleEnabled = true
        #expect(store.next()?.id == b.id)
        store.add(contentsOf: [MediaSource(url: folder.appendingPathComponent("new.mkv"))], at: 0)
        #expect(store.previous()?.id == a.id)
    }

    @Test func transportCallbacksOpenExactlyTheSelectedItemOrNothingAtAnEndpoint() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = PlaylistStore(fileURL: folder.appendingPathComponent("nothing"), preferences: nil, persistHistory: false)
        let a = MediaSource(url: folder.appendingPathComponent("a.mkv")), b = MediaSource(url: folder.appendingPathComponent("b.mkv"))
        var opened = [UUID](); store.onRequestPlay = { opened.append($0.id) }
        // No file is open here; only the typed request path used by all three views is invoked.
        store.load(sources: [a,b]); store.requestPrevious(); #expect(opened.isEmpty)
        store.requestNext(); #expect(opened == [b.id]); store.requestNext(); #expect(opened == [b.id])
        store.repeatMode = .all; store.requestNext(); #expect(opened == [b.id, a.id])
        store.setCurrent(b); store.repeatMode = .none; store.shuffleEnabled = true
        store.requestNext(); store.requestPrevious()
        #expect(opened.suffix(2) == [a.id,b.id])
        store.load(sources: [a]); store.requestNext(); #expect(opened.count == 4)
        store.repeatMode = .all; store.requestNext(); #expect(opened.suffix(1) == [a.id])
    }

    @Test func classicPopupTracksTheirIDsDespiteIdenticalLabelsAndActualRateChanges() {
        let menu = NSPopUpButton(), presets: [Float] = [0.25,0.5,0.75,1,1.25,1.5,2,4]
        menu.addItems(withTitles: presets.map { String(format:"%gx",$0) })
        PlayerControlsBar.displayRate(1, in: menu, presets: presets); #expect(menu.titleOfSelectedItem == "1x")
        PlayerControlsBar.displayRate(1.1, in: menu, presets: presets); #expect(menu.titleOfSelectedItem == "1.1x")
        PlayerControlsBar.displayRate(2, in: menu, presets: presets)
        #expect(menu.titleOfSelectedItem == "2x" && menu.numberOfItems == presets.count)
        PlayerControlsBar.displayTracks([(10,"English"),(27,"English")], selected: 27, fallback: "Subtitle Off", in: menu)
        #expect(menu.numberOfItems == 3 && menu.selectedItem?.tag == 27)
        PlayerControlsBar.displayTracks([(10,"English")], selected: 27, fallback: "Subtitle Off", in: menu)
        #expect(menu.selectedItem?.tag == -1)
    }

    @Test func automaticAudioRestoresSystemSelectionRatherThanTurningOffAudio() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = folder.appendingPathComponent("two-audio.mp4")
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let args = ["-nostdin","-loglevel","error","-f","lavfi","-i","color=s=64x48:r=4:d=2",
                    "-f","lavfi","-i","anullsrc=d=2:r=16000","-map","0:v","-map","1:a","-map","1:a",
                    "-c:v","libx264","-c:a","aac","-metadata:s:a:0","language=eng","-metadata:s:a:1","language=fra",
                    "-disposition:a:0","default","-disposition:a:1","0",movie.path]
        let encoded = try await BackendProcess.run(executable: ffmpeg, arguments: args); try #require(encoded.status == 0)
        let asset = AVURLAsset(url: movie), item = AVPlayerItem(asset: asset)
        let group = try #require(try await asset.loadMediaSelectionGroup(for: .audible))
        try #require(group.options.count == 2)
        let player = AVPlayer(playerItem: item); defer { player.replaceCurrentItem(with: nil) }
        player.appliesMediaSelectionCriteriaAutomatically = true
        player.setMediaSelectionCriteria(.init(preferredLanguages: ["en"], preferredMediaCharacteristics: nil), forMediaCharacteristic: .audible)
        func waitFor(_ condition: () -> Bool) async -> Bool {
            for _ in 0..<120 { if condition() { return true }; try? await Task.sleep(nanoseconds: 20_000_000) }
            return condition()
        }
        try #require(await waitFor { item.status == .readyToPlay })
        let eng = try #require(group.options.firstIndex { $0.extendedLanguageTag?.hasPrefix("en") == true || $0.locale?.language.languageCode?.identifier == "en" })
        let other = 1 - eng
        #expect(AppState.applyClassicAudioSelection(other, to: item))
        try #require(await waitFor { item.currentMediaSelection.selectedMediaOption(in: group) == group.options[other] })
        #expect(!AppState.applyClassicAudioSelection(99, to: item))
        #expect(AppState.applyClassicAudioSelection(nil, to: item))
        #expect(await waitFor { item.currentMediaSelection.selectedMediaOption(in: group) == group.options[eng] })
    }

    @Test func controlCenterDoesNotAdvertiseSeekingOrSpeedForAnUnseekableLiveItem() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let queue = PlaylistStore(fileURL: folder.appendingPathComponent("unused"), preferences: nil, persistHistory: false)
        let c = CatalogFixtureController()
        func state() -> PlaybackNowPlayingController.NavigationAvailability {
            PlaybackNowPlayingController.navigationAvailability(model: c.model, queue: queue)
        }
        #expect(state().canSeek && state().canChangeRate && !state().canNext && !state().canPrevious)
        c.model.media?.isLive = true; c.model.capabilities.canSeek = false; c.model.capabilities.canChangeRate = false
        #expect(!state().canSeek && !state().canChangeRate)
        // DVR ability, not the live label, determines whether system navigation is advertised.
        c.model.capabilities.canSeek = true; #expect(state().canSeek)
        c.model.media = nil; #expect(!state().canSeek)
        let a = MediaSource(url: folder.appendingPathComponent("a.mov")), b = MediaSource(url: folder.appendingPathComponent("b.mov"))
        queue.load(sources: [a,b]); queue.setCurrent(b); queue.shuffleEnabled = true
        #expect(state().canNext); _ = queue.next(); #expect(state().canPrevious)
    }
}
