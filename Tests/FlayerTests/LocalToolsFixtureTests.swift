import AppKit
import Foundation
import Testing
@testable import Flayer

/// Building and laying out every local-tools render surface creates no back-end object and opens no utility window (task-split 1.7,
/// spec-local-tools 11.1): the fixtures hand plain values to the views.
@Suite("Local tools fixtures", .serialized)
@MainActor struct LocalToolsFixtureTests {
    private var surfaceNames: [String] { FlayerRenderExpected.localTools + ["panel-online-subtitles-results", "panel-online-subtitles-error"] }

    @Test func everyLocalToolsSurfaceIsRegistered() {
        let names = Set(FlayerRenderSurfaces.all.map(\.name))
        for name in surfaceNames { #expect(names.contains(name), "missing surface \(name)") }
    }

    @Test func theNewFixturesAreRegisteredAtTheExactLimitAndNoEligibleGroupStates() {
        #expect(surfaceNames.contains("sheet-smart-playlist-condition-limit"))
        #expect(surfaceNames.contains("panel-episode-patterns-no-eligible-group"))
        let editor = SmartPlaylistRuleEditorFixture.atLimit
        #expect(SmartPlaylistDraftRules.nodeCount(editor.draft) == 32)
        #expect(!SmartPlaylistDraftRules.canAddCondition(editor.draft))
        #expect(!SmartPlaylistDraftRules.canAddGroup(editor.draft))
        #expect(editor.issues.isEmpty)
        let patterns = EpisodePatternsFixture.noEligibleGroup
        #expect(patterns.groups.isEmpty && patterns.rows.isEmpty && patterns.selected.isEmpty)
    }

    @Test func everyLocalToolsFixtureBuildsNoBackEndObjectAndOpensNoWindow() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-render-localtools-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: work)
        let inMemory = FlayerInMemoryDefaults()
        let windowsBefore = FlayerUtilityWindows.visibleTestIdentifiers
        try FlayerUITestEnvironment.$renderRoot.withValue(root) {
            try FlayerUITestEnvironment.$renderDefaults.withValue(inMemory) {
                let preferences = FlayerPreferencesStore(fileURL: FlayerPreferencesStore.fileURL)
                try FlayerPreferencesStore.$scopedStore.withValue(preferences) {
                    let fixture = try FlayerRenderFixture(work: work)
                    defer { fixture.library.close() }
                    for name in surfaceNames {
                        let surface = try #require(FlayerRenderSurfaces.all.first { $0.name == name }, "\(name)")
                        let env = FlayerRenderEnv(fixture: fixture, options: FlayerRenderOptions(), appearance: .light, frame: nil, size: surface.size)
                        let built = try surface.build(env)
                        built.view.frame = NSRect(origin: .zero, size: built.size ?? surface.size)
                        built.view.layoutSubtreeIfNeeded()
                        let session = try fixture.homeFixture().session
                        for candidate in [session, fixture.session] {
                            #expect(!candidate.hasVodLoaded, "\(name): no 影视 store")
                            #expect(!candidate.hasCinemaLoaded, "\(name): no cinema service")
                            #expect(candidate.offlineIfLoaded == nil, "\(name): no offline controller")
                        }
                    }
                }
            }
        }
        #expect(FlayerUtilityWindows.visibleTestIdentifiers == windowsBefore, "rendering opens no utility window")
        #expect(FlayerUtilityWindows.visibleTestIdentifiers.isEmpty)
    }
}
