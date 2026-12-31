import AppKit
import Foundation
import Observation
import Testing
@testable import Flayer

@Suite("Room picture readback", .serialized)
@MainActor struct PlaybackCoordinatorScreenReadTests {
    @Test func theRealFrameIsReadOffMainAndAnOldOpenCannotDeliverIt() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("room-readback")
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = try await ArtworkTestSupport.makeVideo(at: folder.appendingPathComponent("时轨之门.mkv"), size: "160x120")
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        let coordinator = PlaybackCoordinator(
            configuration: .init(defaultEngine: .mpv, softwareRendering: false, audioEnabled: false,
                                 hardwareDecoding: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")), library: library)
        do {
            #expect(await coordinator.pictureOnScreenAsync() == nil)
            try await coordinator.open(.init(source: .url(movie), autoplay: false, enginePreference: .mpv))
            // Follow the shipped first-frame signal. No window, screenshots, sleeps or estimated frame timing.
            let first = AsyncStream<Void>.makeStream()
            let shown = withObservationTracking {
                coordinator.firstFramePresented
            } onChange: { first.continuation.finish() }
            if !shown { for await _ in first.stream {} }
            try #require(coordinator.firstFramePresented)

            let image = try #require(await coordinator.pictureOnScreenAsync(longestSide: 80))
            #expect(image.width == 80 && image.height == 60)
            let entered = AsyncStream<Bool>.makeStream()
            let release = DispatchSemaphore(value: 0)
            let read = Task {
                defer { entered.continuation.finish() }
                return await coordinator.pictureOnScreenAsync(longestSide: 80) { renderer, width, height in
                    let frame = try renderer.readFrame(width: width, height: height)
                    let isMain = Thread.isMainThread
                    entered.continuation.yield(isMain)
                    if !isMain { release.wait() } // A synchronous regression reports true instead of deadlocking the test.
                    return frame
                }
            }
            var events = entered.stream.makeAsyncIterator()
            let wasMain = await events.next()
            #expect(wasMain == false)
            coordinator.close()
            release.signal()
            #expect(await read.value == nil, "Closing invalidates even a successful read of the previous open.")
            #expect(await coordinator.pictureOnScreenAsync() == nil)
            await coordinator.shutdown(); library.close()
        } catch {
            await coordinator.shutdown(); library.close(); throw error
        }
    }

    @Test func engineSwitchWithArmedAlarmAndLiveLayerStaysHealthyAndResumes() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("engine-switch-live-alarm")
        defer { try? FileManager.default.removeItem(at: folder) }
        // H.264 MP4 plays on both libmpv and AVFoundation.
        let movie = try await ArtworkTestSupport.makeVideo(at: folder.appendingPathComponent("晴空物语.mp4"),
                                                           seconds: 4, size: "160x120", codec: "libx264")
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        let coordinator = PlaybackCoordinator(
            configuration: .init(defaultEngine: .mpv, softwareRendering: false, audioEnabled: false,
                                 hardwareDecoding: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")), library: library)
        func awaitAlarmState(_ target: Bool, on layer: MPVVideoLayer, timeoutSeconds: Double = 10) async -> Bool {
            let stream = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
            layer.setAlarmStateObserver { stream.continuation.yield($0) }
            defer { layer.setAlarmStateObserver(nil); stream.continuation.finish() }
            if layer.isAlarmArmed == target { return true }
            return await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    for await value in stream.stream where value == target { return true }
                    return false
                }
                group.addTask {
                    try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                    return false
                }
                let result = await group.next() ?? false
                group.cancelAll()
                return result
            }
        }
        do {
            try await coordinator.open(.init(source: .url(movie), autoplay: true, enginePreference: .mpv))
            let mpvView = try #require(coordinator.videoView.subviews.compactMap { $0 as? MPVVideoView }.first)
            let mpvLayer = mpvView.videoLayer
            let core = try #require(coordinator.mpv)
            try await core.setProperty("video-sync", string: "audio")
            try await core.setProperty("video-timing-offset", double: 0.15)
            try await core.setProperty("loop-file", string: "inf")
            try await core.setRate(0.5)
            mpvLayer.contentsScale = 1
            mpvLayer.bounds = CGRect(x: 0, y: 0, width: 160, height: 120)

            // Wait until the live shipped MPVVideoLayer has an armed presentation alarm. The alarm rings once and may ring
            // between the event and this line, so take a moment at which it is read as armed right here, with nothing awaited after it.
            var armedBeforeSwitch = mpvLayer.isAlarmArmed
            let deadline = ContinuousClock.now + .seconds(10)
            while !armedBeforeSwitch, ContinuousClock.now < deadline, await awaitAlarmState(true, on: mpvLayer) {
                armedBeforeSwitch = mpvLayer.isAlarmArmed
            }
            try #require(armedBeforeSwitch, "expected an armed presentation alarm before engine switch")

            // Switch to AVFoundation while the alarm is armed and the layer is live.
            try await coordinator.switchEngine(.avfoundation)
            #expect(coordinator.model.engine == .avfoundation)
            #expect(mpvView.isHidden)
            #expect((await core.playbackSnapshot()).nativeIdle == true)
            #expect(await coordinator.pictureOnScreenAsync() == nil)

            // The armed alarm must settle and disarm cleanly on the idle warm core without re-arming or wedging CGL.
            let disarmed = await awaitAlarmState(false, on: mpvLayer)
            #expect(disarmed && !mpvLayer.isAlarmArmed, "alarm must disarm cleanly after switching to AVFoundation")
            for _ in 0..<2 {
                await withCheckedContinuation { c in mpvLayer.renderer.displayQueue.async { c.resume() } }
            }
            #expect(!mpvLayer.isAlarmArmed, "idle warm core must not re-arm the alarm after it fires")
            let idleTiming = mpvLayer.renderer.displayTiming()
            #expect(idleTiming.wait == 0 && !mpvLayer.renderer.needsFrame(),
                    "idle warm core must have no queued frame and zero wait after switching to AVFoundation")

            // Switch back to mpv: the same live layer resumes playback and armed scheduling.
            try await coordinator.switchEngine(.mpv)
            #expect(coordinator.model.engine == .mpv)
            #expect(!mpvView.isHidden)
            let first = AsyncStream<Void>.makeStream()
            let shown = withObservationTracking {
                coordinator.firstFramePresented
            } onChange: { first.continuation.finish() }
            if !shown { for await _ in first.stream {} }
            try #require(coordinator.firstFramePresented)
            let resumedImage = try #require(await coordinator.pictureOnScreenAsync(longestSide: 80))
            #expect(resumedImage.width == 80 && resumedImage.height == 60)

            let armedAfterReturn = await awaitAlarmState(true, on: mpvLayer)
            #expect(armedAfterReturn, "switching back to mpv must resume presentation alarms on the live layer")
            await coordinator.shutdown()
            #expect(!mpvLayer.isAlarmArmed, "shutdown must disarm any armed alarm on retirement")
            library.close()
        } catch {
            await coordinator.shutdown(); library.close(); throw error
        }
    }
}
