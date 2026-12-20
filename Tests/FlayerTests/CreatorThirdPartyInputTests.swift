import Foundation
import Testing
@testable import Flayer

@Suite("Explicit, unverified third-party feed input") struct CreatorThirdPartyInputTests {
    @Test func thirdPartyURLCanBeSavedWithoutPublisherApprovalAndLinksStayInert() async throws {
        let primary=URL(string:"https://syndication.invalid/feed?opaque=synthetic")!
        let xml="""
        <rss version="2.0"><channel><item><guid isPermaLink="false">n1</guid><title>Figure 1</title>
        <link>https://publisher.invalid/essay/1</link><enclosure url="https://assets.invalid/n1.mp4" type="video/mp4" length="4"/></item></channel></rss>
        """
        let net=CreatorMockHTTP([.init(status:200,data:Data(xml.utf8),finalURL:primary)])
        let store=CreatorSubscriptionStore(backing:CreatorTestBacking(),http:net,enabled:{1})
        let id=try await store.subscribe(primary.absoluteString,name:"My third-party feed")
        #expect(await net.requests.isEmpty)
        #expect(try await store.subscriptions().first?.provenance == .userProvidedUnverified)
        #expect(!(try await store.sourceStatus(id).recoveryEnabled))
        _=try await store.refresh(id)
        let row=try #require(try await store.items(for:id).first)
        #expect(row.hasMedia && row.canOpenOriginal)
        #expect(try await store.itemAction(feed:id,item:row.id,originalOnly:true) == .website(URL(string:"https://publisher.invalid/essay/1")!))
        #expect(try await store.itemAction(feed:id,item:row.id) == .media(URL(string:"https://assets.invalid/n1.mp4")!,title:"Figure 1",original:URL(string:"https://publisher.invalid/essay/1")!))
        #expect(try await store.sourceStatus(id).lastRoute == .directFeed)
        #expect(try await store.subscriptions().first?.provenance == .userProvidedUnverified)
        await #expect(throws:CreatorFeedError.authorizationRequired) {
            try await store.configureSource(id,enabled:true,authorizedPublicHomepage:"https://publisher.invalid/",confirmPublicPublisher:true)
        }
        let calls=await net.requests;#expect(calls.map(\.url)==[primary])
        #expect(calls.allSatisfy { $0.value(forHTTPHeaderField:"Authorization")==nil && $0.value(forHTTPHeaderField:"Cookie")==nil && $0.value(forHTTPHeaderField:"Referer")==nil })
    }
    @Test func opaqueOrNonFeedResponseDoesNotChangeTrustCacheOrContactThePublisher() async throws {
        let url=URL(string:"https://bridge.invalid/stream")!, db=CreatorTestBacking()
        let old=CreatorFeedHTTPReply(status:200,data:Data(CreatorExamples.atom.utf8),finalURL:url,mime:"application/atom+xml")
        let unsupported=CreatorFeedHTTPReply(status:200,data:Data(#"{"items":[],"not_a_feed":true}"#.utf8),finalURL:url,mime:"application/json")
        let login=CreatorFeedHTTPReply(status:200,data:Data("<html><body>Not a feed</body></html>".utf8),finalURL:url,mime:"text/html")
        let net=CreatorMockHTTP([old,unsupported,login]), store=CreatorSubscriptionStore(backing:db,http:net,enabled:{1})
        let id=try await store.subscribe(url.absoluteString);_=try await store.refresh(id)
        let rows=try await store.items(for:id)
        for _ in 0..<2 { await #expect(throws:CreatorFeedError.unsupportedFeed) { try await store.refresh(id) } }
        #expect(try await store.items(for:id)==rows);#expect(try await store.sourceStatus(id).lastError == .unsupportedFeed)
        let restored=CreatorSubscriptionStore(backing:db,http:net,enabled:{1})
        #expect(try await restored.subscriptions().first?.provenance == .userProvidedUnverified)
        #expect(try await restored.items(for:id)==rows)
        #expect(await net.requests.compactMap(\.url) == [url,url,url])
    }
}
