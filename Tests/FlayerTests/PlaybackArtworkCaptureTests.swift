import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite struct PlaybackArtworkCaptureTests {
    @Test func candidateWindowStartsAtResumeAndLimitsReads() {
        var window = PlaybackArtworkCapture.Window(start: 45)
        let before = window.claim(at: 44)
        let first = window.claim(at: 44.75)
        let sameSecond = window.claim(at: 45)
        #expect(!before)
        #expect(first)
        #expect(!sameSecond)
        for position in [46.0, 47, 48, 49] {
            let claimed = window.claim(at: position)
            #expect(claimed)
        }
        let sixth = window.claim(at: 50)
        #expect(!sixth)
        #expect(window.isFinished(at: 50))
        var expired = PlaybackArtworkCapture.Window(start: 45)
        let late = expired.claim(at: 58)
        #expect(!late)
        #expect(expired.isFinished(at: 58))
    }

    @Test func badDecodedPicturesDoNotClaimThePlaybackPoster() async throws {
        let url = try #require(URL(string: "https://example.invalid/watch"))
        let black = try #require(RGBFrame(width: 8, height: 8, pixels: Array(repeating: 0, count: 192)))
        let flat = try #require(RGBFrame(width: 8, height: 8, pixels: Array(repeating: 100, count: 192)))
        let usable = try #require(RGBFrame(width: 8, height: 8, pixels: (0..<64).flatMap {
            Array(repeating: $0 % 2 == 0 ? UInt8(68) : UInt8(168), count: 3)
        }))
        let capture = PlaybackArtworkCapture()
        var delivered = [RGBFrame]()
        let offer: @MainActor (URL, RGBFrame, Int) -> Void = { source, frame, generation in
            #expect(source == url)
            #expect(generation == 11)
            delivered.append(frame)
        }

        capture.begin(url: url, storeGeneration: 11, start: 12)
        for (position, frame) in [(12.0, black), (13.0, flat), (14.0, usable)] {
            let task = try #require(capture.observe(position: position, playerItem: nil, readMPV: { _ in frame }, offer: offer))
            await task.value
            #expect(delivered == (position == 14 ? [usable] : []))
        }
        #expect(capture.observe(position: 15, playerItem: nil, readMPV: { _ in usable }, offer: offer) == nil)
    }

    @Test func clearingAnInFlightCaptureDiscardsItsResult() async throws {
        let url = try #require(URL(string: "https://example.invalid/watch"))
        let usable = try #require(RGBFrame(width: 8, height: 8, pixels: (0..<64).flatMap {
            Array(repeating: $0 % 2 == 0 ? UInt8(68) : UInt8(168), count: 3)
        }))
        let capture = PlaybackArtworkCapture()
        let started = AsyncStream<Void>.makeStream()
        let answer = AsyncStream<RGBFrame>.makeStream()
        var delivered = [RGBFrame]()
        let offer: @MainActor (URL, RGBFrame, Int) -> Void = { _, frame, _ in delivered.append(frame) }
        capture.begin(url: url, storeGeneration: 4, start: 1)
        let captureTask = try #require(capture.observe(position: 1, playerItem: nil, readMPV: { _ in
            started.continuation.yield(())
            var iterator = answer.stream.makeAsyncIterator()
            return await iterator.next() ?? usable
        }, offer: offer))
        var readiness = started.stream.makeAsyncIterator()
        await readiness.next()

        capture.reset()
        answer.continuation.yield(usable)
        answer.continuation.finish()
        started.continuation.finish()
        await captureTask.value
        #expect(delivered.isEmpty)
        #expect(capture.observe(position: 2, playerItem: nil, readMPV: { _ in usable }, offer: offer) == nil)
    }
}

@Suite struct MPVArtworkFrameTests {
    @Test(.enabled(if: ArtworkTestSupport.ffmpeg != nil && MPVBackend.defaultLibraryCandidates.contains {
        FileManager.default.fileExists(atPath: $0)
    }))
    func currentLibmpvPictureIsBoundedAndScopedToTheLoadedVideo() async throws {
        let directory = try ArtworkTestSupport.scratchFolder("current-artwork-picture")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try await ArtworkTestSupport.makeVideo(at: directory.appendingPathComponent("fixture.mkv"), size: "640x360")
        let core = try MPVBackend(configuration: .init(audioEnabled: false, frameWidth: 640, frameHeight: 360))
        do {
            let generation = try await core.load(url: file, autoplay: false)
            try await core.waitUntilReady()
            _ = try await core.waitForFrame(after: 0)
            #expect(await core.artworkFrame(expectedGeneration: generation &+ 1, minimumPosition: 0) == nil)
            #expect(await core.artworkFrame(expectedGeneration: generation, minimumPosition: 1) == nil)
            let frame = try #require(await core.artworkFrame(expectedGeneration: generation, minimumPosition: 0))
            #expect(frame.width == 480 && frame.height == 270)
            #expect(PosterFrameScorer.score(frame).isAcceptable)
            await core.close()
        } catch {
            await core.close()
            throw error
        }
    }
}
