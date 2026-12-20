import Foundation
import os
import Testing
@testable import Flayer

@Suite("VOD catalog response-format negotiation")
struct VodClientFallbackTests {
    private static let xml = #"<?xml version="1.0"?><rss version="5.0"><list/></rss>"#

    @Test func catalogXMLGetsOneSamePathQueryNegotiation() async throws {
        let server = try LoopbackHTTPServer { request in
            if request.query["at"] == "json" { return .json(["code": 1, "list": [["vod_id":"1", "vod_name":"Fixture"]]]) }
            return .text(Self.xml, type: "application/xml")
        }
        let base = try await server.start()
        defer { server.stop() }
        let source = VodSource(name: "Fixture", baseURL: base)
        let client = VodCMSClient(userAgent: "Fixture/1")
        let result = try await client.search(source: source, query: "A+B", page: 2)
        #expect(result.items.map(\.vodID) == ["1"])
        let requests = server.requests
        #expect(requests.count == 2)
        #expect(requests.first?.query["at"] == nil && requests.last?.query["at"] == "json")
        #expect(requests.allSatisfy { $0.query["wd"] == "A+B" && $0.query["pg"] == "2" && $0.path == "/api.php/provide/vod/" && $0.header("user-agent") == "Fixture/1" })
        #expect(requests.first?.target.contains("A%2BB") == true && requests.last?.target.contains("A%2BB") == true)
    }

    @Test func denialExplicitFormatAndNonCatalogDocumentsNeverNegotiate() async throws {
        for path in ["at/xml/", "at/json", "catalog.xml", "apijson.php", "catalog?at=json", "catalog?at=xml"] {
            let url = try #require(URL(string: "https://catalog.example.invalid/" + path))
            #expect(VodCMSClient.negotiatedJSONURL(url) == nil)
        }
        let server = try LoopbackHTTPServer { request in
            switch request.query["wd"] {
            case "denied": return .text(Self.xml, status: 403, type: "application/xml")
            case "xmlerror": return .text("<?xml version=\"1.0\"?><Error>Access denied</Error>", type: "application/xml")
            case "nestedError": return .text("<rss><list><error>Forbidden</error></list></rss>", type: "application/xml")
            case "html": return .text("<html>Sign in</html>", type: "text/html")
            case "xmlmime": return .text("<html>Sign in</html>", type: "application/xml")
            case "challenge": return .init(status: 200, headers: ["Content-Type":"application/xml", "WWW-Authenticate":"Basic realm=\"fixture\""], body: Data(Self.xml.utf8))
            default: return .json(["code":0, "msg":"Refused"])
            }
        }
        let base = try await server.start()
        defer { server.stop() }
        let source = VodSource(name: "Fixture", baseURL: base)
        let client = VodCMSClient()
        for wd in ["denied","xmlerror","nestedError","html","xmlmime","challenge","closed"] {
            do { _ = try await client.search(source: source, query: wd); Issue.record("Unexpected success") }
            catch { #expect(error is VodClientError) }
            #expect(server.requests.filter { $0.query["wd"] == wd }.count == 1)
        }
        #expect(!server.requests.contains { $0.query["at"] != nil })
    }

    @Test func secondResponseSharesByteBudgetAndDoesNotNegotiateAgain() async throws {
        let server = try LoopbackHTTPServer { _ in .text(Self.xml, type: "application/xml") }
        let base = try await server.start()
        defer { server.stop() }
        let source = VodSource(name: "Fixture", baseURL: base)
        let bounded = VodCMSClient(maxBytes: Self.xml.utf8.count + 8)
        await #expect(throws: VodClientError.tooLarge) { _ = try await bounded.search(source: source, query: "bytes") }
        let normal = VodCMSClient()
        await #expect(throws: VodClientError.unsupportedXML) { _ = try await normal.search(source: source, query: "again") }
        #expect(server.requests.filter { $0.query["wd"] == "bytes" }.count == 2)
        #expect(server.requests.filter { $0.query["wd"] == "again" }.count == 2)
    }

    @Test func generationChangeSuppressesNegotiatedRetry() async throws {
        let generation = OSAllocatedUnfairLock(initialState: UInt64(0))
        let server = try LoopbackHTTPServer { _ in
            generation.withLock { $0 += 1 }
            return .text(Self.xml, type: "application/xml")
        }
        let base = try await server.start()
        defer { server.stop() }
        var client = VodCMSClient()
        client.sourceEpoch = { generation.withLock { $0 } }
        let source = VodSource(name: "Fixture", baseURL: base)
        await #expect(throws: VodNetworkPolicyError.sourceChanged) { _ = try await client.search(source: source, query: "fixture") }
        #expect(server.requests.count == 1)
    }
}
