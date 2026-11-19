import Foundation
import Testing
@testable import Flayer

@Suite("Live startup options are source scoped")
@MainActor struct MPVLiveStartupPolicyTests {
    @Test func confirmedLiveUsesLowLatencyAndLocalRestoresNativeDefaults() async throws {
        let core = try MPVBackend(configuration: .init(audioEnabled: false))
        let policy = MPVLiveStartupPolicy()
        let names = ["cache-pause-initial", "cache-pause-wait", "demuxer-lavf-analyzeduration"]
        do {
            let initial = try await core.propertySnapshot(names)
            try await policy.configure(live: false, core: core)
            #expect(try await core.propertySnapshot(names).values == initial.values)
            try await policy.configure(live: true, core: core)
            #expect(try await core.propertyFlag("cache-pause-initial") == false)
            #expect(abs((try await core.propertyDouble("cache-pause-wait") ?? 0) - 0.2) < 0.00001)
            #expect(abs((try await core.propertyDouble("demuxer-lavf-analyzeduration") ?? 0) - 0.2) < 0.00001)
            try await policy.configure(live: false, core: core)
            let restored = try await core.propertySnapshot(names)
            #expect(initial.values == restored.values)
            try await core.setProperty("cache-pause-wait", double: 3.5)
            try await policy.configure(live: false, core: core)
            #expect(try await core.propertyDouble("cache-pause-wait") == 3.5)
            try await policy.configure(live: true, core: core)
            #expect(abs((try await core.propertyDouble("cache-pause-wait") ?? 0) - 0.2) < 0.00001)
            try await policy.configure(live: false, core: core)
            #expect(try await core.propertyDouble("cache-pause-wait") == 3.5)
            policy.clear(); await core.close()
        } catch { policy.clear(); await core.close(); throw error }
    }
}
