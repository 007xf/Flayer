import Foundation
import Network
#if DEBUG
import os
#endif

/// Production relays always bind an OS-assigned loopback port. Debug test runners
/// can request bounded ports, without changing the endpoint type or DNS/relay policy.
enum RelayListenPort {
    enum Role { case audio, poster }
    static func next(_ role: Role) throws -> NWEndpoint.Port {
        #if DEBUG
        guard let opt = ProcessInfo.processInfo.environment["FLAYER_TEST_BOUNDED_RELAYS"] else { return .any }
        return try select(role, option: opt, isTest: FlayerStorageLocations.isTestProcess)
        #else
        return .any
        #endif
    }
    #if DEBUG
    private static let audio = OSAllocatedUnfairLock(initialState: UInt16(0))
    private static let poster = OSAllocatedUnfairLock(initialState: UInt16(0))
    static func select(_ role: Role, option: String?, isTest: Bool) throws -> NWEndpoint.Port {
        guard let option else { return .any }
        guard isTest, option == "1" else { throw POSIXError(.EPERM) }
        let (base, cursor): (UInt16, OSAllocatedUnfairLock<UInt16>) =
            role == .audio ? (18_020, audio) : (18_180, poster)
        let port = cursor.withLock { i in defer { i = (i + 1) % 128 }; return base + i }
        guard let value = NWEndpoint.Port(rawValue: port) else { throw POSIXError(.EINVAL) }
        return value
    }
    #endif
}
