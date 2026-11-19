import AppKit
import CryptoKit
import Foundation
import Testing
@testable import Flayer

/// T4 protocol acceptance against an explicitly provisioned, anonymous,
/// loopback-only fixture. This does not pretend a media GET is a directory UI.
@Suite("Loopback remote file protocol acceptance", .serialized)
@MainActor struct LocalRemoteServiceTests {
    private nonisolated static let enabled = ProcessInfo.processInfo.environment["FLAYER_LOCAL_REMOTE_METADATA"] != nil

    @Test(.enabled(if: enabled))
    func remoteInputOpensFTPHTTPAndDAVWithActualDecodedFramesAndSeeking() async throws {
        let environment = ProcessInfo.processInfo.environment
        let metadataPath = try #require(environment["FLAYER_LOCAL_REMOTE_METADATA"])
        let metadata = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: metadataPath))) as? [String: Any])
        #expect(metadata["host"] as? String == "127.0.0.1")
        let ftpPort = try #require(metadata["ftpPort"] as? Int), davPort = try #require(metadata["davPort"] as? Int)
        guard (1...65535).contains(ftpPort), (1...65535).contains(davPort), metadata["host"] as? String == "127.0.0.1" else {
            throw MPVBackendError.invalidInput("Remote acceptance requires loopback-only test servers")
        }
        let filename = try #require(metadata["mediaName"] as? String)
        guard !filename.contains("/"), !filename.contains("\0") else { throw MPVBackendError.invalidInput("Invalid fixture name") }
        let ftpNames = metadata["ftpMediaNames"] as? [String] ?? [filename]
        guard (1...8).contains(ftpNames.count), ftpNames.allSatisfy({ !$0.contains("/") && !$0.contains("\0") }) else { throw MPVBackendError.invalidInput("Invalid generated FTP fixtures") }
        let cases = ftpNames.map { ("ftp", ftpPort, $0) } + [("http", davPort, filename), ("dav", davPort, filename)]
        var results: [[String: Any]] = []
        for (index, value) in cases.enumerated() {
            let (scheme, port, name) = value
            var parts = URLComponents(); parts.scheme = scheme; parts.host = "127.0.0.1"; parts.port = port; parts.path = "/" + name
            let url = try #require(parts.url)
            do {
                var result = try await exercise(url, requestedScheme: scheme)
                result["fixtureIndex"] = index; results.append(result)
            }
            catch {
                let category = (error as? FlayerError)?.category.rawValue ?? "native-or-timeout"
                results.append(["fixtureIndex": index, "requestedScheme": scheme, "passed": false, "failureCategory": category])
                Issue.record("Loopback \(scheme) fixture \(index) playback failed (\(category)); no credentials are used")
            }
        }
        if let output = environment["FLAYER_LOCAL_REMOTE_REPORT"] {
            let file = URL(fileURLWithPath: output)
            let object: [String: Any] = ["scope": "Generated local fixture; actual mpv demux, decode, playback position and seek, no directory browsing UI",
                "softwareRendering": true, "audioSink": "null", "results": results]
            try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted,.sortedKeys]).write(to: file, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        #expect(results.count == cases.count && results.allSatisfy { $0["passed"] as? Bool == true })
    }

    private func exercise(_ url: URL, requestedScheme: String) async throws -> [String: Any] {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-loopback-remote-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let suite = "flayer.area.acceptance.remote." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: directory.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: directory.appendingPathComponent("library.sqlite")), commandDefaults: defaults)
        let runtime = try #require(c.commandRuntime)
        var errors: [FlayerError] = [], requests = 0
        runtime.errorHandler = { errors.append($0) }
        runtime.inputHandler = { request in
            #expect(request.purpose == .openURL && request.currentText == "ftp://")
            requests += 1; return .text(url.absoluteString)
        }
        let command = FlayerCommandID(rawValue: "flayer.menu.101_0_1_3")
        let state = try #require(runtime.state(of: command))
        #expect(state.isEnabled)
        do {
            #expect(runtime.perform(command))
            try await wait(seconds: 12) {
                if !errors.isEmpty { throw errors[0] }
                if case .failed(let error) = c.model.phase { throw error }
                return c.model.media != nil && c.model.duration != nil && c.model.position > 0.25
            }
            let core = try #require(c.mpv)
            var firstDecoded: MPVSoftwareFrame?
            try await wait(seconds: 3) {
                guard let frame = try await core.softwareFrame(), Self.hasDecodedPixels(frame) else { return false }
                firstDecoded = frame; return true
            }
            let first = try #require(firstDecoded)
            let firstState = await core.playbackSnapshot()
            #expect(firstState.width == 320 && firstState.height == 180 && firstState.duration > 11.5)
            #expect(firstState.seekable && firstState.tracks.contains { $0.kind == "video" } && firstState.tracks.contains { $0.kind == "audio" })
            let before = firstState.position
            try await wait(seconds: 4) { (await core.playbackSnapshot()).position >= before + 0.45 }
            c.pause()
            try await wait(seconds: 3) { if case .paused = c.model.phase { return true }; return false }
            c.seek(.absolute(8))
            try await wait(seconds: 4) { abs((await core.playbackSnapshot()).position - 8) < 0.15 }
            var next: MPVSoftwareFrame?
            try await wait(seconds: 3) {
                guard let frame = try await core.softwareFrame(), frame.revision > first.revision, frame.rgba != first.rgba,
                      Self.hasDecodedPixels(frame) else { return false }
                next = frame; return true
            }
            let after = await core.playbackSnapshot(), second = try #require(next)
            #expect(requests == 1 && errors.isEmpty)
            let result: [String: Any] = ["requestedScheme": requestedScheme, "openedScheme": c.originalSource?.url.scheme ?? "unknown",
                "passed": true, "typedInputRequests": requests, "engine": c.model.engine.rawValue,
                "duration": after.duration, "seekable": after.seekable, "positionBeforeProgress": before,
                "positionAfterSeek": after.position, "frameBeforeSHA256": SHA256.hash(data: first.rgba).map { String(format: "%02x", $0) }.joined(),
                "frameAfterSHA256": SHA256.hash(data: second.rgba).map { String(format: "%02x", $0) }.joined(),
                "videoTracks": after.tracks.filter { $0.kind == "video" }.count, "audioTracks": after.tracks.filter { $0.kind == "audio" }.count]
            runtime.shutdown(); await c.shutdown(); c.library.close()
            defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory)
            return result
        } catch {
            runtime.shutdown(); await c.shutdown(); c.library.close()
            defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private func wait(seconds: Double, _ predicate: () async throws -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while ProcessInfo.processInfo.systemUptime < deadline {
            if try await predicate() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw MPVBackendError.timedOut
    }

    private nonisolated static func hasDecodedPixels(_ frame: MPVSoftwareFrame) -> Bool {
        var colored = 0, sampled = 0
        for index in stride(from: 0, to: frame.rgba.count, by: 64) {
            guard index + 2 < frame.rgba.count else { break }
            sampled += 1
            if frame.rgba[index] > 12 || frame.rgba[index + 1] > 12 || frame.rgba[index + 2] > 12 { colored += 1 }
        }
        return sampled > 0 && colored > sampled / 100
    }
}

@Suite("FTP path boundary normalization")
struct FTPPathBoundaryTests {
    @Test func pathsDecodeOnceWithoutChangingAuthorityOrOpaqueSuffixes() throws {
        let cases = [
            ("ftp://viewer%40example.invalid@example.invalid:2121/01%20clip.mp4?mode=one%2Ftwo#frag%20x", "ftp://viewer%40example.invalid@example.invalid:2121/01 clip.mp4?mode=one%2Ftwo#frag%20x"),
            ("ftp://[::1]:2121/02%20%E4%B8%AD%E6%96%87.mp4", "ftp://[::1]:2121/02 中文.mp4"),
            ("ftps://example.invalid/03%20Hash%23Question%3F.mp4", "ftps://example.invalid/03 Hash#Question?.mp4"),
            ("ftp://example.invalid/04%20Percent%25.mp4", "ftp://example.invalid/04 Percent%.mp4"),
            ("ftp://example.invalid/encoded%2520literal.mp4", "ftp://example.invalid/encoded%20literal.mp4")]
        for (input, expected) in cases {
            let url = try #require(URL(string: input))
            #expect(try MPVBackend.ftpMediaAddress(url) == expected)
        }
        let http = try #require(URL(string: "https://example.invalid/clip%20name.mp4?line=one%2Ftwo#frag%20x"))
        #expect(try MPVBackend.ftpMediaAddress(http) == http.absoluteString)
    }

    @Test func decodedControlCharactersAreRejectedBeforeFTPCommands() throws {
        for encoded in ["%00", "%0D", "%0A", "%09", "%7F"] {
            let url = try #require(URL(string: "ftp://example.invalid/path" + encoded + "clip.mp4"))
            #expect(throws: MPVBackendError.self) { try MPVBackend.ftpMediaAddress(url) }
        }
    }
}
