import Foundation
import Testing
@testable import Flayer

final class CreatorTestBacking: CreatorShelfBacking, @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Data?, reads = 0, writes = 0, fail = false
    func load() throws -> Data? { lock.withLock { reads += 1; return bytes } }
    func save(_ data: Data) throws { try lock.withLock { if fail { throw CreatorFeedError.storage }; writes += 1; bytes = data } }
    func refuse() { lock.withLock { fail = true } }
    var io: [Int] { lock.withLock { [reads,writes] } }
}
final class CreatorTestKey: CreatorShelfKey, @unchecked Sendable {
    private let lock = NSLock()
    private var key: Data?
    func read() throws -> Data? { lock.withLock { key } }
    func write(_ data: Data) throws { lock.withLock { key = data } }
    func forget() { lock.withLock { key = nil } }
}
actor CreatorMockHTTP: CreatorFeedFetching {
    var replies: [CreatorFeedHTTPReply], requests: [URLRequest] = []
    init(_ replies: [CreatorFeedHTTPReply] = []) { self.replies = replies }
    func fetch(_ r: URLRequest) async throws -> CreatorFeedHTTPReply {
        requests.append(r); guard !replies.isEmpty else { throw CreatorFeedError.network }; return replies.removeFirst()
    }
}
actor CreatorPauseHTTP: CreatorFeedFetching {
    var parked: CheckedContinuation<CreatorFeedHTTPReply,Never>?, started: CheckedContinuation<Void,Never>?
    func fetch(_ r: URLRequest) async throws -> CreatorFeedHTTPReply {
        await withCheckedContinuation { c in parked = c; started?.resume(); started = nil }
    }
    func waitStarted() async { if parked == nil { await withCheckedContinuation { started = $0 } } }
    func finish(_ r: CreatorFeedHTTPReply) { parked?.resume(returning:r); parked = nil }
}
@MainActor final class CreatorTestGate { var epoch: UInt64? = 1 }
enum CreatorExamples {
    static let feed = URL(string:"https://feed.invalid/local/feed.xml?private=only-fixture")!
    static let rss = """
    <?xml version="1.0"?><rss version="2.0"><channel><title>Local fixture</title>
    <item><guid isPermaLink="false">episode-1</guid><title><![CDATA[Opening & title]]></title>
    <link>https://article.invalid/episodes/1</link><pubDate>Wed, 02 Oct 2002 13:00:00 GMT</pubDate>
    <enclosure url="https://media.invalid/clip.mp4?sig=fixture" length="32" type="video/mp4"/></item>
    <item><guid isPermaLink="false">article-2</guid><title>Notes</title><link>/articles/notes</link></item>
    </channel></rss>
    """
    static let atom = """
    <feed xmlns="http://www.w3.org/2005/Atom" xml:base="https://articles.invalid/series/">
     <entry xml:base="s1/"><id>tag:fixture.test,2020:1</id><title type="xhtml"><div xmlns="http://www.w3.org/1999/xhtml">Atom One</div></title>
     <link href="entry"/><link rel="enclosure" type="audio/mpeg" xml:base="../media/" href="one"/>
     <updated>2003-12-13T18:30:02Z</updated></entry></feed>
    """
    static func resp(_ xml: String = rss, status: Int = 200, etag: String? = nil, modified: String? = nil) -> CreatorFeedHTTPReply {
        .init(status:status,data:Data(xml.utf8),finalURL:feed,etag:etag,modified:modified)
    }
}

@Suite("CreatorFeedCore") struct CreatorFeedCoreTests {
    @Test func rssEnclosureDistinctFromOriginalAndPageOnly() throws {
        let a = try CreatorFeedXML.parse(Data(CreatorExamples.rss.utf8),source:CreatorExamples.feed)
        #expect(a.count == 2); #expect(a[0].title == "Opening & title")
        #expect(a[0].media?.absoluteString == "https://media.invalid/clip.mp4?sig=fixture")
        #expect(a[0].original?.absoluteString == "https://article.invalid/episodes/1"); #expect(a[0].date != nil)
        #expect(a[1].media == nil); #expect(a[1].original?.absoluteString == "https://feed.invalid/articles/notes")
    }
    @Test func atomNestedBasesAndNamespaceAliasing() throws {
        let a = try #require(CreatorFeedXML.parse(Data(CreatorExamples.atom.utf8),source:CreatorExamples.feed).first)
        #expect(a.title == "Atom One"); #expect(a.original?.absoluteString == "https://articles.invalid/series/s1/entry")
        #expect(a.media?.absoluteString == "https://articles.invalid/series/media/one"); #expect(a.date != nil)
        let xml = """
        <rss version="2.0" xmlns:m="http://search.yahoo.com/mrss/"><channel><item><title>Media RSS</title>
        <m:group><m:content medium="video" url="https://media.invalid/opaque"/></m:group></item></channel></rss>
        """
        let extensionItem = try #require(CreatorFeedXML.parse(Data(xml.utf8),source:CreatorExamples.feed).first)
        #expect(extensionItem.media?.host == "media.invalid"); #expect(extensionItem.original == nil)
    }
    @Test func rdfAndAtomContentAndNoAlternateMIMELeak() throws {
        let xml = """
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns="http://purl.org/rss/1.0/">
        <channel rdf:about="https://a.invalid/"/><item rdf:about="https://a.invalid/one"><title>One</title>
        <link>https://a.invalid/article</link></item></rdf:RDF>
        """
        let i = try #require(CreatorFeedXML.parse(Data(xml.utf8),source:CreatorExamples.feed).first)
        #expect(i.original?.path == "/article")
        let content = """
        <a:feed xmlns:a="http://www.w3.org/2005/Atom"><a:entry><a:id>1</a:id>
        <a:link rel="alternate" type="image/jpeg" href="photo"/><a:link rel="alternate" type="text/html" href="article"/>
        <a:content type="audio/mp4" src="listen"/></a:entry></a:feed>
        """
        let c = try #require(CreatorFeedXML.parse(Data(content.utf8),source:CreatorExamples.feed).first)
        #expect(c.original?.lastPathComponent == "article"); #expect(c.media?.lastPathComponent == "listen")
    }
    @Test func rejectsDoctypeWrongRootTruncatedAndOversizeDocuments() throws {
        let d = "<?xml version=\"1.0\"?><!-- fixture --><!DOCTYPE rss><rss><channel/></rss>"
        for encoding: String.Encoding in [.utf8,.utf16LittleEndian,.utf16BigEndian,.utf32LittleEndian,.utf32BigEndian] {
            #expect(throws:CreatorFeedError.invalidXML) { try CreatorFeedXML.parse(d.data(using:encoding)!,source:CreatorExamples.feed) }
        }
        #expect(throws:CreatorFeedError.unsupportedFeed) { try CreatorFeedXML.parse(Data("<html/>".utf8),source:CreatorExamples.feed) }
        #expect(throws:CreatorFeedError.invalidXML) { try CreatorFeedXML.parse(Data("<rss><channel>".utf8),source:CreatorExamples.feed) }
        #expect(throws:CreatorFeedError.tooLarge) { try CreatorFeedXML.parse(Data(repeating:32,count:CreatorFeedInput.maxBody+1),source:CreatorExamples.feed) }
        let deep = "<rss><channel>" + String(repeating:"<a>",count:52) + String(repeating:"</a>",count:52) + "</channel></rss>"
        #expect(throws:CreatorFeedError.tooLarge) { try CreatorFeedXML.parse(Data(deep.utf8),source:CreatorExamples.feed) }
        let cdata = "<rss><channel><item><link>https://x.invalid/p</link><description><![CDATA[<!DOCTYPE html>]]></description></item></channel></rss>"
        #expect(try CreatorFeedXML.parse(Data(cdata.utf8),source:CreatorExamples.feed).count == 1)
    }
    @Test func noHTMLScrapingOrImplicitActionsAndDupeIDs() throws {
        let doc = """
        <rss xmlns:custom="urn:unknown-extension"><channel>
         <item><guid isPermaLink="false">same</guid><title>First</title><link>https://a.invalid/1</link>
         <description><![CDATA[<video src="https://x.invalid/f.mp4"/>]]></description>
         <custom:enclosure url="https://other.invalid/f.mp3" type="audio/mpeg"/>
         <enclosure url="https://x.invalid/f.mp4" type="image/png"/></item>
         <item><guid isPermaLink="false">same</guid><title>Dup</title><link>https://a.invalid/2</link></item>
         <item><title>No safe link</title><link>file:///clip.mp4</link></item></channel></rss>
        """
        let r = try CreatorFeedXML.parse(Data(doc.utf8),source:CreatorExamples.feed)
        #expect(r.count == 1); #expect(r[0].title == "First"); #expect(r[0].media == nil)
    }
    @Test func nonHTMLAtomOriginalAndOpaqueRSSGUIDDoNotInventPages() throws {
        let pdf = #"<feed xmlns="http://www.w3.org/2005/Atom"><entry><id>tag:fixture:one</id><link type="application/pdf" href="/paper.pdf"/></entry></feed>"#
        let entry = try #require(CreatorFeedXML.parse(Data(pdf.utf8),source:CreatorExamples.feed).first)
        #expect(entry.media == nil && entry.original?.path == "/paper.pdf")
        let opaque = "<rss><channel><item><title>No target</title><guid>not-a-permalink</guid></item></channel></rss>"
        #expect(try CreatorFeedXML.parse(Data(opaque.utf8),source:CreatorExamples.feed).isEmpty)
    }
    @Test func allowedURLsAndRedactedActions() {
        for bad in ["file:///path","javascript:void(0)","data:text/plain,hi","https://user:pass@x.invalid/path","https://x.invalid:99999/x","https://x.invalid:/x","https://x.invalid/%0A","https://x.invalid/a%5Cb"] {
            #expect(CreatorFeedInput.url(bad) == nil)
        }
        #expect(CreatorFeedInput.url("https://x.invalid/%E7%8C%AB?q=a%2Bb#one",isFeed:true)?.fragment == nil)
        #expect(CreatorFeedInput.url("http://[::1]:5491/local.xml") != nil)
        let a = CreatorAction.website(CreatorExamples.feed)
        #expect(!String(reflecting:a).contains("only-fixture")); #expect(Mirror(reflecting:a).children.isEmpty)
    }
    @Test func defaultIsOffAndCleanOptInDoesNotCreateOrFetch() async throws {
        let db = CreatorTestBacking(), net = CreatorMockHTTP()
        let off = CreatorSubscriptionStore(backing:db,http:net)
        await #expect(throws:CreatorFeedError.disabled) { try await off.subscribe(CreatorExamples.feed.absoluteString) }
        #expect(db.io == [0,0])
        let store = CreatorSubscriptionStore(backing:db,http:net,enabled:{ 7 })
        #expect(try await store.creators().isEmpty); #expect(try await store.subscriptions().isEmpty)
        _ = try await store.subscribe(CreatorExamples.feed.absoluteString)
        #expect(await net.requests.isEmpty)
    }
    @Test func durableCreatorCRUDAndStableActions() async throws {
        let db = CreatorTestBacking(), net = CreatorMockHTTP(), a = CreatorSubscriptionStore(backing:db,http:net,enabled:{ 1 })
        let k = try await a.saveCreator(name:" One ", homepage:"https://me.invalid/#1")
        await #expect(throws:CreatorFeedError.duplicate) { try await a.saveCreator(name:"Alias",homepage:"https://ME.invalid:443/#1") }
        let b = CreatorSubscriptionStore(backing:db,http:net,enabled:{ 1 })
        #expect(try await b.creators() == [.init(id:k,name:"One")])
        _ = try await b.saveCreator(id:k,name:"Two",homepage:"https://me.invalid/new")
        #expect(try await b.creatorAction(k) == .website(URL(string:"https://me.invalid/new")!))
        try await b.removeCreator(k); #expect(try await b.creators().isEmpty); #expect(await net.requests.isEmpty)
    }
    @Test func conditionalRefreshPreservesHistoryAndUpdatesInPlace() async throws {
        let changed = CreatorExamples.rss.replacingOccurrences(of:"Opening & title",with:"Revised title")
        let db = CreatorTestBacking(), net = CreatorMockHTTP([CreatorExamples.resp(etag:"\"v1\"",modified:"Mon, 01 Jan 2024 00:00:00 GMT"),
            CreatorExamples.resp("",status:304,etag:"\"v2\""),CreatorExamples.resp(changed,etag:"\"v3\"")])
        let a = CreatorSubscriptionStore(backing:db,http:net,enabled:{ 1 })
        let id = try await a.subscribe(CreatorExamples.feed.absoluteString,name:"Podcast")
        #expect(try await a.refresh(id) == .init(notModified:false,inserted:2,total:2))
        let first = try await a.items(for:id)
        let b = CreatorSubscriptionStore(backing:db,http:net,enabled:{ 1 })
        #expect(try await b.refresh(id) == .init(notModified:true,inserted:0,total:2))
        #expect(try await b.refresh(id) == .init(notModified:false,inserted:0,total:2))
        let now = try await b.items(for:id); #expect(first.map(\.id) == now.map(\.id)); #expect(now[0].title == "Revised title")
        let reqs = await net.requests
        #expect(reqs.count == 3); #expect(reqs[0].value(forHTTPHeaderField:"If-None-Match") == nil)
        #expect(reqs[1].value(forHTTPHeaderField:"If-None-Match") == "\"v1\""); #expect(reqs[2].value(forHTTPHeaderField:"If-None-Match") == "\"v2\"")
        #expect(reqs[2].value(forHTTPHeaderField:"If-Modified-Since") == "Mon, 01 Jan 2024 00:00:00 GMT")
        let a1 = try await b.itemAction(feed:id,item:now[0].id)
        #expect(a1 == .media(URL(string:"https://media.invalid/clip.mp4?sig=fixture")!,title:"Revised title",original:URL(string:"https://article.invalid/episodes/1")))
        #expect(try await b.itemAction(feed:id,item:now[1].id) == .website(URL(string:"https://feed.invalid/articles/notes")!))
    }

    @Test func oldestFirstAndRepeatedLongUndatedFeedsNeverHideNewEntries() async throws {
        func xml(_ count: Int, dated: Bool) -> String {
            let rows = (0..<count).map { n -> String in
                let when = dated ? "<updated>2020-01-01T" + String(format:"%02d:%02d:00Z",n/60,n%60) + "</updated>" : ""
                return "<entry><id>tag:local:\(n)</id><title>Item \(n)</title><link href='/article/\(n)'/>\(when)</entry>"
            }.joined()
            return "<feed xmlns='http://www.w3.org/2005/Atom'>" + rows + "</feed>"
        }
        for dated in [true,false] {
            let before = xml(130,dated:dated), after = xml(131,dated:dated)
            let n = CreatorMockHTTP([CreatorExamples.resp(before),CreatorExamples.resp(before),CreatorExamples.resp(after),CreatorExamples.resp(after)])
            let s = CreatorSubscriptionStore(backing:CreatorTestBacking(),http:n,enabled:{ 1 })
            let id = try await s.subscribe(CreatorExamples.feed.absoluteString)
            #expect(try await s.refresh(id).total == 128)
            #expect(try await s.items(for:id).first?.title == (dated ? "Item 129" : "Item 0"))
            #expect(try await s.refresh(id).inserted == 0)
            #expect(try await s.refresh(id).inserted == 1)
            #expect(try await s.items(for:id).first?.title == "Item 130")
            #expect(try await s.refresh(id).inserted == 0)
            #expect(try await s.items(for:id).first?.title == "Item 130")
        }
    }
    @Test func mixedFeedKeepsUndatedReadStateAcrossRepeatedRefreshAndReload() async throws {
        let limit = CreatorFeedInput.maxRemembered
        let dated = (0..<limit).map { n in
            let stamp = String(format: "2020-01-01T%02d:%02d:00Z", n / 60, n % 60)
            return "<item><title>Item \(n)</title><link>/\(n)</link><pubDate>\(stamp)</pubDate></item>"
        }.joined()
        func response(_ rows: String, at url: URL = CreatorExamples.feed) -> CreatorFeedHTTPReply {
            .init(status: 200, data: Data("<rss><channel>\(rows)</channel></rss>".utf8), finalURL: url)
        }
        let otherURL = URL(string: "https://second.invalid/feed")!
        let guid = "<guid isPermaLink='false'>post-1</guid>"
        let note = "<item>\(guid)<title>Note</title><link>/note</link></item>"
        let edited = "<item>\(guid)<title>Revised</title><link>/corrected</link></item>"
        let newest = "<item><title>Newest</title><link>/new</link><pubDate>2021-01-01T00:00:00Z</pubDate></item>"
        let later = dated.replacingOccurrences(of: "2020-", with: "2022-")
            .replacingOccurrences(of: "<link>/", with: "<link>/later/")
        let db = CreatorTestBacking()
        let http = CreatorMockHTTP([response(dated), response(dated + note), response(dated + note),
                                    response(edited + dated), response(note, at: otherURL),
                                    response(dated + edited + newest), response(dated + edited + newest),
                                    response(later + edited)])
        func makeStore() -> CreatorSubscriptionStore {
            CreatorSubscriptionStore(backing: db, http: http, enabled: { 1 })
        }
        let first = makeStore()
        let id = try await first.subscribe(CreatorExamples.feed.absoluteString)
        #expect(try await first.refresh(id).total == limit)
        #expect(try await first.refresh(id).inserted == 1)
        let noteRow = try #require(try await first.items(for: id).first)
        #expect(noteRow.title == "Note" && noteRow.date == nil)
        try await first.setItemRead(true, feed: id, item: noteRow.id)
        let remembered = try await first.items(for: id)
        let restored = makeStore()
        #expect(try await restored.refresh(id).inserted == 0)
        let repeated = try await restored.items(for: id)
        #expect(repeated.count == limit && repeated.first?.id == noteRow.id)
        #expect(repeated.first?.isRead == true)
        #expect(repeated.map(\.id) == remembered.map(\.id))
        #expect(try await restored.refresh(id).inserted == 0)
        let updated = try await restored.items(for: id)
        #expect(updated.first?.title == "Revised" && updated.first?.isRead == true)
        #expect(updated.first?.id == noteRow.id && updated.first?.date == nil)
        let otherID = try await restored.subscribe(otherURL.absoluteString)
        #expect(try await restored.refresh(otherID).inserted == 1)
        let otherItem = try #require(try await restored.items(for: otherID).first)
        #expect(otherItem.id == noteRow.id && !otherItem.isRead)
        #expect(try await restored.refresh(id).inserted == 1)
        let newer = try await restored.items(for: id)
        #expect(newer.prefix(2).map(\.title) == ["Newest", "Revised"])
        #expect(newer.count == limit && newer.dropFirst().first?.isRead == true)
        #expect(try await restored.refresh(id).inserted == 0)
        #expect(try await restored.items(for: id).prefix(2).map(\.title) == ["Newest", "Revised"])
        #expect(try await restored.refresh(id).inserted == limit)
        let displaced = try await makeStore().items(for: id)
        #expect(displaced.count == limit && !displaced.contains(where: { $0.id == noteRow.id }))
    }

    @Test func badRefreshOrUnsolicited304NeverPublishesPartialResult() async throws {
        let net = CreatorMockHTTP([CreatorExamples.resp("",status:304),CreatorExamples.resp(etag:"normal"),CreatorExamples.resp("<rss><broken")])
        let db = CreatorTestBacking(), s = CreatorSubscriptionStore(backing:db,http:net,enabled:{ 1 })
        let id = try await s.subscribe(CreatorExamples.feed.absoluteString)
        await #expect(throws:CreatorFeedError.invalidResponse) { try await s.refresh(id) }
        #expect(try await s.items(for:id).isEmpty)
        _ = try await s.refresh(id); let before = try await s.items(for:id)
        await #expect(throws:CreatorFeedError.invalidXML) { try await s.refresh(id) }
        #expect(try await s.items(for:id) == before)
        db.refuse(); await #expect(throws:CreatorFeedError.storage) { try await s.unsubscribe(id) }
        #expect(try await s.subscriptions().count == 1)
    }
    @Test func inflightCancelRemoveAndRevokeCannotPublish() async throws {
        for mode in 0..<4 {
            let net = CreatorPauseHTTP(), db = CreatorTestBacking(), gate = await CreatorTestGate()
            let s = CreatorSubscriptionStore(backing:db,http:net,enabled:{ gate.epoch })
            let id = try await s.subscribe(CreatorExamples.feed.absoluteString)
            let t = Task { try await s.refresh(id) }
            await net.waitStarted()
            await #expect(throws:CreatorFeedError.busy) { try await s.refresh(id) }
            if mode == 0 { await s.cancel(id) }
            if mode == 1 { try await s.unsubscribe(id) }
            if mode == 2 { await MainActor.run { gate.epoch = 2 } } // off and on before transport completes
            if mode == 3 { t.cancel() }
            await net.finish(CreatorExamples.resp())
            do { _ = try await t.value; Issue.record("A revoked refresh should not publish") }
            catch { #expect(error is CancellationError || (error as? CreatorFeedError) == .stale) }
            if mode != 1 { #expect(try await s.items(for:id).isEmpty) }
        }
    }
    @Test func encryptedRestartAndLostKeyFailClosed() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("CreatorFeedTests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let key = CreatorTestKey(), disk = EncryptedCreatorShelf(directory:dir,key:key)
        #expect(try disk.load() == nil); #expect(try key.read() == nil)
        let s = CreatorSubscriptionStore(backing:disk,http:CreatorMockHTTP([CreatorExamples.resp(etag:"opaque-validator")]),enabled:{ 1 })
        let id = try await s.subscribe(CreatorExamples.feed.absoluteString,name:"private alias")
        _ = try await s.refresh(id)
        let file = dir.appendingPathComponent("catalog.sealed"), bytes = try Data(contentsOf:file)
        for needle in ["only-fixture","private alias","opaque-validator","media.invalid","sig=fixture"] { #expect(bytes.range(of:Data(needle.utf8)) == nil) }
        #expect((try FileManager.default.attributesOfItem(atPath:file.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let b = CreatorSubscriptionStore(backing:disk,http:CreatorMockHTTP(),enabled:{ 1 }); #expect(try await b.items(for:id).count == 2)
        key.forget(); #expect(throws:CreatorFeedError.storage) { try disk.load() }
        #expect(throws:CreatorFeedError.storage) { try disk.save(Data("replacement".utf8)) }
        #expect(try Data(contentsOf:file) == bytes)
    }
    @Test @MainActor func routingIsOnlyOnClickAndDecoderFailureFallsBackToOriginal() async throws {
        let page = URL(string:"https://article.invalid/original")!, media = URL(string:"https://media.invalid/clip.mp4")!
        var calls: [String] = []
        let action = CreatorAction.media(media,title:"One",original:page)
        let ok = try await CreatorFeedRouting.activate(action,stillCurrent:{ true },play:{ u,_ in calls.append(u.lastPathComponent); return true },browse:{ u in calls.append(u.lastPathComponent); return true })
        #expect(ok == .playing); #expect(calls == ["clip.mp4"]); calls = []
        let fallback = try await CreatorFeedRouting.activate(action,stillCurrent:{ true },play:{ u,_ in calls.append(u.lastPathComponent); return false },browse:{ u in calls.append(u.lastPathComponent); return true })
        #expect(fallback == .openedOriginal); #expect(calls == ["clip.mp4","original"]); calls = []
        let home = try await CreatorFeedRouting.activate(.website(page),homepage:true,stillCurrent:{ true },play:{ _,_ in Issue.record("opened player"); return false },browse:{ _ in true })
        #expect(home == .openedHomepage)
        var valid = true
        await #expect(throws:CreatorFeedError.stale) { try await CreatorFeedRouting.activate(action,stillCurrent:{ valid },play:{ _,_ in valid = false; return false },browse:{ _ in Issue.record("stale browser"); return false }) }
        await #expect(throws:CancellationError.self) { try await CreatorFeedRouting.activate(action,stillCurrent:{ true },play:{ _,_ in throw CancellationError() },browse:{ _ in Issue.record("cancelled browser"); return false }) }
    }
}
