import AppKit
import Foundation
import Testing
@testable import Flayer

/// The sample content of the seeded test window (`FLAYER_UI_TEST_SEED=pages`).
@Suite(.serialized) @MainActor struct FlayerUITestPageSeedTests {
    @Test func theSwitchesAreInertWithoutATestRootAndUnknownValuesAreRefused() throws {
        #expect(try FlayerUITestOptions(environment: ["FLAYER_UI_TEST_SEED": "pages", "FLAYER_UI_TEST_PAGE": "vod", "FLAYER_UI_TEST_NOTICE": "1"]) == FlayerUITestOptions())
        let asked = try FlayerUITestOptions(environment: ["FLAYER_UI_TEST_ROOT": "/x", "FLAYER_UI_TEST_SEED": "pages",
                                                          "FLAYER_UI_TEST_PAGE": "detail", "FLAYER_UI_TEST_LAUNCH": "1", "FLAYER_UI_TEST_NOTICE": "1"])
        #expect(asked.seedsPages && asked.page == .detail && asked.playsLaunch && asked.asksAboutMatching)
        for (name, value) in [("FLAYER_UI_TEST_SEED", "everything"), ("FLAYER_UI_TEST_PAGE", "live")] {
            #expect(throws: CocoaError.self) { try FlayerUITestOptions(environment: ["FLAYER_UI_TEST_ROOT": "/x", name: value]) }
        }
    }

    @Test func theStillsDifferAndOneOfThemIsVeryBright() throws {
        let lightness = try FlayerUITestPageSeed.Still.allCases.map { still in
            let data = try FlayerUITestPageSeed.jpegData(FlayerUITestPageSeed.stillImage(still), width: 160, height: 90)
            let bitmap = try #require(NSBitmapImageRep(data: data))
            var total = 0.0
            for x in stride(from: 0, to: 160, by: 8) {
                for y in stride(from: 0, to: 90, by: 6) { total += Double(bitmap.colorAt(x: x, y: y)?.brightnessComponent ?? 0) }
            }
            return total / Double(20 * 15)
        }
        #expect(lightness.max() ?? 0 > 0.85)
        #expect(lightness.min() ?? 1 < 0.25)
        #expect(Set(lightness.map { Int($0 * 10) }).count == lightness.count)
    }

    @Test func everySeededPageHasItsContentAndNothingLeavesTheTestRoot() async throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory.appendingPathComponent("Flayer-page-seed-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: parent) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: parent)
        try await FlayerUITestEnvironment.$renderRoot.withValue(root) {
            try await FlayerUITestEnvironment.$renderDefaults.withValue(FlayerInMemoryDefaults()) {
                #expect(throws: CocoaError.self) { try FlayerUITestPageSeed.writeMedia(under: parent) }
                try Data("clip".utf8).write(to: parent.appendingPathComponent(FlayerUITestPageSeed.clipName))
                let layout = try FlayerUITestPageSeed.writeMedia(under: parent)
                _ = try FlayerUITestPageSeed.writeMedia(under: parent)  // a second start over the same tree
                let inside = parent.resolvingSymlinksInPath().path + "/"
                #expect(layout.files.allSatisfy { $0.resolvingSymlinksInPath().path.hasPrefix(inside) && fm.fileExists(atPath: $0.path) })

                let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
                let coordinator = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false),
                    playlist: PlaylistStore(fileURL: root.appendingPathComponent("playlist.json"), defaults: FlayerInMemoryDefaults()),
                    library: library, commandDefaults: FlayerInMemoryDefaults())
                let session = FlayerSession(controller: coordinator)
                let preferences = FlayerPreferencesStore(fileURL: root.appendingPathComponent("settings.json"))
                preferences.attach(to: session)
                try await FlayerUITestPageSeed.install(into: session, preferences: preferences, layout: layout, probeWait: .seconds(1))

                let model = session.home.model.model
                #expect(model.hero != nil && !model.continueWatching.isEmpty)
                let names = model.allTitles.map(\.displayTitle)
                for invented in ["时轨之门", "雾港的回声", "晴空物语", "星环战记"] { #expect(names.contains { $0.hasPrefix(invented) }) }
                let series = try #require(model.allTitles.first { $0.displayTitle == FlayerUITestPageSeed.seriesTitle })
                #expect(series.items.count > 1)
                #expect(preferences.value.allowsLocal(.cinema))
                #expect(!session.cinema.sources.isEmpty && !session.cinema.snapshot.allTitles.isEmpty)
                #expect(session.snapshotVodPage != nil)

                // The NAS: one local volume, a folder that opens, and no drive or server to connect to.
                let browser = session.driveBrowser
                #expect(browser.volumes == [layout.library] && browser.driveRows.isEmpty)
                #expect(preferences.value.webDAVServers.isEmpty && preferences.value.mediaServers.isEmpty)
                #expect(browser.services?.art === session.driveArt, "its folders take their pictures from the library, as in the application")
                browser.selectVolume(layout.library)
                try await waitFor { !browser.files.isEmpty }
                let folder = try #require(browser.files.first { $0.kind == .folder })
                browser.activate(folder)
                try await waitFor { browser.path.count == 2 && !browser.files.isEmpty }
                #expect(browser.files.allSatisfy { $0.url.isFileURL })

                for page in FlayerUITestOptions.Page.allCases {
                    FlayerUITestPageSeed.show(page, in: session)
                    #expect((session.ui.navigation.route.titleKey != nil) == (page == .detail))
                }
                #expect(!FlayerSnapshotMode.isActive)
                await coordinator.shutdown()
                library.close()
            }
        }
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(25)) }
        #expect(condition())
    }
}
