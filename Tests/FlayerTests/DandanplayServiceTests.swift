import Foundation
import Darwin
import Testing
@testable import Flayer

@Suite("Dandanplay signed API and bounded local fingerprints", .serialized)
struct DandanplayServiceTests {
    @Test func localFingerprintUsesExactlyFirst16MiBAndNeverChangesSource() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let small = folder.appendingPathComponent("01 私有电影 [x].mkv")
        try Data("abc".utf8).write(to: small)
        let fingerprint = try await DandanplayService.fingerprint(file: small, duration: 123.9)
        #expect(fingerprint.fileName == "01 私有电影 [x]")
        #expect(fingerprint.fileHash == "900150983cd24fb0d6963f7d28e17f72")
        #expect(fingerprint.fileSize == 3 && fingerprint.videoDuration == 123)
        #expect(try Data(contentsOf: small) == Data("abc".utf8))

        let large = folder.appendingPathComponent("02 sparse video.mp4")
        FileManager.default.createFile(atPath: large.path, contents: nil)
        let writer = try FileHandle(forWritingTo: large)
        defer { try? writer.close() }
        let prefix = UInt64(DandanplayService.hashPrefixBytes)
        try writer.truncate(atOffset: prefix + 19); try writer.seek(toOffset: prefix)
        try writer.write(contentsOf: Data("outside hash prefix".utf8)); try writer.synchronize()
        let first = try await DandanplayService.fingerprint(file: large, duration: 1)
        #expect(first.fileSize == Int64(prefix + 19))
        #expect(first.fileHash == "2c7ab85a893283e98c931e9511add182")
        try writer.seek(toOffset: prefix); try writer.write(contentsOf: Data("changed tail bytes!".utf8)); try writer.synchronize()
        let changedTail = try await DandanplayService.fingerprint(file: large, duration: 1)
        #expect(changedTail.fileHash == first.fileHash && changedTail.fileSize == first.fileSize)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
    }

    @Test func nonregularFilesInvalidDurationAndCancellationDoNotBlockOrUpload() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("01 source.mp4"), fifo = folder.appendingPathComponent("02 pipe")
        try Data("abc".utf8).write(to: file)
        try #require(mkfifo(fifo.path, 0o600) == 0)
        await #expect(throws: DandanplayError.fileUnavailable) { try await DandanplayService.fingerprint(file: fifo, duration: 10) }
        for duration in [Double.nan, .infinity, -1, Double(Int32.max)] {
            await #expect(throws: DandanplayError.invalidInput) { try await DandanplayService.fingerprint(file: file, duration: duration) }
        }
        await #expect(throws: DandanplayError.invalidInput) { try await DandanplayService.fingerprint(file: URL(string: "https://example.com/movie.mp4")!, duration: 10) }
        // The task starts the call only once it is cancelled, so the outcome does not depend on how fast the
        // three-byte hash runs against the cancel() below (a hash that wins that race is a legitimate result).
        let reading = Task {
            while !Task.isCancelled { await Task.yield() }
            return try await DandanplayService.fingerprint(file: file, duration: 10)
        }
        reading.cancel()
        await #expect(throws: CancellationError.self) { try await reading.value }
    }

    @Test func matchPostsOnlyBasenameAndExactSignedProtocol() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("01 private source.mkv")
        try Data("abc".utf8).write(to: file)
        DandanplayFixtureProtocol.reset { request in
            #expect(request.httpMethod == "POST" && request.url?.path == "/api/v2/match")
            #expect(request.value(forHTTPHeaderField: "X-AppId") == "fixture-app")
            #expect(request.value(forHTTPHeaderField: "X-Timestamp") == "1735660800")
            #expect(request.value(forHTTPHeaderField: "X-Signature") == "m94HuBjtF8Srs24XOwq/T47OXNXM2tnmAlJosQYDNwY=")
            #expect(request.value(forHTTPHeaderField: "X-AppSecret") == nil)
            #expect(request.value(forHTTPHeaderField: "Cookie") == nil && request.value(forHTTPHeaderField: "Authorization") == nil)
            let body = try Self.body(request), object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
            #expect(object["fileName"] as? String == "01 private source")
            #expect(object["fileHash"] as? String == "900150983cd24fb0d6963f7d28e17f72")
            #expect(object["fileSize"] as? Int == 3 && object["videoDuration"] as? Int == 12)
            #expect(object["matchMode"] as? String == "hashAndFileName")
            #expect(!String(decoding: body, as: UTF8.self).contains(folder.path))
            return try .json(["success": true, "errorCode": 0, "isMatched": true, "matches": [Self.candidateJSON()]])
        }
        let service = try service(additionalHeaders: ["Cookie": "must-not-leave", "Authorization": "private-session"])
        let result = try await service.match(file: file, duration: 12.8)
        #expect(result.isMatched && result.candidates.count == 1)
        #expect(result.candidates[0].episodeID == 9_876_543_210 && result.candidates[0].shift == -0.5)
        #expect(try Data(contentsOf: file) == Data("abc".utf8))
    }

    @Test func missingAndFailingCredentialsReturnTypedErrorsBeforeReadingOrRequesting() async throws {
        DandanplayFixtureProtocol.reset { _ in Issue.record("Missing credentials reached HTTP"); return try .json([:]) }
        let missing = try service(credentials: FixtureCredentials(value: nil))
        await #expect(throws: DandanplayError.credentialsMissing) { try await missing.match(file: URL(fileURLWithPath: "/must-not-be-read.mp4"), duration: 1) }
        await #expect(throws: DandanplayError.credentialsMissing) { try await missing.search(anime: "测试作品") }
        await #expect(throws: DandanplayError.credentialsMissing) { try await missing.comments(episodeID: 123) }
        let failing = try service(credentials: FixtureCredentials(value: nil, fails: true))
        await #expect(throws: DandanplayError.credentialsUnavailable) { try await failing.search(anime: "测试作品") }
        #expect(DandanplayFixtureProtocol.requests.isEmpty)
        let credential = try DandanplayCredentials(appID: "fixture-app", appSecret: "fixture-secret")
        #expect(!String(describing: credential).contains("fixture-secret"))
        #expect(!String(reflecting: credential).contains("fixture-secret"))
        #expect(!String(describing: credential.customMirror.children).contains("fixture-secret"))
    }

    @Test func searchEscapesKeywordsSignsOnlyPathAndPreservesCandidatesAndHasMore() async throws {
        DandanplayFixtureProtocol.reset { request in
            #expect(request.url?.path == "/api/v2/search/episodes" && request.httpMethod == "GET")
            #expect(request.value(forHTTPHeaderField: "X-Signature") == "B+TORDXNtFIepsuJdc7Pv45at8CwplhxdtefThm+GNg=")
            let url = try #require(request.url)
            let parts = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            #expect(parts.queryItems?.first { $0.name == "anime" }?.value == "海贼王 & test")
            #expect(parts.queryItems?.first { $0.name == "episode" }?.value == "C1")
            #expect(parts.queryItems?.first { $0.name == "v2" }?.value == "true")
            return try .json(["success": true, "hasMore": true, "animes": [["animeId": 123, "animeTitle": "作品", "type": "tvseries",
                "episodes": [["episodeId": 9_876_543_210, "episodeTitle": "第一集"], ["episodeId": 9_876_543_211, "episodeTitle": "第二集"]]]]])
        }
        let api = try service(), result = try await api.search(anime: "海贼王 & test", episode: "C1")
        #expect(result.hasMore && result.candidates.map(\.episodeID) == [9_876_543_210, 9_876_543_211])
        #expect(result.candidates.allSatisfy { $0.animeTitle == "作品" && $0.shift == 0 })
        await #expect(throws: DandanplayError.invalidInput) { try await api.search(anime: "a") }
        #expect(DandanplayFixtureProtocol.requests.count == 1)
    }

    @Test func fuzzyMatchIsNeverConvertedIntoExactMatch() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("01 unknown.mkv"); try Data("abc".utf8).write(to: file)
        DandanplayFixtureProtocol.reset { _ in try .json(["success": true, "isMatched": false, "matches": [Self.candidateJSON(), Self.candidateJSON(id: 456)]]) }
        let api = try service(), fuzzy = try await api.match(file: file, duration: 1)
        #expect(!fuzzy.isMatched && fuzzy.candidates.map(\.episodeID) == [9_876_543_210, 456])
        DandanplayFixtureProtocol.reset { _ in try .json(["success": true, "isMatched": true, "matches": [Self.candidateJSON(), Self.candidateJSON(id: 456)]]) }
        await #expect(throws: DandanplayError.invalidResponse) { try await api.match(file: file, duration: 1) }
        DandanplayFixtureProtocol.reset { _ in try .json(["success": true, "isMatched": false, "matches": []]) }
        #expect(try await api.match(file: file, duration: 1).candidates.isEmpty)
    }

    @Test func commentsConvertTimelineModesColorsAndHashSenderWithoutKeepingMalformedItems() async throws {
        let comments: [[String: Any]] = [
            ["cid": 1, "p": "0.2,1,16777215,user-private", "m": "before shifted start"],
            ["cid": 2, "p": "1.5,1,255,user-private", "m": "scroll"],
            ["cid": 3, "p": "2,4,65280,42", "m": "bottom"],
            ["cid": 4, "p": "2.5,5,16711680,43", "m": "top"],
            ["cid": 2, "p": "1.5,1,255,user-private", "m": "duplicate"],
            ["cid": 5, "p": "nan,1,123,44", "m": "invalid time"],
            ["cid": 6, "p": "3,7,123,44", "m": "unsupported mode"],
            ["cid": 7, "p": "3,1,16777216,44", "m": "invalid color"]
        ]
        DandanplayFixtureProtocol.reset { request in
            #expect(request.value(forHTTPHeaderField: "X-Signature") == "c0UGFGKHIsPBRGHaJl3RxgrXnHM+iAsooD6DtLT2/UM=")
            #expect(request.url?.query?.contains("withRelated=true") == true)
            return try .json(["count": comments.count, "comments": comments])
        }
        let api = try service(), result = try await api.comments(episodeID: 9_876_543_210, shift: -0.5)
        #expect(result.items.map(\.text) == ["scroll", "bottom", "top"])
        #expect(result.items.map(\.mode) == [.scroll, .bottom, .top])
        #expect(result.items.map(\.time) == [1, 1.5, 2] && result.items.map(\.colorRGB) == [255, 65280, 16711680])
        #expect(result.reportedCount == 8 && result.rejectedCount == 5)
        #expect(result.items[0].id == "dandanplay:9876543210:2")
        #expect(result.items.allSatisfy { $0.senderHash?.count == 64 && $0.senderHash != "user-private" })
    }

    @Test func commentRedirectsDropAllCredentialsAndRejectOtherOriginsMethodsAndLoops() async throws {
        DandanplayFixtureProtocol.reset { request in
            if request.url?.host == "api.dandanplay.net" {
                #expect(request.value(forHTTPHeaderField: "X-AppId") == "fixture-app")
                return .init(status: 302, headers: ["Location": "https://comments.dandanplay.net/library/123?opaque=value"], chunks: [])
            }
            #expect(request.url?.host == "comments.dandanplay.net")
            for key in ["X-AppId", "X-Timestamp", "X-Signature", "X-AppSecret", "Cookie", "Authorization"] { #expect(request.value(forHTTPHeaderField: key) == nil) }
            #expect(request.httpMethod == "GET" && request.httpBody == nil)
            return try .json(["count": 0, "comments": []])
        }
        let api = try service()
        #expect(try await api.comments(episodeID: 123).items.isEmpty)
        #expect(DandanplayFixtureProtocol.requests.count == 2)
        for location in ["http://comments.dandanplay.net/123", "https://dandanplay.net.evil.example/123", "https://127.0.0.1/123", "https://user:secret@comments.dandanplay.net/123", "https://comments.dandanplay.net:8443/123"] {
            DandanplayFixtureProtocol.reset { _ in .init(status: 302, headers: ["Location": location], chunks: []) }
            await #expect(throws: DandanplayError.redirectRejected) { try await api.comments(episodeID: 123) }
            #expect(DandanplayFixtureProtocol.requests.count == 1)
        }
        DandanplayFixtureProtocol.reset { _ in .init(status: 302, headers: ["Location": "https://api.dandanplay.net/again"], chunks: []) }
        await #expect(throws: DandanplayError.redirectRejected) { try await api.search(anime: "测试作品") }
        #expect(DandanplayFixtureProtocol.requests.count == 1)
        DandanplayFixtureProtocol.reset { _ in .init(status: 302, headers: ["Location": "https://comments.dandanplay.net/again"], chunks: []) }
        await #expect(throws: DandanplayError.redirectRejected) { try await api.comments(episodeID: 123) }
        #expect(DandanplayFixtureProtocol.requests.count == 4)
        #expect(DandanplayFixtureProtocol.requests.dropFirst().allSatisfy { $0.value(forHTTPHeaderField: "X-AppId") == nil })
    }

    @Test func HTTPAndBusinessFailuresNeverPublishResponseBodiesOrCredentialDetails() async throws {
        let api = try service()
        for (status, expected) in [(401, DandanplayError.authentication), (403, .authentication), (429, .rateLimited), (503, .server(503))] {
            DandanplayFixtureProtocol.reset { _ in try .json(["message": "fixture-secret /Users/private/source.mkv"], status: status) }
            await #expect(throws: expected) { try await api.search(anime: "测试作品") }
        }
        DandanplayFixtureProtocol.reset { _ in try .json(["success": false, "errorCode": 7, "errorMessage": "fixture-secret /Users/private/source.mkv", "errorDetail": "Cookie=private"]) }
        do { _ = try await api.search(anime: "测试作品"); Issue.record("Business failure accepted") }
        catch let error as DandanplayError {
            #expect(error == .apiRejected(7))
            #expect(!error.localizedDescription.contains("fixture-secret") && !error.localizedDescription.contains("source.mkv"))
        }
        DandanplayFixtureProtocol.reset { _ in .init(status: 200, headers: [:], chunks: [Data("not JSON fixture-secret".utf8)]) }
        await #expect(throws: DandanplayError.invalidResponse) { try await api.search(anime: "测试作品") }
    }

    @Test func declaredAndChunkedResponsesAreBoundedBeforeAccumulation() async throws {
        let api = try service(maximumBytes: 128)
        DandanplayFixtureProtocol.reset { _ in .init(status: 200, headers: ["Content-Length": "129"], chunks: []) }
        await #expect(throws: DandanplayError.responseTooLarge) { try await api.search(anime: "测试作品") }
        DandanplayFixtureProtocol.reset { _ in .init(status: 200, headers: [:], chunks: [Data(repeating: 32, count: 100), Data(repeating: 32, count: 100)]) }
        await #expect(throws: DandanplayError.responseTooLarge) { try await api.search(anime: "测试作品") }
    }

    @Test func cancellationStopsInFlightTransferAndDeadlineCoversRedirectChain() async throws {
        DandanplayFixtureProtocol.reset { _ in .init(status: 200, headers: [:], chunks: [], finish: false) }
        let api = try service(), operation = Task { try await api.search(anime: "测试作品") }
        for _ in 0..<200 { if !DandanplayFixtureProtocol.requests.isEmpty { break }; try await Task.sleep(nanoseconds: 1_000_000) }
        try #require(!DandanplayFixtureProtocol.requests.isEmpty)
        operation.cancel()
        await #expect(throws: CancellationError.self) { try await operation.value }
        DandanplayFixtureProtocol.reset { _ in
            Thread.sleep(forTimeInterval: 0.04)
            return .init(status: 302, headers: ["Location": "https://comments.dandanplay.net/next"], chunks: [])
        }
        let timed = try service(timeout: 0.1)
        await #expect(throws: DandanplayError.timeout) { try await timed.comments(episodeID: 123) }
    }

    private func service(credentials: (any DandanplayCredentialStoring)? = nil, maximumBytes: Int = 16 * 1024 * 1024,
                         additionalHeaders: [String: String] = [:], timeout: TimeInterval = 2) throws -> DandanplayService {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DandanplayFixtureProtocol.self]; config.httpAdditionalHeaders = additionalHeaders
        let credential = try DandanplayCredentials(appID: "fixture-app", appSecret: "fixture-secret")
        return DandanplayService(credentials: credentials ?? FixtureCredentials(value: credential), session: URLSession(configuration: config),
            timeout: timeout, maximumResponseBytes: maximumBytes, now: { Date(timeIntervalSince1970: 1_735_660_800) })
    }
    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-dandanplay-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }
    private static func candidateJSON(id: Int64 = 9_876_543_210) -> [String: Any] {
        ["episodeId": id, "animeId": 123, "animeTitle": "作品", "episodeTitle": "第一集", "type": "tvseries", "shift": -0.5]
    }
    private static func body(_ request: URLRequest) throws -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var output = Data(), buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { throw DandanplayError.invalidResponse }
            if count == 0 { break }; output.append(contentsOf: buffer.prefix(count))
        }
        return output
    }
}

private struct FixtureCredentials: DandanplayCredentialStoring {
    let value: DandanplayCredentials?
    var fails = false
    func loadCredentials() async throws -> DandanplayCredentials? {
        if fails { throw NSError(domain: "fixture-secret /Users/private", code: 1) }; return value
    }
}
private struct DandanplayHTTPFixture {
    var status: Int
    var headers: [String: String]
    var chunks: [Data]
    var finish = true
    static func json(_ value: [String: Any], status: Int = 200) throws -> Self {
        .init(status: status, headers: ["Content-Type": "application/json"], chunks: [try JSONSerialization.data(withJSONObject: value)])
    }
}
private final class DandanplayFixtureProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var handler: ((URLRequest) throws -> DandanplayHTTPFixture)?
    private static var captured: [URLRequest] = []
    static var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return captured }
    static func reset(_ value: @escaping (URLRequest) throws -> DandanplayHTTPFixture) {
        lock.lock(); handler = value; captured = []; lock.unlock()
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); Self.captured.append(request); let handler = Self.handler; Self.lock.unlock()
        do {
            guard let handler else { throw DandanplayError.invalidResponse }
            let fixture = try handler(request)
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: fixture.status, httpVersion: "HTTP/1.1", headerFields: fixture.headers))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in fixture.chunks { client?.urlProtocol(self, didLoad: chunk) }
            if fixture.finish { client?.urlProtocolDidFinishLoading(self) }
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
