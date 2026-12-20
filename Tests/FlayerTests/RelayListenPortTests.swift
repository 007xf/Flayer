#if DEBUG
import Foundation
import Network
import Testing
@testable import Flayer

@Suite struct RelayListenPortTests {
    @Test func fixturePortsRequireAnExplicitTestProcessAndStayInSeparateBlocks() throws {
        #expect(try RelayListenPort.select(.audio, option: nil, isTest: false) == .any)
        #expect(throws: POSIXError.self) { try RelayListenPort.select(.poster, option: "1", isTest: false) }
        #expect(throws: POSIXError.self) { try RelayListenPort.select(.audio, option: "19782", isTest: true) }
        var audio = Set<UInt16>(), poster = Set<UInt16>()
        for _ in 0..<128 {
            audio.insert(try RelayListenPort.select(.audio, option: "1", isTest: true).rawValue)
            poster.insert(try RelayListenPort.select(.poster, option: "1", isTest: true).rawValue)
        }
        #expect(audio == Set(UInt16(18_020)..<UInt16(18_148)))
        #expect(poster == Set(UInt16(18_180)..<UInt16(18_308)))
        #expect(audio.isDisjoint(with: poster))
    }
}
#endif
