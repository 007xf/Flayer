import Foundation
import Testing
@testable import Flayer

@Suite("影视 player error texts")
struct VodPlayerErrorTextTests {
    static let all: [VodPlayerError] = [.disabled, .invalidTitle, .invalidMarkers, .invalidRate, .invalidDocument, .unsupportedVersion,
                                                .limitExceeded, .storageUnavailable, .invalidRule, .notVodPlayback, .effectsUnavailable,
                                                .incompatiblePictureMode]

    @Test func theTwelveCasesAreAllListedAndNoTwoShareAText() {
        #expect(Set(Self.all.map(\.rawValue)).count == 12)
        #expect(Set(Self.all.map { VodPlayerErrorText.message($0, context: .playback) }).count == 12)
    }

    @Test(arguments: VodPlayerErrorTextTests.all) func everyCaseHasAText(error: VodPlayerError) {
        #expect(!VodPlayerErrorText.message(error, context: .playback).isEmpty)
    }

    @Test func everyTextIsInTheEnglishTable() throws {
        let table = try #require(try FlayerLocalizationTests.localizationFile()["strings"] as? [String: String])
        // The keys of the tables are the Chinese source texts: read them in Chinese whatever language the machine runs in.
        FlayerL10n.$override.withValue(.zhHans) {
            for context in [VodPlayerErrorText.Context.playback, .markers, .transfer] {
                for error in Self.all {
                    let text = VodPlayerErrorText.message(error, context: context)
                    #expect(table[text] != nil, "no English entry for \(text)")
                }
            }
        }
    }

    @Test func onlyTheLimitDependsOnWhereItIsSaid() {
        for error in Self.all where error != .limitExceeded {
            #expect(VodPlayerErrorText.message(error, context: .markers) == VodPlayerErrorText.message(error, context: .playback))
        }
        #expect(VodPlayerErrorText.message(.limitExceeded, context: .markers) == FL("片中段最多 64 段。"))
        #expect(VodPlayerErrorText.message(.limitExceeded, context: .transfer) == FL("超出数量上限。"))
        #expect(VodPlayerErrorText.message(.limitExceeded, context: .playback) == FL("超出数量上限。"))
    }
}
