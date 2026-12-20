import Foundation
import Testing
@testable import Flayer

@Suite("Decoder capabilities and bounded HTTP transfer", .serialized)
struct SharedNetworkPrimitiveTests {
    @Test func codecNamesNormalizeToOneFamily() {
        let table: [(String?, FlayerDecoderCapabilities.Family)] = [
            ("avc1.64002A", .avc), ("h264", .avc), ("H.264 / AVC", .avc),
            ("hev1", .hevc), ("hvc1.2.4.L153.B0", .hevc), ("bytevc1", .hevc), ("h265", .hevc), ("dvh1.05.06", .hevc),
            ("vp09.00.51.08", .vp9), ("vp9", .vp9), ("Google VP9", .vp9),
            ("av01.0.13M.08", .av1), ("dav1", .av1), ("libdav1d", .av1), ("Alliance for Open Media AV1", .av1),
            ("vvc1", .vvc), ("vvi1", .vvc), ("h266", .vvc),
            ("ap4h", .prores), ("apcn", .prores), ("prores", .prores), ("apv", .apv),
            (nil, .other), ("", .other), ("mpeg2video", .other),
        ]
        for (raw, family) in table { #expect(FlayerDecoderCapabilities.family(raw) == family, "\(raw ?? "nil")") }
    }

    @Test func twitchCodecsFollowHardwareSupport() {
        #expect(FlayerDecoderCapabilities(hardware: [.avc]).twitchSupportedCodecs == "h264")
        #expect(FlayerDecoderCapabilities(hardware: [.avc, .hevc]).twitchSupportedCodecs == "h264,h265")
        #expect(FlayerDecoderCapabilities(hardware: [.avc, .hevc, .av1]).twitchSupportedCodecs == "h264,h265,av1")
        let caps = FlayerDecoderCapabilities(hardware: [.hevc])
        #expect(caps.isHardware("hvc1") && !caps.isHardware("av01"))
    }

    @Test func thisMacReportsHardwareDecodersFromVideoToolbox() {
        let caps = FlayerDecoderCapabilities.probe()
        // Every Mac that runs this macOS decodes H.264 and HEVC in hardware.
        #expect(caps.hardware.isSuperset(of: [.avc, .hevc]))
        #expect(caps.performanceCores >= 1)
        #expect(!caps.hardware.contains(.vvc) && !caps.hardware.contains(.apv))
    }

    @Test func redirectPolicyIsExplicit() {
        let a = URL(string: "https://media.example:8920/a")!
        #expect(!BoundedHTTPTransfer.allows(.refuse, from: a, to: a, count: 0))
        #expect(BoundedHTTPTransfer.allows(.sameOrigin(maximum: 5), from: a, to: URL(string: "https://media.example:8920/b"), count: 0))
        #expect(!BoundedHTTPTransfer.allows(.sameOrigin(maximum: 5), from: a, to: URL(string: "https://media.example/b"), count: 0))
        #expect(!BoundedHTTPTransfer.allows(.sameOrigin(maximum: 5), from: a, to: URL(string: "http://media.example:8920/b"), count: 0))
        #expect(!BoundedHTTPTransfer.allows(.sameOrigin(maximum: 5), from: a, to: URL(string: "https://media.example:8920/b"), count: 5))
        #expect(BoundedHTTPTransfer.allows(.sameOrigin(maximum: 1), from: URL(string: "https://media.example/a"), to: URL(string: "https://media.example:443/b"), count: 0))
        #expect(!BoundedHTTPTransfer.allows(.sameOrigin(maximum: 1), from: URL(string: "https://media.example/a"), to: URL(string: "https://guest@media.example/b"), count: 0))
        let hosts = BoundedHTTPTransfer.RedirectPolicy.httpsHosts(["objects.githubusercontent.com"], maximum: 3)
        #expect(BoundedHTTPTransfer.allows(hosts, from: a, to: URL(string: "https://objects.githubusercontent.com/x"), count: 2))
        #expect(!BoundedHTTPTransfer.allows(hosts, from: a, to: URL(string: "http://objects.githubusercontent.com/x"), count: 0))
        #expect(!BoundedHTTPTransfer.allows(hosts, from: a, to: URL(string: "https://evil.example/x"), count: 0))
    }

    @Test func bodyIsHashedCappedAndStreamedToAPrivateFile() async throws {
        let body = Data((0..<70_000).map { UInt8($0 % 251) })
        TransferFixtureProtocol.reset { _ in (200, [body.prefix(30_000), body.suffix(40_000)]) }
        let config = BoundedHTTPTransfer.hardenedConfiguration(timeout: 5)
        config.protocolClasses = [TransferFixtureProtocol.self]
        let request = URLRequest(url: URL(string: "https://fixture.invalid/file")!)

        let inMemory = try await BoundedHTTPTransfer(configuration: config, maximumBytes: 100_000).run(request)
        #expect(inMemory.data == body && inMemory.byteCount == body.count)
        let expected = try await Self.shasum(body)
        #expect(inMemory.sha256 == expected)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-transfer-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("download")
        let streamed = try await BoundedHTTPTransfer(configuration: config, maximumBytes: 100_000, destination: file).run(request)
        #expect(streamed.data.isEmpty && streamed.sha256 == expected)
        #expect(try Data(contentsOf: file) == body)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        // An existing destination is never overwritten.
        await #expect(throws: BoundedHTTPTransfer.TransferError.file) {
            _ = try await BoundedHTTPTransfer(configuration: config, maximumBytes: 100_000, destination: file).run(request)
        }

        let capped = dir.appendingPathComponent("capped")
        await #expect(throws: BoundedHTTPTransfer.TransferError.tooLarge) {
            _ = try await BoundedHTTPTransfer(configuration: config, maximumBytes: 50_000, destination: capped).run(request)
        }
        #expect(!FileManager.default.fileExists(atPath: capped.path), "A failed transfer removes its partial file")

        TransferFixtureProtocol.reset { _ in (404, [Data("missing".utf8)]) }
        let missing = try await BoundedHTTPTransfer(configuration: config, maximumBytes: 100_000).run(request)
        #expect(missing.http.statusCode == 404 && missing.data.isEmpty)
        _ = try await BoundedHTTPTransfer(configuration: config, maximumBytes: 100_000, destination: capped).run(request)
        #expect(!FileManager.default.fileExists(atPath: capped.path))
        _ = try await BoundedHTTPTransfer(configuration: config, maximumBytes: 100_000, destination: file).run(request)
        #expect(try Data(contentsOf: file) == body)

    }

    @Test func cloudStatusOnlyAndBoundedErrorPrefixStillWorkWithFileLifetimeFixes() async throws {
        let config = BoundedHTTPTransfer.hardenedConfiguration(timeout: 5)
        config.protocolClasses = [TransferFixtureProtocol.self]
        let request = URLRequest(url: URL(string: "https://fixture.invalid/cloud")!)
        TransferFixtureProtocol.reset { _ in (429, [Data("server diagnostic".utf8)]) }
        let error = try await BoundedHTTPTransfer(configuration: config, maximumBytes: 32, errorBodyLimit: 6).run(request)
        #expect(error.http.statusCode == 429 && error.data == Data("server".utf8) && error.byteCount == 6 && error.sha256.isEmpty)
        TransferFixtureProtocol.reset { _ in (200, [Data("ignored".utf8)]) }
        let status = try await BoundedHTTPTransfer(configuration: config, maximumBytes: 1, discardBodyForStatuses: [200]).run(request)
        #expect(status.http.statusCode == 200 && status.byteCount == 0 && status.data.isEmpty)
    }

    private static func shasum(_ data: Data) async throws -> String {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-sha-" + UUID().uuidString)
        try data.write(to: file); defer { try? FileManager.default.removeItem(at: file) }
        let result = try await BackendProcess.run(executable: URL(fileURLWithPath: "/usr/bin/shasum"), arguments: ["-a", "256", file.path], timeout: 10)
        return String(String(decoding: result.stdout, as: UTF8.self).split(separator: " ").first ?? "")
    }
}

private final class TransferFixtureProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var handler: ((URLRequest) -> (Int, [Data]))?
    static func reset(_ value: @escaping (URLRequest) -> (Int, [Data])) { lock.lock(); handler = value; lock.unlock() }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); let handler = Self.handler; Self.lock.unlock()
        guard let handler, let url = request.url else { client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return }
        let (status, chunks) = handler(request)
        let length = chunks.reduce(0) { $0 + $1.count }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "\(length)"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in chunks { client?.urlProtocol(self, didLoad: chunk) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
