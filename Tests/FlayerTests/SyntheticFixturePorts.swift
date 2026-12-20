import Foundation
import Network
import os

/// Optional small, explicit port blocks for runners that deny external traffic and
/// do not permit arbitrary localhost services. No application code uses these ports.
enum SyntheticFixturePorts {
    private static let cursor = OSAllocatedUnfairLock(initialState: UInt16(0))
    static func nextFramePort() -> NWEndpoint.Port {
        guard ProcessInfo.processInfo.environment["FLAYER_TEST_FIXED_FRAME_PORTS"] == "1" else { return .any }
        let value = cursor.withLock { i in defer { i = (i + 1) % 96 }; return UInt16(17_640) + i }
        return NWEndpoint.Port(rawValue: value)!
    }
    private static let proxyCursor = OSAllocatedUnfairLock(initialState: UInt16(0))
    static func nextIndependentProxy() -> NWEndpoint.Port {
        guard ProcessInfo.processInfo.environment["FLAYER_TEST_BOUNDED_RELAYS"] == "1" else { return .any }
        let number = proxyCursor.withLock { i in defer { i = (i + 1) % 32 }; return UInt16(19_783) + i }
        return NWEndpoint.Port(rawValue: number)!
    }
    static var fixedTransportPorts: Bool { ProcessInfo.processInfo.environment["FLAYER_TEST_FIXED_TRANSPORT_PORTS"] == "1" }
}
