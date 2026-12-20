import Foundation

enum CreatorPublicRecovery {
    typealias Check = @Sendable () async throws -> Void
    struct Result: Sendable { let items:[CreatorFeedItem], route:CreatorPublicationRoute, endpoint:URL }
    static func enforce(_ r:CreatorFeedHTTPReply, now:Date) throws {
        if r.status == 429 || (r.status == 503 && r.retryAfter != nil) { throw CreatorSourceFault(.rateLimited,retry:CreatorSourceAdapters.retryAfter(r.retryAfter,now:now)) }
        if r.authRequired || [401,402,403,407,451].contains(r.status) { throw CreatorFeedError.accessDenied }
        if CreatorPublicURL.forbids(r.robots) { throw CreatorFeedError.robotsDenied }
        if (300...399).contains(r.status) && r.status != 304 { throw CreatorFeedError.redirect }
    }
    static func run(home:URL, primary:URL, usePageIndex:Bool, transport:any CreatorPublicFetching,
                    now:@Sendable () -> Date, check:Check) async throws -> Result {
        guard let home=CreatorPublicURL.clean(home.absoluteString,origin:primary),
              CreatorPublicURL.clean(primary.absoluteString) != nil,
              var origin=URLComponents(url:home,resolvingAgainstBaseURL:false) else { throw CreatorFeedError.authorizationRequired }
        origin.path="/robots.txt"; origin.query=nil;origin.fragment=nil
        guard let robotsURL=origin.url else { throw CreatorFeedError.authorizationRequired }
        func read(_ u:URL,_ cap:Int) async throws -> CreatorFeedHTTPReply {
            try Task.checkCancellation();try await check();try Task.checkCancellation()
            let r=try await transport.get(u,cap:cap)
            try Task.checkCancellation();try await check()
            guard r.finalURL==u, r.data.count<=cap else { throw CreatorFeedError.invalidResponse }
            try enforce(r,now:now());return r
        }
        // Three extra GETs at most: policy, declared home, one expressly advertised same-origin feed.
        let policy=try await read(robotsURL,512*1024), robots:CreatorRobots
        switch policy.status {
        case 404,410: robots=try CreatorRobots(Data())
        case 200:
            guard CreatorPublicURL.mime(policy.mime)=="text/plain" else { throw CreatorFeedError.robotsDenied }
            robots=try CreatorRobots(policy.data)
        default: throw CreatorFeedError.robotsDenied
        }
        guard robots.permits(home) else { throw CreatorFeedError.robotsDenied }
        let r=try await read(home,CreatorPublisherPage.cap)
        guard r.status==200 else {
            if [404,410].contains(r.status) { throw CreatorFeedError.missing };throw CreatorFeedError.httpFailure
        }
        guard ["text/html","application/xhtml+xml"].contains(CreatorPublicURL.mime(r.mime)) else { throw CreatorFeedError.unsupportedFeed }
        let page=try CreatorPublisherPage(data:r.data,page:home,readIndex:usePageIndex)
        if let candidate=page.alternate, CreatorFeedInput.addressKey(candidate) != CreatorFeedInput.addressKey(primary),
           CreatorFeedInput.addressKey(candidate) != CreatorFeedInput.addressKey(home) {
            guard robots.permits(candidate) else { throw CreatorFeedError.robotsDenied }
            let alt=try await read(candidate,CreatorFeedInput.maxBody)
            switch alt.status {
            case 200:
                let mime=CreatorPublicURL.mime(alt.mime)
                if ["application/feed+json","application/json","application/rss+xml","application/atom+xml","application/xml","text/xml"].contains(mime) {
                    do { return .init(items:try CreatorSourceAdapters.parse(alt.data,at:candidate),route:.advertisedFeed,endpoint:candidate) }
                    catch CreatorFeedError.unsupportedFeed { break }
                } else if ["text/html","application/xhtml+xml"].contains(mime) {
                    // A login/deny/challenge page is not a reason to use another representation.
                    _ = try CreatorPublisherPage(data:alt.data,page:candidate,readIndex:false)
                } else { throw CreatorFeedError.unsupportedFeed }
            case 404,410: break
            default: throw CreatorFeedError.httpFailure
            }
        }
        guard usePageIndex, !page.items.isEmpty else { throw CreatorFeedError.unsupportedFeed }
        return .init(items:page.items,route:.publicPageIndex,endpoint:home)
    }
}
