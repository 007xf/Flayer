import AppKit
import Foundation
import Testing
@testable import Flayer

@Suite("Library tools fixtures")
@MainActor
struct LibraryToolsFixtureTests {
    /// Every render fixture of the library tools lays out its view, and none of them builds a back-end object: no 影视 store, no cinema
    /// service, no offline controller (library-tools 11.1, task-split 1.7). Gated like the other render tests (FLAYER_RENDER_UI_TEST=1).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_RENDER_UI_TEST"] == "1"))
    func everyFixtureLaysOutAndBuildsNoBackendObject() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-render-library-tools-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: work)
        let inMemory = FlayerInMemoryDefaults()
        try FlayerUITestEnvironment.$renderRoot.withValue(root) {
            try FlayerUITestEnvironment.$renderDefaults.withValue(inMemory) {
                let preferences = FlayerPreferencesStore(fileURL: FlayerPreferencesStore.fileURL)
                try FlayerPreferencesStore.$scopedStore.withValue(preferences) {
                    let fixture = try FlayerRenderFixture(work: work)
                    defer { fixture.library.close() }
                    let surfaces = FlayerRenderSurfaces.libraryTools
                    #expect(surfaces.map(\.name) == FlayerRenderExpected.libraryTools, "the group registers exactly the expected names, in order")
                    #expect(Set(surfaces.map(\.name)).count == surfaces.count, "every name is unique")
                    for surface in surfaces {
                        let env = FlayerRenderEnv(fixture: fixture, options: FlayerRenderOptions(), appearance: .light, frame: nil, size: surface.size)
                        let built = try surface.build(env)
                        built.view.frame = NSRect(origin: .zero, size: built.size ?? surface.size)
                        built.view.layoutSubtreeIfNeeded()
                        let home = try fixture.homeFixture().session
                        for (label, session) in [("main", fixture.session), ("home", home)] {
                            #expect(!session.hasVodLoaded, "\(surface.name): \(label) session has no 影视 store")
                            #expect(!session.hasCinemaLoaded, "\(surface.name): \(label) session has no cinema service")
                            #expect(session.offlineIfLoaded == nil, "\(surface.name): \(label) session has no offline controller")
                        }
                    }
                }
            }
        }
    }
}
