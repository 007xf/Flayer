import CoreGraphics
import Foundation
import Testing
@testable import Flayer

@Suite("Playback thumbnail request isolation")
@MainActor
struct PlaybackThumbnailServiceTests {
    @Test func hoverCancellationLeavesSceneAndArtworkRequestsRunning() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("thumbnail-slots")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("01 movie.mp4")
        try Data().write(to: file)
        let decode = ThumbnailDecodeGate(image: ArtworkTestSupport.drawnImage(width: 16, height: 16))
        let service = PlaybackThumbnailService { _, _, width in await decode.image(width: width) }

        let scene = Task { await service.thumbnail(url: file, seconds: 1, maxPixelWidth: 320) }
        await decode.waitForRequest(width: 320)
        let artwork = Task { await service.thumbnail(url: file, seconds: 1, maxPixelWidth: 512) }
        await decode.waitForRequest(width: 512)
        let hover = Task { await service.thumbnail(url: file, seconds: 2, maxPixelWidth: 344) }
        await decode.waitForRequest(width: 344)

        hover.cancel()
        await decode.finish(width: 344)
        await decode.finish(width: 320)
        await decode.finish(width: 512)
        #expect(await hover.value == nil)
        #expect(await scene.value != nil)
        #expect(await artwork.value != nil)
        #expect(await decode.wasCancelled(width: 320) == false)
        #expect(await decode.wasCancelled(width: 512) == false)
    }

    @Test func delayedItemCancellationLeavesNewArtworkRunningAndRejectsOldRequests() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("thumbnail-generation")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("01 movie.mp4")
        try Data().write(to: file)
        let image = ArtworkTestSupport.drawnImage(width: 16, height: 16)
        let decode = ThumbnailDecodeGate(image: image)
        let service = PlaybackThumbnailService { _, _, width in
            if width == 512 { return await decode.image(width: width) }
            return image
        }

        let artwork = Task { await service.thumbnail(url: file, seconds: 1, maxPixelWidth: 512, generation: 2) }
        await decode.waitForRequest(width: 512)
        await service.cancelRequests(olderThan: 2)
        await service.cancelRequests(olderThan: 1)
        let lateHover = await service.thumbnail(url: file, seconds: 2, maxPixelWidth: 344, generation: 1)
        await decode.finish(width: 512)

        #expect(lateHover == nil)
        #expect(await artwork.value != nil)
        #expect(await decode.wasCancelled(width: 512) == false)
    }

    @Test func reopeningTheSameFileCancelsOldHoverAndAcceptsNewArtwork() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("thumbnail-open")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("01 still.png")
        try ArtworkTestSupport.png(width: 16, height: 16).write(to: file)
        let image = ArtworkTestSupport.drawnImage(width: 16, height: 16)
        let decode = ThumbnailDecodeGate(image: image)
        let controller = PlaybackItemStateTests.makeCoordinator(in: folder)
        defer { controller.library.close() }
        controller.thumbnails = PlaybackThumbnailService { _, _, width in
            if width == 344 { return await decode.image(width: width) }
            return image
        }
        let request = FlayerOpenRequest(source: .url(file), autoplay: false)
        try await controller.open(request)
        let firstGeneration = controller.item.generation
        let hover = Task { await controller.thumbnail(at: 0, maxPixelWidth: 344) }
        await decode.waitForRequest(width: 344)

        do {
            try await controller.open(request)
        } catch {
            await decode.finish(width: 344)
            _ = await hover.value
            throw error
        }
        #expect(controller.item.generation != firstGeneration)
        let artwork = await controller.thumbnail(at: 0, maxPixelWidth: 512)
        await decode.finish(width: 344)

        #expect(await hover.value == nil)
        #expect(await decode.wasCancelled(width: 344) == true)
        #expect(artwork != nil)
        await controller.shutdown()
    }

    @Test(arguments: [true, false], ["media.mkv", "it's.mkv", "a%0A%5C'b.mkv"])
    func ffmpegReadsTheLoopbackCapabilityFromAPrivateTemporaryFile(succeeds: Bool, leaf: String) async throws {
        let prefix = "sample-prefix"
        let token = "sample-route"
        let url = try #require(URL(string: "http://127.0.0.1:12345/\(prefix)/\(token)/\(leaf)"))
        let expectedEscaped = url.absoluteString.replacingOccurrences(of: "'", with: "'\\''")
        if leaf.contains("'") {
            #expect(url.absoluteString.contains("'"))
            #expect(expectedEscaped.contains("'\\''"))
        }
        let invocation = ThumbnailFFmpegInvocation()
        let png = ArtworkTestSupport.png(width: 16, height: 16)
        let result = await PlaybackThumbnailService.ffmpegImage(url: url, time: 2, width: 16) { arguments, _ in
            let containsCapability = arguments.contains {
                $0.contains("127.0.0.1") || $0.contains(prefix) || $0.contains(token)
            }
            #expect(!containsCapability)
            let inputOption = try #require(arguments.firstIndex(of: "-i"))
            try #require(arguments.indices.contains(inputOption + 1))
            let manifest = URL(fileURLWithPath: arguments[inputOption + 1])
            await invocation.record(manifest)

            #expect(Array(arguments.prefix(inputOption).suffix(8)) == [
                "-f", "concat", "-safe", "0", "-protocol_whitelist", "file,http,tcp", "-ss", "2.0",
            ])
            #expect(manifest.lastPathComponent == "input.ffconcat")
            let permissions = try FileManager.default.attributesOfItem(atPath: manifest.path)[.posixPermissions] as? NSNumber
            let directoryPermissions = try FileManager.default.attributesOfItem(atPath: manifest.deletingLastPathComponent().path)[.posixPermissions] as? NSNumber
            #expect(permissions?.intValue == 0o600)
            #expect(directoryPermissions?.intValue == 0o700)
            let manifestText = try String(contentsOf: manifest, encoding: .utf8)
            let expectedLine = "file '\(expectedEscaped)'"
            #expect(manifestText.split(separator: "\n", omittingEmptySubsequences: false) == [
                "ffconcat version 1.0",
                Substring(expectedLine),
                "option protocol_whitelist http,tcp",
                "duration 3.0",
                "",
            ])

            guard succeeds else { throw BackendProcess.Failure.timedOut }
            let output = try #require(arguments.last)
            try png.write(to: URL(fileURLWithPath: output))
            return 0
        }
        let manifest = try #require(await invocation.manifest)
        #expect((result != nil) == succeeds)
        #expect(!FileManager.default.fileExists(atPath: manifest.path))
        #expect(!FileManager.default.fileExists(atPath: manifest.deletingLastPathComponent().path))
    }
}

private actor ThumbnailFFmpegInvocation {
    private(set) var manifest: URL?

    func record(_ manifest: URL) { self.manifest = manifest }
}

private actor ThumbnailDecodeGate {
    let result: CGImage
    private var pending: [Int: CheckedContinuation<Void, Never>] = [:]
    private var startWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var cancellations: [Int: Bool] = [:]

    init(image: CGImage) { result = image }

    func image(width: Int) async -> CGImage {
        await withCheckedContinuation { continuation in
            pending[width] = continuation
            startWaiters.removeValue(forKey: width)?.resume()
        }
        cancellations[width] = Task.isCancelled
        return result
    }

    func waitForRequest(width: Int) async {
        guard pending[width] == nil else { return }
        await withCheckedContinuation { startWaiters[width] = $0 }
    }

    func finish(width: Int) { pending.removeValue(forKey: width)?.resume() }
    func wasCancelled(width: Int) -> Bool? { cancellations[width] }
}
