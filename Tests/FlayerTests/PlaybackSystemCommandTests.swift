import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite("System playback commands while leaving", .serialized, .timeLimit(.minutes(1)))
struct PlaybackSystemCommandTests {
    @MainActor private final class Gate { var allows = false }

    @Test func everyDecodedSystemCommandIsSilentWhileBlockedAndRunsExactlyOnceWhenAllowed() async {
        let gate = Gate(), player = CatalogFixtureController()
        let remote = PlaybackNowPlayingController(commandTarget: player, allowsCommand: { _ in gate.allows })
        let commands: [PlaybackNowPlayingController.Command] = [
            .play, .pause, .toggle, .stop, .skipForward, .skipBackward, .next, .previous,
            .rate(1.75), .position(43.25)
        ]
        let rate = player.model.rate, position = player.model.position
        for command in commands { await remote.enqueue(command).value }
        #expect(player.trace.isEmpty)
        #expect(player.performedCommands.isEmpty)
        #expect(player.seekTargets.isEmpty)
        #expect(player.model.position == position && player.model.rate == rate)

        gate.allows = true
        for command in commands { await remote.enqueue(command).value }
        #expect(player.trace == ["play", "pause", "toggle", "stop", "seek", "seek", "rate", "seek"])
        #expect(player.performedCommands.map(\.rawValue) == ["flayer.play.next", "flayer.play.previous"])
        #expect(player.seekTargets == [.relative(10), .relative(-10), .absolute(43.25)])
        #expect(player.model.position == 43.25 && player.model.rate == 1.75)
    }

    @Test func shippedSessionChecksTheTransitionAfterArrivalAndHomeNextOpensTheQueuedItem() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("system-commands")
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: folder)
        try await FlayerUITestEnvironment.$renderRoot.withValue(root) {
            try await FlayerUITestEnvironment.$renderDefaults.withValue(FlayerInMemoryDefaults()) {
                let prefs = FlayerPreferencesStore(fileURL: root.appendingPathComponent("preferences.json"),
                                                   mediaServerTokens: MemoryMediaServerTokenStore())
                try await FlayerPreferencesStore.$scopedStore.withValue(prefs) {
                    let files = ["时轨之门.png", "星环战记.png", "雾港的回声.png"].map { root.appendingPathComponent($0) } // l10n-ignore
                    for (i, file) in files.enumerated() {
                        try ArtworkTestSupport.png(width: 16, height: 16, seed: i).write(to: file)
                    }
                    let drives = RemoteDriveRegistry()
                    let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"), drives: drives)
                    let queue = PlaylistStore(fileURL: root.appendingPathComponent("queue.json"), preferences: nil, persistHistory: false)
                    let player = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false,
                                                                          persistHistory: false, playbackRangeStorageURL: nil),
                                                     playlist: queue, library: library, installsCommandRuntime: true)
                    player.drives = drives
                    // Do not register global OS targets. This is the same decoded command path as the native callbacks.
                    let remote = PlaybackNowPlayingController(commandTarget: player)
                    let originalHandler = player.commandHandler
                    var received: [String] = []
                    player.commandHandler = { id in received.append(id.rawValue); return true }
                    await remote.enqueue(.previous).value
                    #expect(received == ["flayer.play.previous"]) // No attached session: allowed.

                    let session = FlayerSession(controller: player)
                    session.attachedPreferences = prefs
                    session.ui.roomMove = .entering
                    await remote.enqueue(.previous).value
                    #expect(received == ["flayer.play.previous", "flayer.play.previous"])
                    session.ui.roomMove = nil
                    player.commandHandler = originalHandler
                    queue.load(urls: files)
                    #expect(!session.filmIsHere && player.model.media == nil && queue.currentIndex == 0)

                    let event = AsyncStream<URL>.makeStream(bufferingPolicy: .bufferingNewest(1))
                    let forward = player.onNewItemOpened
                    player.onNewItemOpened = { url in forward?(url); event.continuation.yield(url); event.continuation.finish() }
                    defer { event.continuation.finish() }

                    // No suspension between queuing a command and flipping the state on the main actor.
                    let justBeforeLeaving = remote.enqueue(.next)
                    session.ui.roomMove = .leaving
                    await justBeforeLeaving.value
                    #expect(queue.currentIndex == 0 && player.model.media == nil)

                    let justBeforeArriving = remote.enqueue(.next)
                    session.ui.roomMove = nil
                    await justBeforeArriving.value
                    #expect(queue.currentIndex == 1)
                    if queue.currentIndex == 1 {
                        var iterator = event.stream.makeAsyncIterator()
                        let opened = await iterator.next()
                        #expect(opened == files[1] && player.model.media?.sourceURL == files[1])
                        #expect(session.filmIsHere)
                    }
                    await player.shutdown()
                    library.close()
                }
            }
        }
    }
}
