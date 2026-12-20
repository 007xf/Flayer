import CryptoKit
import Foundation
import Testing
@testable import Flayer

/// The downloader against a `URLProtocol` stub: every request is answered from memory, an unknown address is a 404, and nothing
/// reaches the network. Each test uses its own models folder under the temporary directory.
@Suite("Whisper model downloader", .serialized)
struct WhisperModelDownloaderTests {
    // MARK: Fixtures

    private static let host = "https://huggingface.co/test/repo/resolve/main/"

    private struct Fixture {
        let root: URL
        let folder: URL
        let entry: WhisperModelEntry
        let body: Data
        let url: URL
    }

    private static func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    /// A catalogue-shaped entry for `body`, with its own file name and address, and a models folder that does not exist yet.
    private static func fixture(_ name: String = "ggml-test.bin", body: Data? = nil, claimedBytes: Int64? = nil, claimedSHA: String? = nil) -> Fixture {
        WhisperDownloadStub.reset()
        let data = body ?? Data((0..<64 * 1024).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        let token = UUID().uuidString.prefix(8).lowercased()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-ModelDownload-" + UUID().uuidString, isDirectory: true)
        let url = URL(string: host + token + "/" + name)!
        let entry = WhisperModelEntry(id: String(name.dropLast(4)), kind: .speech, fileName: name, bytes: claimedBytes ?? Int64(data.count),
                                      sha256: claimedSHA ?? sha(data), url: url, name: { "Test model" }, hint: { "" })
        return Fixture(root: root, folder: root.appendingPathComponent("Models", isDirectory: true), entry: entry, body: data, url: url)
    }

    private static func downloader(_ fixture: Fixture, freeSpace: @escaping WhisperModelDownloader.FreeSpace = { _ in Int64.max }) -> WhisperModelDownloader {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WhisperDownloadStub.self]
        return WhisperModelDownloader(modelsFolder: fixture.folder, sessionConfiguration: configuration, freeSpace: freeSpace)
    }

    private static func permissions(_ url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) as? NSNumber)?.intValue ?? -1
    }

    private static func contents(_ folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    private static func thrown(_ operation: () async throws -> URL) async -> WhisperDownloadError? {
        do { _ = try await operation(); return nil } catch { return error as? WhisperDownloadError }
    }

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [WhisperDownloadProgress] = []
        func add(_ value: WhisperDownloadProgress) { lock.lock(); values.append(value); lock.unlock() }
        var all: [WhisperDownloadProgress] { lock.lock(); defer { lock.unlock() }; return values }
    }

    @Test func droppingIdleDownloaderReleasesItWithoutCallingInvalidate() {
        let f = Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        weak var weakDownloader: WhisperModelDownloader?
        autoreleasepool { let d = Self.downloader(f); weakDownloader = d }
        #expect(weakDownloader == nil)
    }

    @Test func invalidateBeforeStartingRejectsWithoutCreatingATask() async throws {
        let f = Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let d = Self.downloader(f); d.invalidate()
        #expect(await Self.thrown { try await d.download(f.entry) { _ in } } == .cancelled)
        #expect(WhisperDownloadStub.requestedURLs().isEmpty)
    }

    @Test func busyCompetitorCannotRemoveOwnersPartialFile() async throws {
        let f = Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        WhisperDownloadStub.set(f.url.absoluteString, .init(body: f.body, stallAfter: 8))
        let d = Self.downloader(f); defer { d.invalidate() }
        let t = Task { try await d.download(f.entry) { _ in } }; defer { t.cancel() }
        for _ in 0..<100 where WhisperDownloadStub.requestedURLs().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!WhisperDownloadStub.requestedURLs().isEmpty)
        let partial = d.partialURL(for: f.entry); try Data("sentinel".utf8).write(to: partial)
        #expect(await Self.thrown { try await d.download(f.entry) { _ in } } == .busy)
        #expect(try Data(contentsOf: partial) == Data("sentinel".utf8))
        d.cancel(); #expect(await Self.thrown { try await t.value } == .cancelled)
        #expect(!FileManager.default.fileExists(atPath: partial.path))
    }

    // MARK: Success

    @Test func aVerifiedFileEndsUpUnderItsCatalogueNameWithTheRightPermissions() async throws {
        let f = Self.fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        WhisperDownloadStub.set(f.url.absoluteString, .init(headers: ["Content-Disposition": "attachment; filename=\"evil-name.bin\""], body: f.body))
        let collected = Collector()
        let result = try await Self.downloader(f).download(f.entry) { collected.add($0) }
        #expect(result == f.folder.appendingPathComponent("ggml-test.bin"))
        #expect(try Data(contentsOf: result) == f.body)
        #expect(Self.contents(f.folder) == ["ggml-test.bin"], "no partial file is left, and the server's file name is ignored")
        #expect(Self.permissions(f.folder) == 0o700)
        #expect(Self.permissions(result) == 0o600)
        let last = try #require(collected.all.last)
        #expect(last.receivedBytes == Int64(f.body.count) && last.expectedBytes == f.entry.bytes && last.fraction == 1)
    }

    @Test func anExistingFileIsReplacedAndTheFolderKeepsItsMode() async throws {
        let f = Self.fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try FileManager.default.createDirectory(at: f.folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try Data("old".utf8).write(to: f.folder.appendingPathComponent("ggml-test.bin"))
        try Data("stale".utf8).write(to: f.folder.appendingPathComponent("ggml-test.bin.partial"))
        WhisperDownloadStub.set(f.url.absoluteString, .init(body: f.body))
        let result = try await Self.downloader(f).download(f.entry) { _ in }
        #expect(try Data(contentsOf: result) == f.body)
        #expect(Self.contents(f.folder) == ["ggml-test.bin"])
        #expect(Self.permissions(f.folder) == 0o755, "an existing folder is not touched")
    }

    @Test func aRedirectToAHuggingFaceCDNHostIsFollowed() async throws {
        let f = Self.fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let cdn = "https://cas-bridge.xethub.hf.co/xet/" + UUID().uuidString
        WhisperDownloadStub.set(f.url.absoluteString, .init(redirect: cdn))
        WhisperDownloadStub.set(cdn, .init(body: f.body))
        let result = try await Self.downloader(f).download(f.entry) { _ in }
        #expect(try Data(contentsOf: result) == f.body)
        #expect(WhisperDownloadStub.requestedURLs().contains(cdn))
    }

    // MARK: Refusals

    @Test(arguments: ["https://evil.example/model.bin", "http://cdn-lfs.huggingface.co/model.bin", "https://huggingface.co.evil.example/m.bin", "https://user:pw@huggingface.co/m.bin"])
    func aRedirectAnywhereElseIsRefusedAndNeverRequested(target: String) async throws {
        let f = Self.fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        WhisperDownloadStub.set(f.url.absoluteString, .init(redirect: target))
        WhisperDownloadStub.set(target, .init(body: f.body))
        let error = await Self.thrown { try await Self.downloader(f).download(f.entry) { _ in } }
        #expect(error == .redirectRefused)
        #expect(!WhisperDownloadStub.requestedURLs().contains(target), "the foreign address was not contacted")
        #expect(Self.contents(f.folder).isEmpty)
    }

    @Test func anEntryWhoseAddressIsNotOnTheAllowListIsNeverRequested() async throws {
        let f = Self.fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let foreign = WhisperModelEntry(id: "x", kind: .speech, fileName: "ggml-x.bin", bytes: 10, sha256: f.entry.sha256, url: URL(string: "https://evil.example/ggml-x.bin")!,
                                        name: { "x" }, hint: { "" })
        let error = await Self.thrown { try await Self.downloader(f).download(foreign) { _ in } }
        #expect(error == .redirectRefused)
        #expect(!WhisperDownloadStub.requestedURLs().contains("https://evil.example/ggml-x.bin"))
    }

    @Test func aWrongHashDeletesTheFileAndSaysSo() async throws {
        let f = Self.fixture(claimedSHA: String(repeating: "0", count: 64))
        defer { try? FileManager.default.removeItem(at: f.root) }
        WhisperDownloadStub.set(f.url.absoluteString, .init(body: f.body))
        let error = await Self.thrown { try await Self.downloader(f).download(f.entry) { _ in } }
        #expect(error == .checksumMismatch)
        #expect(Self.contents(f.folder).isEmpty, "neither the partial nor the final file exists")
        FlayerL10n.$override.withValue(.zhHans) { #expect(WhisperDownloadError.checksumMismatch.errorDescription?.hasPrefix("文件校验不符，已删除") == true) }
    }

    @Test func aWrongSizeDeletesTheFile() async throws {
        let f = Self.fixture(claimedBytes: 64 * 1024 + 5)
        defer { try? FileManager.default.removeItem(at: f.root) }
        WhisperDownloadStub.set(f.url.absoluteString, .init(body: f.body))
        let error = await Self.thrown { try await Self.downloader(f).download(f.entry) { _ in } }
        #expect(error == .wrongSize(expected: Int64(f.body.count) + 5, actual: Int64(f.body.count)))
        #expect(Self.contents(f.folder).isEmpty)
    }

    @Test func aServerErrorAndATransportFailureAreErrorsWithoutAFile() async throws {
        let f = Self.fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        WhisperDownloadStub.set(f.url.absoluteString, .init(status: 503, body: Data("busy".utf8)))
        #expect(await Self.thrown { try await Self.downloader(f).download(f.entry) { _ in } } == .httpStatus(503))
        #expect(Self.contents(f.folder).isEmpty)
        WhisperDownloadStub.set(f.url.absoluteString, .init(failure: URLError.notConnectedToInternet))
        #expect(await Self.thrown { try await Self.downloader(f).download(f.entry) { _ in } } == .network)
        #expect(Self.contents(f.folder).isEmpty)
        // Nothing was retried: one request per call.
        #expect(WhisperDownloadStub.requestedURLs().filter { $0 == f.url.absoluteString }.count == 2)
    }

    // MARK: Space

    @Test func notEnoughSpaceIsRefusedBeforeAnyRequest() async throws {
        let f = Self.fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        WhisperDownloadStub.set(f.url.absoluteString, .init(body: f.body))
        let needed = Int64(f.body.count) + Int64(f.body.count) / 10
        let short = Self.downloader(f, freeSpace: { _ in needed - 1 })
        #expect(await Self.thrown { try await short.download(f.entry) { _ in } } == .notEnoughSpace(needed: needed, available: needed - 1))
        #expect(WhisperDownloadStub.requestedURLs().isEmpty)
        #expect(Self.contents(f.folder).isEmpty)
        // Exactly the file plus 10 % is enough.
        let enough = Self.downloader(f, freeSpace: { _ in needed })
        let result = try await enough.download(f.entry) { _ in }
        #expect(FileManager.default.fileExists(atPath: result.path))
        #expect(WhisperModelDownloader.requiredSpace(forBytes: 1000) == 1100)
    }

    @Test func theRealFreeSpaceProbeFindsTheNearestExistingFolder() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-NoSuch-" + UUID().uuidString).appendingPathComponent("deeper")
        let free = WhisperModelDownloader.availableSpace(missing)
        #expect((free ?? 0) > 0)
    }

    // MARK: Cancel

    @Test func cancellingRemovesThePartialFileAndStopsTheTransfer() async throws {
        let f = Self.fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        WhisperDownloadStub.set(f.url.absoluteString, .init(body: f.body, stallAfter: 8 * 1024))
        let downloader = Self.downloader(f)
        let task = Task { try await downloader.download(f.entry) { _ in } }
        // The transfer is running once the stub has been asked for the file.
        for _ in 0..<500 where !WhisperDownloadStub.requestedURLs().contains(f.url.absoluteString) { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(150))
        downloader.cancel()
        let outcome: WhisperDownloadError? = await {
            do { _ = try await task.value; return nil } catch { return error as? WhisperDownloadError }
        }()
        #expect(outcome == .cancelled)
        #expect(Self.contents(f.folder).isEmpty, "the partial file is removed")
    }

    @Test func cancellingTheTaskCancelsTheDownload() async throws {
        let f = Self.fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        WhisperDownloadStub.set(f.url.absoluteString, .init(body: f.body, stallAfter: 4 * 1024))
        let downloader = Self.downloader(f)
        let task = Task { try await downloader.download(f.entry) { _ in } }
        for _ in 0..<500 where !WhisperDownloadStub.requestedURLs().contains(f.url.absoluteString) { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        let outcome: WhisperDownloadError? = await {
            do { _ = try await task.value; return nil } catch { return error as? WhisperDownloadError }
        }()
        #expect(outcome == .cancelled)
        #expect(Self.contents(f.folder).isEmpty)
    }

    @Test func aSecondDownloadWhileOneRunsIsRefused() async throws {
        let f = Self.fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        WhisperDownloadStub.set(f.url.absoluteString, .init(body: f.body, stallAfter: 4 * 1024))
        let downloader = Self.downloader(f)
        let first = Task { try await downloader.download(f.entry) { _ in } }
        for _ in 0..<500 where !WhisperDownloadStub.requestedURLs().contains(f.url.absoluteString) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await Self.thrown { try await downloader.download(f.entry) { _ in } } == .busy)
        downloader.cancel()
        _ = try? await first.value
    }

    // MARK: Hashing

    @Test func theStreamedHashEqualsTheOneShotHashOfALargeFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-Sha-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // 2.5 MiB: more than two read pieces and a short last one.
        let data = Data((0..<(5 << 19)).map { UInt8(truncatingIfNeeded: $0 / 7) })
        let file = root.appendingPathComponent("blob.bin")
        try data.write(to: file)
        #expect(try WhisperModelDownloader.sha256Hex(of: file) == Self.sha(data))
        #expect(throws: WhisperDownloadError.cancelled) { try WhisperModelDownloader.sha256Hex(of: file, shouldContinue: { false }) }
    }

    @Test func everyErrorHasAReadableMessageInTheSourceLanguage() {
        FlayerL10n.$override.withValue(.zhHans) {
            let all: [WhisperDownloadError] = [.notEnoughSpace(needed: 2_000_000_000, available: 1_000_000_000), .checksumMismatch, .wrongSize(expected: 1, actual: 2),
                                               .redirectRefused, .httpStatus(500), .network, .cannotWrite, .cancelled, .busy]
            for error in all { #expect(!(error.errorDescription ?? "").isEmpty) }
            #expect(WhisperDownloadError.httpStatus(500).errorDescription == "服务器返回了错误（HTTP 500）。")
            #expect(WhisperDownloadError.longestDescription.count >= WhisperDownloadError.network.errorDescription!.count)
        }
    }

    @Test func aServerThatSendsMoreThanTheCatalogueSaysIsStoppedAndNothingIsLeft() async throws {
        // The catalogue says 1 KiB less than the body: the declared length already differs, and the transfer is stopped at once.
        let f = Self.fixture(claimedBytes: 64 * 1024 - 1024)
        defer { try? FileManager.default.removeItem(at: f.root) }
        WhisperDownloadStub.set(f.url.absoluteString, .init(body: f.body))
        let error = await Self.thrown { try await Self.downloader(f).download(f.entry) { _ in } }
        #expect(error == .wrongSize(expected: Int64(f.body.count) - 1024, actual: Int64(f.body.count)))
        #expect(Self.contents(f.folder).isEmpty)
        // A body four times the catalogue's size. (The stub always declares its length, so the declared-length rule decides here; the rule
        // for bytes past the catalogue's size without a declared length is the same guard in the same delegate method and is not reached.)
        WhisperDownloadStub.reset()
        let g = Self.fixture(claimedBytes: 16 * 1024)
        defer { try? FileManager.default.removeItem(at: g.root) }
        WhisperDownloadStub.set(g.url.absoluteString, .init(body: g.body))
        let again = await Self.thrown { try await Self.downloader(g).download(g.entry) { _ in } }
        guard case .wrongSize(let expected, _)? = again else { Issue.record("wrong error \(String(describing: again))"); return }
        #expect(expected == 16 * 1024)
        #expect(Self.contents(g.folder).isEmpty)
    }

    @Test func staleSuffixPartialFilesAreRemovedAndFreshOnesAndOtherFilesAreNot() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-Partials-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["ggml-small-q5_1.bin.partial", "ggml-tiny-q5_1.bin.partial", "ggml-base-q5_1.bin", "notes.txt"] {
            try Data("x".utf8).write(to: folder.appendingPathComponent(name))
        }
        let old = Date(timeIntervalSinceNow: -2 * 3600)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: folder.appendingPathComponent("ggml-small-q5_1.bin.partial").path)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: folder.appendingPathComponent("ggml-base-q5_1.bin").path)
        #expect(WhisperPartialFiles.removeStale(in: folder) == 1)
        #expect(Self.contents(folder) == ["ggml-base-q5_1.bin", "ggml-tiny-q5_1.bin.partial", "notes.txt"], "only the stale partial file went")
        #expect(WhisperPartialFiles.removeStale(in: folder, now: Date(timeIntervalSinceNow: 2 * 3600)) == 1, "an hour later the other one is stale too")
        #expect(WhisperPartialFiles.removeStale(in: folder.appendingPathComponent("missing")) == 0)
    }
}

/// Answers every request from an in-memory table keyed by absolute URL and records the requests. An address that is not in the
/// table is a 404, so nothing falls through to the network.
final class WhisperDownloadStub: URLProtocol, @unchecked Sendable {
    struct Route {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
        var redirect: String?
        var failure: URLError.Code?
        /// Delivers this many bytes and then stalls until the request is cancelled.
        var stallAfter: Int?

        init(status: Int = 200, headers: [String: String] = [:], body: Data = Data(), redirect: String? = nil, failure: URLError.Code? = nil, stallAfter: Int? = nil) {
            self.status = status; self.headers = headers; self.body = body; self.redirect = redirect; self.failure = failure; self.stallAfter = stallAfter
        }
    }

    private static let lock = NSLock()
    private static var routes: [String: Route] = [:]
    private static var log: [String] = []

    static func set(_ url: String, _ route: Route) { lock.lock(); routes[url] = route; lock.unlock() }
    static func requestedURLs() -> [String] { lock.lock(); defer { lock.unlock() }; return log }
    /// Starts a test from a clean table.
    static func reset() { lock.lock(); routes = [:]; log = []; lock.unlock() }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return }
        Self.lock.lock(); Self.log.append(url.absoluteString); let stored = Self.routes[url.absoluteString]; Self.lock.unlock()
        if let failure = stored?.failure { client?.urlProtocol(self, didFailWithError: URLError(failure)); return }
        if let target = stored?.redirect.flatMap(URL.init(string:)) {
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString])!
            var next = request
            next.url = target
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            return
        }
        let route = stored ?? Route(status: 404)
        var headers = route.headers
        headers["Content-Length"] = String(route.body.count)
        let response = HTTPURLResponse(url: url, statusCode: route.status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let stall = route.stallAfter {
            client?.urlProtocol(self, didLoad: route.body.prefix(stall))
            return   // never finishes: the test cancels the request
        }
        if !route.body.isEmpty { client?.urlProtocol(self, didLoad: route.body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
