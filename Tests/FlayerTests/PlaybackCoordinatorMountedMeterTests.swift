import Foundation
import os
import Testing
@testable import Flayer

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct PlaybackCoordinatorMountedMeterMountedShareTests {
    @Test func dataVolumeAutoHomeCannotShadowAnUnrelatedShareFolder() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("end-autohome").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: folder) }
        let share = folder.appendingPathComponent("a", isDirectory: true)
        let home = share.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let film = try MPVBackendIdleReleaseTests.film(in: home)
        let data = URL(fileURLWithPath: "/System/Volumes/Data", isDirectory: true)
        let rows: [NetworkShareBrowser.MountedVolumeInfo] = [
            .init(mountPoint: URL(fileURLWithPath: "/", isDirectory: true), fileSystemType: "apfs"),
            .init(mountPoint: data, fileSystemType: "apfs", extendedFlags: UInt32(MNT_EXT_ROOT_DATA_VOL)),
            .init(mountPoint: data.appendingPathComponent("home"), fileSystemType: "autofs",
                  mountSource: "map auto_home", flags: UInt32(MNT_AUTOMOUNTED)),
            .init(mountPoint: share, fileSystemType: "smbfs")
        ]
        var probes = [String]()
        #expect(MountedShareReadMeter.contains(film, mounts: rows) { probes.append($0) })
        #expect(!probes.contains { $0 == share.path || $0.hasPrefix(share.path + "/") || $0.hasPrefix(data.path) },
                "neither the share nor the Data volume or auto_home may be probed")
        // Another unrelated share under /home is not this file's mount. The
        // Data-root child's alias still cannot lie inside the chosen share.
        probes.removeAll()
        let unrelated = rows + [.init(mountPoint: URL(fileURLWithPath: "/home/other", isDirectory: true), fileSystemType: "nfs")]
        #expect(MountedShareReadMeter.contains(film, mounts: unrelated) { probes.append($0) })
        #expect(!probes.contains { $0 == share.path || $0.hasPrefix(share.path + "/") || $0.hasPrefix(data.path) || $0.hasPrefix("/home") })
        let alias = folder.appendingPathComponent("by-name")
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: ".")
        for nested in [home, alias.appendingPathComponent("a/home")] {
            probes.removeAll()
            #expect(!MountedShareReadMeter.contains(film, mounts: rows + [.init(mountPoint: nested, fileSystemType: "apfs")]) { probes.append($0) })
            #expect(!probes.contains { $0 == share.path || $0.hasPrefix(share.path + "/") || $0.hasPrefix(data.path) })
        }
        // A real conflicting root alias must still be declined, without opening it.
        let ambiguous: [NetworkShareBrowser.MountedVolumeInfo] = Array(rows.prefix(3)) +
            [.init(mountPoint: URL(fileURLWithPath: "/home", isDirectory: true), fileSystemType: "smbfs")]
        probes.removeAll()
        #expect(!MountedShareReadMeter.contains(URL(fileURLWithPath: "/home/inner/home/时轨之门.y4m"), mounts: ambiguous) { probes.append($0) })
        #expect(!probes.contains { $0 == "/home" || $0.hasPrefix("/home/") || $0.hasPrefix(data.path) })
        let c = PlaybackCoordinator(configuration: .init(defaultEngine: .mpv, softwareRendering: true,
                                                           audioEnabled: false, hardwareDecoding: false, persistHistory: false),
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("list.json"), persistHistory: false),
                                    library: MediaLibrary(databaseURL: folder.appendingPathComponent("lib.sqlite")))
        c.readMeterMounts = { rows }
        do {
            try await c.open(.init(source: .url(film), autoplay: false, enginePreference: .mpv))
            let meter = c.bufferStatus
            meter.useClock { 100 }
            meter.updateMPV(generation: c.generation, forwardBytes: nil, cacheSeconds: nil,
                            rawInputBytesPerSecond: 4096, cacheSpeedBytesPerSecond: nil, fileSizeBytes: nil,
                            durationSeconds: nil, videoBitrate: nil, audioBitrate: nil, isBuffering: true, cacheEOF: false)
            #expect(meter.readBeatIsRunning && meter.readBytesPerSecond == 4096)
        } catch { await c.shutdown(); c.library.close(); throw error }
        await c.shutdown(); c.library.close()
    }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct PlaybackCoordinatorPreparationMountedMeterTests {
    @Test func openingFilesUsesTheContainingMountAndFreshDirectMeasurements() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("idle-mounts").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: folder) }
        func dir(_ name: String) throws -> URL {
            let d = folder.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true); return d
        }
        let a = try dir("a"), ab = try dir("ab"), child = try dir("a/inner")
        let net = try MPVBackendIdleReleaseTests.film(in: a)
        let nested = try MPVBackendIdleReleaseTests.film(in: child)
        let local = try MPVBackendIdleReleaseTests.film(in: ab)
        let link = folder.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "a")
        let c = PlaybackCoordinator(configuration: .init(defaultEngine: .mpv, softwareRendering: true,
                                                           audioEnabled: false, hardwareDecoding: false, persistHistory: false),
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("list.json"), persistHistory: false),
                                    library: MediaLibrary(databaseURL: folder.appendingPathComponent("lib.sqlite")))
        c.readMeterMounts = { [.init(mountPoint: a, fileSystemType: "smbfs"),
                                .init(mountPoint: URL(fileURLWithPath: "/", isDirectory: true), fileSystemType: "apfs"),
                                .init(mountPoint: child, fileSystemType: "apfs")] }
        do {
            for (url, enabled) in [(net, true), (nested, false), (local, false),
                                   (link.appendingPathComponent(net.lastPathComponent), true)] {
                try await c.open(.init(source: .url(url), autoplay: false, enginePreference: .mpv))
                let s = c.bufferStatus
                func sample(_ raw: Double?) {
                    s.updateMPV(generation: c.generation, forwardBytes: nil, cacheSeconds: nil,
                                rawInputBytesPerSecond: raw, cacheSpeedBytesPerSecond: nil,
                                fileSizeBytes: nil, durationSeconds: nil, videoBitrate: nil,
                                audioBitrate: nil, isBuffering: true, cacheEOF: false)
                }
                var instant: TimeInterval = 100
                s.useClock { instant }
                sample(4096)
                if enabled { #expect(s.readBytesPerSecond == 4096) }
                #expect(s.readBeatIsRunning == enabled, "file \(url.deletingLastPathComponent().lastPathComponent)")
                instant += 3; sample(4096)
                #expect(s.readBytesPerSecond == nil, "stale positive direct telemetry is unknown like direct HTTP")
                sample(0); #expect(s.readBytesPerSecond == 0, "a measured zero is a real observation")
                sample(nil); #expect(s.readBytesPerSecond == nil, "no telemetry is unknown, not a fabricated zero")
                if enabled, let core = c.mpv {
                    print("mounted-file fixture, cache=\(String(describing: try await core.propertyString("cache"))) raw-input-rate=\(String(describing: try await core.propertyDouble("demuxer-cache-state/raw-input-rate")))")
                }
            }
        } catch { await c.shutdown(); c.library.close(); throw error }
        await c.shutdown(); c.library.close()
    }
    @Test func localAliasesNeverProbeTheShareAndNestedMountBoundariesWin() throws {
        let root = try ArtworkTestSupport.scratchFolder("mount-routes").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let share = root.appendingPathComponent("a", isDirectory: true)
        // Deliberately don't create the target: classification cannot require the share to answer.
        let local = share.appendingPathComponent("internal", isDirectory: true)
        let alias = root.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: "a")
        let loop = root.appendingPathComponent("loop", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: loop.path, withDestinationPath: "loop")
        // Force a local prefix synonym on every test machine, not only on macOS /var.
        let via = root.appendingPathComponent("by-name", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: via.path, withDestinationPath: ".")
        let disk = NetworkShareBrowser.MountedVolumeInfo(mountPoint: URL(fileURLWithPath: "/", isDirectory: true), fileSystemType: "apfs")
        let alternateRows = [disk, .init(mountPoint: via.appendingPathComponent("a", isDirectory: true), fileSystemType: "smbfs")]
        // The physical data volume has firmlink mirrors of the ordinary namespace.
        // If the kernel does not explicitly attest a mount there, never enter it
        // speculatively (the ordinary spelling may already be a remote mount).
        let mirror = root.appendingPathComponent("mirror", isDirectory: true)
        let mirrorRows = [disk, .init(mountPoint: share, fileSystemType: "smbfs"),
                          .init(mountPoint: mirror, fileSystemType: "apfs", extendedFlags: UInt32(MNT_EXT_ROOT_DATA_VOL))]
        var mirrorProbes = [String]()
        #expect(!MountedShareReadMeter.contains(mirror.appendingPathComponent("not-an-attested-mount/x"), mounts: mirrorRows) { mirrorProbes.append($0) })
        #expect(!mirrorProbes.contains { $0.hasSuffix("/mirror") || $0.contains("/mirror/") })
        var alternateProbes = [String]()
        #expect(MountedShareReadMeter.contains(via.appendingPathComponent("alias/x"), mounts: alternateRows) { alternateProbes.append($0) })
        #expect(!alternateProbes.contains { $0.hasSuffix("/a") || $0.contains("/a/") })
        // Reverse it: only the mount row uses the prefix alias. Resolving *only*
        // the input would proceed to readlinkat/openat on the remote mount itself.
        alternateProbes.removeAll()
        #expect(MountedShareReadMeter.contains(share.appendingPathComponent("x"), mounts: alternateRows) { alternateProbes.append($0) })
        #expect(!alternateProbes.contains { $0.hasSuffix("/a") || $0.contains("/a/") })
        // The table can also spell the nested local mount differently than its
        // remote parent. Neither spelling may cause a lookup on the missing share.
        for parentRows in [alternateRows, [disk, .init(mountPoint: share, fileSystemType: "smbfs")]] {
            let nestedRows = parentRows + [.init(mountPoint: via.appendingPathComponent("a/internal"), fileSystemType: "apfs")]
            alternateProbes.removeAll()
            #expect(!MountedShareReadMeter.contains(local.appendingPathComponent("x"), mounts: nestedRows) { alternateProbes.append($0) })
            #expect(!alternateProbes.contains { $0.hasSuffix("/a") || $0.contains("/a/") })
        }
        for fs in ["smbfs", "nfs", "webdav", "macfuse"] {
            let mounts = [disk, .init(mountPoint: local, fileSystemType: "apfs"), .init(mountPoint: share, fileSystemType: fs)]
            var probed = [String]()
            func on(_ path: URL) -> Bool {
                MountedShareReadMeter.contains(path, mounts: mounts) { probed.append($0) }
            }
            #expect(on(share.appendingPathComponent("x")))
            #expect(!on(local.appendingPathComponent("x")))
            #expect(probed.isEmpty, "direct and nested mount facts must not open or probe any volume")
            #expect(on(alias.appendingPathComponent("x")))
            // The kernel may spell the local /var alias as /private/var. Check
            // the same fixture node in either spelling, including a probe of the
            // missing remote itself (not just a probe below it).
            let anchor = "/" + root.lastPathComponent + "/"
            #expect(probed.contains { $0.hasSuffix(anchor + "alias") })
            #expect(!probed.contains { $0.hasSuffix(anchor + "a") || $0.contains(anchor + "a/") })
            #expect(!on(root.appendingPathComponent("ab/x")))
            #expect(!on(loop.appendingPathComponent("x")))
            #expect(!MountedShareReadMeter.contains(share, mounts: []))
            #expect(!MountedShareReadMeter.contains(share, mounts: [disk]) { _ in Issue.record("strict local disk needs no probe when no network mounts exist") })
        }
    }

}

extension PlaybackCoordinatorPreparationMountedMeterTests {
    enum WhileProbeIsHeld: CaseIterable { case pause, replace, close }

    @Test func anOrdinaryFilmReadsTheMountTableOffTheMainThread() async throws {
        let dir = try ArtworkTestSupport.scratchFolder("nw-main").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: dir) }
        let film = try MPVBackendIdleReleaseTests.film(in: dir)
        let c = PlaybackCoordinator(configuration: .init(defaultEngine: .mpv, softwareRendering: true,
                                                          audioEnabled: false, hardwareDecoding: false, persistHistory: false),
                                    playlist: PlaylistStore(fileURL: dir.appendingPathComponent("list.json"), persistHistory: false),
                                    library: MediaLibrary(databaseURL: dir.appendingPathComponent("lib.sqlite")))
        let samples = OSAllocatedUnfairLock(initialState: [Bool]())
        c.readMeterMounts = { samples.withLock { $0.append(Thread.isMainThread) }; return [] }
        do {
            try await c.open(.init(source: .url(film), autoplay: false, enginePreference: .mpv))
            #expect(samples.withLock { $0 } == [false])
        } catch { await c.shutdown(); c.library.close(); throw error }
        await c.shutdown(); c.library.close()
    }

    @Test(arguments: WhileProbeIsHeld.allCases)
    func folderProbeLeavesTheWindowFreeAndCannotPublishAnOldOpen(_ gesture: WhileProbeIsHeld) async throws {
        let dir = try ArtworkTestSupport.scratchFolder("nw-folder").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try MPVBackendIdleReleaseTests.film(in: dir)
        let next = try MPVBackendIdleReleaseTests.film(in: dir, name: "星环战记")
        var config = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: true, audioEnabled: false,
                                                      hardwareDecoding: false, persistHistory: false)
        config.similarFiles = .selected
        let c = PlaybackCoordinator(configuration: config,
                                    playlist: PlaylistStore(fileURL: dir.appendingPathComponent("list.json"), persistHistory: false),
                                    library: MediaLibrary(databaseURL: dir.appendingPathComponent("db")), installsCommandRuntime: false)
        let (events, entered) = AsyncStream<Bool>.makeStream()
        let release = DispatchSemaphore(value: 0)
        c.readMeterMounts = {
            let main = Thread.isMainThread
            entered.yield(main)
            if !main { release.wait() } // Never deadlock the main thread on the pre-fix path.
            return [.init(mountPoint: dir, fileSystemType: "smbfs")]
        }
        var starts = 0
        c.bufferStatus.readBeatSleep = { starts += 1; throw CancellationError() }
        let old = Task {
            defer { entered.finish() }
            try await c.open(.init(source: .url(first), autoplay: true, enginePreference: .mpv))
        }
        do {
            var it = events.makeAsyncIterator()
            let onMain = await it.next()
            #expect(onMain == false, "folder lookup must not run on the main thread")
            if onMain == false {
                let core = try #require(c.mpv)
                let loads = OSAllocatedUnfairLock(initialState: [[String]]())
                await core.setCommandObserver { cmd in if cmd.first == "loadfile" { loads.withLock { $0.append(cmd) } } }
                switch gesture {
                case .pause:
                    c.pause()
                    #expect(!c.userWantsPlayback)
                    release.signal()
                    try await old.value
                    #expect(await core.playbackSnapshot().state == .paused)
                    #expect(!c.bufferStatus.readBeatIsRunning && starts == 0)
                    #expect(loads.withLock { $0 }.count == 1)
                case .replace, .close:
                    c.readMeterMounts = { [] }
                    if gesture == .replace {
                        try await c.open(.init(source: .url(next), autoplay: false, enginePreference: .mpv))
                    } else { c.close() }
                    let native = await core.playbackSnapshot().generation
                    let meter = c.bufferStatus.generation
                    release.signal()
                    await #expect(throws: CancellationError.self) { try await old.value }
                    #expect(await core.playbackSnapshot().generation == native)
                    #expect(c.bufferStatus.generation == meter && !c.bufferStatus.readBeatIsRunning)
                    let sent = loads.withLock { $0 }
                    #expect(!sent.contains { $0.contains(first.path) })
                    if gesture == .replace {
                        #expect(sent.count == 1 && sent.first?.contains(next.path) == true)
                        #expect(try await core.propertyString("path") == next.path)
                    } else { #expect(sent.isEmpty) }
                }
            } else { try await old.value }
        } catch {
            release.signal(); old.cancel(); _ = await old.result
            await c.shutdown(); c.library.close(); throw error
        }
        await c.shutdown(); c.library.close()
    }
}
