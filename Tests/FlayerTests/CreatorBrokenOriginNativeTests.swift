import Foundation
import Testing
@testable import Flayer

#if DEBUG
// Only these two explicitly simulated origins are mapped onto the fixture's already-bound port.
// The difficult path (including the OLD endpoint's 410) crosses real TCP, not a canned primary response.
private struct ThirdPartyPrimaryHTTP:CreatorFeedFetching {
    let base:URL
    func fetch(_ q:URLRequest) async throws->CreatorFeedHTTPReply {
        guard let logical=q.url, logical.host=="lab-publisher.invalid", logical.scheme=="https",
              logical.query==nil,logical.path=="/old.xml" else { throw CreatorFeedError.authorizationRequired }
        var real=q;real.url=base.appendingPathComponent("old.xml")
        let r=try await CreatorFeedHTTP().fetch(real)
        return .init(status:r.status,data:r.data,finalURL:logical,etag:r.etag,modified:r.modified,mime:r.mime,retryAfter:r.retryAfter,robots:r.robots,authRequired:r.authRequired)
    }
}
private struct ThirdPartyPublisherHTTP:CreatorPublicFetching {
    let base:URL
    func get(_ u:URL,cap:Int) async throws->CreatorFeedHTTPReply {
        guard u.host=="lab-publisher.invalid",u.scheme=="https",u.query==nil,["/robots.txt","/journal","/new.xml"].contains(u.path)
        else { throw CreatorFeedError.authorizationRequired }
        let r=try await CreatorPublicHTTP(loopbackFixture:base).get(base.appendingPathComponent(String(u.path.dropFirst())),cap:cap)
        return .init(status:r.status,data:r.data,finalURL:u,mime:r.mime,retryAfter:r.retryAfter,robots:r.robots,authRequired:r.authRequired)
    }
}
@Suite("Broken subscription on a controlled HTTP origin") struct CreatorBrokenOriginNativeTests {
    @Test func healthyThen410ReadsOnlyAuthorizedMetadataForAlternateAndStructuredPage() async throws {
        let xml="<rss version='2.0'><channel><item><guid isPermaLink='false'>1</guid><title>Old issue</title><link>https://lab-publisher.invalid/old-issue</link></item></channel></rss>"
        let replacement="""
        <feed xmlns="http://www.w3.org/2005/Atom"><entry><id>1</id><title>New issue</title>
        <link href="https://lab-publisher.invalid/new-issue"/><link rel="enclosure" type="video/mp4" href="https://assets.invalid/a.mp4"/></entry></feed>
        """
        let alt="<html><head><link rel='alternate' type='application/atom+xml' href='/new.xml'></head></html>"
        let index=#"<html><head><script type="application/ld+json">{"@context":"https://schema.org","@type":"Article","headline":"Indexed","url":"https://lab-publisher.invalid/note"}</script></head></html>"#
        let logical=URL(string:"https://lab-publisher.invalid/old.xml")!, home="https://lab-publisher.invalid/journal"
        let server=try LoopbackHTTPServer { _ in .notFound };let base=try await server.start();defer{server.stop()}
        for (body,route) in [(alt,CreatorPublicationRoute.advertisedFeed),(index,.publicPageIndex)] {
            server.clearRequests();server.setRoute { r in r.path=="/old.xml" ? .text(xml,type:"application/rss+xml") : .notFound }
            let s=CreatorSubscriptionStore(backing:CreatorTestBacking(),http:ThirdPartyPrimaryHTTP(base:base),publicHTTP:ThirdPartyPublisherHTTP(base:base),enabled:{1})
            let id=try await s.subscribe(logical.absoluteString)
            try await s.configureSource(id,enabled:true,authorizedPublicHomepage:home,confirmPublicPublisher:true,usePageIndex:route == .publicPageIndex)
            #expect(server.requests.isEmpty);_=try await s.refresh(id)
            let old=try #require(try await s.items(for:id).first);try await s.setItemRead(true,feed:id,item:old.id)
            server.setRoute { r in
                switch r.path {
                case "/old.xml":return .init(status:410)
                case "/robots.txt":return .text("User-agent: FlayerFeed\nAllow: /\n",type:"text/plain")
                case "/journal":return .text(body,type:"text/html")
                case "/new.xml":return .text(replacement,type:"application/atom+xml")
                default:return .notFound
                }
            }
            if route == .advertisedFeed {
                await #expect(throws:CreatorFeedError.reviewCandidate) { try await s.refresh(id) }
                #expect(try await s.items(for:id).count==1);let staged=try #require(try await s.replacementCandidate(for:id))
                _=try await s.confirmReplacement(feed:id,candidate:staged.id)
            } else { _=try await s.refresh(id) }
            let rows=try await s.items(for:id)
            #expect(rows.count==2 && rows.contains(where: { $0.id==old.id && $0.isRead }))
            #expect(try await s.sourceStatus(id).lastRoute==route)
            let expected=["/old.xml","/old.xml","/robots.txt","/journal"] + (route == .advertisedFeed ? ["/new.xml"] : [])
            #expect(server.requests.map(\.path)==expected)
            #expect(server.requests.allSatisfy { $0.method=="GET" && $0.header("cookie")==nil && $0.header("authorization")==nil && $0.header("referer")==nil })
        }
    }
}
#endif
