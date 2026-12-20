import Foundation
import Testing
@testable import Flayer

private final class CreatorURLFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, url.host == "offline.invalid" else {
            client?.urlProtocol(self,didFailWithError:URLError(.unsupportedURL)); return
        }
        let large = url.path == "/large", unchanged = request.value(forHTTPHeaderField:"If-None-Match") == "\"one\""
        let data = unchanged ? Data() : Data(CreatorExamples.rss.utf8)
        let r = HTTPURLResponse(url:url,statusCode:unchanged ? 304 : 200,httpVersion:"HTTP/1.1",
                                headerFields:["Content-Type":"application/xml","Content-Length":String(large ? CreatorFeedInput.maxBody+1 : data.count),"ETag":"\"one\""])!
        client?.urlProtocol(self,didReceive:r,cacheStoragePolicy:.notAllowed)
        if !data.isEmpty { client?.urlProtocol(self,didLoad:data) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
@Suite("CreatorFeedBindings") struct CreatorFeedBindingTests {
    @Test @MainActor func appDefaultsOffNoSourcesAndRevocationUsesNewEpoch() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("CreatorFeedPrefs-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let p = FlayerPreferencesStore(fileURL:dir.appendingPathComponent("preferences.json"))
        let service = p.creatorSubscriptions
        #expect(p.creatorGrant == nil); #expect(!p.value.allowsVod(.creatorSubscriptions))
        await #expect(throws:CreatorFeedError.disabled) { try await service.subscriptions() }
        #expect(!FileManager.default.fileExists(atPath:dir.path))
        try p.setVodFeature(.creatorSubscriptions,enabled:true)
        #expect(p.creatorGrant == nil) // separate master switch still off
        p.value.vodEnabled = true
        let before = try #require(p.creatorGrant)
        #expect(try await service.creators().isEmpty); #expect(try await service.subscriptions().isEmpty)
        let disk = dir.appendingPathComponent("CreatorSubscriptions-v1")
        #expect(!FileManager.default.fileExists(atPath:disk.path))
        p.value.vodEnabled = false; #expect(p.creatorGrant == nil)
        p.value.vodEnabled = true; #expect(p.creatorGrant != before)
        try p.setVodFeature(.creatorSubscriptions,enabled:false); #expect(p.creatorGrant == nil)
        let stored = try String(contentsOf:dir.appendingPathComponent("preferences.json"),encoding:.utf8)
        #expect(!stored.contains("https://offline.invalid")); #expect(!FileManager.default.fileExists(atPath:disk.path))
    }
    @Test func realBoundedHTTPDelegateAgainstURLProtocolOnly() async throws {
        let n = CreatorFeedHTTP(configuration:{ let c = URLSessionConfiguration.ephemeral; c.protocolClasses = [CreatorURLFixture.self]; return c })
        let idURL = URL(string:"https://offline.invalid/standard")!
        let first = try await n.fetch(.init(url:idURL))
        #expect(first.status == 200); #expect(first.etag == "\"one\"")
        #expect(try CreatorFeedXML.parse(first.data,source:first.finalURL).count == 2)
        var req = URLRequest(url:idURL); req.setValue("\"one\"",forHTTPHeaderField:"If-None-Match")
        let next = try await n.fetch(req); #expect(next.status == 304 && next.data.isEmpty)
        await #expect(throws:CreatorFeedError.tooLarge) { try await n.fetch(.init(url:URL(string:"https://offline.invalid/large")!)) }
    }
    @Test func directPlayerKindNeverPersistsOrInvokesPageRouting() {
        let u = URL(string:"https://media.invalid/clip.mp4?sig=synthetic")!
        let source = MediaSource(url:u, kind:.virtual,title:"test")
        #expect(MediaPersistence.source(source) == nil)
    }
}
