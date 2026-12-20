import Foundation
import Testing
@testable import Flayer

private final class LegacySubtitleReply: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let bytes = Data("fixture".utf8)
        let headers = ["Content-Length": url.path == "/oversize" ? "1048577" : String(bytes.count)]
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite struct LegacySubtitleBackendTests {
    private let local = URL(string: "http://127.0.0.1:1234")!
    private let external = URL(string: "https://translator.example.com")!

    @Test func rotationPreservesPrivateRouteAndReusesPublicLease() throws {
        let pool = LegacySubtitleHTTPSessions()
        pool.proxy = "127.0.0.1:8088"
        let a = try pool.lease(for: local), b = try pool.lease(for: external)
        #expect(a.session.configuration.connectionProxyDictionary?.isEmpty == true)
        #expect(b.session.configuration.connectionProxyDictionary?["HTTPSPort"] as? Int == 8088)
        #expect(b === (try pool.lease(for: external)))
        pool.proxy = " 127.0.0.1:8088 "
        #expect(b === (try pool.lease(for: external)))
        pool.proxy = "http://127.0.0.1:8090"
        let c = try pool.lease(for: external)
        #expect(c !== b)
        #expect(c.session.configuration.connectionProxyDictionary?["HTTPSPort"] as? Int == 8090)
        #expect(b.session.configuration.connectionProxyDictionary?["HTTPSPort"] as? Int == 8088)
        #expect(a === (try pool.lease(for: local)))
        #expect(c.session.configuration.urlCredentialStorage == nil)
        #expect(c.session.configuration.httpCookieStorage == nil)
    }

    @Test func invalidOrPlainPublicRouteNeverFallsBackSilently() throws {
        let pool = LegacySubtitleHTTPSessions()
        pool.proxy = "http://private:fixture@127.0.0.1:8080"
        #expect(throws: SubtitleOnlineError.self) { _ = try pool.lease(for: external) }
        #expect(try pool.lease(for: local).session.configuration.connectionProxyDictionary?.isEmpty == true)
        #expect(throws: SubtitleOnlineError.self) { _ = try pool.lease(for: URL(string: "http://translator.example.com")!) }
    }

    @Test func responsesAreReadWithinTheirCapUsingOnlyAnInjectedFixture() async throws {
        let pool = LegacySubtitleHTTPSessions {
            let c = URLSessionConfiguration.ephemeral
            c.protocolClasses = [LegacySubtitleReply.self]
            return c
        }
        let body = try await pool.read(URLRequest(url: local))
        #expect(body == Data("fixture".utf8))
        await #expect(throws: SubtitleHTTPBody.Failure.self) {
            _ = try await pool.read(URLRequest(url: local.appendingPathComponent("oversize")))
        }
    }

    @Test func legacyFormatsKeepTextAndTiming() throws {
        let files = [
            ("demo.smi", "<SAMI><BODY><SYNC Start=1000><P Class=ENCC>Alpha<SYNC Start=2000><P Class=ENCC>Beta"),
            ("demo.sub", "{1}{1}25\n{25}{50}Alpha"),
            ("demo.mpl2", "[10][20]Alpha"),
            ("demo.tmp", "00:00:01:Alpha\n00:02:Beta"),
            ("demo.sub", "[INFORMATION]\n00:00:01.00,00:00:02.00\nAlpha"),
            ("demo.xml", "<tt><p begin='1s' end='2s'>Alpha</p></tt>")
        ]
        for (name, text) in files {
            let doc = SubtitleParser.parse(data: Data(text.utf8), url: URL(fileURLWithPath: name))
            let first = try #require(doc.cues.first)
            #expect(first.text == "Alpha")
            #expect(first.start == 1)
            #expect(first.end == 2)
        }
    }

    @Test func attributeNamesMatchExactlyAndKeepFirstValidTiming() throws {
        let text = "<transcript><text data-start='40' START='2.5' dur='1'>Demo</text></transcript>"
        let cue = try #require(YouTubeXMLParser.parse(text).cues.first)
        #expect(cue.start == 2.5)
        #expect(cue.end == 3.5)
        #expect(YouTubeXMLParser.parse("<tt><p offset='8s'>No times</p></tt>").cues.isEmpty)
    }
}
