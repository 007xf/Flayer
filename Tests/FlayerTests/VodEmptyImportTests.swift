import Foundation
import Testing
@testable import Flayer

struct VodEmptyImportTests {
    @Test func emptyBareArrayIsNotAnImportEnvelope() throws {
        #expect(throws: VodSupplyError.invalidConfig) {
            _ = try VodTVBoxImport.parse(Data("[]".utf8))
        }
        let manifest = try VodTVBoxImport.parse(Data(#"{"sites":[]}"#.utf8))
        #expect(manifest.accepted.isEmpty)
    }
}
