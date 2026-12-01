import Foundation
import Testing
@testable import Flayer

struct SubtitleOpenDecisionTests {
    @Test func explicitSubtitleWinsAndOtherSidecarsAreAddedUnselected() {
        let explicit = sidecar("Fixture.en.srt")
        let other = sidecar("Fixture.chs.srt.txt")
        let loaded = sidecar("Fixture.cht.ass")
        let stagedExplicit = file("Staging/Fixture.en.srt")
        let decision = PlaybackCoordinator.subtitleOpenDecision(isCurrentOpen: true, userChoseSubtitle: false,
            explicitSubtitles: [explicit.url], loadedSourceSubtitle: stagedExplicit,
            matchingSidecars: [explicit, other, loaded], loadedSidecars: [loaded],
            languages: ["zh", "en"], interfaceLanguage: "zh-Hant")

        #expect(decision.selection == .explicit(stagedExplicit))
        #expect(decision.sidecarsToAddUnselected.map(\.url) == [other.url])
    }

    @Test func lastAttachmentRequestedAsSelectedTakesPrecedence() {
        let source = file("Source.srt")
        let first = file("First.srt")
        let last = file("Last.srt")
        let unselected = file("Unselected.srt")
        let decision = PlaybackCoordinator.subtitleOpenDecision(isCurrentOpen: true, userChoseSubtitle: false,
            explicitSubtitles: [source, first, last, unselected], loadedSourceSubtitle: source,
            loadedAttachments: [.init(url: first, requestedSelection: true), .init(url: last, requestedSelection: true),
                                .init(url: unselected, requestedSelection: false)],
            languages: ["en"], interfaceLanguage: "en")

        #expect(decision.selection == .explicit(last))
    }

    @Test func choiceDuringOpenPreventsSelectionAndStillAddsSidecars() {
        let explicit = file("Requested.srt")
        let loaded = sidecar("Fixture.en.ass")
        let other = sidecar("Fixture.cht.srt.txt")
        let decision = PlaybackCoordinator.subtitleOpenDecision(isCurrentOpen: true, userChoseSubtitle: true,
            explicitSubtitles: [explicit], loadedSourceSubtitle: explicit,
            matchingSidecars: [other], loadedSidecars: [loaded], existingTracks: [embedded(id: 1, language: "en")],
            languages: ["en"], interfaceLanguage: "en")

        #expect(decision.selection == nil)
        #expect(decision.sidecarsToAddUnselected.map(\.url) == [other.url])
    }

    @Test func loadedSidecarReplacesTheEmbeddedDefault() {
        let source = sidecar("Fixture.ja.srt.txt")
        let loaded = DiscoveredSubtitle(url: file("Staging/Fixture.ja.srt"), candidate: source.candidate)
        let defaultTrack = embedded(id: 1, language: "en", selected: true, isDefault: true)
        let decision = PlaybackCoordinator.subtitleOpenDecision(isCurrentOpen: true, userChoseSubtitle: false,
            loadedSidecars: [loaded], existingTracks: [defaultTrack], languages: ["en"], interfaceLanguage: "en")

        #expect(decision.selection == .sidecar(loaded.url))
        #expect(decision.sidecarsToAddUnselected.isEmpty)
    }

    @Test func noSidecarsKeepsTheEmbeddedDefaultOrUsesTheLanguagePreference() {
        let english = embedded(id: 1, language: "en")
        let chinese = embedded(id: 2, language: "zh")
        let defaultTrack = embedded(id: 1, language: "en", selected: true, isDefault: true)
        let selected = PlaybackCoordinator.subtitleOpenDecision(isCurrentOpen: true, userChoseSubtitle: false,
            existingTracks: [defaultTrack, chinese], languages: ["zh", "en"], interfaceLanguage: "en")
        let unselected = PlaybackCoordinator.subtitleOpenDecision(isCurrentOpen: true, userChoseSubtitle: false,
            existingTracks: [english, chinese], languages: ["zh", "en"], interfaceLanguage: "en")

        #expect(selected.selection == nil)
        #expect(selected.sidecarsToAddUnselected.isEmpty)
        #expect(unselected.selection == .existingTrack(chinese.id))
        #expect(unselected.sidecarsToAddUnselected.isEmpty)
    }

    @Test func supersededOpenDoesNotAttachOrSelectSidecars() {
        let explicit = file("Requested.srt")
        let loaded = sidecar("Fixture.en.ass")
        let other = sidecar("Fixture.cht.srt.txt")
        let decision = PlaybackCoordinator.subtitleOpenDecision(isCurrentOpen: false, userChoseSubtitle: false,
            explicitSubtitles: [explicit], loadedSourceSubtitle: explicit, matchingSidecars: [other], loadedSidecars: [loaded],
            languages: ["en"], interfaceLanguage: "en")

        #expect(decision.selection == nil)
        #expect(decision.sidecarsToAddUnselected.isEmpty)
    }

    private func file(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("SubtitleOpenDecisionTests").appendingPathComponent(name)
    }

    private func sidecar(_ name: String) -> DiscoveredSubtitle {
        let url = file(name)
        return .init(url: url, candidate: .init(url: url, score: 90))
    }

    private func embedded(id: Int, language: String, selected: Bool = false, isDefault: Bool = false) -> MPVTrack {
        .init(id: id, kind: "sub", title: "", language: language, codec: "subrip", selected: selected, external: false,
              isDefault: isDefault, forced: false, ffIndex: nil, externalFilename: nil, width: nil, height: nil, channels: nil)
    }
}
