import Foundation
import Testing
@testable import Flayer

/// Drives the real live reconnect loop (`recoverLive`) with a scripted room resolution. The recovery
/// episode starts with five spent room resolutions and a deadline 30 s away, so after one resolution
/// attempt the back-off (30 s) reaches the deadline: the loop ends at its retry limit without waiting
/// or sleeping. A resolution error that ends the reconnect (offline, login, DRM, region) must still end it
/// when it carries the browser cookie failure; only other errors keep the loop going.
@Suite("Live reconnect with an unreadable browser cookie store", .serialized)
@MainActor struct LiveReconnectCookieFailureTests {
    private static let libmpv = MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }
    private static let retryLimitMessage = FL("近期直播重试次数已达上限，请稍后重试")

    private struct Rig {
        let coordinator: PlaybackCoordinator
        let folder: URL
        let resolutions: Counter
    }
    @MainActor private final class Counter { var value = 0 }

    private static func rig(script: @escaping @MainActor (Int) -> NativeLiveError) throws -> Rig {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-reconnect-cookie-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let coordinator = PlaybackCoordinator(configuration: .init(audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json"), persistHistory: false),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")), commandDefaults: TemporaryDefaults.make())
        let page = URL(string: "https://live.example.com/stream")!
        // The only line has expired, so recovery has nothing to retry and must resolve the room.
        let line = LiveStreamCandidate(id: "fixture.line", variantID: "fixture", label: "720p", url: URL(string: "https://cdn.example.com/a.m3u8")!,
                                       transport: .hls, lineID: "line", expiresAt: Date().addingTimeInterval(-60), height: 720)
        let room = LiveRoomInfo(platform: .init(id: "generic", displayName: "Fixture", brandColorHex: 0), roomID: "1", pageURL: page, title: "Fixture")
        let resolution = LiveRoomResolution(room: room, candidates: [line], selected: line, warnings: [], resolvedAt: Date(),
                                            timing: .init(roomSeconds: 0, streamSeconds: 0, probeSeconds: 0))
        var budget = LiveRetryBudget()
        for _ in 0..<5 { _ = budget.nextDelay() }
        let core = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .software))
        coordinator.installLiveRecoveryFixtureForTesting(core: core, original: MediaSource(url: page, kind: .url), resolution: resolution,
                                                         retryBudget: budget, deadline: Date().addingTimeInterval(30))
        let counter = Counter()
        coordinator.liveRecoveryResolveOverride = { _ in counter.value += 1; throw script(counter.value) }
        return Rig(coordinator: coordinator, folder: folder, resolutions: counter)
    }

    /// The messages announced so far (the stream is read up to a marker emitted afterwards).
    private static func notices(_ coordinator: PlaybackCoordinator) async -> [String] {
        let end = "fixture end"
        coordinator.announceMessage(end, symbol: nil)
        var texts: [String] = []
        for await event in coordinator.events {
            if event == .message(end, symbol: nil) { break }
            if case .message(let text, _) = event { texts.append(text) }
        }
        return texts
    }

    private static func cookieError(_ category: FlayerError.Category, _ message: String) -> NativeLiveError {
        var error = NativeLiveError(category, message)
        error.browserCookieReadFailure = .keychainAccess
        return error
    }

    @Test(.enabled(if: libmpv), arguments: [FlayerError.Category.liveOffline, .liveLoginRequired, .drmProtected, .liveRegionBlocked])
    func aTerminalAnswerCarryingTheCookieFailureEndsTheReconnectWithItsOwnMessage(category: FlayerError.Category) async throws {
        let rig = try Self.rig { _ in Self.cookieError(category, "fixture terminal answer") }
        defer { rig.coordinator.close(); try? FileManager.default.removeItem(at: rig.folder) }
        var thrown: Error?
        do { try await rig.coordinator.recoverLive(token: rig.coordinator.generation, refreshOnly: false) } catch { thrown = error }
        let error = try #require(thrown as? NativeLiveError, "The reconnect ends with the resolution's own error, not \(String(describing: thrown))")
        #expect(error.category == category && error.message == "fixture terminal answer")
        #expect(error.flayerError.message != Self.retryLimitMessage)
        #expect(rig.resolutions.value == 1)
        #expect(await Self.notices(rig.coordinator) == [BrowserCookieReadFailure.keychainAccess.message], "The cookie notice is shown once")
    }

    @Test(.enabled(if: libmpv))
    func closingDuringResolutionCannotPublishItsLateFailureToTheNextGeneration() async throws {
        let rig = try Self.rig { _ in NativeLiveError(.network, "unused") }
        defer { rig.coordinator.close(); try? FileManager.default.removeItem(at: rig.folder) }
        let (entered, report) = AsyncStream<Void>.makeStream()
        let (release, unblock) = AsyncStream<Void>.makeStream()
        rig.coordinator.liveRecoveryResolveOverride = { _ in
            report.yield(); report.finish()
            for await _ in release { break }
            throw NativeLiveError(.liveOffline, "late result from the closed room")
        }
        let token = rig.coordinator.generation
        let task = Task { try await rig.coordinator.recoverLive(token: token, refreshOnly: false) }
        for await _ in entered { break }
        rig.coordinator.close()
        unblock.yield(); unblock.finish()
        do { try await task.value; Issue.record("A closed generation must cancel") } catch is CancellationError { }
        #expect(rig.coordinator.model.phase == .idle)
        #expect(rig.coordinator.model.live == nil)
    }

    @Test(.enabled(if: libmpv))
    func anotherErrorCarryingTheCookieFailureKeepsTheReconnectGoing() async throws {
        let rig = try Self.rig { _ in Self.cookieError(.network, "fixture transient failure") }
        defer { rig.coordinator.close(); try? FileManager.default.removeItem(at: rig.folder) }
        var thrown: Error?
        do { try await rig.coordinator.recoverLive(token: rig.coordinator.generation, refreshOnly: false) } catch { thrown = error }
        // The loop went on past the failed resolution and ended at its own retry limit.
        let error = try #require(thrown as? FlayerError, "The reconnect ends at its retry limit, not with the resolution's error: \(String(describing: thrown))")
        #expect(error.message == Self.retryLimitMessage)
        #expect(rig.resolutions.value == 1)
        #expect(await Self.notices(rig.coordinator) == [BrowserCookieReadFailure.keychainAccess.message], "The cookie notice is shown once")
    }
}
