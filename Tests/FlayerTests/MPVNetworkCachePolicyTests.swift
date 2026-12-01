import Foundation
import Testing
@testable import Flayer

struct MPVNetworkCachePolicyTests {
    private let mib: UInt64 = 1_048_576
    private var gib: UInt64 { 1_024 * mib }

    @Test func localLiveAndUnidentifiedAddressesKeepNativeDefaults() throws {
        typealias Source = MPVNetworkCachePolicy.Source
        let local = URL(fileURLWithPath: "/fixture/clip.mp4")
        let file = try #require(URL(string: "https://media.invalid/clip.mp4"))
        let manifest = try #require(URL(string: "https://media.invalid/playlist.m3u8"))
        let opaque = try #require(URL(string: "https://media.invalid/play"))
        let realtime = try #require(URL(string: "rtsp://media.invalid/clip.mp4"))
        #expect(Source.classify(local, isLive: false, isKnownFile: true) == .unchanged)
        #expect(Source.classify(file, isLive: true, isOnDemand: true) == .unchanged)
        #expect(Source.classify(realtime, isLive: false) == .unchanged)
        #expect(Source.classify(manifest, isLive: false, isKnownFile: true) == .unchanged)
        #expect(Source.classify(opaque, isLive: false) == .unchanged)
        #expect(Source.classify(file, isLive: false) == .remoteFile)
        #expect(Source.classify(opaque, isLive: false, isKnownFile: true) == .remoteFile)
        #expect(Source.classify(opaque, isLive: false, isOnDemand: true) == .remoteFile)
        #expect(Source.classify(manifest, isLive: false, isOnDemand: true) == .onDemandStream)
        #expect(Source.classify(opaque, isLive: false, isOnDemand: true, isManifest: true) == .onDemandStream)
        #expect(Source.classify(opaque, isLive: false, isOnDemand: false, isManifest: true) == .unchanged)
        let loopbackOpaque = try #require(URL(string: "http://127.0.0.1:45123/r/token"))
        #expect(Source.classify(loopbackOpaque, isLive: false, routing: .cached(persistentWritable: true)) == .cachedRemoteFile)
        #expect(Source.classify(loopbackOpaque, isLive: false, routing: .cached(persistentWritable: false)) == .remoteFile)
        #expect(Source.classify(manifest, isLive: false, routing: .cached(persistentWritable: true)) == .unchanged)
        #expect(Source.classify(manifest, isLive: false, isOnDemand: true, routing: .cached(persistentWritable: true)) == .onDemandStream)
        #expect(Source.classify(loopbackOpaque, isLive: false, isOnDemand: true, isManifest: true, routing: .cached(persistentWritable: true)) == .onDemandStream)
        #expect(Source.classify(loopbackOpaque, isLive: true, routing: .cached(persistentWritable: true)) == .unchanged)
        #expect(MPVNetworkCachePolicy(source: .unchanged, availableMemory: 64 * gib) == nil)
    }

    @Test func memoryTiersSetBothDemuxerLimits() throws {
        let cases: [(bytes: UInt64, forward: Int, back: Int)] = [
            (0, 192, 64), (4 * gib - 1, 192, 64), (4 * gib, 384, 128),
            (12 * gib - 1, 384, 128), (12 * gib, 768, 256), (UInt64.max, 768, 256),
        ]
        for (bytes, forward, back) in cases {
            let policy = try #require(MPVNetworkCachePolicy(source: .remoteFile, availableMemory: bytes))
            #expect(policy.forwardMiB == forward)
            #expect(policy.backwardMiB == back)
            #expect(policy.cacheSeconds == 120)
            #expect(policy.loadOptions == ["cache=yes", "cache-secs=120", "demuxer-max-bytes=\(forward)MiB", "demuxer-max-back-bytes=\(back)MiB"])

            let nonHTTP = try #require(MPVNetworkCachePolicy(source: .remoteFile, availableMemory: bytes, isHTTP: false))
            #expect(nonHTTP.forwardMiB == forward)
            #expect(nonHTTP.backwardMiB == back)
            #expect(nonHTTP.cacheSeconds == nil)
            #expect(nonHTTP.loadOptions == ["cache=yes", "demuxer-max-bytes=\(forward)MiB", "demuxer-max-back-bytes=\(back)MiB"])

            let adaptive = try #require(MPVNetworkCachePolicy(source: .onDemandStream, availableMemory: bytes))
            #expect(adaptive.forwardMiB == forward)
            #expect(adaptive.backwardMiB == back)
            #expect(adaptive.cacheSeconds == nil)
            #expect(adaptive.loadOptions == ["cache=yes", "demuxer-max-bytes=\(forward)MiB", "demuxer-max-back-bytes=\(back)MiB"])

            let cached = try #require(MPVNetworkCachePolicy(source: .cachedRemoteFile, availableMemory: bytes))
            #expect(cached.forwardMiB == 64)
            #expect(cached.backwardMiB == 32)
            #expect(cached.cacheSeconds == 60)
            #expect(cached.loadOptions == ["cache=yes", "cache-secs=60", "demuxer-max-bytes=64MiB", "demuxer-max-back-bytes=32MiB"])
        }
    }

    @Test func diskRequiresLongBoundedSeekableProgressiveFilesAndFreeSpace() throws {
        let policy = try #require(MPVNetworkCachePolicy(source: .remoteFile, availableMemory: 0))
        let adaptive = try #require(MPVNetworkCachePolicy(source: .onDemandStream, availableMemory: 0))
        let cached = try #require(MPVNetworkCachePolicy(source: .cachedRemoteFile, availableMemory: 0))
        let highMemory = try #require(MPVNetworkCachePolicy(source: .remoteFile, availableMemory: 12 * gib))
        let minimumSize = Double(256 * mib)
        let free = 4 * gib
        #expect(policy.usesDisk(format: "mov,mp4,m4a,3gp", seekable: true, duration: 1_800, sourceBytes: minimumSize, availableDisk: free))
        #expect(policy.usesDisk(format: "matroska", seekable: true, duration: 7_200, sourceBytes: Double(2 * gib), availableDisk: free))
        #expect(!policy.usesDisk(format: "hls", seekable: true, duration: 1_800, sourceBytes: minimumSize, availableDisk: free))
        #expect(!policy.usesDisk(format: "mp4", seekable: false, duration: 1_800, sourceBytes: minimumSize, availableDisk: free))
        #expect(!policy.usesDisk(format: "mp4", seekable: true, duration: .infinity, sourceBytes: minimumSize, availableDisk: free))
        #expect(!policy.usesDisk(format: "mp4", seekable: true, duration: 1_799, sourceBytes: minimumSize, availableDisk: free))
        #expect(!policy.usesDisk(format: "mp4", seekable: true, duration: 1_800, sourceBytes: minimumSize - 1, availableDisk: free))
        #expect(!policy.usesDisk(format: "mp4", seekable: true, duration: 1_800, sourceBytes: Double(2 * gib) + 1, availableDisk: free))
        #expect(!policy.usesDisk(format: "mp4", seekable: true, duration: 1_800, sourceBytes: minimumSize, availableDisk: free - 1))
        #expect(!adaptive.usesDisk(format: "mp4", seekable: true, duration: 1_800, sourceBytes: minimumSize, availableDisk: free))
        #expect(!cached.usesDisk(format: "mp4", seekable: true, duration: 1_800, sourceBytes: minimumSize, availableDisk: free))
        #expect(!cached.usesDisk(format: "matroska", seekable: true, duration: 7_200, sourceBytes: Double(2 * gib), availableDisk: free))
        #expect(!highMemory.usesDisk(format: "mp4", seekable: true, duration: 1_800, sourceBytes: minimumSize, availableDisk: free))
        #expect(highMemory.usesDisk(format: "mp4", seekable: true, duration: 1_800, sourceBytes: Double(gib), availableDisk: free))
    }

    @Test func sessionCleansUpStaleCacheAndLeavesOtherRunningInstancesAlone() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("flayer-mpv-session-" + UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let abandoned = root.appendingPathComponent("11", isDirectory: true)
        let otherInstance = root.appendingPathComponent("22", isDirectory: true)
        try fm.createDirectory(at: abandoned, withIntermediateDirectories: true)
        try fm.createDirectory(at: otherInstance, withIntermediateDirectories: true)
        let session = MPVNetworkCacheSession()
        session.prepare(at: root, processID: 33, isRunning: { $0 == 22 })
        let directory = try #require(session.directory)
        #expect(directory.lastPathComponent == "33")
        #expect(fm.fileExists(atPath: directory.path))
        #expect(!fm.fileExists(atPath: abandoned.path))
        #expect(fm.fileExists(atPath: otherInstance.path))
        session.finish()
        #expect(session.directory == nil)
        #expect(!fm.fileExists(atPath: directory.path))
        #expect(fm.fileExists(atPath: otherInstance.path))
    }
}
