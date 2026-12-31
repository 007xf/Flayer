import Foundation
import Testing
@testable import Flayer

/// The URL admission tests use a recording closure, not a network endpoint. Tests
/// of the default fetch closures use a schemeless URL or a pre-cancelled task.
@MainActor @Suite(.serialized)
struct LiveMetadataBoundaryTests {
    private actor Calls {
        private(set) var addresses: [URL] = []
        func receive(_ url: URL) -> Data { addresses.append(url); return Data() }
    }

    @Test func coverChecksSchemePortIdentityAndHostBeforeFetching() async throws {
        let calls = Calls()
        let safe = try #require(URL(string: "https://artwork.example.org/room.jpg"))
        var userInfo = try #require(URLComponents(url: safe, resolvingAgainstBaseURL: false))
        userInfo.user = "fixture"
        userInfo.password = String(repeating: "x", count: 3)
        let denied = try [
            "http://artwork.example.org/room.jpg", "https://artwork.example.org:8443/",
            "https://localhost/", "https://127.0.0.1/", "https://198.18.0.1/",
            "https://10.0.0.1/", "https://[2001:db8::1]/", "https://artwork.local/"
        ].map { raw in try #require(URL(string: raw)) } + [try #require(userInfo.url)]
        for address in denied {
            _ = await LiveRoomPicture.coverJPEG(address, fetch: { await calls.receive($0) })
        }
        let deniedCalls = await calls.addresses
        #expect(deniedCalls.isEmpty)

        let tls = try #require(URL(string: "https://artwork.example.org:443/room.jpg"))
        for address in [safe, tls] {
            _ = await LiveRoomPicture.coverJPEG(address, fetch: { await calls.receive($0) })
        }
        let allowedCalls = await calls.addresses
        #expect(allowedCalls == [safe, tls])
    }

    @Test func defaultClosuresRejectMissingOrigin() async throws {
        let missingOrigin = try #require(URL(string: "room.jpg"))
        let nameFetch = LiveRoomStreamer().fetch
        await #expect(throws: VodClientError.unsupportedEndpoint) {
            _ = try await nameFetch(URLRequest(url: missingOrigin), 64 * 1024)
        }
        await #expect(throws: VodClientError.unsupportedEndpoint) {
            _ = try await LiveRoomPicture.fetch(missingOrigin)
        }
    }

    @Test func defaultClosuresObserveCancellationBeforeTransfer() async throws {
        // Numeric TEST-NET address; no hostname needs resolution. Cancel inside
        // the child before calling either closure, not in a race with its start.
        let url = try #require(URL(string: "https://192.0.2.1/fixture"))
        let nameFetch = LiveRoomStreamer().fetch
        let name = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await nameFetch(URLRequest(url: url), 64 * 1024)
        }
        let cover = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await LiveRoomPicture.fetch(url)
        }
        await #expect(throws: CancellationError.self) { _ = try await name.value }
        await #expect(throws: CancellationError.self) { _ = try await cover.value }
    }
}
