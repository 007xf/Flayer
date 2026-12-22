import Foundation
import Testing
@testable import Flayer

@Suite("Unified search wiring")
struct UnifiedSearchWiringTests {
    private func overlay() throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Sources/Flayer/Flayer/Overlays/MediaSearchView.swift"), encoding: .utf8)
    }

    @Test func libraryIsNotConvertedAndScoredInsideTheViewUpdate() throws {
        let source = try overlay()
        let view = try #require(source.range(of: "struct MediaSearchView: View"))
        #expect(!source[view.upperBound...].contains("MediaSearchRules.matchScore(query: query, title:"))
    }

    @Test func onlineRowsDoNotTreatTheLastTextAloneAsProofOfSearch() throws {
        let source = try overlay()
        #expect(!source.contains("else if store.lastSubmittedQuery == query {"))
    }
}
