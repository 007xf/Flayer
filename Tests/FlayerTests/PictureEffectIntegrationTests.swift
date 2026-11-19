import Foundation
import Testing
@testable import Flayer

/// How picture-effect selection meets the video service, the media-server models and the preferences.
@Suite("Picture effect integration")
@MainActor
struct PictureEffectIntegrationTests {
    private func makeService(folder: URL) throws -> (FlayerVideoCommandService, PlaybackCoordinator) {
        let defaults = try #require(UserDefaults(suiteName: "flayer.effects." + UUID().uuidString))
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")), commandDefaults: defaults)
        let service = FlayerVideoCommandService(coordinator: c, defaults: defaults, shaderCacheRoot: folder.appendingPathComponent("cache"))
        c.commandRuntime?.videoService = service
        return (service, c)
    }

    private func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-effects-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test func theUsersChainAppliesUntilSettingsArriveAndAgainInCustomMode() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (service, c) = try makeService(folder: folder)
        service.update { $0.preShaders = ["fsrcnnx8"]; $0.preShadersEnabled = true }
        #expect(service.shaderPaths.count == 1, "no settings attached: the legacy behaviour")
        var settings = PictureEffectSettings(); settings.migrated = true
        service.pictureEffects.apply(settings: settings)           // smart
        #expect(service.shaderPaths.isEmpty, "smart selection supplies the list; nothing planned yet")
        #expect(service.preferences.preShaders == ["fsrcnnx8"], "the stored chain is never overwritten")
        settings.mode = .custom
        service.pictureEffects.apply(settings: settings)
        #expect(service.shaderPaths.count == 1)
        await c.shutdown(); c.library.close()
    }

    @Test func chooseAPresetFromTheMenuSwitchesToCustomButRestoringDoesNot() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (service, c) = try makeService(folder: folder)
        var settings = PictureEffectSettings(); settings.migrated = true
        service.pictureEffects.apply(settings: settings)
        var reported: [PictureEffectMode] = []
        service.pictureEffects.onSettingsChange = { reported.append($0.mode) }
        let preset = try #require(MPVShaderLibrary.presets.first { $0.id == "flayer.shaders.ravu" })
        try await service.setPreResizePreset(preset, userInitiated: false)
        #expect(service.pictureEffects.mode == .smart && reported.isEmpty)
        try await service.setPreResizePreset(preset)
        #expect(service.pictureEffects.mode == .custom && reported == [.custom])
        #expect(service.shaderPaths.count == 1)
        await c.shutdown(); c.library.close()
    }

    @Test func plannedShadersGoThroughTheServicesResolution() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (service, c) = try makeService(folder: folder)
        let host = FakePictureEffectHost()
        let controller = PictureEffectController(host: host, power: FakePictureEffectPower(), scheduler: FakePictureEffectClock())
        var settings = PictureEffectSettings(); settings.migrated = true; settings.mode = .sharp
        controller.apply(settings: settings)
        await controller.fileDidOpen()
        let plan = try #require(controller.appliedPlan)
        #expect(plan.shaders == ["fsrcnnx8", "sharpenComplexOutput"])
        // The tunables of the plan reach the resolved sharpener: a cache copy with the level's values.
        let override = try #require(controller.shaderOverride)
        for id in override.ids {
            let values = MPVShaderLibrary.effectiveTunables(id, stored: override.tunables[id])
            let file = try MPVShaderLibrary.resolve(id, tunables: values, cacheRoot: folder.appendingPathComponent("cache"))
            if id == "sharpenComplexOutput" {
                let text = try String(contentsOf: file, encoding: .utf8)
                #expect(text.contains("#define STRENGTH 0.25") && text.contains("#define LIMIT_MARGIN 0.03"))
            }
        }
        await c.shutdown(); c.library.close()
    }

    @Test func plannedDebandReachesTheLegacyTransactionOnlyWhileControlling() async {
        let host = FakePictureEffectHost()
        host.media?.isLive = true                                // compressed: standard deband
        let controller = PictureEffectController(host: host, power: FakePictureEffectPower(), scheduler: FakePictureEffectClock())
        var settings = PictureEffectSettings(); settings.migrated = true
        controller.apply(settings: settings)
        await controller.fileDidOpen()
        #expect(controller.plannedDeband == .standard)
        settings.mode = .custom
        controller.apply(settings: settings)
        await controller.waitForIdle()
        #expect(controller.plannedDeband == nil)
    }

    @Test func mediaServerItemsCarryTheirGenres() throws {
        let json = #"{"Items":[{"Id":"a1","Name":"Show","Type":"Series","IsFolder":true,"Genres":["Animation","Fantasy"]},{"Id":"b2","Name":"Plain","Type":"Movie","IsFolder":false}],"TotalRecordCount":2,"StartIndex":0}"#
        let page = try JSONDecoder().decode(MediaServerItemsPage.self, from: Data(json.utf8))
        #expect(page.items[0].genres == ["Animation", "Fantasy"] && page.items[1].genres.isEmpty)
        #expect(MediaServerItemRef(page.items[0]).genres == ["Animation", "Fantasy"])
        #expect(MediaServerItemRef(id: "x", title: "t").genres.isEmpty)
    }

    // MARK: Preferences store

    private func store(in folder: URL, json: String) throws -> (FlayerPreferencesStore, URL) {
        let file = folder.appendingPathComponent("preferences.json")
        try Data(json.utf8).write(to: file)
        return (FlayerPreferencesStore(fileURL: file), file)
    }

    @Test func firstLaunchWithAnEnabledChainStartsInCustomAndSavesIt() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (service, c) = try makeService(folder: folder)
        service.update { $0.preShaders = ["ravuLiteR3"]; $0.preShadersEnabled = true }
        let (store, file) = try store(in: folder, json: #"{"videoQuality":"balanced"}"#)
        #expect(!store.value.pictureEffects.migrated)
        let session = FlayerSession(controller: c)
        store.attach(to: session)
        #expect(store.value.pictureEffects.mode == .custom && store.value.pictureEffects.migrated)
        #expect(service.pictureEffects.mode == .custom && service.pictureEffects.shaderOverride == nil)
        #expect(service.preferences.preShaders == ["ravuLiteR3"], "the stored chain is untouched")
        let saved = try JSONDecoder().decode(FlayerPreferences.self, from: Data(contentsOf: file))
        #expect(saved.pictureEffects.mode == .custom && saved.pictureEffects.migrated && saved.videoQuality == "balanced")
        await c.shutdown(); c.library.close()
        withExtendedLifetime(session) {}
    }

    @Test func firstLaunchWithoutAChainStartsSmartAndASecondLaunchKeepsTheChoice() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (service, c) = try makeService(folder: folder)
        service.update { $0.preShaders = []; $0.preShadersEnabled = true }
        let (store, file) = try store(in: folder, json: "{}")
        let session = FlayerSession(controller: c)
        store.attach(to: session)
        #expect(store.value.pictureEffects.mode == .smart && service.pictureEffects.mode == .smart && service.pictureEffects.shaderOverride?.ids == [])
        // The user picks anime; a later launch (a new store on the same file, even with a chain stored) keeps it.
        store.value.pictureEffects.mode = .anime
        #expect(service.pictureEffects.mode == .anime, "the store hands changes to the controller")
        service.update { $0.preShaders = ["ravuLiteR3"]; $0.preShadersEnabled = true }
        let relaunched = FlayerPreferencesStore(fileURL: file)
        relaunched.attach(to: session)
        #expect(relaunched.value.pictureEffects.mode == .anime && service.pictureEffects.mode == .anime)
        await c.shutdown(); c.library.close()
        withExtendedLifetime(session) {}
    }

    // Review finding: someone who switched their shaders off must not get automatic ones on the first launch.
    @Test func firstLaunchWithAStackSwitchedOffStartsOffAndRemovedShadersAreDropped() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (service, c) = try makeService(folder: folder)
        service.update { $0.preShaders = ["ravuLiteR3"]; $0.preShadersEnabled = false }
        let (first, _) = try store(in: folder, json: "{}")
        let session = FlayerSession(controller: c)
        first.attach(to: session)
        #expect(first.value.pictureEffects.mode == .off && service.pictureEffects.mode == .off)
        #expect(service.preferences.preShaders == ["ravuLiteR3"], "the stored chain stays where it was")
        await c.shutdown(); c.library.close()
        withExtendedLifetime(session) {}

        // A chain made only of shaders that were removed from the bundle leaves smart selection, and the chain is cleaned.
        let second = try scratch()
        defer { try? FileManager.default.removeItem(at: second) }
        let (service2, c2) = try makeService(folder: second)
        service2.update { $0.preShaders = ["nnedi3N16", "krigBilateral"]; $0.preShadersEnabled = true }
        let (store2, _) = try store(in: second, json: "{}")
        let session2 = FlayerSession(controller: c2)
        store2.attach(to: session2)
        #expect(store2.value.pictureEffects.mode == .smart && service2.preferences.preShaders.isEmpty)
        await c2.shutdown(); c2.library.close()
        withExtendedLifetime(session2) {}
    }

    @Test func theControllersOwnChangesReachTheStoreAndItsFile() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (service, c) = try makeService(folder: folder)
        let (store, file) = try store(in: folder, json: #"{"pictureEffects":{"mode":"sharp","migrated":true}}"#)
        let session = FlayerSession(controller: c)
        store.attach(to: session)
        #expect(service.pictureEffects.mode == .sharp)
        let preset = try #require(MPVShaderLibrary.presets.first { $0.id == "flayer.shaders.ravu" })
        try await service.setPreResizePreset(preset)
        #expect(store.value.pictureEffects.mode == .custom)
        #expect(try JSONDecoder().decode(FlayerPreferences.self, from: Data(contentsOf: file)).pictureEffects.mode == .custom)
        service.pictureEffects.clearLearnedCeilings()
        #expect(store.value.pictureEffects.learnedCeilings.isEmpty)
        await c.shutdown(); c.library.close()
        withExtendedLifetime(session) {}
    }

    @Test func importingAnOldFileKeepsItsPresetAsCustomAndResetGoesBackToSmart() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (service, c) = try makeService(folder: folder)
        let (store, _) = try store(in: folder, json: #"{"pictureEffects":{"mode":"anime","migrated":true}}"#)
        let session = FlayerSession(controller: c)
        store.attach(to: session)
        let old = folder.appendingPathComponent("old.json")
        try Data(#"{"shaderPresetID":"flayer.shaders.ravu"}"#.utf8).write(to: old)
        try store.importFile(old)
        #expect(store.value.pictureEffects.mode == .custom && store.value.pictureEffects.migrated)
        // A removed shader's preset says nothing: smart, not a dead custom chain. The off preset stays off.
        let removed = folder.appendingPathComponent("removed.json")
        try Data(#"{"shaderPresetID":"flayer.shaders.krig"}"#.utf8).write(to: removed)
        try store.importFile(removed)
        #expect(store.value.pictureEffects.mode == .smart)
        let off = folder.appendingPathComponent("off.json")
        try Data(#"{"shaderPresetID":"flayer.shaders.off"}"#.utf8).write(to: off)
        try store.importFile(off)
        #expect(store.value.pictureEffects.mode == .off)
        let plain = folder.appendingPathComponent("plain.json")
        try Data("{}".utf8).write(to: plain)
        try store.importFile(plain)
        #expect(store.value.pictureEffects.mode == .smart)
        store.value.pictureEffects.mode = .sharp
        store.reset()
        #expect(store.value.pictureEffects.mode == .smart && store.value.pictureEffects.migrated)
        #expect(service.pictureEffects.mode == .smart)
        await c.shutdown(); c.library.close()
        withExtendedLifetime(session) {}
    }

    @Test func importingAnOldFileKeepsAnEnabledPostChainRunning() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (service, c) = try makeService(folder: folder)
        let (store, _) = try store(in: folder, json: #"{"pictureEffects":{"mode":"smart","migrated":true}}"#)
        let session = FlayerSession(controller: c)
        store.attach(to: session)
        // An import replaces the pre-scaling chain (with the file's preset, or with nothing) but leaves the post chain alone.
        service.update { $0.postShaders = ["sharpenComplexOutput"]; $0.postShadersEnabled = true }
        let plain = folder.appendingPathComponent("plain.json")
        try Data("{}".utf8).write(to: plain)
        try store.importFile(plain)
        #expect(store.value.pictureEffects.mode == .custom && store.value.pictureEffects.migrated)
        service.update { $0.postShadersEnabled = false }
        try store.importFile(plain)
        #expect(store.value.pictureEffects.mode == .smart)
        await c.shutdown(); c.library.close()
        withExtendedLifetime(session) {}
    }
}
