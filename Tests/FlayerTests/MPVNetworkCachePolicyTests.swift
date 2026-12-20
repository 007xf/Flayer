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

    @Test func aLateBitrateRefinesOnceInTheOpeningGenerationAndNeverAfterExpiry() throws {
        let baseline = try #require(MPVNetworkCachePolicy(source: .cachedRemoteFile, availableMemory: 0))
        var window = MPVCacheBudgetRefinement(generation: 7, applied: baseline, availableMemory: 0, isHTTP: true)
        let high = 37_000_000.0
        #expect(window.observe(generation: 7, now: 0, bitrate: high) == nil)
        window.begin(generation: 7, now: 100)
        #expect(window.observe(generation: 7, now: 100, bitrate: nil) == nil)
        #expect(window.observe(generation: 7, now: 101, bitrate: .nan) == nil)
        #expect(window.observe(generation: 6, now: 102, bitrate: high) == nil)
        #expect(window.observe(generation: 7, now: 103, bitrate: high)?.forwardMiB == 192)
        #expect(window.observe(generation: 7, now: 104, bitrate: high) == nil)
        #expect(window.state == .updated)
        var missing = MPVCacheBudgetRefinement(generation: 8, applied: baseline, availableMemory: 0, isHTTP: true)
        missing.begin(generation: 8, now: 20)
        missing.begin(generation: 8, now: 26)  // duplicate file-loaded does not reopen the window
        #expect(missing.observe(generation: 8, now: 28, bitrate: nil) == nil)
        #expect(missing.observe(generation: 8, now: 40, bitrate: high) == nil)
        #expect(missing.state == .expired)
        var low = MPVCacheBudgetRefinement(generation: 9, applied: baseline, availableMemory: 0, isHTTP: false)
        low.begin(generation: 9, now: 0)
        #expect(low.observe(generation: 9, now: 1, bitrate: 1_000_000) == nil)
        #expect(low.state == .unchanged)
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

    @Test func cachedRemoteBitrateDerivedBudgetCoversEdgeCasesAndMemoryTiers() throws {
        struct Case {
            let label: String
            let availableMemory: UInt64
            let bitrate: Double?
            let expectedForwardMiB: Int
            let expectedBackMiB: Int
            let expectedCacheSeconds: Int
        }
        let cases: [Case] = [
            // Missing or invalid estimates keep today's exact 64 MiB / 32 MiB / 60 s.
            .init(label: "nil", availableMemory: 16 * gib, bitrate: nil, expectedForwardMiB: 64, expectedBackMiB: 32, expectedCacheSeconds: 60),
            .init(label: "zero", availableMemory: 16 * gib, bitrate: 0, expectedForwardMiB: 64, expectedBackMiB: 32, expectedCacheSeconds: 60),
            .init(label: "negative", availableMemory: 16 * gib, bitrate: -10_000_000, expectedForwardMiB: 64, expectedBackMiB: 32, expectedCacheSeconds: 60),
            .init(label: "nan", availableMemory: 16 * gib, bitrate: .nan, expectedForwardMiB: 64, expectedBackMiB: 32, expectedCacheSeconds: 60),
            .init(label: "infinity", availableMemory: 16 * gib, bitrate: .infinity, expectedForwardMiB: 64, expectedBackMiB: 32, expectedCacheSeconds: 60),
            // Low bitrates clamp at the 64 MiB floor and keep 60 s.
            .init(label: "tiny-1kbps", availableMemory: 16 * gib, bitrate: 1_000, expectedForwardMiB: 64, expectedBackMiB: 32, expectedCacheSeconds: 60),
            .init(label: "low-4Mbps", availableMemory: 16 * gib, bitrate: 4_000_000, expectedForwardMiB: 64, expectedBackMiB: 32, expectedCacheSeconds: 60),
            // Medium bitrate (12 Mbit/s -> 172 MiB for 120 s) scales smoothly across all memory tiers.
            .init(label: "anime-12Mbps-lowMem", availableMemory: 0, bitrate: 12_000_000, expectedForwardMiB: 172, expectedBackMiB: 32, expectedCacheSeconds: 120),
            .init(label: "anime-12Mbps-midMem", availableMemory: 4 * gib, bitrate: 12_000_000, expectedForwardMiB: 172, expectedBackMiB: 32, expectedCacheSeconds: 120),
            // High-bitrate 1080p remux (37 Mbit/s -> 530 MiB for 120 s) clamps to each memory tier.
            .init(label: "remux-37Mbps-lowMem", availableMemory: 0, bitrate: 37_000_000, expectedForwardMiB: 192, expectedBackMiB: 32, expectedCacheSeconds: 120),
            .init(label: "remux-37Mbps-midMem", availableMemory: 4 * gib, bitrate: 37_000_000, expectedForwardMiB: 384, expectedBackMiB: 32, expectedCacheSeconds: 120),
            .init(label: "remux-37Mbps-highMem", availableMemory: 12 * gib, bitrate: 37_000_000, expectedForwardMiB: 530, expectedBackMiB: 32, expectedCacheSeconds: 120),
            // Absurdly huge finite bitrates clamp cleanly to the memory tier ceiling without overflow.
            .init(label: "absurd-1e18-lowMem", availableMemory: 0, bitrate: 1e18, expectedForwardMiB: 192, expectedBackMiB: 32, expectedCacheSeconds: 120),
            .init(label: "absurd-maxDouble-midMem", availableMemory: 8 * gib, bitrate: .greatestFiniteMagnitude, expectedForwardMiB: 384, expectedBackMiB: 32, expectedCacheSeconds: 120),
            .init(label: "absurd-maxDouble-highMem", availableMemory: 16 * gib, bitrate: .greatestFiniteMagnitude, expectedForwardMiB: 768, expectedBackMiB: 32, expectedCacheSeconds: 120),
        ]
        for entry in cases {
            let policy = try #require(
                MPVNetworkCachePolicy(source: .cachedRemoteFile, availableMemory: entry.availableMemory,
                                      estimatedBitrateBitsPerSecond: entry.bitrate),
                "Case \(entry.label) must produce a policy"
            )
            #expect(policy.forwardMiB == entry.expectedForwardMiB, "Case \(entry.label) forwardMiB")
            #expect(policy.backwardMiB == entry.expectedBackMiB, "Case \(entry.label) backwardMiB")
            #expect(policy.cacheSeconds == entry.expectedCacheSeconds, "Case \(entry.label) cacheSeconds")
            #expect(policy.loadOptions == [
                "cache=yes",
                "cache-secs=\(entry.expectedCacheSeconds)",
                "demuxer-max-bytes=\(entry.expectedForwardMiB)MiB",
                "demuxer-max-back-bytes=\(entry.expectedBackMiB)MiB"
            ], "Case \(entry.label) loadOptions")
        }
        // Estimated bitrate helper rejects missing/zero/non-finite inputs and computes fileSize * 8 / duration.
        #expect(MPVNetworkCachePolicy.estimatedBitrateBitsPerSecond(fileBytes: nil, durationSeconds: 100) == nil)
        #expect(MPVNetworkCachePolicy.estimatedBitrateBitsPerSecond(fileBytes: 0, durationSeconds: 100) == nil)
        #expect(MPVNetworkCachePolicy.estimatedBitrateBitsPerSecond(fileBytes: 1_000, durationSeconds: 0) == nil)
        #expect(MPVNetworkCachePolicy.estimatedBitrateBitsPerSecond(fileBytes: 1_000, durationSeconds: .infinity) == nil)
        #expect(MPVNetworkCachePolicy.estimatedBitrateBitsPerSecond(fileBytes: 1_000, durationSeconds: .nan) == nil)
        #expect(MPVNetworkCachePolicy.estimatedBitrateBitsPerSecond(fileBytes: 1_000_000, durationSeconds: 2) == 4_000_000)
    }

    /// mpv already treats files on SMB/NFS/WebDAV/FUSE volumes as network streams (cache on, 150 MiB, long cache-secs); a policy of
    /// ours would only have lowered that, so a `file://` URL keeps mpv's own behaviour whatever volume it is on.
    @Test func fileURLsAlwaysKeepMpvsOwnCacheBehaviour() {
        typealias Source = MPVNetworkCachePolicy.Source
        let local = URL(fileURLWithPath: "/fixture/clip.mkv")
        #expect(Source.classify(local, isLive: false) == .unchanged)
        #expect(Source.classify(local, isLive: false, isKnownFile: true) == .unchanged)
        #expect(!MPVNetworkCachePolicy.usesExtendedNetworkTimeout(url: local, source: .unchanged))
    }

    /// A positive bitrate so small that its 120 s target underflows to zero gets the 64 MiB floor, not the largest memory tier.
    @Test func aVanishinglySmallBitrateGetsTheFloorNotTheCeiling() throws {
        let policy = try #require(MPVNetworkCachePolicy(source: .cachedRemoteFile, availableMemory: 16 * gib,
                                                        estimatedBitrateBitsPerSecond: 5e-324))
        #expect(policy.forwardMiB == 64)
        #expect(policy.cacheSeconds == 60)
    }
}
