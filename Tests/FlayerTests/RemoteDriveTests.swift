import AppKit
import Darwin
import Foundation
import Testing
import os
@testable import Flayer

private let fakePassword = "fake-webdav-password-flayer-tests-0123456789"

private func multistatus(_ rows: [String], prefix: String = "D:", declare: String = "xmlns:D=\"DAV:\"") -> String {
    "<?xml version=\"1.0\" encoding=\"utf-8\"?><\(prefix)multistatus \(declare)>\(rows.joined())</\(prefix)multistatus>"
}

private func row(_ href: String, folder: Bool = false, size: Int? = nil, modified: String? = nil, prefix: String = "D:") -> String {
    let type = folder ? "<\(prefix)resourcetype><\(prefix)collection/></\(prefix)resourcetype>" : "<\(prefix)resourcetype/>"
    let length = size.map { "<\(prefix)getcontentlength>\($0)</\(prefix)getcontentlength>" } ?? ""
    let date = modified.map { "<\(prefix)getlastmodified>\($0)</\(prefix)getlastmodified>" } ?? ""
    return "<\(prefix)response><\(prefix)href>\(href)</\(prefix)href><\(prefix)propstat><\(prefix)prop>\(type)\(length)\(date)</\(prefix)prop>"
        + "<\(prefix)status>HTTP/1.1 200 OK</\(prefix)status></\(prefix)propstat></\(prefix)response>"
}

private func dav(_ body: String, status: Int = 207) -> LoopbackHTTPServer.Response {
    .text(body, status: status, type: "application/xml; charset=utf-8")
}

private func basic(_ user: String, _ password: String) -> String { "Basic " + Data("\(user):\(password)".utf8).base64EncodedString() }

private func tempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-remote-drive-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return url
}

/// Every suite that uses the scripted stub runs inside this one serialized suite: the stub is process-wide.
@Suite("Drive network stubs", .serialized) enum DriveStubSerial {}

/// Scripted answers for requests that must not reach the network. A response with a Location is delivered
/// as a redirect, the way a server's 302 reaches URLSession.
final class DriveStubProtocol: URLProtocol, @unchecked Sendable {
    struct Answer: Sendable {
        var status: Int = 200
        var location: String?
        var body = Data()
        /// The request fails with this URL error instead of answering.
        var failure: URLError.Code?
        /// After the headers the body never ends (a large file): the caller must cancel.
        var holdBody = false
        /// The server never answers; the request must finish through cancellation.
        var holdResponse = false
        var headers: [String: String] = [:]
    }
    nonisolated(unsafe) static var script: @Sendable (URLRequest) -> Answer = { _ in Answer(status: 500) }
    nonisolated(unsafe) static var seen: [URLRequest] = []
    nonisolated(unsafe) static var methods: [String] = []
    nonisolated(unsafe) static var stopped = 0
    private static let lock = NSLock()

    /// Replaces the script. `methods` keeps counting across installs, so a HEAD can never slip past a reset.
    static func install(_ script: @escaping @Sendable (URLRequest) -> Answer) {
        lock.lock(); self.script = script; seen = []; lock.unlock()
    }
    static func install(answers: [Answer]) {
        let remaining = OSAllocatedUnfairLock(initialState: ArraySlice(answers))
        install { _ in remaining.withLock { $0.popFirst() ?? Answer(status: 418) } }
    }
    static var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return seen }
    static var allMethods: [String] { lock.lock(); defer { lock.unlock() }; return methods }
    static var stoppedCount: Int { lock.lock(); defer { lock.unlock() }; return stopped }
    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DriveStubProtocol.self]
        return configuration
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { Self.lock.lock(); Self.stopped += 1; Self.lock.unlock() }
    override func startLoading() {
        Self.lock.lock(); Self.seen.append(request); Self.methods.append(request.httpMethod ?? "GET"); let script = Self.script; Self.lock.unlock()
        let answer = script(request)
        if answer.holdResponse { return }
        let url = request.url!
        if let failure = answer.failure { client?.urlProtocol(self, didFailWithError: URLError(failure)); return }
        var headers = answer.headers
        if let location = answer.location { headers["Location"] = location }
        let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: headers)!
        if let location = answer.location, let target = URL(string: location, relativeTo: url) {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target.absoluteURL), redirectResponse: response)
            // The probe does not follow: the redirect response itself is the answer.
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if answer.holdBody { client?.urlProtocol(self, didLoad: Data(repeating: 0, count: 1024)); return }
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension DriveStubSerial {
@Suite("WebDAV client", .serialized)
struct WebDAVClientTests {
    private func client(_ base: String = "https://dav.example.com/dav", directory: URL? = nil, timeout: TimeInterval = 5) -> WebDAVClient {
        WebDAVClient(baseURL: URL(string: base)!, authorization: { _ in basic("user01", fakePassword) },
                     configuration: { DriveStubProtocol.configuration }, timeout: timeout,
                     downloadDirectory: { directory ?? FileManager.default.temporaryDirectory.appendingPathComponent("flayer-unused") })
    }

    @Test func coreIO207DirectChildrenOnlyAndRootReadability() async throws {
        let dav = client()
        let folder = URL(string: "https://dav.example.com/dav/here/")!
        let rejected = "<D:response><D:href>/dav/here/no.mkv</D:href><D:status>HTTP/1.1 403 Forbidden</D:status></D:response>"
        let live = row("/dav/here/yes.mkv", size: 3)
        let mixed = multistatus([row("/dav/here/", folder: true), rejected, live, live,
                                row("/dav/else/near.mkv"), row("/dav/here/sub/deep.mkv")])
        DriveStubProtocol.install { _ in .init(status: 207, body: Data(mixed.utf8)) }
        #expect(try await dav.list(folder).map(\.name) == ["yes.mkv"])
        DriveStubProtocol.install { _ in .init(status: 207, body: Data(multistatus([row("/dav/", folder: true)]).utf8)) }
        try await dav.ping()
        let deniedRoot = multistatus(["<D:response><D:href>/dav/</D:href><D:status>HTTP/1.1 403 Forbidden</D:status></D:response>"])
        DriveStubProtocol.install { _ in .init(status: 207, body: Data(deniedRoot.utf8)) }
        await #expect(throws: FlayerError.self) { try await dav.ping() }
        await #expect(throws: FlayerError.self) { try await dav.list(URL(string: "https://dav.example.com/dav/")!) }
    }

    @Test func multistatusParsesEveryPrefixStyle() throws {
        let cases: [(String, String)] = [
            (multistatus([row("/a/x.mkv", size: 5)]), "D:"),
            (multistatus([row("/a/x.mkv", size: 5, prefix: "d:")], prefix: "d:", declare: "xmlns:d=\"DAV:\""), "d:"),
            (multistatus([row("/a/x.mkv", size: 5, prefix: "")], prefix: "", declare: "xmlns=\"DAV:\""), ""),
            (multistatus([row("/a/x.mkv", size: 5, prefix: "ns0:")], prefix: "ns0:", declare: "xmlns:ns0=\"DAV:\""), "ns0:"),
        ]
        for (xml, label) in cases {
            let rows = try #require(WebDAVMultistatus.parse(Data(xml.utf8)), "prefix \(label)")
            #expect(rows.count == 1 && rows[0].href == "/a/x.mkv" && rows[0].size == 5 && !rows[0].isCollection, "prefix \(label)")
        }
        let folder = try #require(WebDAVMultistatus.parse(Data(multistatus([row("/a/", folder: true)]).utf8)))
        #expect(folder[0].isCollection)
        #expect(WebDAVMultistatus.parse(Data("not xml".utf8)) == nil)
        #expect(WebDAVMultistatus.parse(Data("<html><body/></html>".utf8)) == nil)
        let failed = "<D:multistatus xmlns:D=\"DAV:\"><D:response><D:href>/a/y.mkv</D:href><D:propstat><D:prop><D:getcontentlength>9</D:getcontentlength></D:prop><D:status>HTTP/1.1 404 Not Found</D:status></D:propstat></D:response></D:multistatus>"
        #expect(try #require(WebDAVMultistatus.parse(Data(failed.utf8)))[0].size == nil)
    }

    @Test func agyDAVPreservesMixedCDATAValuesAndDateFormats() throws {
        let xml = """
        <d:multistatus xmlns:d="DAV:"><d:response><d:href>/a/<![CDATA[影片&]]>001.mkv</d:href>
        <d:propstat><d:prop><d:getetag><![CDATA["v&1"]]></d:getetag>
        <d:getcontentlength>1<![CDATA[23]]></d:getcontentlength>
        <d:getlastmodified><![CDATA[Sun, 06 Nov 1994 08:49:37 GMT]]></d:getlastmodified></d:prop>
        <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
        """
        let rows = try #require(WebDAVMultistatus.parse(Data(xml.utf8)))
        try #require(rows.count == 1)
        #expect(rows[0].href == "/a/影片&001.mkv")
        #expect(rows[0].size == 123 && rows[0].etag == "\"v&1\"")
        #expect(rows[0].modified?.timeIntervalSince1970 == 784111777)
    }

    @Test func agyDAVDirectoryParseFixture() throws {
        let n = 1_000
        let formats = ["Sun, 06 Nov 1994 08:49:37 GMT", "1994-11-06T08:49:37.250Z"]
        let xml = Data(multistatus((0..<n).map { row("/a/\($0).mkv", size: $0, modified: formats[$0 % 2]) }).utf8)
        var times: [Double] = []
        for _ in 0..<5 {
            let start = ProcessInfo.processInfo.systemUptime
            let rows = try #require(WebDAVMultistatus.parse(xml))
            times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
            try #require(rows.count == n)
            #expect(rows.enumerated().allSatisfy { i, r in
                r.href == "/a/\(i).mkv" && r.size == Int64(i) && r.modified?.timeIntervalSince1970 == (i % 2 == 0 ? 784111777 : 784111777.25)
            })
        }
        print("AGY_DAV_1000_PARSES_MS=\(times)")
    }

    @Test func datesParseWithAndWithoutFractionalSeconds() throws {
        let formats: [(String, Double)] = [
            ("Sun, 06 Nov 1994 08:49:37 GMT", 784111777), ("1994-11-06T08:49:37Z", 784111777),
            ("1994-11-06T08:49:37.250Z", 784111777.25), ("1994-11-06T08:49:37.250+00:00", 784111777.25),
        ]
        for (text, seconds) in formats {
            let rows = try #require(WebDAVMultistatus.parse(Data(multistatus([row("/a/z.mkv", modified: text)]).utf8)))
            let date = try #require(rows[0].modified, "\(text)")
            #expect(abs(date.timeIntervalSince1970 - seconds) < 0.001, "\(text)")
        }
    }

    @Test func driveVersionReadsFilePropertiesFromDepthZero() async throws {
        let base = URL(string: "https://dav.example.com/dav")!
        let file = base.appendingPathComponent("Movies/Ep 2.mkv")
        let source = MediaSource(url: file, kind: .url)
        let modified = "1994-11-06T08:49:37Z"
        let exact = row("/dav/Movies/Ep%202.mkv", size: 20, modified: modified)
            .replacingOccurrences(of: "</D:prop>", with: "<D:getetag>W/&quot;version-7&quot;</D:getetag></D:prop>")
        DriveStubProtocol.install { _ in
            .init(status: 207, body: Data(multistatus([
                row("https://other.example/dav/Movies/Ep%202.mkv", size: 99),
                row("/dav/Movies/Ep%203.mkv", size: 30),
                exact
            ]).utf8))
        }
        let provider = WebDAVDriveProvider(id: "example", displayName: "Example", baseURL: base,
                                           credentials: { nil }, configuration: { DriveStubProtocol.configuration })
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)
        let version = try await registry.version(of: source)
        #expect(version == RemoteDriveVersion(size: 20, etag: "W/\"version-7\"", modified: Date(timeIntervalSince1970: 784_111_777)))
        let requests = DriveStubProtocol.requests
        #expect(requests.count == 1)
        #expect(requests.first?.url == file)
        #expect(requests.first?.httpMethod == "PROPFIND")
        #expect(requests.first?.value(forHTTPHeaderField: "Depth") == "0")
    }

    @Test func siblingSubtitlesStayInParentAndListedCompanionFolders() async throws {
        let base = URL(string: "https://dav.example.com/dav")!
        let file = base.appendingPathComponent("Movies/Ep 2.mkv")
        let source = MediaSource(url: file, kind: .url)
        DriveStubProtocol.install { request in
            switch request.url?.absoluteString {
            case "https://dav.example.com/dav/Movies/":
                return .init(status: 207, body: Data(multistatus([
                    row("/dav/Movies/", folder: true),
                    row("/dav/Movies/Ep%202.mkv"),
                    row("/dav/Movies/Ep%202.srt"),
                    row("/dav/Movies/Ep%202.srt"),
                    row("/dav/Movies/Other/", folder: true),
                    row("/dav/Movies/Other/Ep%202.ru.srt"),
                    row("/dav/Movies/sUbS/", folder: true),
                    row("/dav/Movies/Subtitles/", folder: true),
                    row("/dav/Separate/Ep%202.ja.srt")
                ]).utf8))
            case "https://dav.example.com/dav/Movies/sUbS/":
                return .init(status: 207, body: Data(multistatus([
                    row("/dav/Movies/sUbS/", folder: true),
                    row("/dav/Movies/sUbS/Ep%202.en.ass"),
                    row("/dav/Movies/sUbS/Nested/Ep%202.fr.srt")
                ]).utf8))
            default:
                return .init(status: 404)
            }
        }
        let provider = WebDAVDriveProvider(id: "example", displayName: "Example", baseURL: base,
                                           credentials: { nil }, configuration: { DriveStubProtocol.configuration })
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)
        let entries = try await registry.siblingSubtitles(of: source)
        #expect(entries.map(\.name) == ["Ep 2.srt", "Ep 2.en.ass"])
        #expect(entries.allSatisfy { $0.kind == .subtitle })
        let requests = DriveStubProtocol.requests
        #expect(requests.count == 3)
        #expect(Set(requests.compactMap { $0.url?.absoluteString }) == [
            "https://dav.example.com/dav/Movies/",
            "https://dav.example.com/dav/Movies/sUbS/",
            "https://dav.example.com/dav/Movies/Subtitles/"
        ])
        #expect(requests.allSatisfy { $0.httpMethod == "PROPFIND" && $0.value(forHTTPHeaderField: "Depth") == "1" })
    }

    @Test func doubledSubtitlesAreClassifiedAndRankedBeforeDownloading() async throws {
        let base = URL(string: "https://dav.example.com/dav")!
        var source = MediaSource(url: base.appendingPathComponent("Movies/Show 1.mkv"), kind: .url)
        source.driveID = "example"
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let rows = [
            row("/dav/Movies/Show%201.mkv"),
            row("/dav/Movies/Show%201.sc.srt.txt"),
            row("/dav/Movies/Show%201.tc.SRT.TXT"),
            row("/dav/Movies/Show%201.en.txt"),
            row("/dav/Movies/Show%2010.srt.txt")
        ]
        DriveStubProtocol.install { request in
            if request.httpMethod == "PROPFIND" {
                return .init(status: 207, body: Data(multistatus(rows).utf8))
            }
            let status = request.value(forHTTPHeaderField: "Range") == nil ? 200 : 206
            return .init(status: status, body: Data("fixture".utf8))
        }
        let provider = WebDAVDriveProvider(id: "example", displayName: "Example", baseURL: base,
                                           credentials: { nil }, configuration: { DriveStubProtocol.configuration },
                                           downloadDirectory: { directory })
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)
        let entries = try await registry.siblingSubtitles(of: source)
        #expect(Set(entries.map(\.name)) == ["Show 1.sc.srt.txt", "Show 1.tc.SRT.TXT", "Show 10.srt.txt"])
        #expect(entries.allSatisfy { $0.kind == .subtitle })

        let discovered = await DriveSidecarDiscovery.find(source, using: registry, languages: ["zh", "en"], interfaceLanguage: "zh-Hant")
        #expect(discovered.map(\.language) == ["zh", "zh"])
        #expect(discovered.map { $0.originalURL?.lastPathComponent } == ["Show 1.tc.SRT.TXT", "Show 1.sc.srt.txt"])
        #expect(discovered.map { $0.url.pathExtension.lowercased() } == ["srt", "srt"])
        let downloads = DriveStubProtocol.requests.filter { $0.httpMethod == "GET" && $0.value(forHTTPHeaderField: "Range") == nil }
        #expect(downloads.compactMap { $0.url?.lastPathComponent } == ["Show 1.tc.SRT.TXT", "Show 1.sc.srt.txt"])
    }

    @Test func webDAVSidecarDiscoveryExcludesMoreSpecificSiblingVideosWithOneParentListing() async throws {
        let base = URL(string: "https://dav.example.com/dav")!
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let parentRows = [
            row("/dav/Movies/", folder: true),
            row("/dav/Movies/The%20Office%20S01E01.mkv"),
            row("/dav/Movies/The%20Office%20S01E01%20%5BUK%5D.mkv"),
            row("/dav/Movies/The%20Office%20S01E01%20%5B4K%5D.nfo"),
            row("/dav/Movies/The%20Office%20S01E01%20%5B4K%5D.mp3"),
            row("/dav/Movies/The%20Office%20S01E01.en.srt"),
            row("/dav/Movies/The%20Office%20S01E01%20%5BUK%5D.en.srt"),
            row("/dav/Movies/The%20Office%20S01E01%20%5B4K%5D.en.srt"),
            row("/dav/Movies/News.mkv"),
            row("/dav/Movies/News%20%5B20190102%5D.mkv"),
            row("/dav/Movies/News%20%5B20190102%5D.srt"),
            row("/dav/Movies/Subs/", folder: true)
        ]
        let subsRows = [
            row("/dav/Movies/Subs/", folder: true),
            row("/dav/Movies/Subs/The%20Office%20S01E01.fr.srt"),
            row("/dav/Movies/Subs/The%20Office%20S01E01%20%5BUK%5D.fr.srt")
        ]
        func installStub() {
            DriveStubProtocol.install { request in
                if request.httpMethod == "PROPFIND" {
                    switch request.url?.absoluteString {
                    case "https://dav.example.com/dav/Movies/":
                        return .init(status: 207, body: Data(multistatus(parentRows).utf8))
                    case "https://dav.example.com/dav/Movies/Subs/":
                        return .init(status: 207, body: Data(multistatus(subsRows).utf8))
                    default:
                        return .init(status: 404)
                    }
                }
                let status = request.value(forHTTPHeaderField: "Range") == nil ? 200 : 206
                return .init(status: status, body: Data("fixture".utf8))
            }
        }
        let provider = WebDAVDriveProvider(id: "example", displayName: "Example", baseURL: base,
                                           credentials: { nil }, configuration: { DriveStubProtocol.configuration },
                                           downloadDirectory: { directory })
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)

        // Base video: drops [UK] subtitles (parent and Subs/), keeps its own and [4K] (since only .nfo/.mp3 exist), with 1 parent PROPFIND.
        installStub()
        var officeSource = MediaSource(url: base.appendingPathComponent("Movies/The Office S01E01.mkv"), kind: .url)
        officeSource.driveID = "example"
        let officeDiscovered = await DriveSidecarDiscovery.find(officeSource, using: registry, languages: ["en"], interfaceLanguage: "en")
        #expect(officeDiscovered.map { $0.originalURL?.lastPathComponent } == [
            "The Office S01E01 [4K].en.srt",
            "The Office S01E01.en.srt",
            "The Office S01E01.fr.srt"
        ])
        let officeListings = DriveStubProtocol.requests.filter { $0.httpMethod == "PROPFIND" }
        #expect(officeListings.compactMap { $0.url?.absoluteString } == [
            "https://dav.example.com/dav/Movies/",
            "https://dav.example.com/dav/Movies/Subs/"
        ])
        let officeDownloads = DriveStubProtocol.requests.filter { $0.httpMethod == "GET" && $0.value(forHTTPHeaderField: "Range") == nil }
        #expect(officeDownloads.compactMap { $0.url?.lastPathComponent } == [
            "The Office S01E01 [4K].en.srt",
            "The Office S01E01.en.srt",
            "The Office S01E01.fr.srt"
        ])

        // Longer sibling video gets only its own [UK] subtitles.
        installStub()
        var ukSource = MediaSource(url: base.appendingPathComponent("Movies/The Office S01E01 [UK].mkv"), kind: .url)
        ukSource.driveID = "example"
        let ukDiscovered = await DriveSidecarDiscovery.find(ukSource, using: registry, languages: ["en"], interfaceLanguage: "en")
        #expect(ukDiscovered.map { $0.originalURL?.lastPathComponent } == [
            "The Office S01E01 [UK].en.srt",
            "The Office S01E01 [UK].fr.srt"
        ])

        // News.mkv does not load or download News [20190102].srt.
        installStub()
        var newsSource = MediaSource(url: base.appendingPathComponent("Movies/News.mkv"), kind: .url)
        newsSource.driveID = "example"
        let newsDiscovered = await DriveSidecarDiscovery.find(newsSource, using: registry, languages: ["en"], interfaceLanguage: "en")
        #expect(newsDiscovered.isEmpty)
        let newsDownloads = DriveStubProtocol.requests.filter { $0.httpMethod == "GET" && $0.value(forHTTPHeaderField: "Range") == nil }
        #expect(newsDownloads.isEmpty)
    }

    @Test func playbackStagingRefusesSymlinksDirectoriesAndOversizedFiles() throws {
        let root = try tempDirectory()
        let files = FileManager.default
        defer { try? files.removeItem(at: root) }
        let cache = root.appendingPathComponent("Cache", isDirectory: true)

        let regular = root.appendingPathComponent("Regular.srt")
        try Data("fixture".utf8).write(to: regular)
        let link = root.appendingPathComponent("Link.srt.txt")
        try files.createSymbolicLink(at: link, withDestinationURL: regular)
        let directory = root.appendingPathComponent("Folder.srt.txt", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        let oversized = root.appendingPathComponent("Large.srt.txt")
        try Data().write(to: oversized)
        let handle = try FileHandle(forWritingTo: oversized)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 64 * 1024 * 1024 + 1)

        for refused in [link, directory, oversized] {
            #expect(throws: FlayerError.self, "\(refused.lastPathComponent)") {
                try WebDAVClient.subtitlePlaybackURL(for: refused, in: cache)
            }
        }
        #expect(!files.fileExists(atPath: cache.path))
    }

    @Test func playbackStagingRefusesGrowthPastTheCapAfterValidation() throws {
        let root = try tempDirectory()
        let files = FileManager.default
        defer { try? files.removeItem(at: root) }
        let cache = root.appendingPathComponent("Cache", isDirectory: true)
        let source = root.appendingPathComponent("Growing.srt.txt")
        try Data("fixture".utf8).write(to: source)
        let oversized = FlayerError(category: .unsupportedFormat, message: FL("字幕文件过大"))

        #expect(throws: oversized) {
            try WebDAVClient.subtitlePlaybackURL(for: source, in: cache) {
                let handle = try FileHandle(forWritingTo: source)
                defer { try? handle.close() }
                try handle.truncate(atOffset: 64 * 1024 * 1024 + 1)
            }
        }
        #expect(try files.contentsOfDirectory(atPath: cache.path).isEmpty)
    }

    @Test func playbackStagingRefusesASymlinkSwappedInAfterValidation() throws {
        let root = try tempDirectory()
        let files = FileManager.default
        defer { try? files.removeItem(at: root) }
        let cache = root.appendingPathComponent("Cache", isDirectory: true)
        let source = root.appendingPathComponent("Episode.srt.txt")
        let original = root.appendingPathComponent("Original.srt.txt")
        let replacement = root.appendingPathComponent("OtherEpisode.srt")
        try Data("original fixture".utf8).write(to: source)
        try Data("replacement fixture".utf8).write(to: replacement)
        let invalid = FlayerError(category: .unsupportedFormat, message: FL("字幕必须是有效的本地文件"))

        #expect(throws: invalid) {
            try WebDAVClient.subtitlePlaybackURL(for: source, in: cache) {
                try files.moveItem(at: source, to: original)
                try files.createSymbolicLink(at: source, withDestinationURL: replacement)
            }
        }
        #expect(try files.contentsOfDirectory(atPath: cache.path).isEmpty)
        #expect(try Data(contentsOf: original) == Data("original fixture".utf8))
        #expect(try Data(contentsOf: replacement) == Data("replacement fixture".utf8))
    }

    @Test func playbackStagingRefusesAFIFOWithoutWaitingForAWriter() async throws {
        let root = try tempDirectory()
        let files = FileManager.default
        defer { try? files.removeItem(at: root) }
        let cache = root.appendingPathComponent("Cache", isDirectory: true)
        let fifo = root.appendingPathComponent("Pipe.srt.txt")
        try #require(mkfifo(fifo.path, 0o600) == 0)

        let staging = Task.detached { try WebDAVClient.subtitlePlaybackURL(for: fifo, in: cache) }
        let fallback = Task.detached {
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return false }
            // Release a blocked open so a regression fails the test without hanging the suite.
            let reader = fifo.path.withCString { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC) }
            if reader >= 0 {
                defer { _ = Darwin.close(reader) }
                let writer = fifo.path.withCString { Darwin.open($0, O_WRONLY | O_NONBLOCK | O_CLOEXEC) }
                if writer >= 0 {
                    defer { _ = Darwin.close(writer) }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            return true
        }
        await #expect(throws: FlayerError.self) { try await staging.value }
        fallback.cancel()
        #expect(await fallback.value == false)
        #expect(!files.fileExists(atPath: cache.path))
    }

    @Test func cancellingPlaybackStagingCancelsTheCopyAndRemovesItsFolder() async throws {
        let root = try tempDirectory()
        let files = FileManager.default
        defer { try? files.removeItem(at: root) }
        let cache = root.appendingPathComponent("Cache", isDirectory: true)
        let source = root.appendingPathComponent("Episode.srt.txt")
        try Data("fixture".utf8).write(to: source)

        let validation = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let workerWasCancelled = OSAllocatedUnfairLock(initialState: false)
        let staging = Task {
            defer { validation.continuation.finish() }
            return try await WebDAVClient.stageSubtitleForPlayback(for: source, in: cache) {
                validation.continuation.yield()
                _ = release.wait(timeout: .now() + .seconds(5))
                workerWasCancelled.withLock { $0 = Task.isCancelled }
            }
        }
        var events = validation.stream.makeAsyncIterator()
        let validated = await events.next() != nil
        staging.cancel()
        release.signal()

        #expect(validated)
        await #expect(throws: CancellationError.self) { try await staging.value }
        #expect(workerWasCancelled.withLock { $0 })
        #expect(try files.contentsOfDirectory(atPath: cache.path).isEmpty)
        #expect(try Data(contentsOf: source) == Data("fixture".utf8))
    }

    @Test func concurrentPlaybackCopiesKeepSameNameSubtitlesSeparate() async throws {
        let root = try tempDirectory()
        let files = FileManager.default
        defer { try? files.removeItem(at: root) }
        let cache = root.appendingPathComponent("Cache", isDirectory: true)
        let firstFolder = root.appendingPathComponent("First", isDirectory: true)
        let secondFolder = root.appendingPathComponent("Second", isDirectory: true)
        try files.createDirectory(at: firstFolder, withIntermediateDirectories: false)
        try files.createDirectory(at: secondFolder, withIntermediateDirectories: false)

        let first = firstFolder.appendingPathComponent("Episode.srt.txt")
        let second = secondFolder.appendingPathComponent("Episode.srt.txt")
        let firstContents = Data("first fixture".utf8)
        let secondContents = Data("second fixture".utf8)
        try firstContents.write(to: first)
        try secondContents.write(to: second)
        async let firstCopy = WebDAVClient.subtitlePlaybackURL(for: first, in: cache)
        async let secondCopy = WebDAVClient.subtitlePlaybackURL(for: second, in: cache)
        let (firstPlaybackURL, secondPlaybackURL) = try await (firstCopy, secondCopy)

        #expect(firstPlaybackURL != secondPlaybackURL)
        #expect(firstPlaybackURL.lastPathComponent == "Episode.srt")
        #expect(secondPlaybackURL.lastPathComponent == "Episode.srt")
        #expect(try Data(contentsOf: firstPlaybackURL) == firstContents)
        #expect(try Data(contentsOf: secondPlaybackURL) == secondContents)
        let permissions = try files.attributesOfItem(atPath: firstPlaybackURL.path)[.posixPermissions] as? NSNumber
        #expect(permissions?.intValue == 0o600)
    }

    @Test func cancellingDriveResolutionStopsAnUnansweredRequest() async {
        let base = URL(string: "https://dav.example.com/dav")!
        let client = WebDAVClient(baseURL: base, authorization: { _ in nil }, configuration: { DriveStubProtocol.configuration })
        let events = AsyncStream<Void>.makeStream()
        DriveStubProtocol.install { _ in
            events.continuation.yield()
            return .init(holdResponse: true)
        }
        let task = Task { try await client.resolve(base.appendingPathComponent("Ep 2.mkv")) }
        var started = events.stream.makeAsyncIterator()
        _ = await started.next()
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        events.continuation.finish()
        #expect(DriveStubProtocol.requests.count == 1)
    }

    @Test func listingResolvesHrefsFiltersAndSorts() async throws {
        let server = try LoopbackHTTPServer { _ in .notFound }
        let origin = try await server.start()
        defer { server.stop() }
        let port = origin.port ?? 0
        server.setRoute { _ in
            dav(multistatus([
                row("/dav/Movies/", folder: true),
                row("/dav/Movies/Ep%2010.mkv", size: 10),
                row("http://127.0.0.1:\(port)/dav/Movies/Ep%202.mkv", size: 2),
                row("/dav/Movies/Season%201/", folder: true),
                row("/dav/Movies/%E5%BD%B1%E7%89%87.mp4", size: 7),
                row("/dav/Movies/日本語.mkv", size: 8),
                row("/dav/Movies/sub.chs.srt", size: 1),
                row("/dav/Movies/notes.txt", size: 1),
                row("/dav/Movies/.hidden.mkv", size: 1),
                row("/dav/Movies/@eaDir/", folder: true),
                row("/dav/Movies/#recycle/", folder: true),
                row("/dav/Movies/list.m3u8", size: 1), row("/dav/Movies/disc.cue", size: 1), row("/dav/Movies/a.pls", size: 1),
                row("/dav/Movies/b.xspf", size: 1), row("/dav/Movies/c.asx", size: 1), row("/dav/Movies/d.wpl", size: 1), row("/dav/Movies/e.m3u", size: 1),
                row("http://evil.example/dav/Movies/Evil.mkv", size: 1),
                row("http://127.0.0.1:\(port + 1)/dav/Movies/OtherPort.mkv", size: 1),
                row("https://127.0.0.1:\(port)/dav/Movies/OtherScheme.mkv", size: 1),
                row("/other/Outside.mkv", size: 1),
                row("/dav/Movies/../../etc/Escape.mkv", size: 1),
                row("/dav/Movies/a%2Fb.mkv", size: 1), row("/dav/Movies/a%5Cb.mkv", size: 1), row("/dav/Movies/%2e%2e/x.mkv", size: 1),
                row("/dav/Movies/q.mkv?token=x", size: 1),
            ]))
        }
        let base = origin.appendingPathComponent("dav")
        let client = WebDAVClient(baseURL: base, authorization: { _ in basic("user01", fakePassword) })
        let entries = try await client.list(origin.appendingPathComponent("dav/Movies"))
        #expect(Set(entries.map(\.name)) == ["Season 1", "Ep 2.mkv", "Ep 10.mkv", "sub.chs.srt", "影片.mp4", "日本語.mkv"])
        #expect(entries.map(\.name) == NetworkShareBrowser.sorted(entries).map(\.name) && entries[0].name == "Season 1")
        let names = entries.map(\.name)
        #expect(try #require(names.firstIndex(of: "Ep 2.mkv")) < #require(names.firstIndex(of: "Ep 10.mkv")))
        let kinds = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0.kind) })
        #expect(kinds["Season 1"] == .folder && kinds["sub.chs.srt"] == .subtitle && kinds["影片.mp4"] == .media && kinds["日本語.mkv"] == .media)
        #expect(entries[0].url.absoluteString.hasSuffix("/dav/Movies/Season%201/"))
        #expect(entries.first { $0.name == "Ep 2.mkv" }?.size == 2 && entries.first { $0.name == "Ep 10.mkv" }?.size == 10)
        let request = try #require(server.requests.first)
        #expect(request.method == "PROPFIND" && request.header("depth") == "1")
        #expect(request.header("authorization") == basic("user01", fakePassword))
        #expect(request.path == "/dav/Movies/")
    }

    @Test func aListingWhoseRowsAreAllOutsideTheFolderIsAnErrorButAnEmptyFolderIsNot() async throws {
        DriveStubProtocol.install { _ in .init(status: 207, body: Data(multistatus([row("https://evil.example/dav/a.mkv"), row("/other/b.mkv")]).utf8)) }
        let folder = URL(string: "https://dav.example.com/dav/")!
        await #expect(throws: FlayerError.self) { _ = try await client().list(folder) }
        DriveStubProtocol.install { _ in .init(status: 207, body: Data(multistatus([row("/dav/", folder: true)]).utf8)) }
        #expect(try await client().list(folder).isEmpty)
    }

    @Test func aHugeListingIsRefused() async throws {
        let rows = (0...WebDAVClient.entryLimit).map { row("/dav/f\($0).mkv", size: 1) }
        DriveStubProtocol.install { _ in .init(status: 207, body: Data(multistatus(rows).utf8)) }
        do { _ = try await client().list(URL(string: "https://dav.example.com/dav/")!); Issue.record("the cap must apply") }
        catch let error as FlayerError { #expect(error.category == .network) }
        DriveStubProtocol.install { _ in .init(status: 207, body: Data(multistatus(Array(rows.prefix(WebDAVClient.entryLimit))).utf8)) }
        #expect(try await client().list(URL(string: "https://dav.example.com/dav/")!).count == WebDAVClient.entryLimit)
    }

    @Test func aFolderOutsideTheBasePathIsNeverRequested() async throws {
        DriveStubProtocol.install { _ in .init(status: 207, body: Data(multistatus([]).utf8)) }
        let c = client()
        for target in ["https://dav.example.com/other", "https://evil.example/dav", "http://dav.example.com/dav", "https://dav.example.com/dav/%2e%2e/other",
                       "https://dav.example.com/dav/a%2Fb", "https://dav.example.com/dav/a%5cb"] {
            await #expect(throws: FlayerError.self, "\(target)") { _ = try await c.list(URL(string: target)!) }
        }
        #expect(DriveStubProtocol.requests.isEmpty)
    }

    @Test func statusAndTransportErrorsMapToFlayerErrorsWithoutCredentials() async throws {
        let secret = basic("user01", fakePassword)
        let table: [(DriveStubProtocol.Answer, FlayerError.Category)] = [
            (.init(status: 401), .permissionDenied), (.init(status: 403), .permissionDenied), (.init(status: 404), .fileNotFound),
            (.init(status: 500), .network), (.init(status: 200, body: Data("hello".utf8)), .network), (.init(status: 207, body: Data("<html/>".utf8)), .network),
            (.init(failure: .cannotConnectToHost), .network), (.init(failure: .networkConnectionLost), .network), (.init(failure: .timedOut), .timeout),
        ]
        for (answer, category) in table {
            DriveStubProtocol.install { _ in answer }
            do { _ = try await client().list(URL(string: "https://dav.example.com/dav/")!); Issue.record("expected failure \(answer.status)/\(String(describing: answer.failure))") }
            catch let error as FlayerError {
                #expect(error.category == category, "status \(answer.status) failure \(String(describing: answer.failure))")
                if category == .network || category == .timeout { #expect(error.recoveries == [.retry]) }
                let text = error.message + (error.detail ?? "")
                #expect(!text.contains(fakePassword) && !text.contains(secret) && !text.contains("user01"))
            }
        }
    }

    @Test func aRedirectToAnotherOriginIsNotFollowed() async throws {
        DriveStubProtocol.install { request in
            request.url?.host == "dav.example.com" ? .init(status: 307, location: "https://other.example.net/dav/") : .init(status: 207, body: Data(multistatus([]).utf8))
        }
        do { _ = try await client().list(URL(string: "https://dav.example.com/dav/")!); Issue.record("the redirect must fail") }
        catch let error as FlayerError { #expect(error.category == .network) }
        #expect(DriveStubProtocol.requests.allSatisfy { $0.url?.host == "dav.example.com" })
    }

    @Test func subtitleDownloadsAreCappedAndKeptInTheGivenFolder() async throws {
        let body = Data(repeating: 0x41, count: 4096)
        let server = try LoopbackHTTPServer { request in request.path.hasSuffix("missing.srt") ? .notFound : .init(status: 200, body: body) }
        let origin = try await server.start()
        let directory = try tempDirectory()
        defer { server.stop(); try? FileManager.default.removeItem(at: directory) }
        let client = WebDAVClient(baseURL: origin, authorization: { _ in basic("user01", fakePassword) }, downloadDirectory: { directory })
        let saved = try await client.download(origin.appendingPathComponent("a/Ep 1.chs.srt"))
        #expect(saved.path.hasPrefix(directory.path) && saved.lastPathComponent == "Ep 1.chs.srt")
        #expect(try Data(contentsOf: saved) == body)
        #expect(server.requests.contains { $0.method == "GET" && $0.header("authorization") == basic("user01", fakePassword) })
        await #expect(throws: FlayerError.self) { _ = try await client.download(origin.appendingPathComponent("a/big.srt"), maxBytes: 100) }
        await #expect(throws: FlayerError.self) { _ = try await client.download(origin.appendingPathComponent("a/missing.srt")) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 1)
    }

    @Test func fileNamesAreLimitedByUtf8BytesAndKeepTheirExtension() {
        #expect(WebDAVClient.safeFileName("../x:y\u{1}.srt") == ".._x_y_.srt" && WebDAVClient.safeFileName("..") == "subtitle.srt" && WebDAVClient.safeFileName("") == "subtitle.srt")
        let long = String(repeating: "字", count: 300) + ".chs.srt"
        let name = WebDAVClient.safeFileName(long)
        #expect(name.utf8.count <= 200 && name.hasSuffix(".srt") && name.hasPrefix("字"))
        #expect(WebDAVClient.safeFileName(String(repeating: "a", count: 300) + ".srt").utf8.count <= 200)
        #expect(WebDAVClient.safeFileName("ok.srt") == "ok.srt")
    }

    @Test func encodedSeparatorsAndDotSegmentsAreNeverInside() {
        let base = URL(string: "https://dav.example.com/dav")!
        for good in ["https://dav.example.com/dav", "https://dav.example.com/dav/a/b.mkv", "https://dav.example.com/dav/%E5%BD%B1.mkv", "https://DAV.example.com:443/dav/x"] {
            #expect(WebDAVClient.isInside(URL(string: good)!, base: base), "\(good)")
        }
        for bad in ["https://dav.example.com/dav/a%2Fb.mkv", "https://dav.example.com/dav/a%2fb.mkv", "https://dav.example.com/dav/a%5Cb.mkv", "https://dav.example.com/dav/a%5cb.mkv",
                    "https://dav.example.com/dav/%2E%2E/x", "https://dav.example.com/dav/%2e%2e/x", "https://dav.example.com/dav/%2e/x", "https://dav.example.com/dav/../x",
                    "https://dav.example.com/davx/a", "https://dav.example.com/", "http://dav.example.com/dav/a", "https://dav.example.com:8443/dav/a"] {
            #expect(!WebDAVClient.isInside(URL(string: bad)!, base: base), "\(bad)")
        }
    }

    @Test func theConfiguredProxyIsAppliedExceptForLoopback() {
        let configuration = URLSessionConfiguration.ephemeral
        WebDAVClient.applyProxy(URL(string: "http://proxy.example.com:3128"), to: configuration)
        let dictionary = configuration.connectionProxyDictionary as? [String: Any]
        #expect(dictionary?["HTTPProxy"] as? String == "proxy.example.com" && dictionary?["HTTPSPort"] as? Int == 3128)
        #expect((dictionary?["ExceptionsList"] as? [String])?.contains("127.0.0.1") == true)
        let socks = URLSessionConfiguration.ephemeral
        WebDAVClient.applyProxy(URL(string: "socks5://127.0.0.1:1080"), to: socks)
        #expect((socks.connectionProxyDictionary as? [String: Any])?["SOCKSPort"] as? Int == 1080)
        let none = URLSessionConfiguration.ephemeral
        WebDAVClient.applyProxy(nil, to: none)
        #expect(none.connectionProxyDictionary == nil)
    }
}
}

/// Mutable facts about a pretend QuarkFS installation, with real (temporary) files for the records.
private final class QuarkWorld: @unchecked Sendable {
    let directory: URL
    private let lock = NSLock()
    private var _installed = true, _running = true, _pid: Int32 = 4242
    private var _path: String?
    private var _start: (UInt64, UInt64) = (100, 200), _zombie = false, _alive = true
    private var _version: String? = nil
    private var _listeners: [QuarkFSBridge.LoopbackListener] = []
    private var _settingsData: Data? = nil
    private var _queriedListenerPorts: [Int] = []
    private var _launches = 0
    var bundle: URL { directory.appendingPathComponent("QuarkFS.app", isDirectory: true) }
    var enginePath: String { bundle.appendingPathComponent("Contents/Resources/Engine/rclone").path }
    var engineListener: QuarkFSBridge.LoopbackListener { .init(pid: 4242, path: enginePath) }
    let password = String(repeating: "qZ9_-", count: 8)

    init() throws {
        directory = try tempDirectory()
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: false)
    }
    deinit { try? FileManager.default.removeItem(at: directory) }

    func set(installed: Bool? = nil, version: String?? = nil, running: Bool? = nil, pid: Int32? = nil, path: String? = nil,
             start: (UInt64, UInt64)? = nil, zombie: Bool? = nil, alive: Bool? = nil,
             listeners: [QuarkFSBridge.LoopbackListener]? = nil, settingsData: Data?? = nil) {
        lock.lock(); defer { lock.unlock() }
        if let installed { _installed = installed }
        if let version { _version = version }
        if let running { _running = running }; if let pid { _pid = pid }
        if let path { _path = path }; if let start { _start = start }; if let zombie { _zombie = zombie }; if let alive { _alive = alive }
        if let listeners { _listeners = listeners }
        if let settingsData { _settingsData = settingsData }
    }
    var launches: Int { lock.lock(); defer { lock.unlock() }; return _launches }
    func launched() { lock.lock(); _launches += 1; lock.unlock() }
    var queriedListenerPorts: [Int] { lock.lock(); defer { lock.unlock() }; return _queriedListenerPorts }

    var credentialsURL: URL { directory.appendingPathComponent("WebDAV-Credentials.json") }
    var recordURL: URL { directory.appendingPathComponent("Runtime/WebDAV-engine.json") }

    func writeCredentials(_ object: [String: Any]? = nil, mode: mode_t = 0o600) throws {
        try? FileManager.default.removeItem(at: credentialsURL)
        try JSONSerialization.data(withJSONObject: object ?? ["username": "quarkuser", "password": password]).write(to: credentialsURL)
        chmod(credentialsURL.path, mode)
    }
    func removeCredentials() { try? FileManager.default.removeItem(at: credentialsURL) }
    func writeRecord(mode: mode_t = 0o600, pid: Int32? = nil, start: (UInt64, UInt64) = (100, 200)) throws {
        try FileManager.default.createDirectory(at: recordURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: recordURL)
        try JSONSerialization.data(withJSONObject: ["pid": Int(pid ?? 4242), "startSeconds": start.0, "startMicroseconds": start.1]).write(to: recordURL)
        chmod(recordURL.path, mode)
    }
    func removeRecord() { try? FileManager.default.removeItem(at: recordURL) }

    var bridge: QuarkFSBridge { makeBridge() }

    func makeBridge(listeners: (@Sendable (Int) -> [QuarkFSBridge.LoopbackListener])? = nil) -> QuarkFSBridge {
        QuarkFSBridge(credentialsURL: credentialsURL, settingsDomain: "flayer.tests.quarkfs.unused",
                      installedApplication: { [self] in lock.lock(); defer { lock.unlock() }; return _installed ? bundle : nil },
                      installedVersion: { [self] in lock.lock(); defer { lock.unlock() }; return _version },
                      applicationRunning: { [self] in lock.lock(); defer { lock.unlock() }; return _running },
                      processFacts: { [self] pid in
                          lock.lock(); defer { lock.unlock() }
                          guard _alive, pid == _pid else { return nil }
                          return .init(startSeconds: _start.0, startMicroseconds: _start.1, path: _path ?? enginePath, isZombie: _zombie)
                      },
                      loopbackListeners: listeners ?? { [self] port in
                          lock.lock(); defer { lock.unlock() }
                          _queriedListenerPorts.append(port)
                          return _listeners
                      },
                      readSettings: { [self] in lock.lock(); defer { lock.unlock() }; return _settingsData })
    }
}

@Suite("QuarkFS bridge", .serialized)
struct QuarkFSBridgeTests {
    private let long = String(repeating: "aB3_-", count: 8)

    @Test func theCredentialFileIsAcceptedOnlyWhenItIsPrivateAndPlain() throws {
        let world = try QuarkWorld()
        let target = world.bridge
        #expect(target.credentialFile() == nil)
        try world.writeCredentials(["username": "quark_user-1", "password": long])
        let good = try #require(target.credentialFile())
        #expect(good.username == "quark_user-1" && good.password == long)
        #expect(!"\(good)".contains(long) && !String(reflecting: good).contains(long))
        for mode: mode_t in [0o640, 0o604, 0o660, 0o644, 0o666, 0o620, 0o602] {
            try world.writeCredentials(["username": "u", "password": long], mode: mode)
            #expect(target.credentialFile() == nil, "mode \(String(mode, radix: 8))")
        }
        let bad: [[String: Any]] = [
            ["username": "", "password": long], ["username": "bad name", "password": long], ["username": "ü", "password": long],
            ["username": "u", "password": String(long.prefix(31))], ["username": "u", "password": long + "!"], ["username": "u"], ["password": long],
            ["username": 5, "password": long], ["username": String(repeating: "a", count: 129), "password": long],
            ["username": "u", "password": String(repeating: "a", count: 257)],
        ]
        for object in bad { try world.writeCredentials(object); #expect(target.credentialFile() == nil, "\(object.keys)") }
        try world.writeCredentials(["username": String(repeating: "a", count: 128), "password": String(repeating: "b", count: 256)])
        #expect(target.credentialFile() != nil)
        try world.writeCredentials(["username": "u", "password": String(repeating: "b", count: 32)])
        #expect(target.credentialFile() != nil)

        // Size: over 4096 bytes is refused even when the JSON is valid.
        let padded = "{\"username\":\"u\",\"password\":\"\(long)\"}" + String(repeating: " ", count: 4100)
        try Data(padded.utf8).write(to: world.credentialsURL); chmod(world.credentialsURL.path, 0o600)
        #expect(target.credentialFile() == nil)
        try Data().write(to: world.credentialsURL); chmod(world.credentialsURL.path, 0o600)
        #expect(target.credentialFile() == nil)

        let real = world.directory.appendingPathComponent("real.json")
        try JSONSerialization.data(withJSONObject: ["username": "u", "password": long]).write(to: real)
        chmod(real.path, 0o600)
        try FileManager.default.removeItem(at: world.credentialsURL)
        try FileManager.default.createSymbolicLink(at: world.credentialsURL, withDestinationURL: real)
        #expect(target.credentialFile() == nil)
        try FileManager.default.removeItem(at: world.credentialsURL)
        try FileManager.default.createDirectory(at: world.credentialsURL, withIntermediateDirectories: false)
        #expect(target.credentialFile() == nil)
    }

    @Test func credentialsAreHandedOutOnlyToTheRealEngine() throws {
        let world = try QuarkWorld()
        try world.writeCredentials()
        try world.writeRecord()
        world.set(listeners: [world.engineListener])
        #expect(world.bridge.credentials() != nil && world.bridge.isRunning)
        // The app is not running.
        world.set(running: false); #expect(world.bridge.credentials() == nil && !world.bridge.isRunning); world.set(running: true)
        // The recorded process is gone, reused (another start time), a zombie, or lives outside the bundle.
        world.set(alive: false); #expect(world.bridge.credentials() == nil); world.set(alive: true)
        world.set(start: (101, 200)); #expect(world.bridge.credentials() == nil); world.set(start: (100, 201)); #expect(world.bridge.credentials() == nil)
        world.set(start: (100, 200), zombie: true); #expect(world.bridge.credentials() == nil); world.set(zombie: false)
        for path in ["/usr/local/bin/rclone", world.bundle.path + ".evil/Contents/MacOS/x",
                     world.directory.appendingPathComponent("QuarkFSX.app/Contents/MacOS/x").path, world.bundle.path] {
            world.set(path: path); #expect(world.bridge.credentials() == nil, "\(path)")
        }
        let bundledEngine = world.bundle.appendingPathComponent("Contents/Resources/bin/rclone").path
        world.set(path: bundledEngine, listeners: [.init(pid: world.engineListener.pid, path: bundledEngine)])
        #expect(world.bridge.credentials() != nil)
        // Another process at the recorded pid.
        try world.writeRecord(pid: 99); #expect(world.bridge.credentials() == nil)
        // The record itself must be a private regular file.
        try world.writeRecord(mode: 0o660); #expect(world.bridge.credentials() == nil)
        try world.writeRecord(mode: 0o644); #expect(world.bridge.credentials() == nil)
        try world.writeRecord(); #expect(world.bridge.credentials() != nil)
        let link = world.directory.appendingPathComponent("elsewhere.json")
        try FileManager.default.moveItem(at: world.recordURL, to: link)
        try FileManager.default.createSymbolicLink(at: world.recordURL, withDestinationURL: link)
        #expect(world.bridge.credentials() == nil)
        world.removeRecord(); #expect(world.bridge.credentials() == nil)
        try Data("garbage".utf8).write(to: world.recordURL); chmod(world.recordURL.path, 0o600)
        #expect(world.bridge.credentials() == nil)
        // Without credentials nothing is authorized either, whatever the engine is.
        try world.writeRecord(); try FileManager.default.removeItem(at: world.credentialsURL)
        #expect(world.bridge.credentials() == nil)
    }

    @Test func thePortComesFromTheSettingsAndFallsBackTo8686() throws {
        let world = try QuarkWorld()
        let target = world.bridge
        #expect(target.port == 8686 && target.baseURL.absoluteString == "http://127.0.0.1:8686/")
        let cases: [(Any, Int)] = [(Data(#"{"infusePort": 9001}"#.utf8), 9001), (Data(#"{"infusePort": 1024}"#.utf8), 1024),
                                   (Data(#"{"infusePort": 65535}"#.utf8), 65535), (Data(#"{"infusePort": 1023}"#.utf8), 8686),
                                   (Data(#"{"infusePort": 65536}"#.utf8), 8686), (Data(#"{"infusePort": "9001"}"#.utf8), 8686),
                                   (Data(#"{"infusePort": 90.5}"#.utf8), 8686), (Data(#"{"infusePort": true}"#.utf8), 8686),
                                   (Data(#"{"other": 1}"#.utf8), 8686), (Data("garbage".utf8), 8686), (#"{"infusePort": 7777}"#, 7777)]
        for (value, expected) in cases {
            world.set(settingsData: .some(QuarkFSBridge.settingsData(from: value)))
            target.refresh()
            #expect(target.port == expected, "\(value)")
        }
        #expect(target.baseURL.absoluteString == "http://127.0.0.1:7777/")
    }

    @Test func statusDistinguishesMissingAppLegacyStatesStoppedAndReady() throws {
        let world = try QuarkWorld()
        let base = URL(string: "http://127.0.0.1:8686/")!
        let inside = world.engineListener
        let outside = QuarkFSBridge.LoopbackListener(pid: 5002, path: "/usr/local/bin/other-dav", loopbackOnly: true)

        world.set(installed: false); #expect(world.bridge.status() == .notInstalled && world.bridge.provider().availability == .hidden)
        world.set(installed: true, version: "1.1.2", running: false, listeners: [])
        #expect(world.bridge.status() == .notRunning)
        world.set(running: true, listeners: [])
        #expect(world.bridge.status() == .webDAVStopped)
        world.set(listeners: [outside])
        #expect(world.bridge.status() == .portTaken)
        world.set(listeners: [inside])
        #expect(world.bridge.status() == .availableLegacy(base) && world.bridge.credentials() == nil && world.bridge.isRunning)
        world.set(version: "1.1.3", running: false, listeners: [])
        #expect(world.bridge.status() == .needsSetup)
        try world.writeCredentials(); try world.writeRecord()
        world.set(running: true, listeners: [inside])
        #expect(world.bridge.status() == .available(base) && world.bridge.credentials() != nil)
        world.set(running: false); #expect(world.bridge.status() == .notRunning)
        #expect(world.bridge.provider().availability == .ready)
        world.set(installed: false); #expect(world.bridge.status() == .notInstalled)
    }

    @Test func theProviderMapsFailuresToQuarkStates() throws {
        let world = try QuarkWorld()
        let open = QuarkFSBridge.bundleID
        let plain = world.bridge.provider()
        #expect(plain.issue(for: world.bridge.notRunningError()) == RemoteDriveIssue(message: "QuarkFS 没有运行，请打开 QuarkFS 后重试。", openApplicationBundleID: open))
        #expect(plain.issue(for: FlayerError(category: .network, message: "x"))?.openApplicationBundleID == open)
        #expect(plain.issue(for: QuarkFSBridge.notInstalledError()) == RemoteDriveIssue(message: "没有安装 QuarkFS"))
        #expect(plain.issue(for: FlayerError(category: .permissionDenied, message: "x"))?.message.contains("重启") == true)
        #expect(plain.issue(for: FlayerError(category: .fileNotFound, message: "x")) == nil)
        #expect(plain.footnote == nil, "footnote is absent in non-available states")

        world.set(version: "1.1.2")
        let legacyBridge = world.bridge
        let legacyProvider = legacyBridge.provider()
        #expect(legacyProvider.issue(for: legacyBridge.notRunningError())?.message == "QuarkFS 1.1.2 没有运行，请打开 QuarkFS 后重试。")
        #expect(legacyProvider.issue(for: legacyBridge.webDAVStoppedError())?.message.contains("1.1.2") == true)
        #expect(legacyProvider.issue(for: legacyBridge.webDAVStoppedError())?.openApplicationBundleID == open)
        #expect(legacyProvider.issue(for: legacyBridge.portTakenError())?.message.contains("8686") == true)
        #expect(legacyProvider.issue(for: legacyBridge.portTakenError())?.openApplicationBundleID == open)
        #expect(legacyProvider.footnote == nil)

        world.set(version: "1.1.3")
        let modernBridge = world.bridge
        #expect(modernBridge.provider().issue(for: modernBridge.needsSetupError())?.message.contains("1.1.3") == true)
        #expect(modernBridge.provider().issue(for: modernBridge.needsSetupError())?.openApplicationBundleID == open)

        // Footnote appears only when available AND QuarkFS is below 1.2.0 (or unparsable); 1.2.0+ reads large files again.
        let expectedFootnote = "说明：如果 QuarkFS 运行记录中本次请求的错误码为 23018，表示夸克限制了这次下载的文件大小。"
        world.set(version: "1.1.2", running: true, listeners: [world.engineListener])
        #expect(world.bridge.provider().footnote == expectedFootnote)
        try world.writeCredentials(); try world.writeRecord()
        world.set(version: "1.1.3", running: true, listeners: [world.engineListener])
        #expect(world.bridge.provider().footnote == expectedFootnote)
        world.set(version: "1.1.9", running: true, listeners: [world.engineListener])
        #expect(world.bridge.provider().footnote == expectedFootnote)
        for modernVersion in ["1.2.0", "1.2.1", "2.0", "1.2.0-beta"] {
            world.set(version: modernVersion, running: true, listeners: [world.engineListener])
            #expect(world.bridge.provider().footnote == nil, "no 23018 footnote for QuarkFS \(modernVersion)")
        }
        for unknownVersion: String? in [nil, "", "garbage", "-1.2.0"] {
            world.set(version: unknownVersion, running: true, listeners: [world.engineListener])
            #expect(world.bridge.provider().footnote == expectedFootnote, "footnote kept for unparsable version \(unknownVersion ?? "nil")")
        }
    }

    @Test func statusTableCoversEveryCombinationOfInstallRunningCredentialsEngineAndListener() throws {
        enum CredCase: CaseIterable { case valid, missing, malformedJSON, malformedPerms, malformedSymlink }
        enum EngineCase: CaseIterable { case valid, missing }
        enum ListenerCase: CaseIterable { case none, inside, insideDifferentPID, insideWildcard, mixed, outside, outsideWildcard }

        let world = try QuarkWorld()
        let base = URL(string: "http://127.0.0.1:8686/")!
        let inside = world.engineListener
        let otherInside = QuarkFSBridge.LoopbackListener(pid: 903, path: world.enginePath)
        let insideWild = QuarkFSBridge.LoopbackListener(pid: inside.pid, path: world.enginePath, loopbackOnly: false)
        let outside = QuarkFSBridge.LoopbackListener(pid: 902, path: "/usr/local/bin/stranger", loopbackOnly: true)
        let outsideWild = QuarkFSBridge.LoopbackListener(pid: 902, path: "/usr/local/bin/stranger", loopbackOnly: false)
        let versions: [String?] = [nil, "1.1.2", "1.1.3", "1.2.0"]

        let symlinkTarget = world.directory.appendingPathComponent("real-creds.json")
        try JSONSerialization.data(withJSONObject: ["username": "quarkuser", "password": world.password]).write(to: symlinkTarget)
        chmod(symlinkTarget.path, 0o600)

        for installed in [false, true] {
            for version in versions {
                let isModern = version == "1.1.3" || version == "1.2.0"
                for running in [false, true] {
                    for cred in CredCase.allCases {
                        world.removeCredentials()
                        switch cred {
                        case .valid: try world.writeCredentials()
                        case .missing: break
                        case .malformedJSON:
                            try Data("{bad".utf8).write(to: world.credentialsURL); chmod(world.credentialsURL.path, 0o600)
                        case .malformedPerms:
                            try world.writeCredentials(mode: 0o644)
                        case .malformedSymlink:
                            try FileManager.default.createSymbolicLink(at: world.credentialsURL, withDestinationURL: symlinkTarget)
                        }
                        for engine in EngineCase.allCases {
                            if engine == .valid { try world.writeRecord() } else { world.removeRecord() }
                            for listener in ListenerCase.allCases {
                                let list: [QuarkFSBridge.LoopbackListener] = switch listener {
                                case .none: []
                                case .inside: [inside]
                                case .insideDifferentPID: [otherInside]
                                case .insideWildcard: [insideWild]
                                case .mixed: [inside, outside]
                                case .outside: [outside]
                                case .outsideWildcard: [outsideWild]
                                }
                                world.set(installed: installed, version: version, running: running, listeners: list)
                                let bridge = world.bridge
                                let actual = bridge.status()
                                let expected: QuarkFSBridge.Status
                                if !installed {
                                    expected = .notInstalled
                                } else {
                                    switch cred {
                                    case .valid:
                                        if !running {
                                            expected = .notRunning
                                        } else {
                                            switch listener {
                                            case .inside: expected = engine == .valid ? .available(base) : .notRunning
                                            case .insideDifferentPID: expected = .notRunning
                                            case .none: expected = .webDAVStopped
                                            case .insideWildcard, .mixed, .outside, .outsideWildcard: expected = .portTaken
                                            }
                                        }
                                    case .malformedJSON, .malformedPerms, .malformedSymlink:
                                        expected = .needsSetup
                                    case .missing:
                                        if isModern {
                                            switch listener {
                                            case .none, .inside, .insideDifferentPID: expected = .needsSetup
                                            case .insideWildcard, .mixed, .outside, .outsideWildcard:
                                                expected = running ? .portTaken : .needsSetup
                                            }
                                        } else if !running {
                                            expected = .notRunning
                                        } else {
                                            switch listener {
                                            case .inside, .insideDifferentPID: expected = .availableLegacy(base)
                                            case .none: expected = .webDAVStopped
                                            case .insideWildcard, .mixed, .outside, .outsideWildcard: expected = .portTaken
                                            }
                                        }
                                    }
                                }
                                let label = "inst=\(installed) ver=\(version ?? "nil") run=\(running) cred=\(cred) eng=\(engine) lst=\(listener)"
                                #expect(actual == expected, "\(label)")
                                // Credentials are handed out ONLY on the verified 1.1.3+ path.
                                let expectCreds = (expected == .available(base))
                                #expect((bridge.credentials() != nil) == expectCreds, "creds \(label)")
                                // Footnote is present ONLY when available AND QuarkFS is below 1.2.0 (or unparsable).
                                let isAvailable = (expected == .available(base) || expected == .availableLegacy(base))
                                let note = bridge.provider().footnote
                                if isAvailable && QuarkFSBridge.hasLargeFileLimitation(version) {
                                    #expect(note?.hasPrefix("说明：") == true && note?.contains("23018") == true, "footnote \(label)")
                                } else {
                                    #expect(note == nil, "no footnote when unavailable or QuarkFS 1.2+: \(label)")
                                }
                                // A 1.1.3+ install or malformed credentials must NEVER downgrade to legacy.
                                if isModern || cred != .missing {
                                    #expect(actual != .availableLegacy(base), "no downgrade: \(label)")
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @Test func legacyRequestsCarryNoAuthorizationAnd113SendsAuthorizationOnlyWhenEnginePasses() async throws {
        let server = try LoopbackHTTPServer { request in
            if request.method == "PROPFIND" {
                return dav(multistatus([row("/", folder: true), row("/Film.mkv", size: 4096), row("/Film.srt", size: 12)]))
            }
            if request.path == "/Film.mkv" { return .init(status: 206, body: Data("ok".utf8)) }
            if request.path == "/Film.srt" { return .init(status: 200, body: Data("1\n00:00:00,000 --> 00:00:01,000\nhi\n".utf8)) }
            return .notFound
        }
        let origin = try await server.start()
        defer { server.stop() }
        let port = try #require(origin.port)

        let world = try QuarkWorld()
        let settings = try JSONSerialization.data(withJSONObject: ["infusePort": port])
        let inside = world.engineListener

        // 1. Legacy 1.1.2: claim while stopped, then launch and verify the listener before listing.
        world.set(installed: true, version: "1.1.2", running: false, settingsData: settings)
        let legacyBridge = world.bridge
        let legacyStarter = QuarkFSStarter(bridge: legacyBridge, launch: {
            world.launched()
            world.set(running: true, listeners: [inside])
        }, timeout: 0.5, interval: 0.02)
        let legacyProvider = legacyBridge.provider(starter: legacyStarter)
        #expect(legacyProvider.ownership(of: origin.appendingPathComponent("Film.mkv")) != nil)
        #expect(world.queriedListenerPorts.isEmpty, "claiming a URL does not inspect listeners")
        let listed = try await legacyProvider.list(legacyProvider.rootFolder)
        #expect(world.queriedListenerPorts.contains(port), "preparing a listing verifies the configured port")
        #expect(world.launches == 1)
        #expect(listed.map(\.name) == ["Film.mkv", "Film.srt"])
        let resolved = try await legacyProvider.resolve(MediaSource(url: origin.appendingPathComponent("Film.mkv"), kind: .url))
        #expect(resolved.url == origin.appendingPathComponent("Film.mkv") && resolved.headers.isEmpty)
        let sub = try await legacyProvider.downloadSubtitle(try #require(listed.first { $0.kind == .subtitle }))
        defer { try? FileManager.default.removeItem(at: sub.deletingLastPathComponent()) }
        #expect(!server.requests.isEmpty && server.requests.allSatisfy { $0.header("authorization") == nil })

        // 2. 1.1.3+ with valid credentials + valid engine record -> Authorization header IS sent.
        server.clearRequests()
        try world.writeCredentials(); try world.writeRecord()
        world.set(version: "1.1.3", running: true, listeners: [inside])
        let modernProvider = world.bridge.provider()
        _ = try await modernProvider.list(modernProvider.rootFolder)
        let authResolved = try await modernProvider.resolve(MediaSource(url: origin.appendingPathComponent("Film.mkv"), kind: .url))
        let expectedAuth = basic("quarkuser", world.password)
        #expect(authResolved.headers["Authorization"] == expectedAuth)
        #expect(!server.requests.isEmpty && server.requests.allSatisfy { $0.header("authorization") == expectedAuth })

        // 3. 1.1.3+ with valid credentials + missing engine record -> NEVER sends credentials or downgrades to legacy.
        server.clearRequests()
        world.removeRecord()
        world.set(version: "1.1.3", running: true, listeners: [inside])
        let starter = QuarkFSStarter(bridge: world.bridge, launch: { world.launched() }, timeout: 0.1, interval: 0.02)
        let brokenModern = world.bridge.provider(starter: starter)
        #expect(world.bridge.status() == .notRunning)
        #expect(world.bridge.credentials() == nil)
        await #expect(throws: FlayerError.self) { _ = try await brokenModern.list(brokenModern.rootFolder) }
        await #expect(throws: FlayerError.self) { _ = try await brokenModern.resolve(MediaSource(url: origin.appendingPathComponent("Film.mkv"), kind: .url)) }
        #expect(server.requests.isEmpty, "a 1.1.3+ install whose engine check failed must never contact or send credentials to the port")
        #expect(world.launches == 1, "only the stopped legacy app needed launching")
    }

    @Test func changingPortsDoesNotAuthorizeAStrangerWhileTheRecordedEngineIsAlive() async throws {
        let reply: @Sendable (LoopbackHTTPServer.Request) -> LoopbackHTTPServer.Response = { _ in
            dav(multistatus([row("/", folder: true), row("/Film.mkv", size: 9)]))
        }
        let engine = try LoopbackHTTPServer(route: reply)
        let oldOrigin = try await engine.start()
        defer { engine.stop() }
        let stranger = try LoopbackHTTPServer(route: reply)
        let newOrigin = try await stranger.start()
        defer { stranger.stop() }
        let oldPort = try #require(oldOrigin.port)
        let newPort = try #require(newOrigin.port)
        try #require(oldPort != QuarkFSBridge.defaultPort && newPort != QuarkFSBridge.defaultPort)

        let world = try QuarkWorld()
        try world.writeCredentials()
        try world.writeRecord()
        world.set(version: "1.1.3", settingsData: Data("{\"infusePort\":\(oldPort)}".utf8))
        let recordedListener = world.engineListener
        let foreignListener = QuarkFSBridge.LoopbackListener(pid: 7101, path: "/usr/local/bin/other-server")
        let bridge = world.makeBridge { port in
            if port == oldPort { return [recordedListener] }
            if port == newPort { return [foreignListener] }
            return []
        }
        let provider = bridge.provider()
        _ = try await provider.list(provider.rootFolder)
        #expect(engine.requests.first?.header("authorization") == basic("quarkuser", world.password))
        engine.clearRequests()

        // The engine and record are untouched. Only the configured port changes.
        world.set(settingsData: Data("{\"infusePort\":\(newPort)}".utf8))
        bridge.refresh()
        let newFile = newOrigin.appendingPathComponent("Film.mkv")
        #expect(bridge.status() == .portTaken && bridge.credentials() == nil)
        #expect(provider.ownership(of: newFile) != nil)
        #expect(provider.authorization(for: newFile) == nil)
        do {
            _ = try await provider.list(provider.rootFolder)
            Issue.record("the listing must refuse the new port")
        } catch let error as FlayerError { #expect(error.detail == "quarkfs.portTaken") }
        do {
            _ = try await provider.resolve(MediaSource(url: newFile, kind: .url))
            Issue.record("playback resolution must refuse the new port")
        } catch let error as FlayerError { #expect(error.detail == "quarkfs.portTaken") }
        #expect(stranger.requests.isEmpty && engine.requests.isEmpty)
    }

    @Test(arguments: [false, true])
    func aRequestRechecksListenerAfterReadiness(redirect: Bool) async throws {
        let server = try LoopbackHTTPServer { _ in
            if redirect { return .redirect("/next/", status: 307) }
            return dav(multistatus([row("/", folder: true)]))
        }
        let origin = try await server.start()
        defer { server.stop() }
        let port = try #require(origin.port)
        try #require(port != QuarkFSBridge.defaultPort)

        let world = try QuarkWorld()
        try world.writeCredentials()
        try world.writeRecord()
        world.set(version: "1.1.3", settingsData: Data("{\"infusePort\":\(port)}".utf8))
        let scans = Counter()
        let recorded = world.engineListener
        let outsider = QuarkFSBridge.LoopbackListener(pid: 7101, path: "/usr/local/bin/other-server")
        let scansWhileReady = redirect ? 2 : 1
        let bridge = world.makeBridge { _ in [scans.next() <= scansWhileReady ? recorded : outsider] }
        let provider = bridge.provider()
        do {
            _ = try await provider.list(provider.rootFolder)
            Issue.record("the request must verify its listener again before sending")
        } catch let error as FlayerError { #expect(error.detail == "quarkfs.portTaken") }
        #expect(scans.count == scansWhileReady + 1)
        if redirect {
            #expect(server.requests.map(\.path) == ["/"])
            #expect(server.requests.first?.header("authorization") == basic("quarkuser", world.password))
        } else {
            #expect(server.requests.isEmpty)
        }
    }

    @Test func aListenerOutsideTheBundleNeverGetsARequest() async throws {
        let server = try LoopbackHTTPServer { _ in dav(multistatus([row("/", folder: true), row("/Secret.mkv", size: 9)])) }
        let origin = try await server.start()
        defer { server.stop() }
        let port = try #require(origin.port)
        let settings = try JSONSerialization.data(withJSONObject: ["infusePort": port])

        let world = try QuarkWorld()
        let strangers: [[QuarkFSBridge.LoopbackListener]] = [
            [.init(pid: 701, path: "/usr/local/bin/other-server", loopbackOnly: true)],
            [.init(pid: 702, path: world.bundle.path + ".evil/Contents/Resources/Engine/rclone", loopbackOnly: true)],
            [.init(pid: 703, path: nil, loopbackOnly: true)],
            [.init(pid: 704, path: world.enginePath, loopbackOnly: false)],
            [.init(pid: 705, path: world.enginePath, loopbackOnly: true),
             .init(pid: 706, path: "/usr/bin/python3", loopbackOnly: true)],
        ]
        for listeners in strangers {
            world.set(installed: true, version: "1.1.2", running: true, listeners: listeners, settingsData: settings)
            let starter = QuarkFSStarter(bridge: world.bridge, launch: { world.launched() }, timeout: 0.2, interval: 0.02)
            let provider = world.bridge.provider(starter: starter)
            #expect(world.bridge.status() == .portTaken)
            #expect(provider.ownership(of: origin.appendingPathComponent("Secret.mkv")) != nil)
            #expect(provider.authorization(for: origin.appendingPathComponent("Secret.mkv")) == nil)
            do { _ = try await provider.list(provider.rootFolder); Issue.record("must refuse stranger") }
            catch let error as FlayerError { #expect(error.detail == "quarkfs.portTaken") }
            #expect(world.launches == 0)
            #expect(server.requests.isEmpty, "stranger listener must never receive a request")
        }
    }

    @Test func systemLoopbackListenersAndBundleVersionReadRealKernelAndPlist() throws {
        func openTCPListener(address: UInt32) throws -> (fd: Int32, port: Int) {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            try #require(fd >= 0)
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: address.bigEndian)
            let bindRC = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard bindRC == 0, listen(fd, 1) == 0 else { close(fd); Issue.record("bind/listen failed"); throw CancellationError() }
            var bound = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let nameRC = withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
            }
            guard nameRC == 0 else { close(fd); Issue.record("getsockname failed"); throw CancellationError() }
            return (fd, Int(UInt16(bigEndian: bound.sin_port)))
        }

        // Loopback-specific 127.0.0.1 listener: detected synchronously while open, gone synchronously after close(fd).
        let loopback = try openTCPListener(address: INADDR_LOOPBACK)
        let foundLoopback = QuarkFSBridge.systemLoopbackListeners(port: loopback.port).first { $0.pid == getpid() }
        #expect(foundLoopback != nil && foundLoopback?.loopbackOnly == true && foundLoopback?.path?.isEmpty == false)
        close(loopback.fd)
        #expect(!QuarkFSBridge.systemLoopbackListeners(port: loopback.port).contains { $0.pid == getpid() })

        // Wildcard 0.0.0.0 listener: reported with loopbackOnly == false so legacy mode never trusts wildcard binds.
        let wildcard = try openTCPListener(address: INADDR_ANY)
        let foundWildcard = QuarkFSBridge.systemLoopbackListeners(port: wildcard.port).first { $0.pid == getpid() }
        #expect(foundWildcard != nil && foundWildcard?.loopbackOnly == false)
        close(wildcard.fd)
        #expect(!QuarkFSBridge.systemLoopbackListeners(port: wildcard.port).contains { $0.pid == getpid() })

        // Read Info.plist from an isolated temporary bundle.
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bundle = dir.appendingPathComponent("FakeQuarkFS.app", isDirectory: true)
        let contents = bundle.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": "1.1.2"], format: .xml, options: 0)
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
        #expect(QuarkFSBridge.bundleShortVersion(at: bundle) == "1.1.2")
        #expect(QuarkFSBridge.bundleShortVersion(at: dir.appendingPathComponent("Missing.app")) == nil)

        for (v, modern) in [("1.0", false), ("1.1.0", false), ("1.1.2", false), ("1.1.2-beta", false),
                            ("1.1.3", true), ("1.1.10", true), ("1.2", true), ("2.0.0", true), (nil, false), ("", false), ("dev", false), ("-1.2.0", false)] {
            #expect(QuarkFSBridge.isAuthenticatedVersion(v) == modern, "\(v ?? "nil")")
        }
        for (v, limited) in [("1.1.2", true), ("1.1.9", true), ("1.2.0", false), ("1.2.1", false), ("2.0", false),
                             ("1.2.0-beta", false), (nil, true), ("", true), ("garbage", true), ("-1.2.0", true)] {
            #expect(QuarkFSBridge.hasLargeFileLimitation(v) == limited, "hasLargeFileLimitation(\(v ?? "nil"))")
        }
    }
}

extension DriveStubSerial {
@Suite("QuarkFS background start", .serialized)
struct QuarkFSStarterTests {
    private func starter(_ world: QuarkWorld, becomesReady: Bool = true, timeout: TimeInterval = 2, delay: TimeInterval = 0) -> QuarkFSStarter {
        QuarkFSStarter(bridge: world.bridge, launch: {
            world.launched()
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
            if becomesReady { try? world.writeRecord(); world.set(running: true, listeners: [world.engineListener]) }
        }, timeout: timeout, interval: 0.02)
    }

    private func stopped() throws -> QuarkWorld {
        let world = try QuarkWorld()
        try world.writeCredentials(); try world.writeRecord(); world.set(running: false)
        return world
    }

    @Test func launchesThenWaitsUntilTheEngineAnswers() async throws {
        let world = try stopped()
        let probes = Counter()
        try await starter(world).ensureReady { if probes.next() < 3 { throw FlayerError(category: .network, message: "x") } }
        #expect(world.launches == 1 && probes.count == 3 && world.bridge.isRunning)
    }

    @Test func timesOutWithTheNotRunningError() async throws {
        let world = try stopped()
        do { try await starter(world, becomesReady: false, timeout: 0.3).ensureReady { }; Issue.record("must time out") }
        catch let error as FlayerError { #expect(error.detail == "quarkfs.notRunning" && error.category == .network) }
        #expect(world.launches == 1)
        // A running engine that refuses the credentials ends with the permission error.
        let refused = try stopped()
        do { try await starter(refused, timeout: 0.3).ensureReady { throw FlayerError(category: .permissionDenied, message: "x") }; Issue.record("must fail") }
        catch let error as FlayerError { #expect(error.category == .permissionDenied) }
    }

    @Test func aRunningEnginePreservesAnUpstreamNetworkFailure() async throws {
        let world = try stopped()
        let upstream = FlayerError(category: .network, message: "Upstream unavailable", detail: "HTTP 503", recoveries: [.retry])
        do {
            try await starter(world, timeout: 0.12).ensureReady { throw upstream }
            Issue.record("expected the last upstream error")
        } catch let error as FlayerError {
            #expect(error.detail == upstream.detail && error.message == upstream.message)
        }
        #expect(world.bridge.provider().issue(for: upstream) == nil)
    }

    @Test func doesNotLaunchWhenAlreadyRunningOrNotInstalled() async throws {
        let running = try QuarkWorld()
        try running.writeCredentials(); try running.writeRecord()
        running.set(listeners: [running.engineListener])
        try await starter(running).ensureReady { Issue.record("no probe is needed") }
        #expect(running.launches == 0)
        let missing = try QuarkWorld()
        missing.set(installed: false)
        do { try await starter(missing).ensureReady { }; Issue.record("not installed") }
        catch let error as FlayerError { #expect(error.detail == "quarkfs.notInstalled") }
        #expect(missing.launches == 0)
    }

    @Test func aModernInstallWithoutCredentialsLaunchesOnceAndThenReportsNeedsSetup() async throws {
        let world = try QuarkWorld()
        world.set(version: "1.1.3", running: false)
        let once = starter(world, becomesReady: false, timeout: 0.2)
        for attempt in 1...3 {
            do { try await once.ensureReady { }; Issue.record("needs setup") }
            catch let error as FlayerError { #expect(error.detail == "quarkfs.needsSetup", "attempt \(attempt)") }
        }
        #expect(world.launches == 1)
    }

    @Test func legacyInstallLaunchesIntoUnauthenticatedModeAndNeverProbesStrangers() async throws {
        let world = try QuarkWorld()
        world.set(version: "1.1.2", running: false, listeners: [])
        let inside = world.engineListener
        let probes = Counter()
        let launchStarter = QuarkFSStarter(bridge: world.bridge, launch: {
            world.launched()
            world.set(running: true, listeners: [inside])
        }, timeout: 2, interval: 0.02)
        try await launchStarter.ensureReady { _ = probes.next() }
        #expect(world.launches == 1 && probes.count == 1 && world.bridge.status() == .availableLegacy(world.bridge.baseURL))

        // A running legacy app without a listener is polled before reporting WebDAV stopped.
        let stoppedWebDAV = try QuarkWorld()
        stoppedWebDAV.set(version: "1.1.2", running: true, listeners: [])
        let noLaunch = QuarkFSStarter(bridge: stoppedWebDAV.bridge, launch: { stoppedWebDAV.launched() }, timeout: 0.5, interval: 0.02)
        do { try await noLaunch.ensureReady { Issue.record("must not probe when WebDAV is off") }; Issue.record("expected webDAVStopped") }
        catch let error as FlayerError { #expect(error.detail == "quarkfs.webDAVStopped") }
        #expect(stoppedWebDAV.queriedListenerPorts.count > 1 && stoppedWebDAV.launches == 0)

        // Running legacy app whose port is held by a stranger fails immediately without launching or probing.
        let taken = try QuarkWorld()
        taken.set(version: "1.1.2", running: true, listeners: [.init(pid: 6002, path: "/usr/local/bin/stranger", loopbackOnly: true)])
        let takenStarter = QuarkFSStarter(bridge: taken.bridge, launch: { taken.launched() }, timeout: 0.5, interval: 0.02)
        do { try await takenStarter.ensureReady { Issue.record("must not probe a stranger") }; Issue.record("expected portTaken") }
        catch let error as FlayerError { #expect(error.detail == "quarkfs.portTaken") }
        #expect(taken.queriedListenerPorts.count == 1 && taken.launches == 0)

        // Launch succeeds for app, but WebDAV stays off until timeout -> reports webDAVStopped.
        let appOnly = try QuarkWorld()
        appOnly.set(version: "1.1.2", running: false, listeners: [])
        let appOnlyStarter = QuarkFSStarter(bridge: appOnly.bridge, launch: {
            appOnly.launched(); appOnly.set(running: true, listeners: [])
        }, timeout: 0.15, interval: 0.02)
        do { try await appOnlyStarter.ensureReady { Issue.record("must not probe") }; Issue.record("expected webDAVStopped") }
        catch let error as FlayerError { #expect(error.detail == "quarkfs.webDAVStopped") }
        #expect(appOnly.launches == 1)

        // A running 1.1.3 app without a listener is polled as well. A foreign listener is refused immediately.
        let modernOff = try QuarkWorld()
        try modernOff.writeCredentials()
        modernOff.set(version: "1.1.3", running: true, listeners: [])
        let modernOffStarter = QuarkFSStarter(bridge: modernOff.bridge, launch: { modernOff.launched() }, timeout: 0.5, interval: 0.02)
        let waitingSince = ContinuousClock.now
        do { try await modernOffStarter.ensureReady { Issue.record("must not probe") }; Issue.record("expected webDAVStopped") }
        catch let error as FlayerError { #expect(error.detail == "quarkfs.webDAVStopped") }
        #expect(waitingSince.duration(to: .now) >= .milliseconds(500))
        #expect(modernOff.queriedListenerPorts.count > 1 && modernOff.launches == 0)

        let modernTaken = try QuarkWorld()
        try modernTaken.writeCredentials()
        modernTaken.set(version: "1.1.3", running: true, listeners: [.init(pid: 6003, path: "/usr/local/bin/stranger", loopbackOnly: true)])
        let modernTakenStarter = QuarkFSStarter(bridge: modernTaken.bridge, launch: { modernTaken.launched() }, timeout: 0.5, interval: 0.02)
        do { try await modernTakenStarter.ensureReady { Issue.record("must not probe stranger") }; Issue.record("expected portTaken") }
        catch let error as FlayerError { #expect(error.detail == "quarkfs.portTaken") }
        #expect(modernTaken.queriedListenerPorts.count == 1 && modernTaken.launches == 0)
    }

    @Test func pollingAStartedAppSucceedsWhenItsWebDAVListenerAppears() async throws {
        let world = try QuarkWorld()
        try world.writeCredentials(); try world.writeRecord()
        world.set(version: "1.1.3", running: true)
        let scans = Counter(), probes = Counter()
        let listener = world.engineListener
        let bridge = world.makeBridge { _ in scans.next() > 1 ? [listener] : [] }
        let starter = QuarkFSStarter(bridge: bridge, launch: { world.launched() }, timeout: 0.5, interval: 0.02)
        try await starter.ensureReady { _ = probes.next() }
        #expect(scans.count == 2 && probes.count == 1 && world.launches == 0)
    }

    @Test func aFirstRunThatCreatesTheCredentialFileSucceeds() async throws {
        let world = try QuarkWorld()
        world.set(running: false)
        let starter = QuarkFSStarter(bridge: world.bridge, launch: {
            world.launched(); try? world.writeCredentials(); try? world.writeRecord()
            world.set(running: true, listeners: [world.engineListener])
        }, timeout: 2, interval: 0.02)
        try await starter.ensureReady { }
        #expect(world.launches == 1)
    }

    @Test func joint63HelperRestartPartitionsSamePathLengthTimeAndETag() throws {
        let world = try QuarkWorld()
        try world.writeCredentials()
        try world.writeRecord()
        world.set(version: "1.3.1", running: true, listeners: [world.engineListener])
        let provider = world.bridge.provider()
        let generation = try #require(provider.quarkFSGeneration)
        let url = provider.rootFolder.url.appendingPathComponent("test.mp4")
        var version = RemoteDriveVersion(size: 4_500_000, etag: "unchanged", modified: Date(timeIntervalSince1970: 123))
        let plain = try #require(RemoteCacheRouting.driveIdentity(driveID: provider.id, stable: url, version: version))
        let first = RemoteDriveVersion.HelperGeneration(id: try #require(generation()), current: generation)
        version.helperGeneration = first
        let identity = try #require(RemoteCacheRouting.driveIdentity(driveID: provider.id, stable: url, version: version))
        #expect(identity.key != plain.key && identity.sourceKey == plain.sourceKey)
        #expect(RemoteCacheRouting.driveIdentity(driveID: provider.id, stable: url, version: version) == identity)
        #expect(version.etag == "unchanged" && identity.validator?.isETag == true)
        // Same PID, but a different process birth timestamp, even within a single second.
        try world.writeRecord(start: (100, 201))
        #expect(generation() == nil)
        world.set(start: (100, 201))
        #expect(!first.isCurrent)
        #expect(RemoteCacheRouting.driveIdentity(driveID: provider.id, stable: url, version: version) == nil)
        version.helperGeneration = .init(id: try #require(generation()), current: generation)
        let next = try #require(RemoteCacheRouting.driveIdentity(driveID: provider.id, stable: url, version: version))
        #expect(next.sourceKey == identity.sourceKey && next.key != identity.key)
        // During an active stream only, a genuine refresh can continue with the same metadata.
        #expect(RemoteCacheRouting.driveIdentity(driveID: provider.id, stable: url, version: version,
                                                 comparingWithOpenGeneration: first) == identity)
        var changed = RemoteDriveVersion(size: version.size, etag: "changed", modified: version.modified)
        #expect(RemoteCacheRouting.driveIdentity(driveID: provider.id, stable: url, version: changed,
                                                 comparingWithOpenGeneration: first) == nil)
        changed.helperGeneration = version.helperGeneration
        #expect(RemoteCacheRouting.driveIdentity(driveID: provider.id, stable: url, version: changed,
                                                 comparingWithOpenGeneration: first) != identity)
    }

    @Test func joint63FirstRunCallersWaitForTheSameCredentialBootstrap() async throws {
        let world = try QuarkWorld()
        world.set(version: "1.3.1", running: false)
        let probes = Counter()
        let shared = QuarkFSStarter(bridge: world.bridge, launch: {
            world.launched()
            // LaunchServices can already report the app running while it is creating its local secrets.
            world.set(running: true)
            try? await Task.sleep(for: .milliseconds(120))
            try? world.writeCredentials()
            try? world.writeRecord()
            world.set(listeners: [world.engineListener])
        }, timeout: 2, interval: 0.02)
        let first = Task { try await shared.ensureReady { _ = probes.next() } }
        for _ in 0..<100 where world.launches == 0 { try await Task.sleep(for: .milliseconds(2)) }
        let successes = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    do { try await shared.ensureReady { _ = probes.next() }; return true }
                    catch { return false }
                }
            }
            var count = 0
            for await ok in group where ok { count += 1 }
            return count
        }
        try await first.value
        #expect(successes == 5)
        #expect(probes.count == 1 && world.launches == 1)
    }

    @Test func joint63PermissionFailureIsNotRetriedUntilTimeout() async throws {
        let world = try stopped()
        let probes = Counter()
        let shared = starter(world, timeout: 0.25)
        do {
            try await shared.ensureReady {
                _ = probes.next()
                throw FlayerError(category: .permissionDenied, message: "Denied", detail: "HTTP 403")
            }
            Issue.record("denial must surface")
        } catch let error as FlayerError {
            #expect(error.category == .permissionDenied && error.detail == "HTTP 403")
        }
        #expect(probes.count == 1)
    }

    @Test func joint63CancelledWaiterCannotContinueAfterSharedSuccess() async throws {
        let world = try stopped()
        let shared = starter(world, delay: 0.18)
        let first = Task { try await shared.ensureReady { } }
        for _ in 0..<100 where world.launches == 0 { try await Task.sleep(for: .milliseconds(2)) }
        let second = Task { try await shared.ensureReady { } }
        try await Task.sleep(for: .milliseconds(30))
        second.cancel()
        try await first.value
        await #expect(throws: CancellationError.self) { try await second.value }
        #expect(world.launches == 1 && world.bridge.isRunning)
    }

    @Test func concurrentRequestsShareOneLaunch() async throws {
        let world = try stopped()
        let shared = starter(world, delay: 0.15)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<5 { group.addTask { try await shared.ensureReady { } } }
            try await group.waitForAll()
        }
        #expect(world.launches == 1)
    }

    @Test func cancellingTheWaitStopsIt() async throws {
        let world = try stopped()
        let shared = starter(world, becomesReady: false, timeout: 30)
        let started = Date()
        let waiting = Task { try await shared.ensureReady { } }
        try await Task.sleep(nanoseconds: 150_000_000)
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        #expect(Date().timeIntervalSince(started) < 5)
        // The next request starts a new wait (and a new launch), since nobody was left waiting.
        let again = Task { try await shared.ensureReady { } }
        try await Task.sleep(nanoseconds: 100_000_000)
        again.cancel()
        _ = try? await again.value
        #expect(world.launches == 2)
    }

    @Test func theProviderStartsQuarkBeforeListingAndResolving() async throws {
        let world = try stopped()
        let base = world.bridge.baseURL
        DriveStubProtocol.install { request in
            guard request.value(forHTTPHeaderField: "Authorization") != nil else { return .init(status: 401) }
            return request.httpMethod == "PROPFIND" ? .init(status: 207, body: Data(multistatus([row("/", folder: true), row("/a.mkv", size: 1)]).utf8)) : .init(status: 206)
        }
        let shared = starter(world)
        let provider = WebDAVDriveProvider(
            id: "quarkfs", displayName: "Q", baseURL: { base },
            credentials: { world.bridge.credentials().map { .init(username: $0.username, password: $0.password) } },
            preparingNote: { world.bridge.isRunning ? nil : "正在启动 QuarkFS…" },
            prepare: { probe in try await shared.ensureReady(probe: probe) },
            configuration: { DriveStubProtocol.configuration })
        #expect(provider.preparingNote == "正在启动 QuarkFS…")
        let entries = try await provider.list(provider.rootFolder)
        #expect(entries.map(\.name) == ["a.mkv"] && world.launches == 1 && provider.preparingNote == nil)
        world.set(running: false)
        let resolved = try await provider.resolve(MediaSource(url: base.appendingPathComponent("a.mkv"), kind: .url))
        #expect(world.launches == 2 && resolved.headers["Authorization"] == basic("quarkuser", world.password))
    }
}
}

private final class ClockBox: @unchecked Sendable {
    private let lock = NSLock(); private var value = Date(timeIntervalSince1970: 1_000_000)
    var now: Date { lock.lock(); defer { lock.unlock() }; return value }
    func advance(_ seconds: TimeInterval) { lock.lock(); value.addTimeInterval(seconds); lock.unlock() }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock(); private var value = 0
    func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}

extension DriveStubSerial {
@Suite("WebDAV servers and the drive registry", .serialized)
struct WebDAVServerTests {
    @Test func addressValidationTable() throws {
        let good: [(String, String)] = [
            ("https://dav.example.com/dav/", "https://dav.example.com/dav"), ("https://dav.pikpak.ai/", "https://dav.pikpak.ai/"),
            ("https://dav.example.com", "https://dav.example.com/"), ("http://127.0.0.1:8686/", "http://127.0.0.1:8686/"),
            ("http://localhost:5244/dav", "http://localhost:5244/dav"), ("http://[::1]:8080/", "http://[::1]:8080/"),
            ("http://192.168.1.20:5244/dav", "http://192.168.1.20:5244/dav"), ("http://10.0.0.5/", "http://10.0.0.5/"),
            ("http://172.16.0.1/", "http://172.16.0.1/"), ("http://172.31.255.1/", "http://172.31.255.1/"),
            ("http://169.254.10.10/", "http://169.254.10.10/"), ("http://nas.local:5244/", "http://nas.local:5244/"),
            ("nas.local:5244/dav", "http://nas.local:5244/dav"), ("192.168.1.2:5244", "http://192.168.1.2:5244/"),
            ("dav.example.com/dav", "https://dav.example.com/dav"), ("https://dav.example.com/我的/", "https://dav.example.com/%E6%88%91%E7%9A%84"),
            ("https://010.1.1.1/", "https://010.1.1.1/"),
        ]
        for (input, expected) in good { #expect(try FlayerWebDAVServer.validatedBaseURL(input).absoluteString == expected, "\(input)") }
        let bad = ["http://dav.example.com/", "http://8.8.8.8/", "http://172.32.0.1/", "http://172.15.0.1/", "http://192.169.0.1/",
                   "http://11.0.0.1/", "http://169.253.0.1/", "http://example.local.evil.com/", "https://user:pw@dav.example.com/",
                   "https://user@dav.example.com/", "https://dav.example.com/?a=1", "https://dav.example.com/#x", "ftp://dav.example.com/",
                   "", "https://", "https://dav.example.com:99999/",
                   // Numeric forms other than canonical dotted-quad never get the http exception.
                   "http://010.1.1.1/", "http://0172.16.0.1/", "http://172.016.0.1/", "http://0x7f.0.0.1/", "http://0x0a.1.1.1/", "http://127.1/",
                   "http://2130706433/", "http://192.168.1/", "http://192.168.001.1/", "http://10.0.0.256/", "http://1.2.3.4.5/", "http://127.0.0.1.evil.com/"]
        for input in bad { #expect(throws: FlayerError.self, "\(input)") { _ = try FlayerWebDAVServer.validatedBaseURL(input) } }
    }

    @Test func pikPakPresetIsHttpsAndEditable() throws {
        let draft = NASBrowserState.pikPakDraft
        #expect(draft.name == "PikPak" && draft.address == "https://dav.pikpak.ai/" && draft.isPikPak)
        let url = try FlayerWebDAVServer.validatedBaseURL(draft.address)
        #expect(url.scheme == "https" && url.host == "dav.pikpak.ai")
        #expect(FlayerWebDAVServer(name: "PikPak", baseURL: url, userName: "u").isPikPak)
        #expect(FlayerWebDAVServer(name: "PikPak", baseURL: URL(string: "https://dav.mypikpak.com/")!, userName: "u").isPikPak)
        #expect(!FlayerWebDAVServer(name: "x", baseURL: URL(string: "https://dav.example.com/")!, userName: "u").isPikPak)
        #expect(throws: FlayerError.self) { _ = try FlayerWebDAVServer.validatedBaseURL("http://dav.pikpak.ai/") }
    }

    private struct World {
        let registry: RemoteDriveRegistry
        let store: MemoryMediaServerTokenStore
        let servers: [FlayerWebDAVServer]
        let quark: QuarkWorld
    }

    private func world() throws -> World {
        let quark = try QuarkWorld()
        try quark.writeCredentials(); try quark.writeRecord()
        quark.set(listeners: [quark.engineListener])
        let pikPak = FlayerWebDAVServer(name: "PikPak", baseURL: URL(string: "https://dav.pikpak.ai/")!, userName: "pikuser")
        let alist = FlayerWebDAVServer(name: "AList", baseURL: URL(string: "https://alist.example.com:5244/dav")!, userName: "alice")
        let nested = FlayerWebDAVServer(name: "Nested", baseURL: URL(string: "https://alist.example.com:5244/dav/team")!, userName: "bob")
        let open = FlayerWebDAVServer(name: "Open", baseURL: URL(string: "http://192.168.1.9:5244/")!, userName: "")
        let store = MemoryMediaServerTokenStore([pikPak.keychainAccount: "pik-secret", alist.keychainAccount: fakePassword, nested.keychainAccount: "bob-secret"])
        let servers = [pikPak, alist, nested, open]
        let registry = RemoteDriveRegistry()
        registry.setProviders([quark.bridge.provider()], for: .quarkFS)
        registry.setProviders(WebDAVDriveProvider.providers(servers: servers, passwords: store), for: .webDAV)
        return World(registry: registry, store: store, servers: servers, quark: quark)
    }

    @Test func eachProviderOwnsAndAuthorizesOnlyItsOwnOriginAndBasePath() throws {
        let w = try world()
        let drives = w.registry.providers.compactMap { $0 as? WebDAVDriveProvider }
        #expect(drives.count == 5)
        func header(_ text: String) -> [String?] {
            let url = URL(string: text)!
            return drives.filter { $0.owns(url) }.map { $0.authorization(for: url) }
        }
        let quarkHeader = basic("quarkuser", w.quark.password)
        #expect(header("http://127.0.0.1:8686/a/b.mkv") == [quarkHeader])
        #expect(header("https://dav.pikpak.ai/My%20Pack/a.mkv") == [basic("pikuser", "pik-secret")])
        #expect(header("https://alist.example.com:5244/dav/Movies/a.mkv") == [basic("alice", fakePassword)])
        #expect(header("http://192.168.1.9:5244/a.mkv") == [nil])
        let none = [
            "http://127.0.0.1:8687/a.mkv", "https://127.0.0.1:8686/a.mkv", "http://localhost:8686/a.mkv", "http://127.0.0.2:8686/a.mkv",
            "http://dav.pikpak.ai/a.mkv", "https://dav.pikpak.ai:8443/a.mkv", "https://dav.pikpak.ai.evil.com/a.mkv", "https://pikpak.ai/a.mkv",
            "https://alist.example.com:5244/other/a.mkv", "https://alist.example.com:5244/davx/a.mkv", "https://alist.example.com/dav/a.mkv",
            "https://alist.example.com:5244/dav/../secret/a.mkv", "https://alist.example.com:5244/dav/a%2Fb.mkv", "http://192.168.1.9:5245/a.mkv",
            "https://example.org/a.mkv", "https://dl-1.mypikpak.net/a.mkv?sign=x",
        ]
        for text in none { #expect(header(text).isEmpty, "\(text)"); #expect(!w.registry.owns(URL(string: text)!), "\(text)") }
        #expect(!w.registry.owns(URL(fileURLWithPath: "/tmp/a.mkv")))
    }

    @Test func theMostSpecificOwnerWinsAndGroupsAreReplacedIndependently() async throws {
        let w = try world()
        let team = URL(string: "https://alist.example.com:5244/dav/team/x.mkv")!
        let outer = URL(string: "https://alist.example.com:5244/dav/other/x.mkv")!
        #expect(w.registry.owner(of: team)?.displayName == "Nested" && w.registry.owner(of: outer)?.displayName == "AList")
        // The header of the deepest server is the one a resolve produces, whatever the order of registration.
        DriveStubProtocol.install { _ in .init(status: 206) }
        let stubbed = RemoteDriveRegistry()
        let inner = FlayerWebDAVServer(name: "Inner", baseURL: URL(string: "https://dav.example.com/a/b")!, userName: "inner")
        let outerServer = FlayerWebDAVServer(name: "Outer", baseURL: URL(string: "https://dav.example.com/a")!, userName: "outer")
        let passwords = MemoryMediaServerTokenStore([inner.keychainAccount: "i", outerServer.keychainAccount: "o"])
        for order in [[inner, outerServer], [outerServer, inner]] {
            stubbed.setProviders(WebDAVDriveProvider.providers(servers: order, passwords: passwords, configuration: { DriveStubProtocol.configuration }), for: .webDAV)
            let resolved = try await stubbed.resolve(MediaSource(url: URL(string: "https://dav.example.com/a/b/f.mkv")!, kind: .url))
            #expect(resolved.headers["Authorization"] == basic("inner", "i"))
        }
        // Replacing one group never drops another module's providers.
        let before = w.registry.providers.count
        w.registry.setProviders([], for: .webDAV)
        #expect(w.registry.provider(id: "quarkfs") != nil && w.registry.providers.count == before - 4)
        let other = RemoteDriveGroup("tests.other")
        w.registry.setProviders(WebDAVDriveProvider.providers(servers: [inner], passwords: passwords), for: other)
        w.registry.setProviders(WebDAVDriveProvider.providers(servers: [outerServer], passwords: passwords), for: .webDAV)
        #expect(w.registry.providers.count == 3 && w.registry.owns(URL(string: "https://dav.example.com/a/b/f.mkv")!))
        w.registry.removeProviders(for: other)
        #expect(w.registry.providers.count == 2 && w.registry.provider(id: "quarkfs") != nil)
    }

    @Test func anAnonymousServerAndAMissingPasswordGetNoHeader() throws {
        let w = try world()
        let drives = w.registry.providers.compactMap { $0 as? WebDAVDriveProvider }
        #expect(drives[4].authorization(for: URL(string: "http://192.168.1.9:5244/a.mkv")!) == nil)
        let alist = URL(string: "https://alist.example.com:5244/dav/a.mkv")!
        #expect(drives[2].authorization(for: alist) != nil)
        try w.store.setToken(nil, for: w.servers[1].keychainAccount)
        #expect(drives[2].authorization(for: alist) == nil)
    }

    @Test func serversStayOutOfPreferencesWithoutTheirPasswords() throws {
        let w = try world()
        var prefs = FlayerPreferences()
        #expect(prefs.webDAVServers.isEmpty)
        prefs.webDAVServers = w.servers
        let data = try JSONEncoder().encode(prefs)
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains(fakePassword) && !text.contains("pik-secret") && !text.lowercased().contains("password"))
        #expect(try JSONDecoder().decode(FlayerPreferences.self, from: data) == prefs)
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "webDAVServers")
        #expect(try JSONDecoder().decode(FlayerPreferences.self, from: JSONSerialization.data(withJSONObject: object)).webDAVServers.isEmpty)
        object["webDAVServers"] = "damaged"
        #expect(try JSONDecoder().decode(FlayerPreferences.self, from: JSONSerialization.data(withJSONObject: object)).webDAVServers.isEmpty)
    }

    @Test func oneBadEntryNeverEmptiesTheListAndInvalidOnesAreDropped() throws {
        let valid = FlayerWebDAVServer(name: "A", baseURL: URL(string: "https://dav.example.com/dav")!, userName: "u")
        let encoded = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(valid)) as? [String: Any])
        func entry(_ change: (inout [String: Any]) -> Void) -> [String: Any] { var copy = encoded; change(&copy); return copy }
        let entries: [Any] = [
            encoded,
            entry { $0["id"] = UUID().uuidString; $0["baseURL"] = "http://dav.example.com/" },        // plain http on the internet
            entry { $0["id"] = UUID().uuidString; $0["baseURL"] = "https://u:p@dav.example.com/x" },  // user info
            entry { $0["id"] = UUID().uuidString; $0["baseURL"] = "https://DAV.example.com/dav/" },   // duplicate address
            entry { $0["id"] = valid.id.uuidString; $0["baseURL"] = "https://other.example.com/" },   // duplicate id
            entry { $0["id"] = UUID().uuidString; $0.removeValue(forKey: "baseURL") },                // damaged
            entry { $0["id"] = UUID().uuidString; $0["userName"] = "a:b"; $0["baseURL"] = "https://x.example.com/" },
            "garbage", 5,
            entry { $0["id"] = UUID().uuidString; $0["name"] = "B"; $0["baseURL"] = "http://192.168.1.5:5244" },
        ]
        let data = try JSONSerialization.data(withJSONObject: ["webDAVServers": entries])
        let decoded = try JSONDecoder().decode(FlayerPreferences.self, from: data)
        #expect(decoded.webDAVServers.map(\.name) == ["A", "B"])
        #expect(decoded.webDAVServers[1].baseURL.absoluteString == "http://192.168.1.5:5244/")
    }

    @Test func removalDeletesThePasswordFirstAndKeepsTheServerWhenThatFails() throws {
        let w = try world()
        var servers = w.servers
        try FlayerWebDAVServer.remove(w.servers[1], from: &servers, passwords: w.store)
        #expect(!servers.contains { $0.id == w.servers[1].id } && w.store.all[w.servers[1].keychainAccount] == nil)
        // A Keychain that refuses to delete: the server stays and the error comes out.
        var kept = w.servers
        #expect(throws: (any Error).self) { try FlayerWebDAVServer.remove(w.servers[0], from: &kept, passwords: UndeletableMediaServerTokenStore("pik-secret")) }
        #expect(kept == w.servers)
    }

    @Test func importAndResetGoThroughTheSameRemoval() throws {
        let w = try world()
        let old = w.servers
        var moved = w.servers[1]
        moved.baseURL = URL(string: "https://evil.example.com/dav")!
        // Dropped ids and entries whose address changed lose their password; unchanged ones keep it.
        var result = FlayerWebDAVServer.reconcile(old: old, new: [moved, w.servers[2]], passwords: w.store)
        #expect(result.failures == 0 && result.servers == [moved, w.servers[2]])
        #expect(w.store.all[w.servers[1].keychainAccount] == nil, "a changed origin must not inherit the password")
        #expect(w.store.all[w.servers[0].keychainAccount] == nil && w.store.all[w.servers[2].keychainAccount] == "bob-secret")
        // Reset: everything goes.
        result = FlayerWebDAVServer.reconcile(old: [w.servers[2]], new: [], passwords: w.store)
        #expect(result.servers.isEmpty && w.store.all[w.servers[2].keychainAccount] == nil)
        // A password that cannot be deleted keeps the old entry instead of orphaning the item.
        let stuck = FlayerWebDAVServer.reconcile(old: [w.servers[0]], new: [], passwords: UndeletableMediaServerTokenStore("x"))
        #expect(stuck.failures == 1 && stuck.servers == [w.servers[0]])
        let stuckChange = FlayerWebDAVServer.reconcile(old: [w.servers[1]], new: [moved], passwords: UndeletableMediaServerTokenStore("x"))
        #expect(stuckChange.servers == [w.servers[1]])
    }

    @Test func aPlaybackSourceNeverCarriesTheAuthorization() async throws {
        let secret = "SECRET-PASSWORD-0123456789"
        let provider = WebDAVDriveProvider(id: "t", displayName: "T", baseURL: URL(string: "https://dav.example.com/dav")!,
                                           credentials: { .init(username: "user01", password: secret) })
        let entry = NetworkShareEntry(url: URL(string: "https://dav.example.com/dav/Movies/Ep%201.mkv")!, name: "Ep 1.mkv", kind: .media, size: 1, modified: nil)
        // The provider could authorize this URL, but the source it hands out has no header at all.
        #expect(provider.authorization(for: entry.url) == basic("user01", secret))
        let source = try await provider.playbackSource(for: entry)
        #expect(source.kind == .url && source.headers.isEmpty && source.url == entry.url && source.title == "Ep 1")
        let json = String(decoding: try JSONEncoder().encode(source), as: UTF8.self)
        #expect(!json.lowercased().contains("authorization") && !json.contains(secret) && !json.contains(basic("user01", secret)))
    }

    @Test func driveFilesPersistByTheirDriveIDWithoutAskingTheRegistry() throws {
        var source = MediaSource(url: URL(string: "http://127.0.0.1:8686/Movies/Ep%201.mkv")!, kind: .url, title: "Ep 1")
        source.driveID = "quarkfs"
        source.headers = ["Authorization": "Basic x"]; source.userAgent = "UA"; source.referer = "r"
        let saved = try #require(MediaPersistence.source(source))
        #expect(saved.url == source.url && saved.driveID == "quarkfs" && saved.headers.isEmpty && saved.userAgent == nil && saved.referer == nil && saved.title == "Ep 1")
        for text in ["http://127.0.0.1:8686/Movies/a.mkv?sign=SECRET", "http://127.0.0.1:8686/a.mkv#frag", "https://u:p@dav.pikpak.ai/a.mkv"] {
            var signed = MediaSource(url: URL(string: text)!, kind: .url); signed.driveID = "quarkfs"
            #expect(MediaPersistence.source(signed) == nil, "\(text)")
        }
        var virtual = source; virtual.kind = .virtual
        #expect(MediaPersistence.source(virtual) == nil)
        // A network URL without a driveID is filtered exactly as before: a plain local stream is never persisted.
        source.driveID = nil
        #expect(MediaPersistence.source(source) == nil)
        #expect(MediaPersistence.source(MediaSource(url: URL(string: "https://example.org/a.mp4")!, kind: .url)) == nil)
    }

    @Test func aBareUrlGetsItsDriveIDFromTheRegistryAtThatMoment() throws {
        let w = try world()
        let stable = URL(string: "http://127.0.0.1:8686/Movies/a.mkv")!
        #expect(MediaPersistence.source(forURL: stable, drives: w.registry)?.driveID == "quarkfs")
        #expect(MediaPersistence.source(forURL: stable, drives: RemoteDriveRegistry()) == nil)
        #expect(MediaPersistence.source(forURL: URL(string: "http://127.0.0.1:8686/a.mkv?sign=x")!, drives: w.registry) == nil)
    }

    @Test func olderPlaylistJSONWithoutTheFieldStillDecodes() throws {
        var source = MediaSource(url: URL(string: "https://dav.pikpak.ai/a.mkv")!, kind: .url)
        source.driveID = "webdav:1"
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(source)) as? [String: Any])
        #expect(object["driveID"] as? String == "webdav:1")
        object.removeValue(forKey: "driveID")
        let old = try JSONDecoder().decode(MediaSource.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old.driveID == nil && old.url == source.url)
        #expect(try JSONDecoder().decode(MediaSource.self, from: JSONEncoder().encode(source)).driveID == "webdav:1")
    }

    @Test func theQuarkProviderClaimsItsPortOnlyWhenInstalledAndSetUp() throws {
        let world = try QuarkWorld()
        let url = URL(string: "http://127.0.0.1:8686/stream.mkv")!
        world.set(installed: false)
        #expect(world.bridge.provider().ownership(of: url) == nil, "not installed: an unrelated local stream is none of its business")
        world.set(installed: true, version: "1.1.3")
        #expect(world.bridge.provider().ownership(of: url) == nil, "1.1.3 installed but never set up")
        try world.writeCredentials()
        #expect(world.bridge.provider().ownership(of: url) != nil)
        // Not claimed means not authorized and not resolved either.
        world.set(installed: false)
        let registry = RemoteDriveRegistry()
        registry.setProviders([world.bridge.provider()], for: .quarkFS)
        #expect(!registry.owns(url) && registry.driveID(of: url) == nil)
        #expect(world.bridge.provider().authorization(for: url) == nil)
    }

    @Test func agyLookupDoesNotFreezeOnBackwardClock() {
        let clock = ClockBox(), reads = Counter()
        let cache = QuarkFSBridge.LookupCache(now: { clock.now })
        #expect(cache.port { reads.next() } == 1)
        clock.advance(-3600)
        #expect(cache.port { reads.next() } == 2)
        #expect(cache.port { reads.next() } == 2)
    }

    @Test func agyShortReadsAreCompleteOrRefused() {
        var calls = 0
        let result = QuarkFSBridge.readExactly(7) { slice in
            calls += 1
            if calls == 1 { errno = EINTR; return -1 }
            let n = min(2, slice.count)
            for i in 0..<n { slice[i] = 7 }
            return n
        }
        #expect(result == Data(repeating: 7, count: 7) && calls == 5)
        #expect(QuarkFSBridge.readExactly(7) { _ in 0 } == nil)
        #expect(QuarkFSBridge.readExactly(7) { _ in errno = EPERM; return -1 } == nil)
    }

    @Test func theQuarkLookupsAreCachedBrieflyAndRefreshedOnDemand() throws {
        let world = try QuarkWorld()
        try world.writeCredentials()
        let reads = Counter(), installs = Counter(), clock = ClockBox()
        let bridge = QuarkFSBridge(credentialsURL: world.credentialsURL, settingsDomain: "flayer.tests.quarkfs.unused",
                                   installedApplication: { _ = installs.next(); return world.bundle },
                                   installedVersion: { nil }, loopbackListeners: { _ in [] },
                                   readSettings: { _ = reads.next(); return Data(#"{"infusePort": 9001}"#.utf8) }, now: { clock.now })
        let provider = bridge.provider()
        let url = URL(string: "http://127.0.0.1:9001/a.mkv")!
        for _ in 0..<50 { #expect(provider.ownership(of: url) != nil) }
        #expect(reads.count == 1 && installs.count == 1, "50 ownership checks cost one preferences read and one install check")
        clock.advance(1.5)
        _ = provider.ownership(of: url)
        #expect(reads.count == 1)
        clock.advance(1)
        _ = provider.ownership(of: url)
        #expect(reads.count == 2 && installs.count == 2, "expired after the lifetime")
        bridge.refresh()
        _ = provider.ownership(of: url)
        #expect(reads.count == 3, "refresh forgets the cache")
    }

    @Test(.timeLimit(.minutes(1)))
    func legacyOwnershipCheckComputesPortOutsideCacheLockWithoutDeadlocking() throws {
        let world = try QuarkWorld()
        let reads = Counter(), listenerCalls = Counter(), installs = Counter(), clock = ClockBox()
        let bridge = QuarkFSBridge(
            credentialsURL: world.credentialsURL,
            settingsDomain: "flayer.tests.quarkfs.unused",
            installedApplication: { _ = installs.next(); return world.bundle },
            installedVersion: { "1.1.2" },
            applicationRunning: { false },
            loopbackListeners: { _ in _ = listenerCalls.next(); return [] },
            readSettings: { _ = reads.next(); return Data(#"{"infusePort": 9001}"#.utf8) },
            now: { clock.now }
        )
        let provider = bridge.provider()
        let url = URL(string: "http://127.0.0.1:9001/Movies/a.mkv")!
        let done = DispatchSemaphore(value: 0)
        let failures = OSAllocatedUnfairLock(initialState: [String]())
        Thread.detachNewThread {
            defer { done.signal() }
            // Legacy ownership no longer nests lookups. Nest them explicitly to reproduce either lock regression.
            let cache = QuarkFSBridge.LookupCache(now: { clock.now })
            let configuredOutsideLock = cache.configured { cache.port { 9001 } == 9001 }
            cache.reset()
            let portOutsideLock = cache.port { cache.configured { true } ? 9001 : 0 } == 9001
            let ownsWhileQuit = (0..<20).allSatisfy { _ in provider.ownership(of: url) != nil }
            let cachedBoth = reads.count == 1 && installs.count == 1
            clock.advance(2.5)
            let ownsAfterExpiry = provider.ownership(of: url) != nil
            let expiredBoth = reads.count == 2 && installs.count == 2
            bridge.refresh()
            let defaultPortUnclaimed = provider.ownership(of: URL(string: "http://127.0.0.1:8686/a.mkv")!) == nil
            let checks = [(configuredOutsideLock, "configured computes outside the lock"),
                          (portOutsideLock, "port computes outside the lock"),
                          (ownsWhileQuit, "legacy ownership survives quitting"),
                          (cachedBoth, "ownership caches configuration and port"),
                          (ownsAfterExpiry && expiredBoth, "ownership recomputes both entries after expiry"),
                          (defaultPortUnclaimed && reads.count == 3, "refresh forgets both entries")]
            failures.withLock { $0 = checks.filter { !$0.0 }.map { $0.1 } }
        }
        // A real deadline is the point of this test: cancelling a test task cannot interrupt a mutex deadlock.
        try #require(done.wait(timeout: .now() + .seconds(3)) == .success, "cached getters deadlocked")
        #expect(failures.withLock { $0 }.isEmpty)
        #expect(listenerCalls.count == 0, "ownership and cache refresh do not inspect listeners")
    }
}
}

extension DriveStubSerial {
@Suite("Drive open-time resolution", .serialized)
struct DriveResolveTests {
    private func provider(_ base: String, user: String = "pikuser", password: String = "pik-secret") -> WebDAVDriveProvider {
        WebDAVDriveProvider(id: "t", displayName: "T", baseURL: URL(string: base)!,
                            credentials: { user.isEmpty ? nil : .init(username: user, password: password) },
                            configuration: { DriveStubProtocol.configuration })
    }

    private func source(_ text: String) -> MediaSource { MediaSource(url: URL(string: text)!, kind: .url, title: "a") }

    @Test func aDirectAnswerKeepsTheStableUrlAndAddsTheHeader() async throws {
        DriveStubProtocol.install { _ in .init(status: 206) }
        let drive = provider("http://127.0.0.1:8686/", user: "quarkuser", password: "q")
        let resolved = try await drive.resolve(source("http://127.0.0.1:8686/Movies/a.mkv"))
        #expect(resolved.url.absoluteString == "http://127.0.0.1:8686/Movies/a.mkv")
        #expect(resolved.headers == ["Authorization": basic("quarkuser", "q")])
        let request = try #require(DriveStubProtocol.requests.first)
        #expect(DriveStubProtocol.requests.count == 1 && request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Range") == "bytes=0-3" && request.value(forHTTPHeaderField: "Authorization") == basic("quarkuser", "q"))
        for status in [200, 416] {
            DriveStubProtocol.install { _ in .init(status: status) }
            #expect(try await drive.resolve(source("http://127.0.0.1:8686/Movies/a.mkv")).headers["Authorization"] != nil, "\(status)")
        }
        #expect(DriveStubProtocol.allMethods.contains("GET") && !DriveStubProtocol.allMethods.contains("HEAD"))
    }

    @Test func theProbeStopsAtTheHeadersAndNeverReadsTheBody() async throws {
        DriveStubProtocol.install { _ in .init(status: 200, holdBody: true) }
        let before = DriveStubProtocol.stoppedCount
        let resolved = try await provider("https://dav.example.com/").resolve(source("https://dav.example.com/big.mkv"))
        #expect(resolved.headers["Authorization"] != nil)
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(DriveStubProtocol.stoppedCount > before, "the transfer was cancelled once the headers were in")
    }

    @Test func aSameOriginRedirectIsFollowedWithTheHeader() async throws {
        DriveStubProtocol.install { request in
            request.url?.path == "/Movies/a.mkv" ? .init(status: 302, location: "/real/a.mkv") : .init(status: 206)
        }
        let drive = provider("https://dav.example.com/")
        let resolved = try await drive.resolve(source("https://dav.example.com/Movies/a.mkv"))
        #expect(resolved.url.absoluteString == "https://dav.example.com/real/a.mkv")
        #expect(resolved.headers["Authorization"] == basic("pikuser", "pik-secret"))
        #expect(DriveStubProtocol.requests.map { $0.url?.path } == ["/Movies/a.mkv", "/real/a.mkv"])
        #expect(DriveStubProtocol.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") != nil })
        DriveStubProtocol.install { _ in .init(status: 302, location: "/loop") }
        await #expect(throws: FlayerError.self) { _ = try await drive.resolve(source("https://dav.example.com/Movies/a.mkv")) }
        #expect(DriveStubProtocol.requests.count == 4)
    }

    @Test func aSameOriginRedirectOutsideTheBasePathIsAnError() async throws {
        let scoped = provider("https://dav.example.com/dav")
        DriveStubProtocol.install { request in request.url?.path == "/dav/a.mkv" ? .init(status: 302, location: "/other/a.mkv") : .init(status: 206) }
        do { _ = try await scoped.resolve(source("https://dav.example.com/dav/a.mkv")); Issue.record("must be refused") }
        catch let error as FlayerError { #expect(error.category == .network) }
        #expect(DriveStubProtocol.requests.count == 1, "the outside target is never requested")
    }

    @Test func aCrossOriginRedirectUsesTheNewUrlWithoutTheHeader() async throws {
        let signed = "https://dl-1.example.net/f/a.mkv?expire=1&sign=SECRETSIGN"
        DriveStubProtocol.install { request in request.url?.host == "dav.example.com" ? .init(status: 302, location: signed) : .init(status: 500) }
        let drive = provider("https://dav.example.com/")
        let stable = source("https://dav.example.com/Movies/a.mkv")
        let resolved = try await drive.resolve(stable)
        #expect(resolved.url.absoluteString == signed && resolved.headers.isEmpty && resolved.title == "a")
        #expect(stable.url.absoluteString == "https://dav.example.com/Movies/a.mkv")
        #expect(DriveStubProtocol.requests.count == 1 && DriveStubProtocol.requests[0].url?.host == "dav.example.com")
        let json = String(decoding: try JSONEncoder().encode(stable), as: UTF8.self)
        #expect(!json.contains("SECRETSIGN") && !json.lowercased().contains("authorization"))
    }

    @Test func plainHttpAcrossOriginsIsRejectedUnlessTheProviderIsOnLoopback() async throws {
        let target = "http://cdn.example.net/a.mkv?sign=SECRETSIGN"
        DriveStubProtocol.install { _ in .init(status: 302, location: target) }
        for base in ["https://dav.example.com/", "http://192.168.1.9:5244/"] {
            do { _ = try await provider(base).resolve(source(base + "a.mkv")); Issue.record("must be rejected: \(base)") }
            catch let error as FlayerError {
                #expect(error.category == .network)
                #expect(!(error.message + (error.detail ?? "")).contains("SECRETSIGN"))
            }
        }
        let local = try await provider("http://127.0.0.1:8686/").resolve(source("http://127.0.0.1:8686/a.mkv"))
        #expect(local.url.absoluteString == target && local.headers.isEmpty)
        DriveStubProtocol.install { _ in .init(status: 302, location: "ftp://cdn.example.net/a.mkv?sign=SECRETSIGN") }
        await #expect(throws: FlayerError.self) { _ = try await provider("http://127.0.0.1:8686/").resolve(source("http://127.0.0.1:8686/a.mkv")) }
    }

    @Test func statusErrorsAreMappedWithoutCredentials() async throws {
        let drive = provider("https://dav.example.com/")
        let table: [(Int, FlayerError.Category)] = [(401, .permissionDenied), (403, .permissionDenied), (404, .fileNotFound), (500, .network), (502, .network)]
        for (status, category) in table {
            DriveStubProtocol.install { _ in .init(status: status) }
            do { _ = try await drive.resolve(source("https://dav.example.com/a.mkv")); Issue.record("\(status)") }
            catch let error as FlayerError {
                #expect(error.category == category, "\(status)")
                #expect(!(error.message + (error.detail ?? "")).contains("pik-secret"))
            }
        }
        DriveStubProtocol.install { _ in .init(status: 500) }
        let other = source("https://other.example.org/a.mkv")
        #expect(try await drive.resolve(other) == other && DriveStubProtocol.requests.isEmpty)
        #expect(!DriveStubProtocol.allMethods.contains("HEAD"))
    }

    @Test func anAnonymousServerGetsNoHeader() async throws {
        DriveStubProtocol.install { _ in .init(status: 200) }
        let resolved = try await provider("http://192.168.1.9:5244/", user: "").resolve(source("http://192.168.1.9:5244/a.mkv"))
        #expect(resolved.headers.isEmpty && DriveStubProtocol.requests.first?.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func aRealServerRedirectIsDeliveredNotFollowed() async throws {
        let cdn = try LoopbackHTTPServer { _ in .init(status: 200, body: Data("cdn".utf8)) }
        let cdnOrigin = try await cdn.start()
        let drive = try LoopbackHTTPServer { _ in .notFound }
        let origin = try await drive.start()
        let directory = try tempDirectory()
        defer { cdn.stop(); drive.stop(); try? FileManager.default.removeItem(at: directory) }
        drive.setRoute { request in
            request.path == "/a.mkv" ? .redirect(cdnOrigin.appendingPathComponent("f/a.mkv").absoluteString, status: 302)
                : request.path == "/direct.mkv" ? .init(status: 200, body: Data("x".utf8)) : .notFound
        }
        let provider = WebDAVDriveProvider(id: "t", displayName: "T", baseURL: origin, credentials: { .init(username: "u", password: fakePassword) },
                                           downloadDirectory: { directory })
        let moved = try await provider.resolve(MediaSource(url: origin.appendingPathComponent("a.mkv"), kind: .url))
        #expect(moved.url == cdnOrigin.appendingPathComponent("f/a.mkv") && moved.headers.isEmpty)
        #expect(cdn.requests.isEmpty)
        let direct = try await provider.resolve(MediaSource(url: origin.appendingPathComponent("direct.mkv"), kind: .url))
        #expect(direct.headers["Authorization"] == basic("u", fakePassword))
        #expect(drive.requests.allSatisfy { $0.method == "GET" && $0.header("range") == "bytes=0-3" })
        // A subtitle download follows the redirect to the CDN and leaves the header at home.
        let saved = try await provider.downloadSubtitle(NetworkShareEntry(url: origin.appendingPathComponent("a.mkv"), name: "a.srt", kind: .subtitle, size: nil, modified: nil))
        let savedBytes = try Data(contentsOf: saved)
        #expect(saved.path.hasPrefix(directory.path) && savedBytes == Data("cdn".utf8))
        #expect(cdn.requests.count == 1 && cdn.requests[0].header("authorization") == nil)
    }
}
}

extension DriveStubSerial {
@Suite("Interactive WebDAV retry", .serialized)
struct WebDAVRetryTests {
    private let folder = URL(string: "https://dav.example.com/dav/")!
    private var file: URL { folder.appendingPathComponent("film.mkv") }

    private final class RetryClock: Sendable {
        private let start = ContinuousClock().now
        private let date = Date(timeIntervalSince1970: 1_735_689_600)
        private let recorded = OSAllocatedUnfairLock(initialState: [Duration]())
        var sleeps: [Duration] { recorded.withLock { $0 } }
        var policy: WebDAVRetryPolicy {
            .init(now: { self.start + self.sleeps.reduce(.zero, +) },
                  wallDate: { self.date },
                  sleep: { delay in self.recorded.withLock { $0.append(delay) } })
        }
    }

    private func client(_ policy: WebDAVRetryPolicy) -> WebDAVClient {
        WebDAVClient(baseURL: folder, authorization: { _ in basic("test", fakePassword) },
                     configuration: { DriveStubProtocol.configuration }, retryPolicy: policy)
    }

    @Test func resolveRetriesTransientStatus() async throws {
        let clock = RetryClock()
        DriveStubProtocol.install(answers: [.init(status: 503), .init(status: 503), .init(status: 206)])
        let result = try await client(clock.policy).resolveForOpen(file, knownFile: false)
        #expect(result.url == file)
        #expect(clock.sleeps == [.milliseconds(300), .milliseconds(900)])
        let requests = DriveStubProtocol.requests
        #expect(requests.count == 3)
        #expect(requests.allSatisfy {
            $0.url == file && $0.httpMethod == "GET" && $0.value(forHTTPHeaderField: "Range") == "bytes=0-3"
                && $0.value(forHTTPHeaderField: "Authorization") != nil
        })
    }

    @Test func resolveStopsAfterBudget() async throws {
        let clock = RetryClock()
        DriveStubProtocol.install(answers: [.init(status: 502), .init(status: 502), .init(status: 502), .init(status: 206)])
        do {
            _ = try await client(clock.policy).resolveForOpen(file, knownFile: true)
            Issue.record("expected the final HTTP 502")
        } catch let error as FlayerError {
            #expect(error.category == .network)
            #expect(error.detail == "HTTP 502")
            #expect(error.recoveries == [.retry])
        }
        #expect(DriveStubProtocol.requests.count == 3)
        #expect(clock.sleeps == [.milliseconds(300), .milliseconds(900)])
    }

    @Test func passiveQuarkListingRecordsVersionsWithoutPreparingAndRetriesOnlyOnce() async throws {
        let clock = RetryClock()
        let launches = Counter()
        let root = folder
        let drive = WebDAVDriveProvider(id: "fixture", displayName: "Fixture", baseURL: { root },
                                        prepare: { _ in _ = launches.next() },
                                        configuration: { DriveStubProtocol.configuration }, retryPolicy: clock.policy,
                                        isQuarkFS: true, firstByteTimeout: 1)
        let xml = Data(multistatus([row("/dav/film.mkv", size: 5, modified: "Wed, 21 Oct 2015 07:28:00 GMT")]).utf8)
        DriveStubProtocol.install(answers: [.init(status: 503), .init(status: 207, body: xml)])
        let files = await drive.listIfReady(drive.rootFolder)
        #expect(files?.map(\.url) == [file])
        #expect(drive.cachedVersion(of: MediaSource(url: file))?.size == 5)
        #expect(DriveStubProtocol.requests.count == 2 && clock.sleeps == [.milliseconds(300)])
        DriveStubProtocol.install(answers: [.init(status: 429, headers: ["Retry-After": "60"]), .init(status: 207, body: xml)])
        #expect(await drive.listIfReady(drive.rootFolder) == nil)
        #expect(DriveStubProtocol.requests.count == 1)
        DriveStubProtocol.install(answers: [.init(status: 503), .init(status: 503), .init(status: 207, body: xml)])
        #expect(await drive.listIfReady(drive.rootFolder) == nil)
        #expect(DriveStubProtocol.requests.count == 2)
        // Explicitly missing validators invalidate the prior version without a depth-zero request.
        DriveStubProtocol.install(answers: [.init(status: 207, body: Data(multistatus([row("/dav/film.mkv", size: 5)]).utf8))])
        #expect(await drive.listIfReady(drive.rootFolder)?.count == 1)
        #expect(drive.cachedVersion(of: MediaSource(url: file)) == nil)
        #expect(launches.count == 0)
    }

    @Test func aListedFileGetsOne404RetryAfterInteractiveListingRecovers() async throws {
        let clock = RetryClock()
        let drive = WebDAVDriveProvider(id: "test", displayName: "Test", baseURL: folder, credentials: { nil },
                                        configuration: { DriveStubProtocol.configuration }, retryPolicy: clock.policy)
        let registry = RemoteDriveRegistry()
        registry.setProviders([drive], for: .webDAV)
        let listing = Data(multistatus([row("/dav/film.mkv", size: 5)]).utf8)
        DriveStubProtocol.install(answers: [.init(status: 503), .init(status: 207, body: listing),
                                             .init(status: 404), .init(status: 206)])
        let listed = try await drive.list(drive.rootFolder)
        #expect(listed.map(\.url) == [file])
        let opened = try await registry.resolveForOpen(MediaSource(url: file), knownFile: false)
        #expect(opened.url == file)
        #expect(DriveStubProtocol.requests.map(\.httpMethod) == ["PROPFIND", "PROPFIND", "GET", "GET"])
        #expect(clock.sleeps == [.milliseconds(300), .milliseconds(400)])
    }

    @Test(arguments: [true, false]) func missingFileRetriesOnlyWhenKnown(_ knownFile: Bool) async throws {
        let clock = RetryClock()
        DriveStubProtocol.install(answers: [.init(status: 404), .init(status: 404), .init(status: 206)])
        do {
            _ = try await client(clock.policy).resolveForOpen(file, knownFile: knownFile)
            Issue.record("expected the final HTTP 404")
        } catch let error as FlayerError {
            #expect(error.category == .fileNotFound)
            #expect(error.message == FL("服务器暂时找不到这个文件"))
            #expect(error.detail == "HTTP 404")
            #expect(error.recoveries == [.retry])
        }
        #expect(DriveStubProtocol.requests.count == (knownFile ? 2 : 1))
        #expect(clock.sleeps == (knownFile ? [.milliseconds(400)] : []))
    }

    @Test func missingFolderIsNotRetried() async throws {
        let clock = RetryClock()
        DriveStubProtocol.install(answers: [.init(status: 404)])
        do {
            _ = try await client(clock.policy).list(folder, browsing: true)
            Issue.record("expected HTTP 404")
        } catch let error as FlayerError {
            #expect(error.category == .fileNotFound)
            #expect(error.message == FL("服务器上找不到这个文件夹"))
            #expect(error.detail == "HTTP 404")
            #expect(error.recoveries.isEmpty)
        }
        #expect(DriveStubProtocol.requests.count == 1)
        #expect(clock.sleeps.isEmpty)
    }

    @Test(arguments: [401, 403]) func authorizationFailuresAreNotRetried(_ status: Int) async throws {
        let clock = RetryClock()
        DriveStubProtocol.install(answers: [.init(status: status), .init(status: 206)])
        do {
            _ = try await client(clock.policy).resolveForOpen(file, knownFile: true)
            Issue.record("expected an authorization failure")
        } catch let error as FlayerError {
            #expect(error.category == .permissionDenied)
            #expect(error.recoveries.isEmpty)
        }
        #expect(DriveStubProtocol.requests.count == 1)
        #expect(clock.sleeps.isEmpty)
    }

    @Test(arguments: ["120", "Wed, 01 Jan 2025 00:02:00 GMT"])
    func retryAfterIsHonouredAndCapped(_ header: String) async throws {
        let clock = RetryClock()
        DriveStubProtocol.install(answers: [.init(status: 429, headers: ["Retry-After": header]), .init(status: 206)])
        _ = try await client(clock.policy).resolveForOpen(file, knownFile: true)
        #expect(DriveStubProtocol.requests.count == 2)
        #expect(clock.sleeps == [.seconds(3)])
    }

    @Test func retryAfterCannotExceedTheOverallBudget() async throws {
        let clock = RetryClock()
        let response = DriveStubProtocol.Answer(status: 503, headers: ["Retry-After": "3"])
        DriveStubProtocol.install(answers: [response, response, .init(status: 206)])
        await #expect(throws: FlayerError.self) {
            _ = try await client(clock.policy).resolveForOpen(file, knownFile: true)
        }
        #expect(DriveStubProtocol.requests.count == 2)
        #expect(clock.sleeps == [.seconds(3)])
    }

    @Test func cancellationDuringBackoffStopsBeforeTheNextRequest() async {
        let pause = AsyncStream<Duration>.makeStream()
        let gate = AsyncStream<Void>.makeStream()
        defer { pause.continuation.finish(); gate.continuation.finish() }
        let start = ContinuousClock().now
        let policy = WebDAVRetryPolicy(now: { start }, sleep: { delay in
            pause.continuation.yield(delay)
            var waiter = gate.stream.makeAsyncIterator()
            _ = await waiter.next()
            try Task.checkCancellation()
        })
        DriveStubProtocol.install(answers: [.init(status: 503), .init(status: 206)])
        let dav = client(policy)
        let file = self.file
        let task = Task {
            defer { pause.continuation.finish() }
            return try await dav.resolveForOpen(file, knownFile: false)
        }
        var events = pause.stream.makeAsyncIterator()
        let delayed = await events.next()
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(delayed == .milliseconds(300))
        #expect(DriveStubProtocol.requests.count == 1)
    }

    @Test func everyAttemptKeepsTheClientTimeoutAndTheRetryWindowOpensAtTheFirstFailure() {
        let elapsed = OSAllocatedUnfairLock(initialState: Duration.zero)
        let start = ContinuousClock().now
        let policy = WebDAVRetryPolicy(now: { start + elapsed.withLock { $0 } }, sleep: { _ in })
        var budget = WebDAVRetryPolicy.Budget(policy: policy, knownFile: false)

        // A slow first attempt must neither shorten its own timeout nor use up the retry window.
        elapsed.withLock { $0 = .seconds(10) }
        #expect(budget.attemptTimeout(maximum: 20) == 20)
        #expect(budget.delay(forStatus: 503, retryAfter: nil) == .milliseconds(300))
        elapsed.withLock { $0 = .seconds(10) + .milliseconds(300) }
        #expect(budget.attemptTimeout(maximum: 20) == 20)
        #expect(budget.delay(forStatus: 503, retryAfter: nil) == .milliseconds(900))

        // The window still bounds how long retrying goes on once failures have started.
        var late = WebDAVRetryPolicy.Budget(policy: policy, knownFile: false)
        elapsed.withLock { $0 = .seconds(20) }
        #expect(late.delay(forStatus: 503, retryAfter: nil) == .milliseconds(300))
        elapsed.withLock { $0 = .seconds(24) + .milliseconds(500) }
        #expect(late.delay(forStatus: 503, retryAfter: nil) == nil)
    }

    @Test func statusMapperUsesRequestContext() {
        let folder = WebDAVClient.error(forStatus: 404, context: .folder)
        let file = WebDAVClient.error(forStatus: 404, context: .file)
        #expect(folder.category == .fileNotFound && file.category == .fileNotFound)
        #expect(folder.message == FL("服务器上找不到这个文件夹") && folder.recoveries.isEmpty)
        #expect(file.message == FL("服务器暂时找不到这个文件") && file.recoveries == [.retry])
        #expect(folder.detail == "HTTP 404" && file.detail == "HTTP 404")
    }

    @Test func transportRetriesConnectionLossButNotCertificateErrors() async throws {
        let clock = RetryClock()
        DriveStubProtocol.install(answers: [.init(failure: .networkConnectionLost), .init(status: 206)])
        _ = try await client(clock.policy).resolveForOpen(file, knownFile: false)
        #expect(DriveStubProtocol.requests.count == 2)
        #expect(clock.sleeps == [.milliseconds(300)])

        DriveStubProtocol.install(answers: [.init(failure: .serverCertificateUntrusted), .init(status: 206)])
        await #expect(throws: FlayerError.self) {
            _ = try await client(clock.policy).resolveForOpen(file, knownFile: false)
        }
        #expect(DriveStubProtocol.requests.count == 1)
        #expect(clock.sleeps == [.milliseconds(300)])
    }

    @Test func retriesShareOneBudgetAcrossRedirectHops() async throws {
        let clock = RetryClock()
        DriveStubProtocol.install(answers: [
            .init(status: 503), .init(status: 302, location: "/dav/moved.mkv"),
            .init(status: 503), .init(status: 503), .init(status: 206),
        ])
        await #expect(throws: FlayerError.self) {
            _ = try await client(clock.policy).resolveForOpen(file, knownFile: true)
        }
        #expect(DriveStubProtocol.requests.map { $0.url?.lastPathComponent } == ["film.mkv", "film.mkv", "moved.mkv", "moved.mkv"])
        #expect(clock.sleeps == [.milliseconds(300), .milliseconds(900)])
    }

    @Test func aMissingFileGetsOne404RetryAcrossRedirectHops() async throws {
        let clock = RetryClock()
        DriveStubProtocol.install(answers: [
            .init(status: 404), .init(status: 302, location: "/dav/moved.mkv"),
            .init(status: 404), .init(status: 206),
        ])
        do {
            _ = try await client(clock.policy).resolveForOpen(file, knownFile: true)
            Issue.record("expected the final HTTP 404")
        } catch let error as FlayerError {
            #expect(error.category == .fileNotFound)
            #expect(error.recoveries == [.retry])
        }
        #expect(DriveStubProtocol.requests.map { $0.url?.lastPathComponent } == ["film.mkv", "film.mkv", "moved.mkv"])
        #expect(clock.sleeps == [.milliseconds(400)])
    }

    @Test func refusedRedirectIsNotRetried() async throws {
        let clock = RetryClock()
        DriveStubProtocol.install(answers: [.init(status: 302, location: "/outside/moved.mkv"), .init(status: 206)])
        await #expect(throws: FlayerError.self) {
            _ = try await client(clock.policy).resolveForOpen(file, knownFile: true)
        }
        #expect(DriveStubProtocol.requests.count == 1)
        #expect(clock.sleeps.isEmpty)
    }

    @Test func backgroundProbeListingVersionAndPingDoNotRetry() async throws {
        let clock = RetryClock()
        let dav = client(clock.policy)
        DriveStubProtocol.install { _ in .init(status: 503) }
        await #expect(throws: FlayerError.self) { _ = try await dav.resolve(file) }
        await #expect(throws: FlayerError.self) { _ = try await dav.list(folder) }
        await #expect(throws: FlayerError.self) { _ = try await dav.version(of: file) }
        await #expect(throws: FlayerError.self) { try await dav.ping() }
        #expect(DriveStubProtocol.requests.map(\.httpMethod) == ["GET", "PROPFIND", "PROPFIND", "PROPFIND"])
        #expect(clock.sleeps.isEmpty)
    }
}
}

/// What a fake drive was asked to do.
private final class DriveCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var _folders: [RemoteDriveFolder] = [], _actions: [String] = []
    var folders: [RemoteDriveFolder] { lock.lock(); defer { lock.unlock() }; return _folders }
    var actions: [String] { lock.lock(); defer { lock.unlock() }; return _actions }
    func listed(_ folder: RemoteDriveFolder) { lock.lock(); _folders.append(folder); lock.unlock() }
    func performed(_ id: String) { lock.lock(); _actions.append(id); lock.unlock() }
}

/// A scripted drive for the browser state.
private struct FakeDrive: RemoteDriveProvider {
    var calls = DriveCalls()
    var id = "fake"
    var displayName = "Fake Drive"
    var availability: RemoteDriveAvailability = .ready
    var footnote: String? = "note"
    var preparingNote: String?
    var tree: [URL: [NetworkShareEntry]] = [:]
    var failure: FlayerError?
    var mapped: RemoteDriveIssue?
    var subtitleDirectory: URL = FileManager.default.temporaryDirectory
    var delay: TimeInterval = 0

    var rootOverride: URL?
    var rootFolder: RemoteDriveFolder { RemoteDriveFolder(url: rootOverride ?? Self.root) }
    static let root = URL(string: "http://127.0.0.1:8686/")!

    func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] {
        calls.listed(folder)
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
        if let failure { throw failure }
        return tree[folder.url] ?? []
    }
    func performIssueAction(_ id: String) async throws { calls.performed(id) }
    func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource {
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
        return MediaSource(url: entry.url, kind: .url, title: entry.name)
    }
    func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL {
        let file = subtitleDirectory.appendingPathComponent(UUID().uuidString + "-" + entry.name)
        try Data("1\n00:00:00,000 --> 00:00:01,000\nhi\n".utf8).write(to: file)
        return file
    }
    func ownership(of url: URL) -> Int? { url.host == "127.0.0.1" ? 0 : nil }
    func issue(for error: FlayerError) -> RemoteDriveIssue? { mapped }
}

@MainActor private final class Recorder {
    var opened: [FlayerOpenRequest] = [], subtitles: [URL] = [], dismissed = 0, apps: [String] = []
    var verified: [(URL, String, String)] = [], stored: [(FlayerWebDAVServer, String)] = [], saved: [FlayerWebDAVServer] = []
    var verifyError: Error?
    var existing: [FlayerWebDAVServer] = []
    var drives: [FakeDrive] = []
}

@Suite("NAS browser remote drives", .serialized)
@MainActor struct NASRemoteDriveTests {
    @Test func agyQuarkRetryRelistsOnlyTheNewLocalRootAfterPortChange() async throws {
        let log = DriveCalls(), recorder = Recorder(), old = FakeDrive.root
        let fresh = try #require(URL(string: "http://127.0.0.1:18974/"))
        let item = NetworkShareEntry(url: fresh.appendingPathComponent("new.mkv"), name: "new.mkv", kind: .media, size: 3, modified: nil)
        var provider = FakeDrive(calls: log, id: "quarkfs", tree: [old:[], fresh:[item]])
        let state = try make([provider], recorder)
        state.selectDrive("quarkfs")
        try await wait { !state.loading }
        #expect(log.folders.map(\.url) == [old])
        provider.rootOverride = fresh
        recorder.drives = [provider]; state.retry()
        try await wait { !state.loading }
        #expect(log.folders.map(\.url) == [old, fresh])
        #expect(state.files.map(\.name) == ["new.mkv"])
        // An untrusted non-loopback root cannot cause a relist on retry.
        provider.rootOverride = URL(string: "https://other.invalid/")
        recorder.drives = [provider]; state.retry()
        #expect(state.error != nil && log.folders.map(\.url) == [old, fresh])
        state.retry()
        #expect(state.error != nil && log.folders.map(\.url) == [old, fresh])
    }

    private func entry(_ path: String, _ kind: NetworkShareEntry.Kind) -> NetworkShareEntry {
        let url = URL(string: "http://127.0.0.1:8686" + path)!
        return NetworkShareEntry(url: url, name: url.lastPathComponent, kind: kind, size: 1, modified: nil)
    }

    private func make(_ drives: [FakeDrive], _ recorder: Recorder, playlist: PlaylistStore? = nil,
                      verify: (@MainActor (URL, String, String) async throws -> Void)? = nil) throws -> NASBrowserState {
        let dir = try tempDirectory()
        recorder.drives = drives
        let environment = NASBrowserEnvironment(
            mounter: FakeShareMounter(mountPoint: dir), playlist: playlist ?? PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")),
            open: { recorder.opened.append($0) }, openItem: { _, _ in },
            loadSubtitle: { recorder.subtitles.append($0) },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: MockMediaServer.deviceID) },
            probe: { _ in throw CancellationError() }, dismiss: { recorder.dismissed += 1 },
            drives: { recorder.drives }, openApplication: { recorder.apps.append($0) },
            verifyWebDAV: { url, user, password in
                recorder.verified.append((url, user, password))
                if let verify { try await verify(url, user, password) }
                if let error = recorder.verifyError { throw error }
            },
            storeWebDAVPassword: { server, password in recorder.stored.append((server, password)) },
            savedWebDAVServers: { recorder.existing })
        return NASBrowserState(environment: environment)
    }

    private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<250 { if predicate() { return }; try await Task.sleep(nanoseconds: 20_000_000) }
        throw MPVBackendError.timedOut
    }

    private func tree() -> [URL: [NetworkShareEntry]] {
        [FakeDrive.root: [entry("/Season%201/", .folder), entry("/Ep%202.mkv", .media), entry("/Ep%2010.mkv", .media), entry("/Ep%202.srt", .subtitle), entry("/list.m3u", .media)],
         URL(string: "http://127.0.0.1:8686/Season%201/")!: [entry("/Season%201/Inner.mp4", .media)]]
    }

    @Test func browsingNavigatingAndPlayingTheQueue() async throws {
        let recorder = Recorder()
        let dir = try tempDirectory()
        let playlist = PlaylistStore(fileURL: dir.appendingPathComponent("queue.json"))
        let state = try make([FakeDrive(tree: tree(), subtitleDirectory: dir)], recorder, playlist: playlist)
        state.refreshDrives()
        #expect(state.driveRows.map(\.title) == ["Fake Drive"])
        state.selectDrive("fake")
        #expect(state.selection == .drive("fake") && state.footnote == "note")
        try await wait { !state.loading && state.files.count == 5 }
        #expect(state.path.map(\.title) == ["Fake Drive"])
        state.activate(try #require(state.files.first { $0.kind == .folder }))
        try await wait { !state.loading && state.files.map(\.name) == ["Inner.mp4"] }
        #expect(state.path.count == 2)
        state.navigate(to: 0)
        try await wait { !state.loading && state.files.count == 5 }
        state.reload()
        try await wait { !state.loading && state.files.count == 5 }

        state.activate(try #require(state.files.first { $0.kind == .subtitle }))
        try await wait { !recorder.subtitles.isEmpty }
        #expect(recorder.subtitles.first?.lastPathComponent.hasSuffix("Ep 2.srt") == true && recorder.opened.isEmpty)
        #expect(FileManager.default.fileExists(atPath: try #require(recorder.subtitles.first).path))

        let chosen = try #require(state.files.first { $0.name == "Ep 10.mkv" })
        state.activate(chosen)
        try await wait { recorder.dismissed == 1 }
        guard case .url(let url)? = recorder.opened.first?.source else { Issue.record("opens as a .url"); return }
        #expect(url == chosen.url && recorder.opened.count == 1)
        // The queue holds the media siblings (no playlist file), without headers, with the chosen file current.
        #expect(playlist.items.map(\.url.lastPathComponent) == ["Ep 2.mkv", "Ep 10.mkv"] || playlist.items.map(\.url.lastPathComponent) == ["Ep 10.mkv", "Ep 2.mkv"])
        #expect(playlist.items.allSatisfy { $0.headers.isEmpty })
        #expect(playlist.currentItem?.url == chosen.url)
    }

    @Test func anIdAddressedFolderKeepsItsItemID() async throws {
        let recorder = Recorder()
        var folder = entry("/Season%201/", .folder)
        folder.itemID = "folder-77"
        let child = URL(string: "http://127.0.0.1:8686/Season%201/")!
        let drive = FakeDrive(tree: [FakeDrive.root: [folder], child: [entry("/Season%201/Inner.mp4", .media)]])
        let state = try make([drive], recorder)
        state.selectDrive("fake")
        try await wait { !state.loading && state.files.count == 1 }
        #expect(drive.calls.folders.last?.itemID == nil)
        state.activate(try #require(state.files.first))
        try await wait { !state.loading && state.files.map(\.name) == ["Inner.mp4"] }
        #expect(drive.calls.folders.last == RemoteDriveFolder(url: child, itemID: "folder-77"))
        #expect(state.path.last?.target == .remote(RemoteDriveFolder(url: child, itemID: "folder-77")))
        state.reload()
        try await wait { !state.loading && drive.calls.folders.count == 3 }
        #expect(drive.calls.folders.last?.itemID == "folder-77")
        // Existing initialisers keep working: no itemID by default.
        #expect(entry("/a.mkv", .media).itemID == nil)
    }

    @Test func aProviderHandledIssueActionRunsAndThenReloads() async throws {
        let recorder = Recorder()
        let action = RemoteDriveIssue.Action(id: "relogin", title: "重新登录")
        let issue = RemoteDriveIssue(message: "登录已失效", action: action)
        var drive = FakeDrive(failure: FlayerError(category: .permissionDenied, message: "x"), mapped: issue)
        drive.tree = tree()
        let state = try make([drive], recorder)
        state.selectDrive("fake")
        try await wait { !state.loading && state.driveIssue != nil }
        #expect(state.driveIssue == issue && drive.calls.folders.count == 1)
        state.runDriveIssueAction()
        try await wait { drive.calls.actions == ["relogin"] && drive.calls.folders.count == 2 && !state.loading }
        #expect(state.selection == .drive("fake"))
        // A drive without an action has nothing to run.
        let plain = FakeDrive(failure: FlayerError(category: .network, message: "x"), mapped: RemoteDriveIssue(message: "m"))
        let other = try make([plain], recorder)
        other.selectDrive("fake")
        try await wait { !other.loading && other.driveIssue != nil }
        other.runDriveIssueAction()
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(plain.calls.actions.isEmpty && plain.calls.folders.count == 1)
    }

    @Test func aPlaylistFileIsNeverOpenedOrQueued() async throws {
        let recorder = Recorder()
        let state = try make([FakeDrive(tree: tree())], recorder)
        state.selectDrive("fake")
        try await wait { !state.loading && state.files.count == 5 }
        state.activate(try #require(state.files.first { $0.name == "list.m3u" }))
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(recorder.opened.isEmpty && recorder.dismissed == 0)
    }

    @Test func aSecondClickWhileOneIsRunningOpensOnlyOnce() async throws {
        let recorder = Recorder()
        let state = try make([FakeDrive(tree: tree(), delay: 0.15)], recorder)
        state.selectDrive("fake")
        try await wait { !state.loading && state.files.count == 5 }
        let chosen = try #require(state.files.first { $0.name == "Ep 10.mkv" })
        state.activate(chosen); state.activate(chosen)
        try await wait { recorder.dismissed >= 1 }
        try await Task.sleep(nanoseconds: 700_000_000)
        #expect(recorder.opened.count == 1 && recorder.dismissed == 1)
        // The same holds for subtitles.
        let subtitle = try #require(state.files.first { $0.kind == .subtitle })
        state.activate(subtitle); state.activate(subtitle)
        try await Task.sleep(nanoseconds: 700_000_000)
        #expect(recorder.subtitles.count == 1)
    }

    @Test func driveIssuesOfferTheirButtons() async throws {
        let recorder = Recorder()
        let down = RemoteDriveIssue(message: "QuarkFS 没有运行", openApplicationBundleID: "com.holmes.QuarkFS")
        let state = try make([FakeDrive(failure: FlayerError(category: .network, message: "x", recoveries: [.retry]), mapped: down)], recorder)
        state.selectDrive("fake")
        try await wait { !state.loading && state.error != nil }
        #expect(state.driveIssue == down && state.error == "QuarkFS 没有运行")
        state.openDriveApplication()
        #expect(recorder.apps == ["com.holmes.QuarkFS"])
        state.retry()
        try await wait { !state.loading && state.error != nil }
        #expect(state.driveIssue == down)
        let plain = try make([FakeDrive(failure: FlayerError(category: .network, message: "x"))], recorder)
        plain.selectDrive("fake")
        try await wait { !plain.loading && plain.error != nil }
        #expect(plain.driveIssue == nil && plain.error == "x")
        let denied = try make([FakeDrive(failure: FlayerError(category: .permissionDenied, message: "没有权限"))], recorder)
        denied.selectDrive("fake")
        try await wait { !denied.loading && denied.error != nil }
        #expect(denied.error == "没有权限")
    }

    @Test func theStartingNoteShowsWhileTheDriveStartsAndClearsAfterwards() async throws {
        let recorder = Recorder()
        let state = try make([FakeDrive(preparingNote: "正在启动 QuarkFS…", tree: tree(), delay: 0.15)], recorder)
        state.selectDrive("fake")
        #expect(state.driveNote == "正在启动 QuarkFS…" && state.loading)
        try await wait { !state.loading && state.files.count == 5 }
        #expect(state.driveNote == nil)
        // Picking another place cancels the wait.
        state.reload(); #expect(state.driveNote == "正在启动 QuarkFS…")
        state.selectVolume(FileManager.default.temporaryDirectory)
        #expect(state.driveNote == nil)
    }

    @Test func aDriveThatNeedsAttentionIsNotListedAndHiddenOnesAreNotShown() async throws {
        let recorder = Recorder()
        let upgrade = RemoteDriveIssue(message: "QuarkFS 1.1.3 尚未初始化本机 WebDAV 连接，请先打开 QuarkFS 并登录夸克账号后重试。")
        let state = try make([FakeDrive(availability: .needsAttention(upgrade)), FakeDrive(id: "gone", displayName: "Gone", availability: .hidden)], recorder)
        state.refreshDrives()
        #expect(state.driveRows.map(\.id) == ["fake"])
        state.selectDrive("fake")
        #expect(state.driveIssue == upgrade && state.path.isEmpty && !state.loading && state.files.isEmpty)
        #expect(state.footnote == nil && state.visibleFootnote == nil)
        state.retry()
        #expect(state.driveIssue == upgrade && state.visibleFootnote == nil)
    }

    @Test func footnoteIsAbsentWhileLoadingOrUnderAnyErrorAndVisibleOnlyWithAListing() async throws {
        let recorder = Recorder()
        // Loading and success: hidden while loading, shown once the listing arrives.
        let slow = FakeDrive(footnote: QuarkFSBridge.limitationFootnote, tree: tree(), delay: 0.12)
        let state = try make([slow], recorder)
        state.selectDrive("fake")
        #expect(state.loading && state.visibleFootnote == nil)
        try await wait { !state.loading && state.files.count == 5 }
        #expect(state.visibleFootnote == QuarkFSBridge.limitationFootnote)

        // Failure clears footnote and keeps visibleFootnote nil.
        let failing = FakeDrive(footnote: QuarkFSBridge.limitationFootnote,
                                failure: FlayerError(category: .network, message: "x", detail: "quarkfs.portTaken"),
                                mapped: RemoteDriveIssue(message: "本机端口 8686 已被其他程序占用", openApplicationBundleID: QuarkFSBridge.bundleID))
        let errState = try make([failing], recorder)
        errState.selectDrive("fake")
        try await wait { !errState.loading && errState.driveIssue != nil }
        #expect(errState.footnote == nil && errState.visibleFootnote == nil)

        // Even if seeded with both footnote and driveIssue/error, visibleFootnote stays nil.
        errState.seedForSnapshot(selection: .drive("fake"), path: [.init(title: "Q", target: .remote(RemoteDriveFolder(url: FakeDrive.root)))],
                                 footnote: QuarkFSBridge.limitationFootnote,
                                 driveIssue: RemoteDriveIssue(message: "QuarkFS 没有运行，请打开 QuarkFS 后重试。"))
        #expect(errState.visibleFootnote == nil)
    }

    @Test func sidebarWidthFitsQuarkFSRowWithoutTruncationInEveryLanguage() {
        for language in FlayerL10n.Language.allCases {
            FlayerL10n.$override.withValue(language) {
                let quark = FL("夸克网盘（QuarkFS）")
                let titles = [FL("添加共享…"), FL("添加 WebDAV…"), FL("添加服务器…"), quark]
                let width = NASBrowserView.sidebarWidth(titles: titles, note: FL("没有已挂载的网络卷"), textScale: 1)
                let needed = FlayerFit.textWidth(quark, font: FlayerFit.nsFont(.rowLabel, emphasized: true))
                #expect(width >= FlayerMetrics.driveSidebarWidth && width <= FlayerFit.SidebarMaximum.drives, "\(language.rawValue): \(width)")
                #expect(width - NASBrowserView.sidebarRowChrome >= needed, "\(language.rawValue): QuarkFS row truncated")
                if language == .zhHans { #expect(width == FlayerMetrics.driveSidebarWidth, "zh-Hans stays 220") }
            }
        }
    }

    @Test func whenTheOpenDriveDisappearsTheSelectionAndListAreCleared() async throws {
        let recorder = Recorder()
        let state = try make([FakeDrive(tree: tree())], recorder)
        state.refreshDrives(); state.selectDrive("fake")
        try await wait { !state.loading && state.files.count == 5 }
        let stale = try #require(state.files.first { $0.kind == .folder })
        recorder.drives = []
        state.refreshDrives()
        #expect(state.selection == nil && state.path.isEmpty && state.files.isEmpty && state.driveRows.isEmpty)
        // A late click on a row of the removed drive does nothing (and never reaches the SMB branch).
        state.activate(stale)
        #expect(state.selection == nil && state.path.isEmpty && !state.loading && recorder.opened.isEmpty)
        // Removed between the click and the action.
        recorder.drives = [FakeDrive(tree: tree())]
        state.refreshDrives(); state.selectDrive("fake")
        try await wait { !state.loading && state.files.count == 5 }
        recorder.drives = []
        state.activate(try #require(state.files.first { $0.kind == .media }))
        #expect(state.selection == nil && state.files.isEmpty && recorder.opened.isEmpty)
    }

    @Test func addingAServerVerifiesBeforeAnythingIsSaved() async throws {
        let recorder = Recorder()
        let state = try make([], recorder)
        state.openWebDAVForm(pikPak: true)
        #expect(state.form == .webdav && state.webDAVDraft == NASBrowserState.pikPakDraft)

        recorder.verifyError = FlayerError(category: .permissionDenied, message: "用户名或密码不正确")
        state.submitWebDAV(name: "PikPak", address: "https://dav.pikpak.ai/", userName: "pikuser", password: "pik-secret") { recorder.saved.append($0) }
        try await wait { !state.loading && state.error != nil }
        #expect(state.error == "用户名或密码不正确" && recorder.stored.isEmpty && recorder.saved.isEmpty)
        #expect(recorder.verified.count == 1 && recorder.verified[0].0.absoluteString == "https://dav.pikpak.ai/")

        for (address, user, password) in [("http://dav.example.com/", "u", "p"), ("https://user:pw@dav.example.com/", "u", "p"),
                                          ("https://dav.example.com/", "u", ""), ("https://dav.example.com/", "", "p")] {
            state.submitWebDAV(name: "", address: address, userName: user, password: password) { recorder.saved.append($0) }
            #expect(state.error != nil, "\(address)")
        }
        #expect(recorder.verified.count == 1 && recorder.saved.isEmpty)

        recorder.verifyError = nil
        state.submitWebDAV(name: "PikPak", address: "https://dav.pikpak.ai/", userName: "pikuser", password: "pik-secret") { recorder.saved.append($0) }
        try await wait { !recorder.saved.isEmpty }
        let server = try #require(recorder.saved.first)
        #expect(server.name == "PikPak" && server.userName == "pikuser" && server.baseURL.absoluteString == "https://dav.pikpak.ai/")
        #expect(recorder.stored.count == 1 && recorder.stored[0].0.id == server.id && recorder.stored[0].1 == "pik-secret")
        #expect(!String(decoding: try JSONEncoder().encode(server), as: UTF8.self).contains("pik-secret"))
    }

    @Test func aDuplicateAddressIsRefusedBeforeTheNetworkIsTouched() async throws {
        let recorder = Recorder()
        recorder.existing = [FlayerWebDAVServer(name: "AList", baseURL: URL(string: "https://alist.example.com:5244/dav")!, userName: "a")]
        let state = try make([], recorder)
        state.openWebDAVForm()
        for address in ["https://alist.example.com:5244/dav", "https://ALIST.example.com:5244/dav/", "alist.example.com:5244/dav"] {
            state.submitWebDAV(name: "x", address: address, userName: "u", password: "p") { recorder.saved.append($0) }
            #expect(state.error == "已经添加过这个服务器", "\(address)")
        }
        #expect(recorder.verified.isEmpty && recorder.saved.isEmpty)
        state.submitWebDAV(name: "x", address: "https://alist.example.com:5244/other", userName: "u", password: "p") { recorder.saved.append($0) }
        try await wait { !recorder.saved.isEmpty }
    }

    @Test func anAnonymousServerStoresNoPassword() async throws {
        let recorder = Recorder()
        let state = try make([], recorder)
        state.openWebDAVForm()
        #expect(state.webDAVDraft == .init(name: "", address: "", isPikPak: false))
        state.submitWebDAV(name: "", address: "192.168.1.9:5244", userName: "", password: "") { recorder.saved.append($0) }
        try await wait { !recorder.saved.isEmpty }
        #expect(recorder.saved[0].userName.isEmpty && recorder.saved[0].baseURL.absoluteString == "http://192.168.1.9:5244/")
        #expect(recorder.saved[0].name == "192.168.1.9" && recorder.stored.isEmpty && recorder.verified[0].1.isEmpty)
    }

    @Test func leavingTheFormAbandonsAVerificationInFlight() async throws {
        let recorder = Recorder()
        let gate = NASTestGate()
        let state = try make([], recorder, verify: { _, _, _ in await gate.wait() })
        state.openWebDAVForm()
        state.submitWebDAV(name: "", address: "https://dav.example.com/", userName: "u", password: "p") { recorder.saved.append($0) }
        #expect(state.loading)
        state.form = nil
        gate.open()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(recorder.stored.isEmpty && recorder.saved.isEmpty && !state.loading)
    }
}

/// Opens the file of a real (loopback) server and answers `resolve` with a different, signed address.
private final class OwnerProvider: RemoteDriveProvider, @unchecked Sendable {
    let id = "tests.owner"
    let displayName = "Owner"
    let origin: URL
    let signed: URL
    let counter = Counter()
    let ownershipChecks = Counter()
    var rootFolder: RemoteDriveFolder { RemoteDriveFolder(url: origin) }
    init(origin: URL, signed: URL) { self.origin = origin; self.signed = signed }
    func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] { [] }
    func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource {
        var source = MediaSource(url: entry.url, kind: .url); source.driveID = id; return source
    }
    func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL { throw CancellationError() }
    func ownership(of url: URL) -> Int? { _ = ownershipChecks.next(); return url.host == origin.host && url.port == origin.port ? 0 : nil }
    func resolve(_ source: MediaSource) async throws -> MediaSource {
        _ = counter.next()
        var resolved = source
        resolved.url = signed
        resolved.headers["Authorization"] = "Basic fake-resolved"
        return resolved
    }
}

/// 0.5 s of silence as a WAV file.
private let silentWAV: Data = {
    var data = Data()
    func put<T: FixedWidthInteger>(_ value: T) { var v = value.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
    let samples = 4000
    data.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + samples * 2)); data.append(contentsOf: Array("WAVEfmt ".utf8))
    put(UInt32(16)); put(UInt16(1)); put(UInt16(1)); put(UInt32(8000)); put(UInt32(16000)); put(UInt16(2)); put(UInt16(16))
    data.append(contentsOf: Array("data".utf8)); put(UInt32(samples * 2)); data.append(Data(count: samples * 2))
    return data
}()

@Suite("Coordinator and drive resolution", .serialized)
@MainActor struct CoordinatorDriveTests {
    private func coordinator(_ dir: URL) -> PlaybackCoordinator {
        PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: true),
                            playlist: PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json")),
                            library: MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite")))
    }

    private func wavServer() async throws -> (LoopbackHTTPServer, URL) {
        let server = try LoopbackHTTPServer { request in
            request.path == "/resolved/a.wav" && request.header("authorization") == "Basic fake-resolved" ? .init(status: 200, headers: ["Content-Type": "audio/wav"], body: silentWAV) : .notFound
        }
        return (server, try await server.start())
    }

    @Test func onlyOwnedNetworkSourcesAreResolvedAndTheStableSourceIsKept() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = coordinator(dir)
        defer { c.library.close() }
        let origin = URL(string: "http://127.0.0.1:8686")!
        let owner = OwnerProvider(origin: origin, signed: URL(string: "https://cdn.example.net/a.mkv?sign=SECRETSIGN")!)
        let registry = RemoteDriveRegistry()
        registry.setProviders([owner], for: RemoteDriveGroup("tests.owner"))
        c.drives = registry
        let stable = origin.appendingPathComponent("Movies/Ep 1.mkv")
        let source = MediaSource(url: stable, kind: .url)
        let engine = try await c.engineSource(for: source, token: 0)
        #expect(engine.url == owner.signed && engine.headers["Authorization"] == "Basic fake-resolved")
        #expect(engine.title == "Ep 1.mkv", "the stable file name, not the CDN's")
        #expect(source.url == stable && source.headers.isEmpty)
        #expect(try await c.engineSource(for: source, token: 0).url == owner.signed && owner.counter.count == 2)
        let local = MediaSource(url: URL(fileURLWithPath: "/tmp/a.mkv"))
        #expect(try await c.engineSource(for: local, token: 0) == local)
        let other = MediaSource(url: URL(string: "https://example.org/a.mkv")!, kind: .url)
        #expect(try await c.engineSource(for: other, token: 0) == other)
        var virtual = source; virtual.kind = .virtual
        #expect(try await c.engineSource(for: virtual, token: 0) == virtual && owner.counter.count == 2)
    }

    @Test func airPlayKnowsADriveFileNeedsMoreThanItsUrl() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = coordinator(dir)
        defer { c.library.close() }
        let origin = URL(string: "http://127.0.0.1:8686")!
        let registry = RemoteDriveRegistry()
        registry.setProviders([OwnerProvider(origin: origin, signed: origin)], for: RemoteDriveGroup("tests.owner"))
        c.drives = registry
        let drive = MediaSource(url: origin.appendingPathComponent("a.mp4"), kind: .url)
        #expect(c.airPlayFacts(for: drive, isLiveRoom: false).requiresHeaders)
        #expect(!c.airPlayFacts(for: MediaSource(url: URL(string: "https://example.org/a.mp4")!, kind: .url), isLiveRoom: false).requiresHeaders)
        #expect(!c.airPlayFacts(for: MediaSource(url: URL(fileURLWithPath: "/tmp/a.mp4")), isLiveRoom: false).requiresHeaders)
        // With no drive registered the same URL needs nothing special.
        c.drives = RemoteDriveRegistry()
        #expect(!c.airPlayFacts(for: drive, isLiveRoom: false).requiresHeaders)
    }

    private func driveFile(_ owner: OwnerProvider, _ url: URL) async throws -> MediaSource {
        try await owner.playbackSource(for: NetworkShareEntry(url: url, name: url.lastPathComponent, kind: .media, size: nil, modified: nil))
    }

    @Test func mpvReceivesTheResolvedSourceAndPersistedStateKeepsTheStableOne() async throws {
        let dir = try tempDirectory()
        let (server, origin) = try await wavServer()
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        // The stable name has an extension the live-webpage resolver would claim: a drive URL skips it.
        let stable = origin.appendingPathComponent("stable/Episode.rmvb")
        let signed = URL(string: origin.absoluteString + "/resolved/a.wav?expire=1000000000&sign=SECRETSIGN")!
        let owner = OwnerProvider(origin: origin, signed: signed)
        let registry = RemoteDriveRegistry()
        registry.setProviders([owner], for: RemoteDriveGroup("tests.owner"))
        let c = coordinator(dir)
        c.drives = registry
        c.playlist.load(sources: [try await driveFile(owner, stable), try await driveFile(owner, origin.appendingPathComponent("stable/Next.rmvb"))])
        for round in 1...2 {
            server.clearRequests()
            // The player opens by URL, as the queue's Next and a history entry do.
            try await c.open(.init(source: .url(stable), autoplay: false, enginePreference: .mpv))
            #expect(owner.counter.count == round, "every open resolves again")
            let requests = server.requests
            #expect(!requests.isEmpty && requests.allSatisfy { $0.path == "/resolved/a.wav" }, "\(requests.map(\.path))")
            #expect(requests.allSatisfy { $0.header("authorization") == "Basic fake-resolved" })
            #expect(c.originalSource?.url == stable && c.originalSource?.headers.isEmpty == true && c.originalSource?.driveID == owner.id)
            #expect(c.model.media?.sourceURL == stable && c.model.media?.title == "Episode.rmvb")
            #expect(c.playlist.currentItem?.url == stable)
        }
        c.playlist.flush(); c.library.close()
        #expect(c.library.history.contains { $0.url == stable }, "history records the stable drive file")
        // Every regular file under the folder, including the ones in the folders the library keeps beside its database.
        let files = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey])?.allObjects as? [URL] ?? []
        var found = false
        for file in files where (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            let bytes = try Data(contentsOf: file)
            for secret in ["fake-resolved", "SECRETSIGN", "resolved/a.wav", "Authorization"] {
                #expect(bytes.range(of: Data(secret.utf8)) == nil, "\(file.lastPathComponent) holds \(secret)")
            }
            if bytes.range(of: Data("stable/Episode.rmvb".utf8)) != nil { found = true }
        }
        #expect(found, "the stable URL is persisted")
        let playlist = try Data(contentsOf: dir.appendingPathComponent("playlist.json"))
        #expect(playlist.range(of: Data("Episode.rmvb".utf8)) != nil && playlist.range(of: Data("Next.rmvb".utf8)) != nil)
        await c.shutdown()
    }

    @Test func savingThePlaylistNeverAsksTheRegistry() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let origin = URL(string: "http://127.0.0.1:8686")!
        let owner = OwnerProvider(origin: origin, signed: origin)
        let group = RemoteDriveGroup("tests.counting." + UUID().uuidString)
        RemoteDriveRegistry.live.setProviders([owner], for: group)
        defer { RemoteDriveRegistry.live.removeProviders(for: group) }
        let store = PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json"))
        var items: [MediaSource] = []
        for index in 0..<30 {
            var item = MediaSource(url: origin.appendingPathComponent("Movies/\(index).mkv"), kind: .url); item.driveID = owner.id
            items.append(item)
        }
        items.append(MediaSource(url: URL(string: "http://example.org/stream.mkv")!, kind: .url))
        store.load(sources: items)
        store.saveNow()
        #expect(owner.ownershipChecks.count == 0, "persistence is decided by the driveID alone")
        #expect(try Data(contentsOf: dir.appendingPathComponent("playlist.json")).range(of: Data("29.mkv".utf8)) != nil)
    }

    @Test func aRemovedDriveKeepsItsQueuedItemsAndOpeningThemSaysSo() async throws {
        let dir = try tempDirectory()
        let (server, origin) = try await wavServer()
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let owner = OwnerProvider(origin: origin, signed: origin.appendingPathComponent("resolved/a.wav"))
        let registry = RemoteDriveRegistry()
        let group = RemoteDriveGroup("tests.owner")
        registry.setProviders([owner], for: group)
        let c = coordinator(dir)
        c.drives = registry
        let stable = origin.appendingPathComponent("stable/Episode.mkv")
        let plain = MediaSource(url: URL(string: "http://example.org/stream.mkv")!, kind: .url)
        c.playlist.load(sources: [try await driveFile(owner, stable), plain])
        // The drive is removed (a saved server deleted) after the queue was built.
        registry.removeProviders(for: group)
        c.playlist.saveNow()
        let saved = try Data(contentsOf: dir.appendingPathComponent("playlist.json"))
        #expect(saved.range(of: Data("Episode.mkv".utf8)) != nil, "the drive item is still in the saved playlist")
        #expect(saved.range(of: Data("stream.mkv".utf8)) == nil, "a plain http URL without a driveID is still not persisted")
        do { try await c.open(.init(source: .url(stable), autoplay: false, enginePreference: .mpv)); Issue.record("must fail") }
        catch let error as FlayerError {
            #expect(error.category == .fileNotFound && error.message == "这个网盘已不再配置，请重新添加后再试")
        }
        #expect(server.requests.isEmpty)
        c.library.close()
        await c.shutdown()
    }

    @Test func queuedLegacyQuarkFSSourceSurvivesQuitAndLaunchesForPlayback() async throws {
        let world = try QuarkWorld()
        let mediaPath = "/Episode.wav"
        let server = try LoopbackHTTPServer { request in
            if request.method == "PROPFIND" {
                return dav(multistatus([row("/", folder: true), row(mediaPath, size: silentWAV.count)]))
            }
            return request.path == mediaPath
                ? .init(status: 200, headers: ["Content-Type": "audio/wav"], body: silentWAV) : .notFound
        }
        let origin = try await server.start()
        defer { server.stop() }
        let port = try #require(origin.port)
        try #require(port != 8686)
        let settings = try JSONSerialization.data(withJSONObject: ["infusePort": port])
        world.set(version: "1.1.2", running: false, listeners: [], settingsData: settings)
        let bridge = world.bridge
        let starter = QuarkFSStarter(bridge: bridge, launch: {
            world.launched()
            world.set(running: true, listeners: [world.engineListener])
        }, timeout: 2, interval: 0.02)
        let provider = bridge.provider(starter: starter)
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .quarkFS)
        let url = origin.appendingPathComponent("Episode.wav")
        let entry = NetworkShareEntry(url: url, name: "Episode.wav", kind: .media, size: nil, modified: nil)
        let queueURL = world.directory.appendingPathComponent("01 playlist.json")
        let savedQueue = PlaylistStore(fileURL: queueURL, preferences: nil, persistHistory: true)
        savedQueue.load(sources: [try await provider.playbackSource(for: entry)])
        savedQueue.saveNow()

        let queue = PlaylistStore(fileURL: queueURL, preferences: nil, persistHistory: true)
        let restored = try #require(queue.items.first)
        #expect(restored.url == url && restored.driveID == provider.id)
        #expect(bridge.status() == .notRunning)
        #expect(MediaPersistence.source(forURL: restored.url, drives: registry)?.driveID == provider.id)
        #expect(AppState.updatedRecentURLs(adding: restored.url, to: [], drives: registry) == [url])
        let other = try #require(URL(string: "https://www.youtube.com/watch?v=abcdefghijk"))
        #expect(AppState.updatedRecentURLs(adding: other, to: [restored.url], drives: registry) == [other, url])

        let library = MediaLibrary(databaseURL: world.directory.appendingPathComponent("02 library.sqlite"), drives: registry)
        defer { library.close() }
        #expect(library.addBookmark(url: restored.url, time: 0.2)?.url == url)
        #expect(library.bookmarks(for: url).map(\.time) == [0.2])
        #expect(world.launches == 0 && server.requests.isEmpty)

        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, playbackRangeStorageURL: nil),
                                    playlist: queue, library: library, installsCommandRuntime: false)
        c.drives = registry
        do {
            try await c.open(.init(source: .url(restored.url), autoplay: true, enginePreference: .mpv))
        } catch {
            #expect((error as? FlayerError)?.message != FL("这个网盘已不再配置，请重新添加后再试"))
            await c.shutdown()
            throw error
        }
        #expect(world.launches == 1)
        #expect(c.item.stage == .ready && c.model.media?.sourceURL == url && c.originalSource?.driveID == provider.id)
        let requests = server.requests
        #expect(requests.first?.method == "PROPFIND" && requests.first?.header("depth") == "0")
        #expect(requests.contains { $0.method == "GET" && $0.path == mediaPath })
        #expect(requests.allSatisfy { $0.header("authorization") == nil })
        await c.shutdown()
    }

    @Test func aStreamOfAnUninstalledQuarkFSOpensAsBeforeAndIsNotPersisted() async throws {
        let dir = try tempDirectory()
        let (server, origin) = try await wavServer()
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let world = try QuarkWorld()
        world.set(installed: false)
        let registry = RemoteDriveRegistry()
        registry.setProviders([world.bridge.provider()], for: .quarkFS)
        let c = coordinator(dir)
        c.drives = registry
        let url = origin.appendingPathComponent("resolved/a.wav")
        let quarkURL = URL(string: "http://127.0.0.1:8686/a.wav")!
        #expect(!registry.owns(url) && !registry.owns(quarkURL))
        let source = MediaSource(url: url, kind: .url)
        #expect(try await c.engineSource(for: source, token: 0) == source)
        #expect(MediaPersistence.source(source) == nil && !c.airPlayFacts(for: source, isLiveRoom: false).requiresHeaders)
        // The same URL on a machine where QuarkFS is installed and set up is its own.
        world.set(installed: true); try world.writeCredentials()
        registry.setProviders([world.bridge.provider()], for: .quarkFS)
        #expect(registry.owns(quarkURL) && !registry.owns(url), "only its own port")
        c.library.close()
        await c.shutdown()
    }

    @Test func theMpvDiagnosticLogRefusesCredentialedDriveFilesButNotPlainOnes() async throws {
        let dir = try tempDirectory()
        let (server, origin) = try await wavServer()
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let owner = OwnerProvider(origin: origin, signed: origin.appendingPathComponent("resolved/a.wav"))
        let registry = RemoteDriveRegistry()
        registry.setProviders([owner], for: RemoteDriveGroup("tests.owner"))
        let c = coordinator(dir)
        c.drives = registry
        c.diagnosticLogEnabled = { true }
        do { try await c.open(.init(source: .url(origin.appendingPathComponent("stable/a.wav")), autoplay: false, enginePreference: .mpv)); Issue.record("must be refused") }
        catch let error as FlayerError { #expect(error.category == .permissionDenied && error.detail == "FLAYER_MPV_LOG_FILE") }
        #expect(server.requests.isEmpty, "mpv never saw the address")
        // A source no drive owns resolves to itself, diagnostic log or not, so nothing is refused for it.
        c.drives = RemoteDriveRegistry()
        let plain = MediaSource(url: origin.appendingPathComponent("stable/a.wav"), kind: .url)
        let engine = try await c.engineSource(for: plain, token: 0)
        #expect(engine == plain && engine.headers.isEmpty)
        c.library.close()
        await c.shutdown()
    }

    @Test func aCredentialedPlainHttpDriveFileNeverGoesThroughTheConfiguredProxy() async throws {
        let dir = try tempDirectory()
        let (server, origin) = try await wavServer()
        let other = try LoopbackHTTPServer { _ in .notFound }
        let otherOrigin = try await other.start()
        defer { server.stop(); other.stop(); try? FileManager.default.removeItem(at: dir) }
        let owner = OwnerProvider(origin: origin, signed: origin.appendingPathComponent("resolved/a.wav"))
        let registry = RemoteDriveRegistry()
        registry.setProviders([owner], for: RemoteDriveGroup("tests.owner"))
        let c = coordinator(dir)
        c.drives = registry
        // A proxy nobody listens on: using it would fail the open.
        c.configuration.httpProxy = "http://127.0.0.1:1"
        try await c.open(.init(source: .url(origin.appendingPathComponent("stable/a.wav")), autoplay: false, enginePreference: .mpv))
        let core = try #require(c.mpv)
        #expect(try await core.propertyString("http-proxy") == "", "no proxy for the credentialed load")
        #expect(!server.requests.isEmpty && server.requests.allSatisfy { $0.header("authorization") == "Basic fake-resolved" })
        // The next, ordinary load gets the configured proxy back (and fails here, as the proxy is dead).
        _ = try? await c.open(.init(source: .url(otherOrigin.appendingPathComponent("plain.wav")), autoplay: false, enginePreference: .mpv))
        #expect(try await core.propertyString("http-proxy") == "http://127.0.0.1:1")
        c.library.close()
        await c.shutdown()
    }

    @Test func theProxyValueFollowsTheSharedPredicate() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = coordinator(dir)
        defer { c.library.close() }
        let origin = URL(string: "http://192.168.1.9:5244")!
        let registry = RemoteDriveRegistry()
        registry.setProviders([OwnerProvider(origin: origin, signed: origin)], for: RemoteDriveGroup("tests.owner"))
        c.drives = registry
        c.configuration.httpProxy = "http://proxy.example.com:3128"
        var drive = MediaSource(url: origin.appendingPathComponent("a.mkv"), kind: .url)
        #expect(c.mpvProxy(for: drive, stable: drive) == "http://proxy.example.com:3128", "no header, nothing to protect")
        drive.headers["Authorization"] = "Basic x"
        #expect(c.mpvProxy(for: drive, stable: drive) == "", "private http with a credential")
        var cdn = MediaSource(url: URL(string: "https://dl.example.net/a.mkv?sign=x")!, kind: .url)
        #expect(c.mpvProxy(for: cdn, stable: drive) == "http://proxy.example.com:3128", "https may use the proxy")
        cdn.headers["Authorization"] = "Basic x"
        #expect(c.mpvProxy(for: cdn, stable: drive) == "http://proxy.example.com:3128", "https tunnels the header")
        // A source no drive owns keeps the behaviour it always had, whatever headers it has.
        var plain = MediaSource(url: URL(string: "http://example.org/a.mkv")!, kind: .url)
        plain.headers["Authorization"] = "Bearer y"
        #expect(c.mpvProxy(for: plain, stable: plain) == "http://proxy.example.com:3128")
        #expect(c.mpvProxy(for: MediaSource(url: URL(fileURLWithPath: "/tmp/a.mkv")), stable: MediaSource(url: URL(fileURLWithPath: "/tmp/a.mkv"))) == "")
        c.configuration.httpProxy = nil
        #expect(c.mpvProxy(for: plain, stable: plain) == "")
    }

    @Test func theSystemEngineRefusesACredentialedHttpDriveFileWhenASystemProxyApplies() async throws {
        let dir = try tempDirectory()
        let (server, origin) = try await wavServer()
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let owner = OwnerProvider(origin: origin, signed: origin.appendingPathComponent("resolved/a.wav"))
        let registry = RemoteDriveRegistry()
        registry.setProviders([owner], for: RemoteDriveGroup("tests.owner"))
        let c = coordinator(dir)
        c.drives = registry
        c.systemProxyApplies = { _ in true }
        do { try await c.open(.init(source: .url(origin.appendingPathComponent("stable/a.wav")), autoplay: false, enginePreference: .avfoundation)); Issue.record("must be refused") }
        catch let error as FlayerError { #expect(error.category == .permissionDenied && error.recoveries == [.switchEngine(.mpv)]) }
        #expect(server.requests.isEmpty, "the credential was never sent")
        c.library.close()
        await c.shutdown()
    }
}

@Suite("Drive proxy policy")
struct DriveProxyPolicyTests {
    @Test func credentialsOverPlainHttpAreNeverProxied() {
        let table: [(String, Bool, Bool)] = [
            ("http://127.0.0.1:8686/a.mkv", true, false), ("http://192.168.1.9:5244/a", true, false), ("http://10.0.0.5/a", true, false),
            ("http://nas.local:5244/a", true, false), ("http://HOST.example.com/a", true, false),
            ("https://dav.pikpak.ai/a", true, true), ("https://alist.example.com:5244/dav/a", true, true),
            ("http://127.0.0.1:8686/a.mkv", false, true), ("http://example.org/a", false, true), ("https://example.org/a", false, true),
        ]
        for (text, carries, allowed) in table {
            #expect(RemoteDriveProxyPolicy.mayUseProxy(to: URL(string: text)!, carriesAuthorization: carries) == allowed, "\(text) \(carries)")
        }
    }

    @Test func theClientAppliesThePredicatePerRequest() {
        let proxy = URL(string: "http://proxy.example.com:3128")
        func dictionary(_ url: String, authorization: Bool) -> [String: Any]? {
            var request = URLRequest(url: URL(string: url)!)
            if authorization { request.setValue("Basic x", forHTTPHeaderField: "Authorization") }
            let configuration = URLSessionConfiguration.ephemeral
            WebDAVClient.applyProxy(proxy, to: configuration, for: request)
            return configuration.connectionProxyDictionary as? [String: Any]
        }
        #expect(dictionary("http://192.168.1.9:5244/dav", authorization: true)?.isEmpty == true, "an empty dictionary: no proxy, not even the system's")
        #expect(dictionary("http://127.0.0.1:8686/", authorization: true)?.isEmpty == true)
        #expect(dictionary("http://nas.local/dav", authorization: true)?.isEmpty == true)
        #expect(dictionary("https://dav.pikpak.ai/", authorization: true)?["HTTPSProxy"] as? String == "proxy.example.com")
        #expect(dictionary("http://192.168.1.9:5244/dav", authorization: false)?["HTTPProxy"] as? String == "proxy.example.com")
        #expect(dictionary("https://cdn.example.net/a?sign=x", authorization: false)?["HTTPSPort"] as? Int == 3128)
    }
}

extension DriveStubSerial {
@Suite("Cinema interactive starts and player waiting notes", .serialized)
@MainActor struct CinemaPlaybackCoordinatorReadinessTests {
    /// Use the production registry / WebDAV resolve / startup path with an in-memory URLProtocol.
    /// The only substituted boundary after successful resolution is mpv's input byte source.
    private struct LocalPayload: RemoteDriveResolving {
        let registry: RemoteDriveRegistry
        let file: URL
        func owns(_ url: URL) -> Bool { registry.owns(url) }
        func driveID(of url: URL) -> String? { registry.driveID(of: url) }
        func preparingNote(for url: URL) -> String? { registry.preparingNote(for: url) }
        func resolve(_ s: MediaSource) async throws -> MediaSource { throw CancellationError() }
        func resolveForOpen(_ s: MediaSource, knownFile: Bool, waitForBody: Bool) async throws -> MediaSource {
            var resolved = try await registry.resolveForOpen(s, knownFile: knownFile, waitForBody: waitForBody)
            guard resolved.url == s.url else { throw CinemaError.invalidEntry }
            resolved.url = file; resolved.kind = .file
            return resolved
        }
    }

    private func fixtures(_ world: QuarkWorld) throws -> (URL, Data, URL) {
        let base = try #require(URL(string: "http://127.0.0.1:54321/"))
        let file = world.directory.appendingPathComponent("时轨之门.wav")
        try silentWAV.write(to: file)
        DriveStubProtocol.install { request in
            if request.httpMethod == "PROPFIND" {
                let xml = multistatus([row("/", folder: true), row("/" + ("时轨之门.mkv".addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""), size: silentWAV.count)])
                return .init(status: 207, body: Data(xml.utf8), headers: ["Content-Type": "application/xml"])
            }
            return .init(status: 200, body: silentWAV, headers: ["Content-Type": "audio/wav", "Content-Length": String(silentWAV.count)])
        }
        return (base, Data(#"{"infusePort":54321}"#.utf8), file)
    }

    /// Observe the two real registry operations and hold resolution independently from metadata.
    /// The cache gets a private transport and the engine records its address without reading it.
    private struct ReturnCacheProbe: RemoteDriveResolving, RemoteDriveOpenVersionResolving {
        struct Observations {
            var versionCalls = 0
            var versions: [RemoteDriveVersion?] = []
            var deferred = false
            var finishedOpenProbes = 0
        }
        let registry: RemoteDriveRegistry
        let heldResolution: OpenGate?
        let observations = OSAllocatedUnfairLock(initialState: Observations())
        func owns(_ url: URL) -> Bool { registry.owns(url) }
        func driveID(of url: URL) -> String? { registry.driveID(of: url) }
        func requiresRequestAuthorization(for url: URL) -> Bool { registry.requiresRequestAuthorization(for: url) }
        func reauthorize(_ resolved: MediaSource, for stable: MediaSource, driveID: String?, required: Bool) throws -> MediaSource {
            try registry.reauthorize(resolved, for: stable, driveID: driveID, required: required)
        }
        func preparingNote(for url: URL) -> String? { registry.preparingNote(for: url) }
        func resolve(_ source: MediaSource) async throws -> MediaSource { try await registry.resolve(source) }
        func resolveForOpen(_ source: MediaSource, knownFile: Bool, waitForBody: Bool) async throws -> MediaSource {
            await heldResolution?.pause()
            try Task.checkCancellation()
            return try await registry.resolveForOpen(source, knownFile: knownFile, waitForBody: waitForBody)
        }
        func cachedVersion(of source: MediaSource) -> RemoteDriveVersion? { registry.cachedVersion(of: source) }
        func versionForOpen(of source: MediaSource) async throws -> RemoteDriveOpenVersion {
            defer { observations.withLock { $0.finishedOpenProbes += 1 } }
            let decision = try await registry.versionForOpen(of: source)
            observations.withLock {
                switch decision {
                case .value(let version): $0.versionCalls += 1; $0.versions.append(version)
                case .afterResolution: $0.deferred = true
                }
            }
            return decision
        }
        func version(of source: MediaSource) async throws -> RemoteDriveVersion? {
            observations.withLock { $0.versionCalls += 1 }
            let version = try await registry.version(of: source)
            observations.withLock { $0.versions.append(version) }
            return version
        }
    }

    @Test(arguments: ["closed", "starting", "ready"])
    func return1OneOpenKeepsTheCacheAcrossHelperReadiness(_ state: String) async throws {
        let world = try QuarkWorld()
        let settings = Data(#"{"infusePort":54321}"#.utf8)
        let base = try #require(URL(string: "http://127.0.0.1:54321/"))
        let url = base.appendingPathComponent("时轨之门.mkv")
        let href = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)).percentEncodedPath
        let modified = "Fri, 01 Jan 2021 00:00:00 GMT"
        world.set(version: "1.1.2", running: state != "closed", start: (501, 202),
                  listeners: state == "ready" ? [world.engineListener] : [], settingsData: settings)
        let bridge = world.bridge, registry = RemoteDriveRegistry()
        let launch = OpenGate()
        let starter = QuarkFSStarter(bridge: bridge, launch: { world.launched(); await launch.pause() },
                                     timeout: 8, interval: 0.01)
        var provider = bridge.provider(starter: starter)
        provider.configuration = { DriveStubProtocol.configuration }
        registry.setProviders([provider], for: .quarkFS)
        DriveStubProtocol.install { request in
            if request.httpMethod == "PROPFIND" {
                return .init(status: 207, body: Data(multistatus(request.url?.path == "/" ?
                    [row("/", folder: true)] : [row(href, size: silentWAV.count, modified: modified)]).utf8))
            }
            return .init(status: 200, body: silentWAV, headers: ["Content-Type": "audio/wav", "Content-Length": String(silentWAV.count)])
        }
        let library = MediaLibrary(databaseURL: world.directory.appendingPathComponent("return-cache.sqlite"), drives: registry)
        defer { library.close() }
        var config = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: true, audioEnabled: false,
                                        persistHistory: false, playbackRangeStorageURL: nil)
        config.similarFiles = .selected
        let c = PlaybackCoordinator(configuration: config,
            playlist: PlaylistStore(fileURL: world.directory.appendingPathComponent("queue.json"), preferences: nil, persistHistory: false),
            library: library, installsCommandRuntime: false)
        let resolution = state == "closed" ? nil : OpenGate()
        let probe = ReturnCacheProbe(registry: registry, heldResolution: resolution)
        c.drives = probe
        c.remoteCache = RemoteMediaCache(root: world.directory.appendingPathComponent("RemoteBytes"),
                       capacity: 1 << 20, minimumFreeSpace: 1024, freeSpace: { _ in 1 << 30 },
                       transport: .init { _ in throw URLError(.cancelled) })
        let engine = ScriptedEngine(); engine.reads = false
        c.scriptedEngineOpen = { _, input in try await engine.open(input) }
        let before = world.queriedListenerPorts.count
        let work = Task { try await c.open(.init(source: .url(url), autoplay: false, enginePreference: .mpv)) }
        let limit = ContinuousClock.now.advanced(by: .seconds(4))
        while ContinuousClock.now < limit {
            let decision = probe.observations.withLock { !$0.versions.isEmpty || $0.deferred }
            if decision && (state != "closed" || world.launches == 1) { break }
            await Task.yield()
        }
        let beforeReady = probe.observations.withLock { $0 }
        if state == "ready" {
            // The resolution gate is closed: a completed Depth-0 verifies true parallel work.
            #expect(beforeReady.versionCalls == 1 && beforeReady.versions.first.flatMap { $0 } != nil)
            #expect(DriveStubProtocol.requests.map(\.httpMethod) == ["PROPFIND"])
            #expect(DriveStubProtocol.requests.first?.url == url)
        } else {
            #expect(DriveStubProtocol.requests.isEmpty)
            #expect(engine.opened.isEmpty)
            // The old generation (or absent one) may not supply the route.
            if state == "closed" { #expect(world.launches == 1) }
        }
        await resolution?.resume()
        if state == "starting" {
            // Leave the helper in its starting state until the real starter begins to check it.
            let wait = ContinuousClock.now.advanced(by: .seconds(3))
            while world.queriedListenerPorts.count <= before + 3 && ContinuousClock.now < wait { await Task.yield() }
        }
        if state != "ready" {
            world.set(running: true, start: (502, 202), listeners: [world.engineListener])
        }
        await launch.resume()
        do { try await work.value }
        catch { await c.shutdown(); throw error }
        let actual = probe.observations.withLock { $0 }
        let generation = try #require(provider.quarkFSGeneration)
        let generationID = try #require(generation())
        var version = RemoteDriveVersion(size: Int64(silentWAV.count), modified: Date(timeIntervalSince1970: 1_609_459_200))
        version.helperGeneration = .init(id: generationID, current: generation)
        let identity = try #require(RemoteCacheRouting.driveIdentity(driveID: provider.id, stable: url, version: version))
        #expect(actual.versionCalls == 1 && actual.versions == [version])
        #expect(c.remoteCacheRoute?.identity == identity)
        #expect(engine.opened.count == 1 && engine.opened.first.map { RemoteCacheRouting.isCacheAddress($0.url) } == true)
        let methods = DriveStubProtocol.requests.filter { $0.url == url }.map(\.httpMethod)
        #expect(methods == (state == "ready" ? ["PROPFIND", "GET"] : ["GET", "PROPFIND"]))
        #expect(world.launches == (state == "closed" ? 1 : 0))
        #expect(c.openingNote == nil)
        await c.shutdown()
    }


    @Test(arguments: [false, true])
    func return1UnsuccessfulStartupLeavesNoVersionRequest(cancel: Bool) async throws {
        let world = try QuarkWorld()
        let (origin, settings, _) = try fixtures(world)
        let url = origin.appendingPathComponent("时轨之门.mkv")
        world.set(version: "1.1.2", running: false, listeners: [], settingsData: settings)
        let bridge = world.bridge, registry = RemoteDriveRegistry(), launch = OpenGate()
        let starter = QuarkFSStarter(bridge: bridge, launch: {
            world.launched()
            if cancel { await launch.pause() }
        }, timeout: cancel ? 8 : 0, interval: 0.01)
        var provider = bridge.provider(starter: starter)
        provider.configuration = { DriveStubProtocol.configuration }
        registry.setProviders([provider], for: .quarkFS)
        let library = MediaLibrary(databaseURL: world.directory.appendingPathComponent("return-cache.sqlite"), drives: registry)
        defer { library.close() }
        let c = PlaybackCoordinator(configuration: .init(defaultEngine: .mpv, softwareRendering: true, audioEnabled: false,
                                       persistHistory: false, playbackRangeStorageURL: nil),
            playlist: PlaylistStore(fileURL: world.directory.appendingPathComponent("queue.json"), preferences: nil, persistHistory: false),
            library: library, installsCommandRuntime: false)
        let probe = ReturnCacheProbe(registry: registry, heldResolution: nil)
        c.drives = probe
        c.remoteCache = RemoteMediaCache(root: world.directory.appendingPathComponent("RemoteBytes"),
            capacity: 1 << 20, minimumFreeSpace: 1024, freeSpace: { _ in 1 << 30 },
            transport: .init { _ in throw URLError(.cancelled) })
        let engine = ScriptedEngine(); engine.reads = false
        c.scriptedEngineOpen = { _, input in try await engine.open(input) }
        let work = Task { try await c.open(.init(source: .url(url), autoplay: false, enginePreference: .mpv)) }
        if cancel {
            let limit = ContinuousClock.now.advanced(by: .seconds(4))
            while world.launches == 0 && ContinuousClock.now < limit { await Task.yield() }
            #expect(world.launches == 1)
            c.cancelOpen()
        }
        let result = await work.result
        if case .success = result { Issue.record("unsuccessful startup must not play") }
        if !cancel {
            if case .failed(let error) = c.model.phase { #expect(error.detail == "quarkfs.notRunning") }
            else { Issue.record("expected the real starter's not-running failure") }
        }
        // Even if the helper becomes ready after the old open has ended, no metadata request survives.
        world.set(running: true, listeners: [world.engineListener])
        await launch.resume()
        #expect(probe.observations.withLock { $0.versionCalls } == 0)
        #expect(c.remoteCacheRoute == nil && c.openingNote == nil && engine.opened.isEmpty)
        #expect(DriveStubProtocol.requests.isEmpty)
        await c.shutdown()
    }


    @Test func return1AClosedHelperCannotReuseItsStillValidEngineRecord() async throws {
        let world = try QuarkWorld()
        try world.writeCredentials(); try world.writeRecord()
        world.set(version: "1.1.3", running: true, listeners: [world.engineListener],
                  settingsData: Data(#"{"infusePort":54321}"#.utf8))
        let bridge = world.bridge
        var provider = bridge.provider(starter: .init(bridge: bridge, launch: { world.launched() }))
        provider.configuration = { DriveStubProtocol.configuration }
        let base = provider.rootFolder.url, url = base.appendingPathComponent("时轨之门.mkv")
        let href = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)).percentEncodedPath
        DriveStubProtocol.install { _ in
            .init(status: 207, body: Data(multistatus([row("/", folder: true),
                row(href, size: silentWAV.count, modified: "Fri, 01 Jan 2021 00:00:00 GMT")]).utf8))
        }
        #expect(await provider.listIfReady(provider.rootFolder)?.first?.url == url)
        let media = MediaSource(url: url, kind: .url)
        let listed = try #require(provider.cachedVersion(of: media))
        let generation = try #require(listed.helperGeneration)
        world.set(running: false, listeners: [])
        // The fixture still has the old engine record and process; its cached generation alone is misleading.
        #expect(generation.isCurrent)
        #expect(provider.cachedVersion(of: media) == nil)
        #expect(try await provider.version(of: media) == nil)
        #expect(DriveStubProtocol.requests.count == 1 && world.launches == 0)
    }

    @Test(arguments: [false, true])
    func return1CancellingLiveMetadataLeavesNoOldRegistration(replace: Bool) async throws {
        let world = try QuarkWorld()
        let (origin, settings, payload) = try fixtures(world)
        let url = origin.appendingPathComponent("时轨之门.mkv")
        world.set(version: "1.1.2", running: true, listeners: [world.engineListener], settingsData: settings)
        let bridge = world.bridge, registry = RemoteDriveRegistry()
        var provider = bridge.provider(starter: .init(bridge: bridge, launch: { world.launched() }))
        provider.configuration = { DriveStubProtocol.configuration }
        registry.setProviders([provider], for: .quarkFS)
        DriveStubProtocol.install { request in
            if request.httpMethod == "PROPFIND" { return .init(holdResponse: true) }
            return .init(status: 200, body: silentWAV, headers: ["Content-Type": "audio/wav", "Content-Length": String(silentWAV.count)])
        }
        let library = MediaLibrary(databaseURL: world.directory.appendingPathComponent("return-cache.sqlite"), drives: registry)
        defer { library.close() }
        let c = PlaybackCoordinator(configuration: .init(defaultEngine: .mpv, softwareRendering: true, audioEnabled: false,
                                       persistHistory: false, playbackRangeStorageURL: nil),
            playlist: PlaylistStore(fileURL: world.directory.appendingPathComponent("queue.json"), preferences: nil, persistHistory: false),
            library: library, installsCommandRuntime: false)
        let probe = ReturnCacheProbe(registry: registry, heldResolution: nil)
        c.drives = probe
        c.remoteCache = RemoteMediaCache(root: world.directory.appendingPathComponent("RemoteBytes"),
            capacity: 1 << 20, minimumFreeSpace: 1024, freeSpace: { _ in 1 << 30 },
            transport: .init { _ in throw URLError(.cancelled) })
        let engine = ScriptedEngine(); engine.reads = false
        c.scriptedEngineOpen = { _, input in try await engine.open(input) }
        let work = Task { try await c.open(.init(source: .url(url), autoplay: false, enginePreference: .mpv)) }
        let limit = ContinuousClock.now.advanced(by: .seconds(4))
        while ContinuousClock.now < limit {
            if Set(DriveStubProtocol.requests.filter { $0.url == url }.compactMap(\.httpMethod)) == ["GET", "PROPFIND"] { break }
            await Task.yield()
        }
        #expect(Set(DriveStubProtocol.requests.filter { $0.url == url }.compactMap(\.httpMethod)) == ["GET", "PROPFIND"])
        #expect(probe.observations.withLock { $0.finishedOpenProbes } == 0 && engine.opened.isEmpty)
        let cancelling = ContinuousClock.now
        if replace {
            try await c.open(.init(source: .files([payload]), autoplay: false, enginePreference: .mpv))
        } else { c.cancelOpen() }
        if case .success = await work.result { Issue.record("the cancelled open must not complete") }
        let stoppedBy = cancelling.advanced(by: .seconds(5))
        while probe.observations.withLock({ $0.finishedOpenProbes }) == 0 && ContinuousClock.now < stoppedBy { await Task.yield() }
        #expect(ContinuousClock.now < stoppedBy)
        #expect(probe.observations.withLock { $0.finishedOpenProbes } == 1)
        #expect(c.remoteCacheRoute == nil && c.openingNote == nil)
        #expect(DriveStubProtocol.requests.filter { $0.httpMethod == "PROPFIND" }.count == 1)
        #expect(world.launches == 0)
        if replace {
            #expect(c.originalSource?.url == payload && engine.opened.map(\.url) == [payload])
        } else {
            #expect(engine.opened.isEmpty && c.model.phase == .idle)
        }
        await c.shutdown()
    }

    @Test func stoppedHelperWithOccupiedPortIsNotStartable() throws {
        let world = try QuarkWorld()
        let (origin, settings, _) = try fixtures(world)
        world.set(version: "1.1.2", running: false, listeners: [.init(pid: 6789, path: "/synthetic/other")], settingsData: settings)
        let provider = world.bridge.provider(starter: .init(bridge: world.bridge, launch: { world.launched() }))
        let registry = RemoteDriveRegistry(); registry.setProviders([provider], for: .quarkFS)
        let source = CinemaSource(kind: .quarkFS, name: "时轨之门", path: origin.absoluteString, shareID: provider.id)
        #expect(CinemaLiveRemoteListing(registry: registry, mountedShares: { [] }).readings(for: [source], mounts: []).sources[source.id]?.state == .unavailable)
        #expect(world.launches == 0 && DriveStubProtocol.requests.isEmpty)
    }

    @Test(arguments: [false, true])
    func cinemaPlayHandoffWaitsThenOpens(startedButDAVStopped: Bool) async throws {
        let world = try QuarkWorld()
        let (origin, settings, payload) = try fixtures(world)
        world.set(version: "1.1.2", running: startedButDAVStopped, listeners: [], settingsData: settings)
        let registry = RemoteDriveRegistry(), bridge = world.bridge, center = NotificationCenter()
        let starter = QuarkFSStarter(bridge: bridge, launch: { world.launched() }, timeout: 8, interval: 0.01)
        var provider = bridge.provider(starter: starter)
        provider.configuration = { DriveStubProtocol.configuration }
        registry.setProviders([provider], for: .quarkFS)
        let library = MediaLibrary(databaseURL: world.directory.appendingPathComponent("cinema.sqlite"), drives: registry)
        defer { library.close() }
        let db = try #require(library.database)
        let store = try CinemaStore(database: db)
        let prefs = FlayerPreferencesStore(fileURL: world.directory.appendingPathComponent("prefs.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.onlinePosterMatching = false
        let queue = PlaylistStore(fileURL: world.directory.appendingPathComponent("playlist.json"), preferences: nil, persistHistory: false)
        let posters = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true)
        let artwork = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { false }, isPassive: true,
                                           artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, playbackRangeStorageURL: nil),
                                   playlist: queue, library: library, installsCommandRuntime: false)
        c.drives = LocalPayload(registry: registry, file: payload)
        var opening: Task<Void, Error>?
        let service = CinemaService(library: library, store: store, volumeMonitor: .init(notificationCenter: center),
            artwork: artwork, preferencesProvider: { prefs }, drivesProvider: { registry }, mountedSharesProvider: { [] },
            playlistProvider: { queue }, opener: { request in
                var sample = request; sample.autoplay = false; sample.enginePreference = .mpv
                opening = Task { try await c.open(sample) }
            })
        defer { service.stop() }
        let source = try store.upsertSource(.init(kind: .quarkFS, name: "时轨之门", path: origin.absoluteString, shareID: provider.id))
        let url = origin.appendingPathComponent("时轨之门.mkv")
        let entry = CinemaEntry(id: UUID().uuidString, sourceID: source.id, relativePath: "时轨之门.mkv", title: "时轨之门", stableURL: url)
        try store.commit(.init(entries: [entry], missedPaths: []), for: source)
        try store.setOnline(false, sourceID: source.id)
        try db.run("INSERT INTO media(path,title,duration,resume_position,last_played,play_count) VALUES(?, '时轨之门', 150, 50, 1700000000, 1)", [.text(url.absoluteString)])
        service.start()
        await service.refresh().value
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await service.scanSource(id: source.id)
        await service.refresh().value
        let title = try #require(service.continueWatching.first)
        #expect(title.primaryEntry?.isAvailable == true && service.sources.allSatisfy(\.isOnline))
        let media = MediaSource(url: url, kind: .url)
        #expect(await provider.resolveIfReady(media) == nil)
        #expect(try await provider.resolveForPreviewIfReady(media) == nil)
        #expect(await provider.listIfReady(provider.rootFolder) == nil)
        #expect(try await provider.version(of: media) == nil)
        #expect(try await provider.siblingSidecars(of: media).subtitles.isEmpty)
        #expect(world.launches == 0 && DriveStubProtocol.requests.isEmpty)
        let before = world.queriedListenerPorts.count
        #expect(await service.playEntry(entry, in: title, fromStart: true))
        let work = try #require(opening)
        let clock = ContinuousClock(); let limit = clock.now.advanced(by: .seconds(4))
        // No sleeps or production process. Wait until the fake starter actually enters its wait.
        while clock.now < limit {
            if startedButDAVStopped ? world.queriedListenerPorts.count > before + 3 : world.launches == 1 { break }
            await Task.yield()
        }
        #expect(startedButDAVStopped ? world.queriedListenerPorts.count > before + 3 : world.launches == 1)
        #expect(c.openingNote == (startedButDAVStopped ? nil : FL("正在启动 QuarkFS…")))
        #expect(c.model.media == nil && DriveStubProtocol.requests.isEmpty)
        world.set(running: true, listeners: [world.engineListener])
        try await work.value
        #expect(c.openingNote == nil && c.item.stage == .ready && c.originalSource?.url == url)
        #expect(world.launches == (startedButDAVStopped ? 0 : 1))
        #expect(DriveStubProtocol.requests.contains { $0.httpMethod == "GET" && $0.url?.lastPathComponent == "时轨之门.mkv" })
        await c.shutdown()
    }

    @Test(arguments: ["notRunning", "webDAVStopped", "portTaken", "needsSetup", "notInstalled"])
    func startupFailureReachesThePlayerAndAnotherClickTriesAgain(_ failure: String) async throws {
        let world = try QuarkWorld()
        let (origin, settings, payload) = try fixtures(world)
        let bridge = world.bridge, registry = RemoteDriveRegistry()
        let url = origin.appendingPathComponent("时轨之门.mkv")
        world.set(version: "1.1.2", running: false, listeners: [], settingsData: settings)
        let starter = QuarkFSStarter(bridge: bridge, launch: {
            world.launched()
            if world.launches > 1 { world.set(running: true, listeners: [world.engineListener]); return }
            switch failure {
            case "notRunning": break
            case "webDAVStopped": world.set(running: true)
            case "notInstalled": world.set(installed: false)
            case "needsSetup": world.set(version: "1.1.3", running: true)
            case "portTaken": world.set(running: true, listeners: [.init(pid: 6789, path: "/synthetic/not-our-listener")])
            default: break
            }
        }, timeout: 0, interval: 0.01)
        var provider = bridge.provider(starter: starter)
        provider.configuration = { DriveStubProtocol.configuration }
        registry.setProviders([provider], for: .quarkFS)
        let library = MediaLibrary(databaseURL: world.directory.appendingPathComponent("cinema.sqlite"), drives: registry)
        defer { library.close() }
        let queue = PlaylistStore(fileURL: world.directory.appendingPathComponent("playlist.json"), preferences: nil, persistHistory: false)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, playbackRangeStorageURL: nil),
                                    playlist: queue, library: library, installsCommandRuntime: false)
        c.drives = LocalPayload(registry: registry, file: payload)
        do { try await c.open(.init(source: .url(url), autoplay: false, enginePreference: .mpv)); Issue.record("open should fail") }
        catch let error as FlayerError { #expect(error.detail == "quarkfs." + failure) }
        if case .failed(let reason) = c.model.phase { #expect(reason.detail == "quarkfs." + failure) }
        else { Issue.record("failure must be visible in the player") }
        #expect(c.openingNote == nil && world.launches == 1 && DriveStubProtocol.requests.isEmpty)
        world.set(installed: true, version: "1.1.2", running: false, listeners: [])
        bridge.refresh()
        try await c.open(.init(source: .url(url), autoplay: false, enginePreference: .mpv))
        #expect(world.launches == 2 && c.item.stage == .ready && c.openingNote == nil)
        await c.shutdown()
    }

    @Test func cancelStopsTheWaitAndANewerOpenOwnsItsNote() async throws {
        let world = try QuarkWorld()
        let (origin, settings, payload) = try fixtures(world)
        world.set(version: "1.1.2", running: false, listeners: [], settingsData: settings)
        let bridge = world.bridge, registry = RemoteDriveRegistry()
        let starter = QuarkFSStarter(bridge: bridge, launch: { world.launched() }, timeout: 20, interval: 0.01)
        var provider = bridge.provider(starter: starter)
        provider.configuration = { DriveStubProtocol.configuration }
        registry.setProviders([provider], for: .quarkFS)
        let library = MediaLibrary(databaseURL: world.directory.appendingPathComponent("cinema.sqlite"), drives: registry)
        defer { library.close() }
        let queue = PlaylistStore(fileURL: world.directory.appendingPathComponent("playlist.json"), preferences: nil, persistHistory: false)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, playbackRangeStorageURL: nil),
                                   playlist: queue, library: library, installsCommandRuntime: false)
        c.drives = LocalPayload(registry: registry, file: payload)
        let url = origin.appendingPathComponent("时轨之门.mkv"), clock = ContinuousClock()
        let now = clock.now
        let old = Task { try await c.open(.init(source: .url(url), autoplay: false, enginePreference: .mpv)) }
        while world.launches < 1 && clock.now < now.advanced(by: .seconds(4)) { await Task.yield() }
        #expect(c.openingNote == FL("正在启动 QuarkFS…"))
        c.cancelOpen()
        _ = await old.result
        #expect(c.openingNote == nil && c.model.phase == .idle && DriveStubProtocol.requests.isEmpty)
        #expect(clock.now < now.advanced(by: .seconds(5)))
        let retry = Task { try await c.open(.init(source: .url(url), autoplay: false, enginePreference: .mpv)) }
        let until = clock.now.advanced(by: .seconds(4))
        while world.launches < 2 && clock.now < until { await Task.yield() }
        #expect(world.launches == 2 && c.openingNote == FL("正在启动 QuarkFS…"))
        let replacement = world.directory.appendingPathComponent("星环战记.wav")
        try silentWAV.write(to: replacement)
        try await c.open(.init(source: .files([replacement]), autoplay: false, enginePreference: .mpv))
        _ = await retry.result
        #expect(c.openingNote == nil && c.originalSource?.url == replacement && DriveStubProtocol.requests.isEmpty)
        await c.shutdown()
    }
}
}
