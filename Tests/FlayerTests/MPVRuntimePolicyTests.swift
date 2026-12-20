import Foundation
import Testing
@testable import Flayer

@Suite("Native media transport policy", .serialized)
struct MPVRuntimePolicyTests {
    // The extra gate can pass a staged release dylib; default CI uses its usual installed test runtime.
    private static var runtimeConfiguration: MPVBackendConfiguration {
        .init(libraryPath: ProcessInfo.processInfo.environment["FLAYER_TEST_MPV_POLICY_LIBRARY"],
              audioEnabled: false, frameWidth: 32, frameHeight: 32)
    }
    private static var hasRuntime: Bool {
        if let library = runtimeConfiguration.libraryPath { return FileManager.default.fileExists(atPath: library) }
        return MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }
    }
    @Test(.enabled(if: MPVRuntimePolicyTests.hasRuntime))
    func nativeTLSVerificationEnabledBeforeAnyLoad() async throws {
        let core = try MPVBackend(configuration: Self.runtimeConfiguration)
        do {
            #expect(try await core.propertyFlag("tls-verify") == true)
            if let file = Self.runtimeConfiguration.libraryPath { #expect(await core.libraryPath == file) }
        } catch { await core.close(); throw error }
        await core.close()
    }
}

private final class RuntimeSampleCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
    var value: Int { lock.withLock { count } }
}

extension MPVRuntimePolicyTests {
    @Test func bundledCAFallbackPreservesExplicitTrustAndForeignLibraries() {
        let frameworks = URL(fileURLWithPath: "/test/App.app/Contents/Frameworks", isDirectory: true)
        let packaged = frameworks.appendingPathComponent("libmpv.2.dylib")
        let external = URL(fileURLWithPath: "/test/elsewhere/libmpv.2.dylib")
        #expect(MPVBackend.bundledFallbackCA(library: packaged, frameworks: frameworks, hasTrustOverride: false, isReadable: { $0 == "/etc/ssl/cert.pem" }) == "/etc/ssl/cert.pem")
        for (library, directory, custom, readable) in [
            (packaged, Optional(frameworks), true, true), (external, frameworks, false, true),
            (packaged, frameworks, false, false), (packaged, nil, false, true)
        ] {
            #expect(MPVBackend.bundledFallbackCA(library: library, frameworks: directory, hasTrustOverride: custom, isReadable: { _ in readable }) == nil)
        }
    }

    @Test func frameworkSymlinkToExternalLibraryPreservesThatLibraryTrustSource() throws {
        let fm = FileManager.default, dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let frameworks = dir.appendingPathComponent("Frameworks", isDirectory: true)
        try fm.createDirectory(at: frameworks, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let outside = dir.appendingPathComponent("external.dylib"), link = frameworks.appendingPathComponent("libmpv.dylib")
        try Data().write(to: outside); try fm.createSymbolicLink(at: link, withDestinationURL: outside)
        #expect(MPVBackend.bundledFallbackCA(library: link, frameworks: frameworks, hasTrustOverride: false, isReadable: { _ in true }) == nil)
    }

    @Test func positionThrottleHasNoFirstDelayAndNeverExceedsOneTick() {
        #expect(MPVBackend.positionDelay(last: nil, now: 200) == nil)
        #expect(MPVBackend.positionDelay(last: 200, now: 200.10) == nil)
        #expect(abs((MPVBackend.positionDelay(last: 200, now: 200.02) ?? -1) - 0.03) < 0.000001)
        #expect(MPVBackend.positionDelay(last: 200, now: 200) == 0.05)
        #expect(MPVBackend.positionDelay(last: 200, now: -5) == 0.05)
    }

    @Test(.enabled(if: MPVRuntimePolicyTests.hasRuntime))
    func readinessAndFrameWaitUseOnlyInjectedElapsedTime() async throws {
        let reads = RuntimeSampleCounter()
        var cfg = Self.runtimeConfiguration
        cfg.monotonicNow = { Double(reads.next() * 100) }
        let core = try MPVBackend(configuration: cfg)
        do {
            let before = reads.value
            do { try await core.waitUntilReady(timeout: .nan); Issue.record("An idle backend cannot be ready") }
            catch MPVBackendError.timedOut {}
            #expect(reads.value == before + 2)
            let next = reads.value
            do { _ = try await core.waitForFrame(after: .max, timeout: .infinity); Issue.record("No such frame") }
            catch MPVBackendError.timedOut {}
            #expect(reads.value == next + 2)
        } catch { await core.close(); throw error }
        await core.close()
    }

    // No file reads, codecs, FFmpeg CLI, audio output, or credentials are needed to construct this origin.
    private static func wav() -> Data {
        var data = Data()
        func ascii(_ value: String) { data.append(contentsOf: value.utf8) }
        func number<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        let count: UInt32 = 16_000
        ascii("RIFF"); number(count + 36); ascii("WAVEfmt "); number(UInt32(16))
        number(UInt16(1)); number(UInt16(1)); number(UInt32(8_000)); number(UInt32(16_000))
        number(UInt16(2)); number(UInt16(16)); ascii("data"); number(count); data.append(Data(count: Int(count)))
        return data
    }

    @Test(.enabled(if: MPVRuntimePolicyTests.hasRuntime))
    func directLiveRecoversOne503AndRestoresUnrelatedStreamOptions() async throws {
        let attempts = RuntimeSampleCounter(), payload = Self.wav()
        let server = try LoopbackHTTPServer { _ in
            if attempts.next() == 1 { return .text("try again", status: 503) }
            return .init(headers: ["Content-Type": "audio/wav"], body: payload)
        }
        let origin = try await server.start(); defer { server.stop() }
        let core = try MPVBackend(configuration: Self.runtimeConfiguration)
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try payload.write(to: local); defer { try? FileManager.default.removeItem(at: local) }
        do {
            // Exercise this path on the release lib and on dev builds that also have curl.
            // This choice affects only this isolated test instance, never an app/production default.
            if try await core.propertyFlag("curl-enabled") == true {
                try await core.setProperty("curl-enabled", flag: false)
            }
            try await core.setProperty("stream-lavf-o", string: "icy=0")
            try await core.load(url: origin.appendingPathComponent("fixture.wav"), headers: [:], autoplay: false,
                                confirmedDirectLive: true, openingPlaybackIntent: nil)
            try await core.waitUntilReady(timeout: 5)
            #expect(try await core.propertyString("user-agent") == MPVBackend.defaultUserAgent)
            let options = try #require(try await core.propertyString("stream-lavf-o"))
            #expect(options.contains("icy=0")); #expect(options.contains("reconnect_on_http_error=5xx"))
            #expect(options.contains("reconnect_max_retries=1")); #expect(options.contains("reconnect_streamed=1"))
            #expect(!options.contains("reconnect_on_network_error=1")); #expect(!options.contains("reconnect_at_eof=1"))
            #expect(attempts.value >= 2)
            try await core.load(url: origin.appendingPathComponent("cached.wav"), headers: ["User-Agent": "FixturePlayer/1"],
                                autoplay: false, networkCache: .cachedRemoteFile, confirmedDirectLive: true, openingPlaybackIntent: nil)
            try await core.waitUntilReady(timeout: 3)
            #expect(try await core.propertyString("stream-lavf-o") == "icy=0")
            #expect(try await core.propertyString("user-agent") == "FixturePlayer/1")
            try await core.load(url: local, autoplay: false); try await core.waitUntilReady(timeout: 3)
            #expect(try await core.propertyString("stream-lavf-o") == "icy=0")
            #expect((await core.playbackSnapshot()).duration > 0)
        } catch { await core.close(); throw error }
        await core.close()
    }

    @Test(.enabled(if: MPVRuntimePolicyTests.hasRuntime), arguments: [403, 503])
    func blockedHTTPStatusNeverTurnsIntoAnUnboundedRetry(status: Int) async throws {
        let attempts = RuntimeSampleCounter()
        let server = try LoopbackHTTPServer { _ in
            _ = attempts.next()
            return .text("fixture status", status: status)
        }
        let origin = try await server.start(); defer { server.stop() }
        let core = try MPVBackend(configuration: Self.runtimeConfiguration)
        do {
            let nativeCurl = try await core.propertyFlag("curl-enabled") == true
            try await core.load(url: origin.appendingPathComponent("fixture.wav"), headers: [:], autoplay: false,
                                confirmedDirectLive: true, openingPlaybackIntent: nil)
            do { try await core.waitUntilReady(timeout: 5); Issue.record("Origin returned only errors") }
            catch MPVBackendError.operation {}
            #expect(attempts.value == (status == 503 && !nativeCurl ? 2 : 1))
        } catch { await core.close(); throw error }
        await core.close()
    }

    @Test(arguments: [false, true])
    func huyaProxyRefusalFinishesWithoutMetadataOrSockets(afterMetadata: Bool) async throws {
        let lookups = RuntimeSampleCounter(), notes = RuntimeSampleCounter()
        let sourceData = Data(#"{"data":[{"gameLiveInfo":{"uid":7}}]}"#.utf8)
        let room = LiveRoomInfo(platform: LivePlatformMatcher.info("huya"), roomID: "fixture",
                                pageURL: URL(string: "https://room.example.invalid/")!, title: "",
                                sourceData: afterMetadata ? sourceData : nil)
        let connector = HuyaDanmakuConnector(room: room, session: .init(store: LiveSessionStore()),
            onProxyRequired: { _ = notes.next() }, systemProxyRequired: { url in
                #expect(url == HuyaWebSocketTransport.proxyLookupURL)
                return lookups.next() >= (afterMetadata ? 2 : 1)
            })
        var items = 0
        for await _ in connector.stream() { items += 1 }
        let status = await connector.status(), diagnostics = await connector.diagnostics()
        #expect(items == 0); #expect(status.state == .failed); #expect(status.lastErrorCategory == .permissionDenied)
        #expect(status.reconnectionAttempts == 0); #expect(diagnostics.lastFailureStage == "proxy-policy")
        #expect(diagnostics.transportReleased); #expect(notes.value == 1); #expect(lookups.value == (afterMetadata ? 2 : 1))
        await connector.close()
        #expect((await connector.status()).state == .closed)
    }
}

extension MPVRuntimePolicyTests {
    @Test(.enabled(if: MPVRuntimePolicyTests.hasRuntime
            && FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")
            && FileManager.default.isExecutableFile(atPath: "/usr/bin/openssl")))
    func positiveTLSFixtureUsesOnlyExplicitTemporaryTrust() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("flayer-native-tls-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: dir) }
        let config = dir.appendingPathComponent("fixture.cnf")
        let cnf = """
            [req]
            distinguished_name = name
            [name]
            [cert]
            basicConstraints = critical,CA:TRUE
            subjectAltName = IP:127.0.0.1
            keyUsage = critical,digitalSignature,keyEncipherment,keyCertSign
            extendedKeyUsage = serverAuth
            """
        try cnf.write(to: config, atomically: true, encoding: .utf8)
        for name in ["server", "other"] {
            let r = try await BackendProcess.run(executable: URL(fileURLWithPath: "/usr/bin/openssl"), arguments: [
                "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256", "-days", "1", "-subj", "/CN=" + name,
                "-config", config.path, "-extensions", "cert", "-keyout", dir.appendingPathComponent(name + ".key").path,
                "-out", dir.appendingPathComponent(name + ".pem").path
            ], timeout: 8, outputLimit: 8192, discardStdout: true)
            try #require(r.status == 0)
        }
        try Self.wav().write(to: dir.appendingPathComponent("fixture.wav"))
        // No system trust store, real host, account or hardcoded workstation proxy is consulted.
        let env = ProcessInfo.processInfo.environment
        let fixturePort = env["FLAYER_TEST_TLS_PORT_SEED"].flatMap(UInt16.init)
            ?? (env["FLAYER_TEST_LOOPBACK_PORT_SEED"] == nil ? 0 : 24910)
        let arguments = ["-I", "-c", #"""
            import http.server, os, pathlib, signal, ssl, sys
            os.chdir(sys.argv[2])
            signal.alarm(20)
            class Fixture(http.server.BaseHTTPRequestHandler):
                def do_GET(self):
                    if self.path != '/fixture.wav':
                        self.send_error(404); return
                    data = pathlib.Path('fixture.wav').read_bytes()
                    self.send_response(200)
                    self.send_header('Content-Type', 'audio/wav')
                    self.send_header('Content-Length', str(len(data))); self.end_headers(); self.wfile.write(data)
                def log_message(self, *args): pass
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.load_cert_chain('server.pem', 'server.key')
            seed = int(sys.argv[1])
            for port in ([seed, seed + 1] if 0 < seed < 65535 else [0]):
                try: httpd = http.server.HTTPServer(('127.0.0.1', port), Fixture); break
                except OSError: pass
            else: raise SystemExit(2)
            httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
            pathlib.Path('port.new').write_text(str(httpd.server_port))
            pathlib.Path('port.new').replace('port')
            httpd.serve_forever()
            """#, String(fixturePort), dir.path]
        let server = Task {
            try await BackendProcess.run(executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: arguments,
                                         timeout: 20, outputLimit: 8192, discardStdout: true)
        }
        do {
            let ready = dir.appendingPathComponent("port")
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            while !fm.fileExists(atPath: ready.path), ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            try #require(fm.fileExists(atPath: ready.path))
            let port = try #require(UInt16(try String(contentsOf: ready, encoding: .utf8)))
            let endpoint = try #require(URL(string: "https://127.0.0.1:\(port)/fixture.wav"))
            try await checkFixtureTrust(endpoint: endpoint, dir: dir)
        } catch { server.cancel(); _ = try? await server.value; throw error }
        server.cancel(); _ = try? await server.value
    }

    private func checkFixtureTrust(endpoint: URL, dir: URL) async throws {
        for (anchor, accepts) in [("server.pem", true), ("other.pem", false)] {
            // New client for each anchor: a previously verified HTTP/TLS connection must not be reused.
            let core = try MPVBackend(configuration: Self.runtimeConfiguration)
            do {
                try #require(try await core.propertyFlag("tls-verify") == true)
                try await core.setProperty("tls-ca-file", string: dir.appendingPathComponent(anchor).path)
                try await core.load(url: endpoint, autoplay: false)
                if accepts {
                    try await core.waitUntilReady(timeout: 4)
                    #expect((await core.playbackSnapshot()).duration > 0)
                } else {
                    do { try await core.waitUntilReady(timeout: 4); Issue.record("Unrelated fixture trust anchor was accepted") }
                    catch MPVBackendError.operation {}
                }
            } catch { await core.close(); throw error }
            await core.close()
        }
    }
}

extension MPVRuntimePolicyTests {
    @Test(.enabled(if: MPVRuntimePolicyTests.hasRuntime))
    func nativeMediaRefusesUnsupportedExplicitProxyWithoutOpeningASocket() async throws {
        let core = try MPVBackend(configuration: Self.runtimeConfiguration)
        let target = URL(string: "https://media.example.invalid/fixture.wav")!
        do {
            try await core.configureAppMediaProxy("HTTP://proxy.example.invalid:8080", for: target)
            #expect(try await core.propertyString("http-proxy") == "http://proxy.example.invalid:8080")
            for proxy in ["socks5://proxy.example.invalid:1080", "https://proxy.example.invalid", "http://"] {
                do { try await core.configureAppMediaProxy(proxy, for: target); Issue.record("Unsupported proxy accepted") }
                catch let e as FlayerError {
                    #expect(e.category == .permissionDenied); #expect(!e.message.contains("proxy.example.invalid"))
                }
                #expect(try await core.propertyString("http-proxy") == "http://proxy.example.invalid:8080")
                #expect((await core.playbackSnapshot()).state == .idle)
            }
            try await core.configureAppMediaProxy("", for: URL(fileURLWithPath: "/fixture.wav"))
            #expect(try await core.propertyString("http-proxy") == "")
        } catch { await core.close(); throw error }
        await core.close()
    }
}
