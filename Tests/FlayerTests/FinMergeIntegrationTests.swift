import Testing
@testable import Flayer

#if DEBUG
@MainActor @Suite("Final merge: playback and preferences", .serialized)
struct FinMergeIntegrationTests {
    @Test func programmeMarkersAndSourceReopensKeepDistinctClocks() async throws {
        try await FinBVodTests().p2SeriesMarksStayOnProgrammeClockAcrossDifferentBreaks()
        for path in ["engine", "advanced", "route"] {
            try await FinAPlaybackTests().reopenUsesSourceClock(path)
        }
    }

    @Test(arguments: ["open", "seek", "close"])
    func stoppedPacketsSurviveOrdinaryNavigation(_ action: String) async throws {
        try await FinAPlaybackTests().finishingPackets(action)
    }

    @Test func importedOptOutClosesTheLivePanelAndClearsUndo() async throws {
        try await FinBVodTests().exerciseMergedPreferenceImport()
    }
}
#endif
