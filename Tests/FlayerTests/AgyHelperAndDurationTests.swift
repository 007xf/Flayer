import CoreGraphics
import CoreVideo
import Darwin
import Foundation
import Testing
@testable import Flayer

@Suite struct AgyPrivateHelperWorkspaceTests {
    private func isOwned(_ directory: URL, prefix: String) -> Bool {
        let stem = prefix + String(getpid()) + "-"
        let name = directory.lastPathComponent
        return name.hasPrefix(stem) && UUID(uuidString: String(name.dropFirst(stem.count))) != nil
    }

    @Test func ordinaryChildHasIsolatedWorkingDirectoryAndScratchRemovedOnReturn() async throws {
        let result = try await LiveProcessRunner().run(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", #"printf '%s\n' "$TMPDIR"; if [ "." -ef "$TMPDIR" ]; then printf 'same\n'; else printf 'different\n'; fi; /usr/bin/stat -f '%Lp' ."#],
            timeout: 3)
        #expect(result.exitCode == 0)
        let lines = String(decoding: result.stdout, as: UTF8.self).split(whereSeparator: \.isNewline)
        try #require(lines.count == 3)
        let temp = URL(fileURLWithPath: String(lines[0]), isDirectory: true)
        #expect(isOwned(temp, prefix: "flayer-helper-"))
        #expect(lines[1] == "same", "Compare while child directories still exist, including /var and /private/var aliases")
        #expect(lines[2] == "700")
        #expect(!FileManager.default.fileExists(atPath: temp.path))
    }

    @Test func bothInputDirectoriesAreOwnedAndCleanUp() throws {
        let url = URL(string: "https://example.org/fixture")!
        let live = try LivePrivateToolInput(provider: .ytDLP, url: url)
        defer { live.cleanup() }
        let stream = try StreamGetPrivateRequestInput(url: url, platformID: "fixture", cookie: "", quality: "OD")
        defer { stream.cleanup() }
        #expect(isOwned(live.directory, prefix: "flayer-live-"))
        #expect(isOwned(stream.directory, prefix: "flayer-streamget-"))
        for dir in [live.directory, stream.directory] {
            let attrs = try FileManager.default.attributesOfItem(atPath: dir.path)
            #expect(attrs[.posixPermissions] as? Int == 0o700)
        }
        live.cleanup(); stream.cleanup()
        #expect(!FileManager.default.fileExists(atPath: live.directory.path))
        #expect(!FileManager.default.fileExists(atPath: stream.directory.path))
    }


    @Test func existingInputOwnerKeepsItsDirectoryEvenWhenLaunchFails() async throws {
        let directory = try LiveHelperWorkspace.create(.live)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runner = LiveProcessRunner()
        await #expect(throws: LiveResolverError.launchFailed) {
            try await runner.run(executable: directory.appendingPathComponent("missing"), arguments: [], timeout: 1, privateDirectory: directory)
        }
        #expect(FileManager.default.fileExists(atPath: directory.path))
        let publicSibling = directory.appendingPathComponent("ordinary", isDirectory: true)
        try FileManager.default.createDirectory(at: publicSibling, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: publicSibling.path)
        await #expect(throws: LiveResolverError.launchFailed) {
            try await runner.run(executable: URL(fileURLWithPath: "/usr/bin/true"), arguments: [], timeout: 1, privateDirectory: publicSibling)
        }
        let result = try await runner.run(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", #"printf '%s\n' "$TMPDIR" "$TMP" "$TEMP"; /bin/pwd -P"#], timeout: 2, privateDirectory: directory)
        #expect(result.exitCode == 0)
        let paths = String(decoding: result.stdout, as: UTF8.self).split(whereSeparator: \.isNewline)
        #expect(paths.count == 4)
        #expect(paths.allSatisfy { URL(fileURLWithPath: String($0)).resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path })
    }

    @Test func cancellationRemovesScratchAfterReapingHarmlessFixtureChild() async throws {
        let fm = FileManager.default
        let witness = fm.temporaryDirectory.appendingPathComponent("agy-scratch-witness-" + UUID().uuidString)
        defer { try? fm.removeItem(at: witness) }
        var configured = LiveProcessRunner()
        configured.afterChildStart = { job, handle in
            // One readiness byte after writing the witness, then stop. Never poll the real processes or users' files.
            var fd = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
            if poll(&fd, 1, 3000) > 0 { _ = try? handle.read(upToCount: 1) }
            job.stop(.cancelled)
        }
        let runner = configured
        await #expect(throws: LiveResolverError.cancelled) {
            try await runner.run(executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", #"printf '%s' "$TMPDIR" > "$1"; printf r >&2; exec /bin/sleep 10"#, "fixture", witness.path],
                timeout: 4)
        }
        let dir = URL(fileURLWithPath: try String(contentsOf: witness, encoding: .utf8))
        #expect(isOwned(dir, prefix: "flayer-helper-"))
        #expect(!fm.fileExists(atPath: dir.path))
    }

    @Test func restartCleansOnlyRecognizedDeadOwnedDirectoriesNeverLegacyOrLiveNames() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("agy-own-sweep-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let prefixes = ["flayer-browser-import-", "flayer-live-", "flayer-helper-", "flayer-streamget-"]
        var dead: [URL] = [], keep: [URL] = []
        for prefix in prefixes {
            dead.append(root.appendingPathComponent(prefix + "700001-" + UUID().uuidString))
            keep.append(root.appendingPathComponent(prefix + "700002-" + UUID().uuidString))
            keep.append(root.appendingPathComponent(prefix + UUID().uuidString))
            keep.append(root.appendingPathComponent(prefix + "700001-not-a-uuid"))
        }
        keep.append(root.appendingPathComponent("something-700001-" + UUID().uuidString))
        for directory in dead + keep {
            try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try Data([42]).write(to: directory.appendingPathComponent("owner-fixture"))
        }
        let link = root.appendingPathComponent("flayer-live-700001-" + UUID().uuidString)
        try fm.createSymbolicLink(at: link, withDestinationURL: keep[0])
        let regular = root.appendingPathComponent("flayer-helper-700001-" + UUID().uuidString)
        try Data([42]).write(to: regular)
        BrowserCookieImport.sweepAbandonedImports(in: root) { $0 != 700001 }
        #expect(dead.allSatisfy { !fm.fileExists(atPath: $0.path) })
        #expect(keep.allSatisfy { fm.fileExists(atPath: $0.appendingPathComponent("owner-fixture").path) })
        #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == keep[0].path)
        #expect(try Data(contentsOf: regular) == Data([42]))
    }
}

@Suite @MainActor struct AgyDetailProbeTests {
    private actor Responses {
        private var calls = 0
        func next(_ value: Double?) -> Double? { calls += 1; return value }
        var count: Int { calls }
    }

    @Test func repeatedUnavailableDurationsAreRememberedAndNonfiniteIsNotAnEstimate() async throws {
        let rig = try HomeLibraryRig(label: "agy-detail-probe")
        defer { rig.finish() }
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        prefs.value.persistHistory = true
        let responses = Responses()
        let home = FlayerHomeService(library: rig.library, preferences: prefs, online: nil,
            isPassive: false, probeDuration: { url in
                await responses.next(url.lastPathComponent == "infinite" ? .infinity : nil)
            })
        defer { home.model.reader.close() }
        for name in ["unavailable","infinite"] {
            let item = rig.root.appendingPathComponent(name)
            #expect(await home.titleDetail.probeDuration(for: item) == nil)
            #expect(await home.titleDetail.probeDuration(for: item) == nil)
            #expect(home.titleDetail.hasCachedDurationProbe(for: item))
            #expect(home.titleDetail.cachedProbedDuration(for: item) == nil)
        }
        #expect(await responses.count == 2)
    }


    @Test func reachingCapacityEvictsOneOldProbeNotTheOther511() async throws {
        let rig = try HomeLibraryRig(label: "agy-detail-bound")
        defer { rig.finish() }
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        prefs.value.persistHistory = true
        let responses = Responses()
        let home = FlayerHomeService(library: rig.library, preferences: prefs, online: nil,
            isPassive: false, probeDuration: { _ in await responses.next(17) })
        defer { home.model.reader.close() }
        for i in 0...512 {
            #expect(await home.titleDetail.probeDuration(for: rig.root.appendingPathComponent("file\(i)")) == 17)
        }
        #expect(!home.titleDetail.hasCachedDurationProbe(for: rig.root.appendingPathComponent("file0")))
        for i in 1...512 {
            #expect(await home.titleDetail.probeDuration(for: rig.root.appendingPathComponent("file\(i)")) == 17)
        }
        #expect(await responses.count == 513)
    }

    @Test func historyOffThenOnInvalidatesSuspendedProbeEvenWithSameFinalBoolean() async throws {
        let rig = try HomeLibraryRig(label: "agy-detail-history-cycle")
        defer { rig.finish() }
        let store = try #require(rig.library.artworkStore)
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        prefs.value.persistHistory = true
        let (entered, start) = AsyncStream<Void>.makeStream()
        let (finish, release) = AsyncStream<Void>.makeStream()
        defer { start.finish(); release.finish() }
        let home = FlayerHomeService(library: rig.library, preferences: prefs, online: nil, isPassive: false,
            probeDuration: { _ in start.yield(); for await _ in finish { break }; return 20 })
        defer { home.model.reader.close() }
        let url = rig.root.appendingPathComponent("fixture")
        let op = Task { await home.titleDetail.probeDuration(for: url) }
        for await _ in entered { break }
        store.setFrameWorkEnabled(false); store.setFrameWorkEnabled(true)
        release.yield()
        #expect(await op.value == nil)
        #expect(!home.titleDetail.hasCachedDurationProbe(for: url))
    }

    @Test func historyDisabledWhileProbeIsRunningDiscardsItsResult() async throws {
        let rig = try HomeLibraryRig(label: "agy-detail-history")
        defer { rig.finish() }
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        prefs.value.persistHistory = true
        let (entered, start) = AsyncStream<Void>.makeStream()
        let (finish, release) = AsyncStream<Void>.makeStream()
        defer { start.finish(); release.finish() }
        let home = FlayerHomeService(library: rig.library, preferences: prefs, online: nil,
            isPassive: false, probeDuration: { _ in
                start.yield(); for await _ in finish { break }; return 12
            })
        defer { home.model.reader.close() }
        let url = rig.root.appendingPathComponent("local-fixture")
        let operation = Task { await home.titleDetail.probeDuration(for: url) }
        for await _ in entered { break }
        prefs.value.persistHistory = false
        release.yield()
        #expect(await operation.value == nil)
        prefs.value.persistHistory = true
        #expect(!home.titleDetail.hasCachedDurationProbe(for: url))
    }
}


@Suite struct AgyCaptureFrameTests {
    @Test func repeatedConversionsPreserveDimensionsAndEachFramesRGB() throws {
        let width = 7, height = 3
        for (b,g,r) in [(UInt8(0),UInt8(0),UInt8(255)), (255,0,0), (0,255,0), (0,0,255)] {
            var pixel: CVPixelBuffer?
            let attrs = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]] as CFDictionary
            try #require(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs, &pixel) == kCVReturnSuccess)
            let buffer = try #require(pixel)
            try #require(CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess)
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0..<height {
                for x in 0..<width {
                    let i = y * stride + x * 4
                    base[i] = b; base[i+1] = g; base[i+2] = r; base[i+3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            let image = try CaptureFrameConverter.cgImage(from: buffer)
            #expect(image.width == width && image.height == height)
            let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0,y: 0,width: width,height: height))
            let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
            for i in 0..<(width*height) {
                let components = [bytes[4*i],bytes[4*i+1],bytes[4*i+2],bytes[4*i+3]]
                #expect(zip(components, [r,g,b,255]).allSatisfy { abs(Int($0.0)-Int($0.1)) <= 2 })
            }
        }
    }
}
