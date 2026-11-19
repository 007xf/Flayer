import AppKit
import Foundation
import Testing
@testable import Flayer

@Suite("Atomic advanced media properties", .serialized)
struct AdvancedMediaTransactionTests {
    @Test func failedBatchRestoresScalarAndActualFilterGraph() async throws {
        let core = try MPVBackend(configuration: .init(audioEnabled: false, frameWidth: 160, frameHeight: 90))
        do {
            try await core.setVolume(38); try await core.setRate(1.25)
            try await core.setProperty("af", string: "lavfi=[volume=0.5]")
            let before = try await core.propertySnapshot(["volume", "speed", "af", "deinterlace"])
            do {
                _ = try await core.applyPropertyTransaction([
                    .number("volume", 72), .number("speed", 1.5),
                    .string("af", "lavfi=[volume=0.8]"), .string("deinterlace", "invalid-mode")
                ], expectedGeneration: before.generation, namespace: UUID().uuidString,
                   domain: "audio", revision: 1, fence: .init())
                Issue.record("Invalid native choice must fail the complete batch")
            } catch is MPVBackendError {}
            let after = try await core.propertySnapshot(["volume", "speed", "af", "deinterlace"])
            #expect(after.values == before.values)
            await core.close()
        } catch { await core.close(); throw error }
    }

    @Test func cancelledAndOlderRevisionsCannotMutateNativeProperties() async throws {
        let core = try MPVBackend(configuration: .init(audioEnabled: false, frameWidth: 160, frameHeight: 90))
        do {
            let namespace = UUID().uuidString
            let token = try await core.propertySnapshot([]).generation
            let cancelled = MPVPropertyTransactionFence(); cancelled.cancel()
            do {
                _ = try await core.applyPropertyTransaction([.number("volume", 12)], expectedGeneration: token,
                    namespace: namespace, domain: "audio", revision: 1, fence: cancelled)
                Issue.record("Cancelled fence accepted")
            } catch is CancellationError {}
            _ = try await core.applyPropertyTransaction([.number("volume", 45), .number("speed", 1.2)],
                expectedGeneration: token, namespace: namespace, domain: "audio", revision: 3, fence: .init())
            do {
                _ = try await core.applyPropertyTransaction([.number("volume", 99)], expectedGeneration: token,
                    namespace: namespace, domain: "audio", revision: 2, fence: .init())
                Issue.record("Stale revision accepted")
            } catch MPVBackendError.superseded {}
            let task = Task {
                try await core.applyPropertyTransaction([.number("volume", 77)], expectedGeneration: token,
                    namespace: namespace, domain: "audio", revision: 4, fence: .init())
            }
            task.cancel()
            do { _ = try await task.value; Issue.record("Cancelled Swift task accepted") }
            catch is CancellationError {}
            #expect(try await core.propertyDouble("volume") == 45)
            #expect(try await core.propertyDouble("speed") == 1.2)
            await core.close()
        } catch { await core.close(); throw error }
    }

    @Test func concurrentBatchesAndSnapshotsNeverExposeMixedPairs() async throws {
        let core = try MPVBackend(configuration: .init(audioEnabled: false, frameWidth: 160, frameHeight: 90))
        do {
            try await core.setVolume(30); try await core.setRate(1)
            let token = try await core.propertySnapshot([]).generation
            let namespace = UUID().uuidString
            let reader = Task {
                for _ in 0..<100 {
                    let state = try await core.propertySnapshot(["volume", "speed"], expectedGeneration: token)
                    let volume = try #require(state.values["volume"]?.double)
                    let speed = try #require(state.values["speed"]?.double)
                    #expect(abs(volume - (30 + (speed - 1) * 100)) < 0.0001)
                    await Task.yield()
                }
            }
            var writers: [Task<Void, Error>] = []
            for index in 1...40 {
                writers.append(Task {
                    do {
                        let result = try await core.applyPropertyTransaction([
                            .number("volume", Double(30 + index)), .number("speed", 1 + Double(index) / 100)
                        ], expectedGeneration: token, namespace: namespace, domain: "pair",
                           revision: UInt64(index), fence: .init())
                        #expect(result.values["volume"]?.double == Double(30 + index))
                        #expect(result.values["speed"]?.double == 1 + Double(index) / 100)
                    } catch MPVBackendError.superseded {}
                })
            }
            for task in writers { try await task.value }
            try await reader.value
            #expect(try await core.propertyDouble("volume") == 70)
            #expect(try await core.propertyDouble("speed") == 1.4)
            await core.close()
        } catch { await core.close(); throw error }
    }

    @Test func sameRevisionReplayCannotReplaceCommittedOrRolledBackValues() async throws {
        let core = try MPVBackend(configuration: .init(audioEnabled: false, frameWidth: 160, frameHeight: 90))
        do {
            let namespace = UUID().uuidString
            let token = try await core.propertySnapshot([]).generation
            let committed: [MPVPropertyMutation] = [.number("volume", 45), .number("speed", 1.2)]
            _ = try await core.applyPropertyTransaction(committed, expectedGeneration: token,
                namespace: namespace, domain: "audio", revision: 10, fence: .init())
            for replay in [committed, [.number("volume", 99), .number("speed", 1.5)]] {
                do {
                    _ = try await core.applyPropertyTransaction(replay, expectedGeneration: token,
                        namespace: namespace, domain: "audio", revision: 10, fence: .init())
                    Issue.record("An already attempted revision must not be replayed")
                } catch MPVBackendError.superseded { }
                #expect(try await core.propertyDouble("volume") == 45)
                #expect(try await core.propertyDouble("speed") == 1.2)
            }
            do {
                _ = try await core.applyPropertyTransaction([.number("volume", 66), .string("deinterlace", "invalid-mode")],
                    expectedGeneration: token, namespace: namespace, domain: "audio", revision: 11, fence: .init())
                Issue.record("Invalid native choice must fail")
            } catch is MPVBackendError { }
            do {
                _ = try await core.applyPropertyTransaction([.number("volume", 77)], expectedGeneration: token,
                    namespace: namespace, domain: "audio", revision: 11, fence: .init())
                Issue.record("A failed revision must not be reused with a new payload")
            } catch MPVBackendError.superseded { }
            #expect(try await core.propertyDouble("volume") == 45)
            _ = try await core.applyPropertyTransaction([.number("volume", 52)], expectedGeneration: token,
                namespace: namespace, domain: "audio", revision: 12, fence: .init())
            #expect(try await core.propertyDouble("volume") == 52)
            await core.close()
        } catch { await core.close(); throw error }
    }

    @MainActor @Test func nativeReplacementWithinSameControllerRejectsOldGeneration() async throws {
        let (directory, c, local) = try await context()
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let core = try #require(c.mpv)
            let controllerGeneration = c.generation
            let old = try await core.propertySnapshot(["volume"])
            try await core.load(url: local, autoplay: false)
            try await core.waitUntilReady()
            #expect(c.generation == controllerGeneration)
            do {
                _ = try await core.applyPropertyTransaction([.number("volume", 12)], expectedGeneration: old.generation,
                    namespace: UUID().uuidString, domain: "audio", revision: 1, fence: .init())
                Issue.record("Old native generation accepted")
            } catch MPVBackendError.superseded {}
            do {
                _ = try await core.propertySnapshot(["volume"], expectedGeneration: old.generation)
                Issue.record("Snapshot accepted an old native generation")
            } catch MPVBackendError.superseded {}
            #expect(try await core.propertyDouble("volume") == old.values["volume"]?.double)
            let state = try await c.advancedMedia.readNativeState()
            #expect(state.nativeGeneration == (try await core.propertySnapshot([])).generation)
            await c.shutdown(); c.library.close()
        } catch { await c.shutdown(); c.library.close(); throw error }
    }

    @MainActor @Test func queuedCancelledAudioCannotOverwriteNewerRequestOrEnablePassthrough() async throws {
        let (directory, c, _) = try await context()
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let core = try #require(c.mpv)
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let blocker = Task.detached { await core.holdForAdvancedTransactionTest(entered, release: release) }
            while entered.wait(timeout: .now()) != .success { try await Task.sleep(nanoseconds: 1_000_000) }
            var old = AdvancedAudioProcessingSettings(); old.channels = .stereo; old.sampleRate = 24000
            let first = Task { try await c.advancedMedia.applyAudio(old) }
            await Task.yield()
            var latest = AdvancedAudioProcessingSettings(); latest.channels = .mono; latest.sampleRate = 32000
            let second = Task { try await c.advancedMedia.applyAudio(latest) }
            await Task.yield()
            first.cancel()
            release.signal(); await blocker.value
            do { try await first.value; Issue.record("Cancelled queued audio request completed") }
            catch is CancellationError {}
            try await second.value
            #expect(c.advancedMedia.audio == latest)
            #expect(try await core.propertyString("audio-samplerate") == "32000")
            let before = try await core.propertySnapshot(["af", "audio-channels", "audio-samplerate"])
            var bitstream = c.currentAudioSettings; bitstream.passthrough = true
            #expect(throws: FlayerError.self) { try c.advancedMedia.composedAudioFilters(base: bitstream) }
            #expect((try await core.propertySnapshot(["af", "audio-channels", "audio-samplerate"])).values == before.values)
            await c.shutdown(); c.library.close()
        } catch { await c.shutdown(); c.library.close(); throw error }
    }

    @MainActor @Test func newerEnginePreferencePreventsOldVolumeRestoration() async throws {
        let (directory, c, _) = try await context()
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let core = try #require(c.mpv)
            try await core.setVolume(40)
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let blocker = Task.detached { await core.holdForAdvancedTransactionTest(entered, release: release) }
            while entered.wait(timeout: .now()) != .success { try await Task.sleep(nanoseconds: 1_000_000) }
            let first = Task { try await c.advancedMedia.selectEnginePreference(.mpv) }
            await Task.yield()
            try await c.advancedMedia.selectEnginePreference(.automatic, reopenCurrent: false)
            c.setVolume(0.8)
            release.signal(); await blocker.value
            do { try await first.value; Issue.record("Superseded engine request completed") }
            catch is CancellationError {}
            for _ in 0..<100 {
                if try await core.propertyDouble("volume") == 80 { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            #expect(c.advancedMedia.enginePreference == .automatic)
            #expect(try await core.propertyDouble("volume") == 80)
            await c.shutdown(); c.library.close()
        } catch { await c.shutdown(); c.library.close(); throw error }
    }

    @MainActor @Test func largeAndNonRGBICCProfilesAreRejectedBeforeNativeWrites() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerICC-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("01 too-large.icc")
        #expect(FileManager.default.createFile(atPath: file.path, contents: nil))
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 16 * 1024 * 1024 + 1); try handle.close()
        #expect(throws: FlayerError.self) { try PlaybackAdvancedMedia.validateICCProfile(file) }
        let gray = URL(fileURLWithPath: "/System/Library/ColorSync/Profiles/Generic Gray Profile.icc")
        if FileManager.default.isReadableFile(atPath: gray.path) {
            #expect(throws: FlayerError.self) { try PlaybackAdvancedMedia.validateICCProfile(gray) }
        }
    }

    @MainActor private func context() async throws -> (URL, PlaybackCoordinator, URL) {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerAtomicMedia-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let local = directory.appendingPathComponent("01 synthetic.mp4")
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let result = try await BackendProcess.run(executable: ffmpeg, arguments: [
            "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "color=c=blue:s=96x64:r=5:d=1",
            "-c:v", "libx264", local.path
        ], timeout: 8, discardStdout: true)
        #expect(result.status == 0)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: directory.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: directory.appendingPathComponent("library.sqlite")))
        do { try await c.open(.init(source: .files([local]), autoplay: false, enginePreference: .mpv)) }
        catch { await c.shutdown(); c.library.close(); throw error }
        return (directory, c, local)
    }
}

private extension MPVBackend {
    /// Test-only actor occupancy makes cancellation/supersession deterministic.
    /// The gate has a hard two-second release even if a test assertion throws.
    func holdForAdvancedTransactionTest(_ entered: DispatchSemaphore, release: DispatchSemaphore) {
        entered.signal()
        _ = release.wait(timeout: .now() + 2)
    }
}
