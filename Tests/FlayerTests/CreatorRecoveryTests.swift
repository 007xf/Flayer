import Foundation
import Testing
@testable import Flayer

private final class RecoveryClock: @unchecked Sendable {
    private let lock=NSLock(); private var date=Date(timeIntervalSince1970:1_700_000_000)
    func now()->Date { lock.withLock { date } }
    func add(_ n:TimeInterval){ lock.withLock { date=date.addingTimeInterval(n) } }
}
private actor RecoveryOrigin: CreatorPublicFetching {
    var paths:[String]=[], queue:[CreatorFeedHTTPReply]
    init(_ queue:[CreatorFeedHTTPReply]=[]) { self.queue=queue }
    func get(_ u:URL,cap:Int) throws -> CreatorFeedHTTPReply {
        paths.append(u.path)
        guard !queue.isEmpty else { throw CreatorFeedError.offline }
        let r=queue.removeFirst();guard r.finalURL==u else { throw CreatorFeedError.invalidResponse };return r
    }
}
private actor FixedPrimary: CreatorFeedFetching {
    let error:CreatorFeedError
    init(_ e:CreatorFeedError) { error=e }
    func fetch(_ r:URLRequest) throws -> CreatorFeedHTTPReply { throw error }
}
private actor PausedPublisher: CreatorPublicFetching {
    var paths:[String]=[];var parked:CheckedContinuation<CreatorFeedHTTPReply,Never>?, signalling:CheckedContinuation<Void,Never>?
    func get(_ u:URL,cap:Int) async -> CreatorFeedHTTPReply {
        paths.append(u.path)
        return await withCheckedContinuation { c in parked=c;signalling?.resume();signalling=nil }
    }
    func waitStarted() async { if parked==nil { await withCheckedContinuation { signalling=$0 } } }
    func finish(_ r:CreatorFeedHTTPReply) { parked?.resume(returning:r);parked=nil }
}
private enum R {
    static let host=URL(string:"https://publisher.invalid")!, primary=host.appendingPathComponent("old"), home=host.appendingPathComponent("publication")
    static let json=#"{"version":"https://jsonfeed.org/version/1.1","title":"Journal","items":[{"id":"episode-1","title":"Episode","content_html":"<b>untrusted body</b>","url":"https://publisher.invalid/article","attachments":[{"url":"https://asset.invalid/data","mime_type":"video/mp4"}]},{"id":"notes","content_text":"body","url":"https://publisher.invalid/notes"},{"id":"notes","content_text":"repeat","url":"https://publisher.invalid/duplicate"}]}"#
    static let page="<html><head><link rel='alternate' type='application/feed+json' href='/feed.json'></head><body></body></html>"
    static let ld=#"{"@context":"https://schema.org","@type":"ItemList","itemListElement":[{"@type":"ListItem","item":{"@type":"Article","headline":"Public note","url":"/note","articleBody":"NEVER COPY"}},{"@type":"Article","headline":"Other origin","url":"https://other.invalid/item"},{"@type":"ListItem","name":"Ignored JS","url":"javascript:void(0)"}]}"#
    static let index="<html><head><script type='application/ld+json'>"+ld+"</script></head><body><a href='/not-an-item'>Nothing to follow</a></body></html>"
    static func reply(_ path:String="/old",_ body:String="",_ status:Int=200,_ mime:String="application/rss+xml",retry:String?=nil,robots:String?=nil,auth:Bool=false)->CreatorFeedHTTPReply {
        .init(status:status,data:Data(body.utf8),finalURL:URL(string:path,relativeTo:host)!.absoluteURL,mime:mime,retryAfter:retry,robots:robots,authRequired:auth)
    }
    static var allow:CreatorFeedHTTPReply { reply("/robots.txt","User-agent: *\nAllow: /\n",200,"text/plain") }
    static var gone:CreatorFeedHTTPReply { reply("/old","",410) }
    static var missing:CreatorFeedHTTPReply { reply("/old","",404) }
    static func prefs(_ s:CreatorSubscriptionStore,_ id:UUID,_ index:Bool=false) async throws {
        try await s.configureSource(id,enabled:true,authorizedPublicHomepage:home.absoluteString,confirmPublicPublisher:true,usePageIndex:index)
    }
}
@Suite("Authorized publisher metadata recovery") struct CreatorRecoveryTests {
    @Test func changingAddressKeepsTheReadWindowAndMergesWithoutReplayingOffscreenIDs() async throws {
        let cap = CreatorFeedInput.maxRemembered
        func page(_ rows: [Int]) -> String {
            let xml = rows.map { n in
                "<item><guid isPermaLink='false'>row-\(n)</guid><title>Row \(n)</title><link>/post/\(n)</link></item>"
            }.joined()
            return "<rss><channel>\(xml)</channel></rss>"
        }
        let db = CreatorTestBacking(), publisher = RecoveryOrigin()
        var old = R.reply("/old", page(Array(0...cap)))
        old.etag = "old-tag"
        old.modified = "Mon, 01 Jan 2024 00:00:00 GMT"
        let http = CreatorMockHTTP([old, R.reply("/new", page([0, cap, cap + 1]))])
        func make() -> CreatorSubscriptionStore {
            CreatorSubscriptionStore(backing: db, http: http, publicHTTP: publisher, enabled: { 1 })
        }
        let store = make()
        _ = try await store.subscribe("https://before.invalid/feed")
        let id = try await store.subscribe(R.primary.absoluteString, name: "My Feed")
        _ = try await store.subscribe("https://after.invalid/feed")
        _ = try await store.refresh(id)
        let current = try await store.feedAddress(for: id)
        let records = try await store.subscriptions()
        let first = try await store.items(for: id)
        try #require(first.count == cap)
        for row in first.prefix(2) { try await store.setItemRead(true, feed: id, item: row.id) }
        let read = try await store.items(for: id)
        let before = db.io[1]
        let new = R.host.appendingPathComponent("new")
        try await store.changeAddress(of: id, to: new.absoluteString, expecting: current)
        #expect(db.io[1] == before + 1)
        #expect(await http.requests.count == 1)
        #expect(await publisher.paths.isEmpty)
        let cold = make()
        #expect(try await cold.feedAddress(for: id) == new)
        #expect(try await cold.subscriptions() == records)
        #expect(try await cold.items(for: id) == read)
        #expect(try await cold.refresh(id) == .init(notModified: false, inserted: 1, total: cap))
        let items = try await cold.items(for: id)
        #expect(items.first?.title == "Row \(cap + 1)")
        #expect(items.dropFirst().map(\.id) == Array(read.dropLast()).map(\.id))
        #expect(items.filter(\.isRead).map(\.id) == Array(first.prefix(2)).map(\.id))
        #expect(!items.contains(where: { $0.title == "Row \(cap)" }))
        let requests = await http.requests
        let request = try #require(requests.last)
        #expect(requests.count == 2 && request.url == new)
        #expect(request.value(forHTTPHeaderField: "If-None-Match") == nil)
        #expect(request.value(forHTTPHeaderField: "If-Modified-Since") == nil)
        // A caller explicitly replacing a subscription still gets a new, empty record.
        _ = try await cold.subscribe(R.primary.absoluteString, name: "Replacement", replacing: id)
        #expect(try await cold.items(for: id).isEmpty)
    }

    @Test func changingAddressInvalidatesOldApprovalStagingHistoryAndDirectVerification() async throws {
        let db = CreatorTestBacking(), clock = RecoveryClock()
        func advertised(_ path: String) -> [CreatorFeedHTTPReply] {
            let page = "<html><head><link rel='alternate' type='application/rss+xml' href='\(path)'></head></html>"
            return [R.allow, R.reply("/publication", page, 200, "text/html"), R.reply(path, CreatorExamples.rss)]
        }
        let publisher = RecoveryOrigin(advertised("/a.xml") + advertised("/b.xml"))
        let http = CreatorMockHTTP([R.gone, R.reply("/old", CreatorExamples.rss), R.missing, R.missing,
                                    R.reply("/new", R.page, 200, "text/html")])
        let store = CreatorSubscriptionStore(backing: db, http: http, publicHTTP: publisher, now: { clock.now() }, enabled: { 1 })
        let id = try await store.subscribe(R.primary.absoluteString)
        try await R.prefs(store, id, true)
        await #expect(throws: CreatorFeedError.reviewCandidate) { try await store.refresh(id) }
        let candidate = try #require(try await store.replacementCandidate(for: id))
        _ = try await store.confirmReplacement(feed: id, candidate: candidate.id)
        _ = try await store.refresh(id)
        clock.add(3601)
        await #expect(throws: CreatorFeedError.missing) { try await store.refresh(id) }
        clock.add(301)
        await #expect(throws: CreatorFeedError.reviewCandidate) { try await store.refresh(id) }
        struct Snapshot: Decodable { let feeds: [CreatorSubscriptionStore.Feed] }
        func persisted() throws -> CreatorSubscriptionStore.Feed {
            guard let data = try db.load() else { throw CreatorFeedError.storage }
            let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
            guard let feed = snapshot.feeds.first else { throw CreatorFeedError.storage }
            return feed
        }
        let old = try persisted()
        let preview = try #require(old.staged)
        #expect(old.approvedReplacement == candidate.address && old.verifiedDirect == true)
        #expect(old.health?.missingSince != nil && old.health?.nextRecovery != nil && old.health?.lastError == .reviewCandidate)
        let before = try await store.items(for: id)
        try await store.changeAddress(of: id, to: "https://publisher.invalid/new", expecting: R.primary)
        let changed = try persisted()
        #expect(changed.approvedReplacement == nil && changed.staged == nil)
        #expect(changed.health == nil && changed.verifiedDirect == false)
        #expect(changed.observedIDs == old.observedIDs)
        #expect(try await store.items(for: id) == before)
        #expect(try await store.authorizedRecoveryHomepage(for: id) == R.home)
        #expect(try await store.sourceStatus(id).pageIndexEnabled)
        await #expect(throws: CreatorFeedError.stale) { try await store.confirmReplacement(feed: id, candidate: preview.id) }
        await #expect(throws: CreatorFeedError.unsupportedFeed) { try await store.refresh(id) }
        #expect(await publisher.paths.count == 6)
        #expect(try await store.items(for: id) == before)
    }

    @Test func addressEditKeepsBackoffByHostButPublicAuthorityOnlyByOrigin() async throws {
        let cases = [
            ("https://PUBLISHER.invalid:443/new?format=rss", true, true),
            ("https://publisher.invalid:8443/new", true, false),
            ("http://publisher.invalid/new", true, false),
            ("https://child.publisher.invalid/new", false, false),
            ("https://other.invalid/new", false, false)
        ]
        for (address, sameHost, sameOrigin) in cases {
            let db = CreatorTestBacking(), clock = RecoveryClock(), publisher = RecoveryOrigin()
            let http = CreatorMockHTTP([R.reply("/old", "", 429, retry: "600")])
            func make() -> CreatorSubscriptionStore {
                CreatorSubscriptionStore(backing: db, http: http, publicHTTP: publisher, now: { clock.now() }, enabled: { 1 })
            }
            let store = make()
            let id = try await store.subscribe(R.primary.absoluteString)
            try await R.prefs(store, id, true)
            await #expect(throws: CreatorFeedError.rateLimited) { try await store.refresh(id) }
            let until = try #require(try await store.sourceStatus(id).rateLimitedUntil)
            try await store.configureSource(id, enabled: false, authorizedPublicHomepage: R.home.absoluteString,
                                            confirmPublicPublisher: true, usePageIndex: true)
            try await store.changeAddress(of: id, to: address, expecting: R.primary)
            let cold = make()
            let status = try await cold.sourceStatus(id)
            #expect(!status.enabled && status.lastError == nil)
            #expect(status.rateLimitedUntil == (sameHost ? until : nil))
            #expect(status.recoveryEnabled == sameOrigin && status.pageIndexEnabled == sameOrigin)
            #expect(try await cold.authorizedRecoveryHomepage(for: id) == (sameOrigin ? R.home : nil))
            await #expect(throws: CreatorFeedError.sourceDisabled) { try await cold.refresh(id) }
            if !sameOrigin {
                let current = try await cold.feedAddress(for: id)
                try await cold.changeAddress(of: id, to: R.primary.absoluteString, expecting: current)
                #expect(try await cold.authorizedRecoveryHomepage(for: id) == nil)
                #expect(!(try await cold.sourceStatus(id).pageIndexEnabled))
            }
            #expect(await http.requests.count == 1)
            #expect(await publisher.paths.isEmpty)
        }
    }

    @Test func staleInvalidDuplicateAndSpellingOnlyAddressEditsDoNotWriteOrFetch() async throws {
        let db = CreatorTestBacking(), http = CreatorMockHTTP(), publisher = RecoveryOrigin()
        let off = CreatorSubscriptionStore(backing: db, http: http, publicHTTP: publisher)
        await #expect(throws: CreatorFeedError.disabled) {
            try await off.changeAddress(of: UUID(), to: "bad", expecting: R.primary)
        }
        #expect(db.io == [0, 0])
        let store = CreatorSubscriptionStore(backing: db, http: http, publicHTTP: publisher, enabled: { 1 })
        let id = try await store.subscribe(R.primary.absoluteString)
        _ = try await store.subscribe("https://other.invalid/feed")
        try await R.prefs(store, id, true)
        let current = try await store.feedAddress(for: id)
        let original = try db.load()
        let writes = db.io[1]
        try await store.changeAddress(of: id, to: "  https://PUBLISHER.invalid:443/old#top  ", expecting: current)
        await #expect(throws: CreatorFeedError.invalidURL) {
            try await store.changeAddress(of: id, to: "https://user@publisher.invalid/feed", expecting: current)
        }
        await #expect(throws: CreatorFeedError.duplicate) {
            try await store.changeAddress(of: id, to: "https://OTHER.invalid:443/feed#alias", expecting: current)
        }
        await #expect(throws: CreatorFeedError.notFound) {
            try await store.changeAddress(of: UUID(), to: "https://publisher.invalid/new", expecting: current)
        }
        #expect(try db.load() == original)
        #expect(db.io[1] == writes)
        let new = R.host.appendingPathComponent("new")
        try await store.changeAddress(of: id, to: new.absoluteString, expecting: current)
        await #expect(throws: CreatorFeedError.stale) {
            try await store.changeAddress(of: id, to: current.absoluteString, expecting: current)
        }
        #expect(try await store.feedAddress(for: id) == new)
        #expect(db.io[1] == writes + 1)
        #expect(await http.requests.isEmpty)
        #expect(await publisher.paths.isEmpty)
    }

    @Test func failedAddressSaveKeepsTheEncryptedShelfAndActorSnapshot() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("creator-address")
        defer { try? FileManager.default.removeItem(at: folder) }
        let key = CreatorTestKey()
        let disk = EncryptedCreatorShelf(directory: folder, key: key)
        let http = CreatorMockHTTP([R.reply("/old", CreatorExamples.rss)]), publisher = RecoveryOrigin()
        let store = CreatorSubscriptionStore(backing: disk, http: http, publicHTTP: publisher, enabled: { 1 })
        let id = try await store.subscribe(R.primary.absoluteString)
        try await R.prefs(store, id, true)
        _ = try await store.refresh(id)
        let row = try #require(try await store.items(for: id).first)
        try await store.setItemRead(true, feed: id, item: row.id)
        let saved = try await store.items(for: id)
        let file = folder.appendingPathComponent("catalog.sealed")
        let bytes = try Data(contentsOf: file)
        let originalKey = try #require(try key.read())
        key.forget()
        await #expect(throws: CreatorFeedError.storage) {
            try await store.changeAddress(of: id, to: "https://other.invalid/new", expecting: R.primary)
        }
        #expect(try Data(contentsOf: file) == bytes)
        #expect(try await store.feedAddress(for: id) == R.primary)
        #expect(try await store.items(for: id) == saved)
        #expect(try await store.authorizedRecoveryHomepage(for: id) == R.home)
        try key.write(originalKey)
        let cold = CreatorSubscriptionStore(backing: disk, http: http, publicHTTP: publisher, enabled: { 1 })
        #expect(try await cold.feedAddress(for: id) == R.primary)
        #expect(try await cold.items(for: id) == saved)
        #expect(try await cold.authorizedRecoveryHomepage(for: id) == R.home)
        #expect(await http.requests.count == 1)
        #expect(await publisher.paths.isEmpty)
    }

    @Test func returningToTheOriginalAddressCannotReviveItsCancelledRefresh() async throws {
        let db = CreatorTestBacking(), http = CreatorPauseHTTP(), publisher = RecoveryOrigin()
        let store = CreatorSubscriptionStore(backing: db, http: http, publicHTTP: publisher, enabled: { 1 })
        let id = try await store.subscribe(R.primary.absoluteString)
        let task = Task { try await store.refresh(id) }
        await http.waitStarted()
        let new = R.host.appendingPathComponent("new")
        try await store.changeAddress(of: id, to: new.absoluteString, expecting: R.primary)
        try await store.changeAddress(of: id, to: R.primary.absoluteString, expecting: new)
        let before = db.io[1]
        await http.finish(R.reply("/old", CreatorExamples.rss))
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(db.io[1] == before)
        #expect(try await store.items(for: id).isEmpty)
        #expect(try await store.sourceStatus(id).lastError == nil)
    }

    @Test func jsonFeedUsesPublishedIDOriginalAndTypedAttachmentsWithoutRetainingHTML() throws {
        let entries=try CreatorSourceAdapters.parse(Data(R.json.utf8),at:R.primary)
        #expect(entries.map(\.title)==["Episode","无标题"]);#expect(entries.first?.media?.host=="asset.invalid")
        #expect(entries.first?.original?.path=="/article");#expect(entries.last?.media==nil)
        let rss=try CreatorFeedXML.parse(Data(CreatorExamples.rss.utf8),source:R.primary)
        #expect(entries[0].id==rss[0].id)
        #expect(!(try String(decoding:JSONEncoder().encode(entries),as:UTF8.self)).contains("untrusted body"))
        let old=R.json.replacingOccurrences(of:"version/1.1",with:"version/1")
        #expect(try CreatorSourceAdapters.parse(Data(old.utf8),at:R.primary).count==2)
        #expect(throws:CreatorFeedError.unsupportedFeed) { try CreatorSourceAdapters.parse(Data("{}".utf8),at:R.primary) }
        #expect(throws:CreatorFeedError.tooLarge) { try CreatorSourceAdapters.object(Data(String(repeating:"[",count:45).utf8),cap:500) }
    }
    @Test func oneFailedSourceDoesNotChangeReadStateOrBlockAnother() async throws {
        let db=CreatorTestBacking(), pub=PausedPublisher(), bURL=R.host.appendingPathComponent("other")
        let http=CreatorMockHTTP([R.reply("/old",R.json),R.gone,R.reply("/other",R.json)])
        let store=CreatorSubscriptionStore(backing:db,http:http,publicHTTP:pub,enabled:{1})
        let a=try await store.subscribe(R.primary.absoluteString), b=try await store.subscribe(bURL.absoluteString)
        try await R.prefs(store,a);_=try await store.refresh(a)
        let row=try #require(try await store.items(for:a).first);try await store.setItemRead(true,feed:a,item:row.id)
        let pending=Task { try await store.refresh(a) };await pub.waitStarted()
        _=try await store.refresh(b);#expect(try await store.sourceStatus(b).lastRoute == .directFeed)
        let sameID=try #require(try await store.items(for:b).first);#expect(sameID.id==row.id && !sameID.isRead)
        await pub.finish(R.reply("/robots.txt","",403))
        do { _=try await pending.value;Issue.record("a denied source must not succeed") } catch { #expect((error as? CreatorFeedError) == .accessDenied) }
        #expect(try await store.items(for:a).first?.isRead==true);#expect(try await store.sourceStatus(b).lastError==nil)
    }
    @Test func approvedReplacementIsAutomaticNextTimeButAnotherSectionsSameGUIDNeedsFreshConsent() async throws {
        let clock=RecoveryClock(), db=CreatorTestBacking()
        let section=R.page.replacingOccurrences(of:"/feed.json",with:"/another.json")
        let pub=RecoveryOrigin([R.allow,R.reply("/publication",R.page,200,"text/html"),R.reply("/feed.json",R.json,200,"application/feed+json"),
                 R.allow,R.reply("/publication",R.page,200,"text/html"),R.reply("/feed.json",R.json,200,"application/feed+json"),
                 R.allow,R.reply("/publication",section,200,"text/html"),R.reply("/another.json",R.json,200,"application/feed+json")])
        let s=CreatorSubscriptionStore(backing:db,http:CreatorMockHTTP([R.gone,R.gone,R.gone]),publicHTTP:pub,now:{clock.now()},enabled:{1})
        let id=try await s.subscribe(R.primary.absoluteString);try await R.prefs(s,id)
        await #expect(throws:CreatorFeedError.reviewCandidate) { try await s.refresh(id) }
        let first=try #require(try await s.replacementCandidate(for:id));_=try await s.confirmReplacement(feed:id,candidate:first.id)
        let rows=try await s.items(for:id);try await s.setItemRead(true,feed:id,item:rows[0].id)
        clock.add(3601);#expect(try await s.refresh(id).inserted==0);#expect(try await s.items(for:id).first?.isRead==true)
        clock.add(3601);await #expect(throws:CreatorFeedError.reviewCandidate) { try await s.refresh(id) }
        #expect(try await s.items(for:id).count==2);let second=try #require(try await s.replacementCandidate(for:id));#expect(first.address != second.address)
        _=try await s.confirmReplacement(feed:id,candidate:second.id);let all=try await s.items(for:id)
        #expect(all.count==4 && Set(all.map(\.id)).count==4 && all.filter(\.isRead).count==1)
    }
    @Test func perSourceIsOffForRecoveryUntilExplicitAuthorizationAndQuerySecretsNeverLeak() async throws {
        let http=CreatorMockHTTP([R.gone]), pub=RecoveryOrigin()
        let s=CreatorSubscriptionStore(backing:CreatorTestBacking(),http:http,publicHTTP:pub,enabled:{1})
        let id=try await s.subscribe(R.primary.absoluteString), other=try await s.subscribe(CreatorExamples.feed.absoluteString)
        #expect(!(try await s.sourceStatus(id).recoveryEnabled));#expect(await http.requests.isEmpty)
        await #expect(throws:CreatorFeedError.missing) { try await s.refresh(id) }
        for raw in ["https://other.invalid/","http://publisher.invalid/home","https://publisher.invalid/h?api_key=test","https://publisher.invalid/h#f","https://127.0.0.1/private"] {
            await #expect(throws:CreatorFeedError.authorizationRequired) { try await s.configureSource(id,enabled:true,authorizedPublicHomepage:raw,confirmPublicPublisher:true) }
        }
        await #expect(throws:CreatorFeedError.authorizationRequired) { try await s.configureSource(id,enabled:true,authorizedPublicHomepage:R.home.absoluteString) }
        await #expect(throws:CreatorFeedError.authorizationRequired) { try await s.configureSource(other,enabled:true,authorizedPublicHomepage:"https://feed.invalid/",confirmPublicPublisher:true) }
        try await R.prefs(s,id);try await s.configureSource(other,enabled:false)
        await #expect(throws:CreatorFeedError.sourceDisabled) { try await s.refresh(other) }
        #expect(try await s.sourceStatus(id).enabled);#expect(!(try await s.sourceStatus(other).enabled))
        #expect(await pub.paths.isEmpty);#expect(await http.requests.count==1)
    }
    @Test func advertisedFeedRecoveryGetsOnlyThreeMetadataDocumentsThenNoAutomaticPlaybackOrValidators() async throws {
        let db=CreatorTestBacking(), pub=RecoveryOrigin([R.allow,R.reply("/publication",R.page,200,"text/html"),R.reply("/feed.json",R.json,200,"application/feed+json")])
        var primary=R.reply("/old",CreatorExamples.rss);primary.etag="private-validator"
        let http=CreatorMockHTTP([primary,R.gone,R.reply("/old",R.json,200,"application/feed+json")])
        let s=CreatorSubscriptionStore(backing:db,http:http,publicHTTP:pub,enabled:{1})
        let id=try await s.subscribe(R.primary.absoluteString);try await R.prefs(s,id)
        _=try await s.refresh(id);let old=try await s.items(for:id)
        try await s.setItemRead(true,feed:id,item:old[0].id)
        await #expect(throws:CreatorFeedError.reviewCandidate) { try await s.refresh(id) }
        let staged=try #require(try await s.replacementCandidate(for:id));#expect(staged.address.path=="/feed.json" && staged.itemCount==2)
        #expect(try await s.items(for:id).count==2);await #expect(throws:CreatorFeedError.stale) { try await s.confirmReplacement(feed:id,candidate:UUID()) }
        _=try await s.confirmReplacement(feed:id,candidate:staged.id);let h=try await s.sourceStatus(id)
        #expect(h.lastRoute == .advertisedFeed && h.cachedItems==4)
        #expect(try await s.items(for:id).contains(where:{ $0.id==old[0].id && $0.isRead && $0.title==old[0].title }))
        #expect(try await s.items(for:id).contains(where:{ $0.id != old[0].id && !$0.isRead && $0.title=="Episode" }))
        #expect(await pub.paths==["/robots.txt","/publication","/feed.json"])
        let entry=try #require(try await s.items(for:id).first(where:{$0.title=="Episode"}))
        #expect(try await s.itemAction(feed:id,item:entry.id) == .media(URL(string:"https://asset.invalid/data")!,title:"Episode",original:URL(string:"https://publisher.invalid/article")))
        _=try await s.refresh(id);let req=await http.requests
        #expect(req[1].value(forHTTPHeaderField:"If-None-Match")=="private-validator")
        #expect(req[2].value(forHTTPHeaderField:"If-None-Match")==nil);#expect(req[0].value(forHTTPHeaderField:"Accept")?.contains("application/feed+json")==true)
        let restored=CreatorSubscriptionStore(backing:db,http:http,publicHTTP:pub,enabled:{1});#expect(try await restored.sourceStatus(id).lastRoute == .directFeed)
    }
    @Test func missingMustBeStableAcrossTimeAndRecoveryBudgetPersistsAcrossReopen() async throws {
        let clock=RecoveryClock(), db=CreatorTestBacking(), pub=RecoveryOrigin([R.allow,R.reply("/publication",R.index,200,"text/html")])
        let http=CreatorMockHTTP([R.missing,R.missing,R.missing,R.missing])
        let make={ CreatorSubscriptionStore(backing:db,http:http,publicHTTP:pub,now:{clock.now()},enabled:{1}) }
        let s=make(), id=try await s.subscribe(R.primary.absoluteString);try await R.prefs(s,id,true)
        await #expect(throws:CreatorFeedError.missing) { try await s.refresh(id) };clock.add(120)
        await #expect(throws:CreatorFeedError.missing) { try await s.refresh(id) };#expect(await pub.paths.isEmpty)
        clock.add(180);let reopened=make();_=try await reopened.refresh(id)
        #expect(try await reopened.sourceStatus(id).lastRoute == .publicPageIndex)
        let row=try #require(try await reopened.items(for:id).first);#expect(row.title=="Public note" && !row.hasMedia)
        #expect(try await reopened.itemAction(feed:id,item:row.id) == .website(URL(string:"https://publisher.invalid/note")!))
        await #expect(throws:CreatorFeedError.cooldown) { try await reopened.refresh(id) }
        #expect(await pub.paths==["/robots.txt","/publication"]);#expect(try await reopened.items(for:id).count==1)
    }
    @Test func rejectedMalformedAndUnprovenHTMLNeverTriggerRecovery() async throws {
        for (r, expected) in [(R.reply("/old","<rss><broken"),CreatorFeedError.invalidXML),
                              (R.reply("/old","<html><head></head><body>Unknown</body></html>",200,"text/html"),.unsupportedFeed),
                              (R.reply("/old","<html><head></head><body><form></form></body></html>",200,"text/html"),.accessDenied),
                              (R.reply("/old","",200,"text/html",auth:true),.accessDenied),(R.reply("/old","",302),.redirect),
                              (R.reply("/old","",401),.accessDenied),(R.reply("/old","",403),.accessDenied),(R.reply("/old","",503),.httpFailure)] {
            let pub=RecoveryOrigin(), s=CreatorSubscriptionStore(backing:CreatorTestBacking(),http:CreatorMockHTTP([R.reply("/old",CreatorExamples.rss),r]),publicHTTP:pub,enabled:{1})
            let id=try await s.subscribe(R.primary.absoluteString);try await R.prefs(s,id);_=try await s.refresh(id)
            let before=try await s.items(for:id)
            await #expect(throws:expected) { try await s.refresh(id) }
            #expect(try await s.items(for:id)==before);#expect(try await s.sourceStatus(id).lastError==expected)
            #expect(await pub.paths.isEmpty)
        }
    }
    @Test func realFormatLossRequiresEarlierHealthyFeedAndAStandardPublisherMarker() async throws {
        let html=R.reply("/old",R.page,200,"text/html"), pub=RecoveryOrigin([R.allow,R.reply("/publication",R.page,200,"text/html"),R.reply("/feed.json",R.json,200,"application/json")])
        let s=CreatorSubscriptionStore(backing:CreatorTestBacking(),http:CreatorMockHTTP([html,R.reply("/old",CreatorExamples.rss),html]),publicHTTP:pub,enabled:{1})
        let id=try await s.subscribe(R.primary.absoluteString);try await R.prefs(s,id)
        await #expect(throws:CreatorFeedError.unsupportedFeed) { try await s.refresh(id) };#expect(await pub.paths.isEmpty)
        _=try await s.refresh(id);_=try await s.refresh(id);#expect(try await s.sourceStatus(id).lastRoute == .advertisedFeed)
    }
    @Test func deniedRateLimitedTLSOfflineDoNotTryAlternativeAndKeepKnownCache() async throws {
        let clock=RecoveryClock(), db=CreatorTestBacking(), pub=RecoveryOrigin(), http=CreatorMockHTTP([R.reply("/old",R.json,200,"application/json"),R.reply("/old","",429,retry:"7200"),R.reply("/old",R.json)])
        let s=CreatorSubscriptionStore(backing:db,http:http,publicHTTP:pub,now:{clock.now()},enabled:{1})
        let id=try await s.subscribe(R.primary.absoluteString);try await R.prefs(s,id);_=try await s.refresh(id)
        let known=try await s.items(for:id)
        await #expect(throws:CreatorFeedError.rateLimited) { try await s.refresh(id) };clock.add(7199)
        let s2=CreatorSubscriptionStore(backing:db,http:http,publicHTTP:pub,now:{clock.now()},enabled:{1})
        await #expect(throws:CreatorFeedError.rateLimited) { try await s2.refresh(id) };#expect(await http.requests.count==2)
        clock.add(1);_=try await s2.refresh(id)
        for e in [CreatorFeedError.tls,.offline,.timeout,.accessDenied] {
            let blocked=CreatorSubscriptionStore(backing:db,http:FixedPrimary(e),publicHTTP:pub,now:{clock.now()},enabled:{1})
            await #expect(throws:e) { try await blocked.refresh(id) };#expect(try await blocked.items(for:id)==known)
        }
        #expect(await pub.paths.isEmpty)
    }
    @Test func robotsGroupsLongestTieEscapingAndWildcardAreBounded() throws {
        let text="User-agent: *\nDisallow: /\nUser-agent: FlayerFeed\nDisallow: /priv*\nAllow: /private/public$\nDisallow: /%61bc\nAllow: /tie\nDisallow: /tie\n"
        let r=try CreatorRobots(Data(text.utf8))
        for (path,want) in [("/normal",true),("/private",false),("/private/public",true),("/private/public/other",false),("/abc",false),("/tie",true)] {
            #expect(r.permits(URL(string:path,relativeTo:R.host)!.absoluteURL)==want)
        }
        #expect(!((try CreatorRobots(Data("User-agent: *\nCrawl-delay: 25".utf8))).permits(R.home)))
        #expect(throws:CreatorFeedError.robotsDenied) { try CreatorRobots(Data(repeating:65,count:512*1024+1)) }
    }
    @Test func robotsHeadersOrMetaDenialsAndRouteDenialsStopBeforeContent() async throws {
        let blocked=R.reply("/robots.txt","User-agent: *\nDisallow: /publication",200,"text/plain")
        let noFeed=R.reply("/robots.txt","User-agent: *\nDisallow: /feed.json",200,"text/plain")
        let page=R.reply("/publication",R.page,200,"text/html")
        for (responses,want,howMany) in [([blocked],CreatorFeedError.robotsDenied,1),([R.reply("/robots.txt","",503)],.robotsDenied,1),
            ([R.reply("/robots.txt","",403)],.accessDenied,1),([R.allow,R.reply("/publication",R.page,200,"text/html",robots:"noarchive")],.robotsDenied,2),
            ([R.allow,R.reply("/publication","<html><head><meta name='robots' content='nofollow'></head></html>",200,"text/html")],.robotsDenied,2),
            ([noFeed,page],.robotsDenied,2),([R.allow,page,R.reply("/feed.json","",403)],.accessDenied,3),
            ([R.allow,page,R.reply("/feed.json","",429,retry:"600")],.rateLimited,3)] {
            let pub=RecoveryOrigin(responses), s=CreatorSubscriptionStore(backing:CreatorTestBacking(),http:CreatorMockHTTP([R.gone]),publicHTTP:pub,enabled:{1})
            let id=try await s.subscribe(R.primary.absoluteString);try await R.prefs(s,id,true)
            await #expect(throws:want) { try await s.refresh(id) };#expect(await pub.paths.count==howMany)
        }
    }
    @Test func noThirdPartyDiscoveryNoGeneralAnchorsNoScriptsAndSeparatePageConsent() async throws {
        let evil="<html><head><!--<link rel='alternate' type='application/atom+xml' href='/comment'>--><script>let z=\"<link rel='alternate' type='application/feed+json' href='/script'>\";</script><link rel='alternate' type='application/feed+json' href='https://outside.invalid/feed'></head><body><link rel='alternate' type='application/rss+xml' href='/body'><a href='/article'>not metadata</a></body></html>"
        let p=try CreatorPublisherPage(data:Data(evil.utf8),page:R.home,readIndex:true);#expect(p.alternate==nil && p.items.isEmpty)
        let pub=RecoveryOrigin([R.allow,R.reply("/publication",R.index,200,"text/html")])
        let s=CreatorSubscriptionStore(backing:CreatorTestBacking(),http:CreatorMockHTTP([R.gone]),publicHTTP:pub,enabled:{1})
        let id=try await s.subscribe(R.primary.absoluteString);try await R.prefs(s,id,false)
        await #expect(throws:CreatorFeedError.unsupportedFeed) { try await s.refresh(id) };#expect(try await s.items(for:id).isEmpty)
        let base="<html><head><base href='https://outside.invalid/'></head></html>"
        #expect(throws:CreatorFeedError.authorizationRequired) { try CreatorPublisherPage(data:Data(base.utf8),page:R.home,readIndex:true) }
        let gated=R.index.replacingOccurrences(of:"\"headline\":\"Public note\"",with:"\"isAccessibleForFree\":false,\"headline\":\"Public note\"")
        #expect(throws:CreatorFeedError.accessDenied) { try CreatorPublisherPage(data:Data(gated.utf8),page:R.home,readIndex:true) }
    }
    @Test func policyRevisionFencesLateDiscoveryAndDisableKeepsCachedResultsReadOnly() async throws {
        let pub=PausedPublisher(), s=CreatorSubscriptionStore(backing:CreatorTestBacking(),http:CreatorMockHTTP([R.reply("/old",R.json),R.gone]),publicHTTP:pub,enabled:{1})
        let id=try await s.subscribe(R.primary.absoluteString);try await R.prefs(s,id);_=try await s.refresh(id)
        let cached=try await s.items(for:id)
        let pending=Task { try await s.refresh(id) };await pub.waitStarted()
        try await s.configureSource(id,enabled:false);await pub.finish(R.allow)
        do { _=try await pending.value; Issue.record("revoked request completed") } catch { #expect(error is CancellationError || (error as? CreatorFeedError) == .stale) }
        #expect(await pub.paths==["/robots.txt"]);#expect(try await s.items(for:id)==cached)
        await #expect(throws:CreatorFeedError.sourceDisabled) { try await s.itemAction(feed:id,item:cached[0].id) }
    }
}

#if DEBUG
private struct RecoveryLoopbackOnly: CreatorPublicFetching {
    let fixture:URL
    func get(_ logical:URL,cap:Int) async throws -> CreatorFeedHTTPReply {
        guard logical.host=="publisher.invalid",logical.query==nil,logical.fragment==nil else { throw CreatorFeedError.authorizationRequired }
        let physical=fixture.appendingPathComponent(logical.path.trimmingCharacters(in:CharacterSet(charactersIn:"/")))
        let r=try await CreatorPublicHTTP(loopbackFixture:fixture).get(physical,cap:cap)
        return .init(status:r.status,data:r.data,finalURL:logical,mime:r.mime,retryAfter:r.retryAfter,robots:r.robots,authRequired:r.authRequired)
    }
}
@Suite("Native bounded public metadata transport") struct CreatorRecoveryNativeTests {
    @Test func onlyOwnedLoopbackReadsStatusMimeRetryRobotsAndNeverFollowsRedirectOrSendsSecrets() async throws {
        let server=try LoopbackHTTPServer { r in
            switch r.path {
            case "/headers":return .init(status:429,headers:["Content-Type":"text/plain","Retry-After":"4321","X-Robots-Tag":"noindex","WWW-Authenticate":"Basic realm=\"fixture\""],body:Data("denied".utf8))
            case "/redirect":return .redirect("/never")
            default:return .init(body:Data(repeating:65,count:128),chunked:true)
            }
        }
        let base=try await server.start();defer { server.stop() };let transport=CreatorPublicHTTP(loopbackFixture:base)
        let headers=try await transport.get(base.appendingPathComponent("headers"),cap:256)
        #expect(headers.status==429 && headers.mime=="text/plain" && headers.retryAfter=="4321" && headers.robots=="noindex" && headers.authRequired)
        #expect(try await transport.get(base.appendingPathComponent("redirect"),cap:512).status==302)
        await #expect(throws:CreatorFeedError.tooLarge) { try await transport.get(base.appendingPathComponent("large"),cap:8) }
        await #expect(throws:CreatorFeedError.authorizationRequired) { try await CreatorPublicHTTP().get(base,cap:256) }
        #expect(server.requests.map(\.path)==["/headers","/redirect","/large"])
        #expect(server.requests.allSatisfy { $0.header("authorization")==nil && $0.header("cookie")==nil && $0.header("referer")==nil && $0.header("user-agent")=="FlayerFeed/1.0" })
        server.clearRequests()
        server.setRoute { r in
            switch r.path {
            case "/robots.txt":return .text("User-agent: FlayerFeed\nAllow: /",type:"text/plain")
            case "/publication":return .text(R.page,type:"text/html")
            case "/feed.json":return .text(R.json,type:"application/feed+json")
            default:return .notFound
            }
        }
        let service=CreatorSubscriptionStore(backing:CreatorTestBacking(),http:CreatorMockHTTP([R.gone]),
                           publicHTTP:RecoveryLoopbackOnly(fixture:base),enabled:{1})
        let id=try await service.subscribe(R.primary.absoluteString);try await R.prefs(service,id)
        await #expect(throws:CreatorFeedError.reviewCandidate) { try await service.refresh(id) }
        let candidate=try #require(try await service.replacementCandidate(for:id));_=try await service.confirmReplacement(feed:id,candidate:candidate.id)
        #expect(try await service.sourceStatus(id).lastRoute == .advertisedFeed);#expect(try await service.items(for:id).count==2)
        #expect(server.requests.map(\.path)==["/robots.txt","/publication","/feed.json"])
        #expect(server.requests.allSatisfy { $0.method=="GET" && $0.header("authorization")==nil && $0.header("cookie")==nil && $0.header("referer")==nil })

    }
}
#endif

@Suite("Creator subscription editor and provenance")
struct BackendGapsFCreatorTests {
    @Test func editorReadsAndDismissalAreGatedLocalAndPreserveCacheAndCooldown() async throws {
        let db = CreatorTestBacking()
        let pub = RecoveryOrigin([R.allow, R.reply("/publication", R.page, 200, "text/html"),
                                   R.reply("/feed.json", R.json, 200, "application/feed+json")])
        let http = CreatorMockHTTP([R.reply("/old", CreatorExamples.rss), R.gone])
        let store = CreatorSubscriptionStore(backing: db, http: http, publicHTTP: pub, enabled: { 1 })
        let id = try await store.subscribe(R.primary.absoluteString)
        #expect(try await store.feedAddress(for: id) == R.primary)
        #expect(try await store.authorizedRecoveryHomepage(for: id) == nil)
        try await R.prefs(store, id)
        #expect(try await store.authorizedRecoveryHomepage(for: id) == R.home)
        #expect(await http.requests.isEmpty)
        _ = try await store.refresh(id)
        let direct = try await store.items(for: id)
        #expect(!direct.isEmpty && direct.allSatisfy { $0.route == .directFeed })
        await #expect(throws: CreatorFeedError.reviewCandidate) { try await store.refresh(id) }
        let candidate = try #require(try await store.replacementCandidate(for: id))
        let before = try await store.sourceStatus(id)
        await #expect(throws: CreatorFeedError.stale) { try await store.dismissReplacement(feed: id, candidate: UUID()) }
        #expect(try await store.replacementCandidate(for: id)?.id == candidate.id)
        let disabled = CreatorSubscriptionStore(backing: db, http: http, publicHTTP: pub, enabled: { nil })
        await #expect(throws: CreatorFeedError.disabled) { try await disabled.feedAddress(for: id) }
        await #expect(throws: CreatorFeedError.disabled) { try await disabled.authorizedRecoveryHomepage(for: id) }
        await #expect(throws: CreatorFeedError.disabled) { try await disabled.dismissReplacement(feed: id, candidate: candidate.id) }
        try await store.dismissReplacement(feed: id, candidate: candidate.id)
        let reopened = CreatorSubscriptionStore(backing: db, http: http, publicHTTP: pub, enabled: { 1 })
        let after = try await reopened.sourceStatus(id)
        #expect(after.lastError == nil && before.nextRecovery == after.nextRecovery)
        #expect(try await reopened.replacementCandidate(for: id) == nil)
        #expect(try await reopened.items(for: id) == direct)
        #expect(try await reopened.feedAddress(for: id) == R.primary)
        #expect(try await reopened.authorizedRecoveryHomepage(for: id) == R.home)
        await #expect(throws: CreatorFeedError.stale) { try await reopened.confirmReplacement(feed: id, candidate: candidate.id) }
        #expect(await http.requests.count == 2)
        #expect(await pub.paths.count == 3)
    }

    @Test func mixedRoutesSurviveReopenAndLegacyItemsDoNotInventProvenance() async throws {
        let db = CreatorTestBacking(), clock = RecoveryClock()
        let pub = RecoveryOrigin([R.allow, R.reply("/publication", R.page, 200, "text/html"),
                                   R.reply("/feed.json", R.json, 200, "application/feed+json"),
                                   R.allow, R.reply("/publication", R.index, 200, "text/html")])
        let http = CreatorMockHTTP([R.reply("/old", CreatorExamples.rss), R.gone, R.gone])
        let store = CreatorSubscriptionStore(backing: db, http: http, publicHTTP: pub, now: { clock.now() }, enabled: { 1 })
        let id = try await store.subscribe(R.primary.absoluteString)
        try await R.prefs(store, id, true)
        _ = try await store.refresh(id)
        await #expect(throws: CreatorFeedError.reviewCandidate) { try await store.refresh(id) }
        let candidate = try #require(try await store.replacementCandidate(for: id))
        _ = try await store.confirmReplacement(feed: id, candidate: candidate.id)
        clock.add(3601)
        _ = try await store.refresh(id)
        let reopened = CreatorSubscriptionStore(backing: db, http: http, publicHTTP: pub, enabled: { 1 })
        let rows = try await reopened.items(for: id)
        #expect(rows.filter { $0.route == .directFeed }.count == 2)
        #expect(rows.filter { $0.route == .advertisedFeed }.count == 2)
        #expect(rows.filter { $0.route == .publicPageIndex }.count == 1)
        let bytes = Data(#"{"id":"old","title":"雾港的回声"}"#.utf8)
        let legacy = try JSONDecoder().decode(CreatorFeedItem.self, from: bytes)
        #expect(legacy.route == nil && legacy.listing.route == nil)
    }
}
