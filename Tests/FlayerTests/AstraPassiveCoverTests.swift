import Foundation
import Testing
@testable import Flayer

@Suite("Astra passive cover resolution")
struct AstraPassiveCoverTests {
    private final class Drive: RemoteDriveResolving, @unchecked Sendable {
        private let lock = NSLock()
        private var active = 0
        var activeCalls: Int { lock.withLock { active } }
        let emptyBody: Bool
        init(emptyBody: Bool) { self.emptyBody = emptyBody }
        func owns(_ candidate: URL) -> Bool { true }
        func driveID(of candidate: URL) -> String? { "fixture" }
        func resolve(_ source: MediaSource) async throws -> MediaSource {
            lock.withLock { active += 1 }
            throw URLError(.notConnectedToInternet)
        }
        func resolveForPreviewIfReady(_ source: MediaSource) async throws -> MediaSource? {
            if emptyBody { throw DriveFileBodyFailure(isQuarkFS: true, quarkFSVersion: "1.1.0") }
            return nil
        }
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), arguments: [true, false])
    func passiveSamplerDistinguishesUnavailableFromNoDataWithoutActiveResolve(_ empty: Bool) async throws {
        let drive = Drive(emptyBody: empty)
        let url = try #require(URL(string: "https://fixture.invalid/not-fetched.mkv"))
        let result = await PosterFrameSampler.chooseRemoteDetailed(from: MediaSource(url: url, kind: .url), drives: drive,
                                                                 allowMetered: true)
        #expect(result.failure == (empty ? .noData : .unavailable))
        #expect(result.bytesRead == 0 && drive.activeCalls == 0)
    }
}
