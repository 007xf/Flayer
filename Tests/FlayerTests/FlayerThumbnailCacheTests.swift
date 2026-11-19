import AppKit
import Foundation
import Testing
@testable import Flayer

/// A long thumbnail playlist must queue extractions instead of starting one FFmpeg
/// per row, and the disk cache must not grow without bound.
@Suite("Playlist thumbnails stay bounded")
struct FlayerThumbnailCacheTests {
    @Test func extractionGateNeverRunsMoreThanItsLimit() async {
        let gate = ThumbnailExtractionGate(limit: 2)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    await gate.acquire()
                    try? await Task.sleep(nanoseconds: 5_000_000)
                    await gate.release()
                }
            }
        }
        #expect(await gate.peak == 2)
    }

    @Test func gateAsksForPruningEveryIntervalOfWrites() async {
        let gate = ThumbnailExtractionGate(limit: 1)
        var prunes = 0
        for index in 1...(FlayerThumbnailCache.pruneInterval * 2) {
            await gate.acquire()
            if await gate.release(wrote: index % 1 == 0) { prunes += 1 }
        }
        await gate.acquire()
        #expect(await gate.release(wrote: false) == false, "Failed extractions do not count")
        #expect(prunes == 2)
    }

    @Test func cancelledWaitersLeaveTheQueueAtOnce() async throws {
        let gate = ThumbnailExtractionGate(limit: 1)
        #expect(await gate.acquire())
        // Rows scrolled away / 简索 moving on: their requests are cancelled while queued.
        let abandoned = (0..<5).map { _ in Task { await gate.acquire() } }
        for _ in 0..<200 where await gate.queued < 5 { try await Task.sleep(nanoseconds: 1_000_000) }
        #expect(await gate.queued == 5)
        abandoned.forEach { $0.cancel() }
        for task in abandoned { #expect(await task.value == false, "A cancelled waiter is told it holds no slot") }
        #expect(await gate.queued == 0)
        // The visible row asked last but now gets the next free slot instead of waiting behind them.
        let visible = Task { await gate.acquire() }
        for _ in 0..<200 where await gate.queued < 1 { try await Task.sleep(nanoseconds: 1_000_000) }
        await gate.release()
        #expect(await visible.value)
        await gate.release()
        #expect(await gate.acquire(), "No slot leaked to the cancelled waiters")
        let early = Task { () -> Bool in withUnsafeCurrentTask { $0?.cancel() }; return await gate.acquire() }
        #expect(await early.value == false, "Already cancelled: no slot taken")
    }

    @Test func pruneRemovesOldestFilesUntilUnderEightyPercent() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-thumbs-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let now = Date()
        for index in 0..<10 {
            let file = folder.appendingPathComponent("\(index).jpg")
            try Data(repeating: 1, count: 1000).write(to: file)
            // index 0 is the oldest
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(Double(index - 10) * 60)], ofItemAtPath: file.path)
        }
        FlayerThumbnailCache.prune(directory: folder, limit: 5000)
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(left.count == 4, "10 KB trimmed to at most 80% of the 5 KB limit")
        #expect(left == ["6.jpg", "7.jpg", "8.jpg", "9.jpg"], "Least recently used go first")
        FlayerThumbnailCache.prune(directory: folder, limit: 5000)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 4, "Under the limit nothing is removed")
    }

    @MainActor @Test func unreadableOrRemoteURLsReturnNothing() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-thumbs-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = FlayerThumbnailCache(directory: folder)
        #expect(await cache.image(for: URL(string: "https://example.com/a.mp4")!) == nil)
        #expect(await cache.image(for: folder.appendingPathComponent("missing.mp4")) == nil)
    }
}

@Suite("Component version lines")
struct ComponentVersionTests {
    @Test func versionLinesFromEachHelperParse() {
        #expect(ComponentStatusRow.version(from: "ffmpeg version 9.0.2 Copyright (c) 2000-2026 the FFmpeg developers", tool: "ffmpeg") == "9.0.2")
        #expect(ComponentStatusRow.version(from: "streamlink 8.6.2", tool: "streamlink") == "8.6.2")
        #expect(ComponentStatusRow.version(from: "2026.10.26", tool: "yt-dlp") == "2026.10.26")
        #expect(ComponentStatusRow.version(from: "", tool: "yt-dlp") == nil)
    }
}
