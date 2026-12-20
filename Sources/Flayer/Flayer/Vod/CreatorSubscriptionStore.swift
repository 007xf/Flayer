import Foundation

/// One owner for creator bookmarks and standard feeds. Optional public publisher recovery runs only inside an explicit refresh; no scheduler or WebView.
actor CreatorSubscriptionStore {
    typealias Gate = @MainActor @Sendable () -> UInt64?
    struct Creator: Codable { let id: UUID; var name: String, url: URL }
    struct Feed: Codable {
        let id: UUID; var name: String, url: URL
        var items: [CreatorFeedItem] = [], hasSnapshot = false
        var etag: String?, modified: String?
        var policy: CreatorSourcePolicy?, health: CreatorSourceHealth?
        var staged: CreatorStagedReplacement?, approvedReplacement: URL?, readIDs:[String]?, verifiedDirect:Bool?
        var observedIDs: [String]? // last bounded response, including items outside the visible window
    }
    private struct Shelf: Codable {
        var version = 1, creators: [Creator] = [], feeds: [Feed] = []
    }
    private struct Download: Sendable {
        let status: Int, items: [CreatorFeedItem], etag: String?, modified: String?
        var route: CreatorPublicationRoute = .directFeed
        var endpoint:URL?, directDeclaration=false
    }
    private struct Flight { let ticket: UUID, epoch: UInt64, job: Task<Download, Error> }
    private let backing: any CreatorShelfBacking, http: any CreatorFeedFetching, enabled: Gate
    private let publicHTTP: any CreatorPublicFetching, now: @Sendable () -> Date
    private var cached: Shelf?, flights: [UUID:Flight] = [:]
    init(backing: any CreatorShelfBacking, http: any CreatorFeedFetching = CreatorFeedHTTP(), publicHTTP: any CreatorPublicFetching = CreatorPublicHTTP(), now: @escaping @Sendable () -> Date = { Date() }, enabled: @escaping Gate = { nil }) {
        self.backing = backing; self.http = http; self.enabled = enabled; self.publicHTTP = publicHTTP; self.now = now
    }
    @discardableResult private func authorize() async throws -> UInt64 {
        try Task.checkCancellation()
        guard let generation = await enabled() else { throw CreatorFeedError.disabled }
        try Task.checkCancellation(); return generation
    }
    private func shelf() throws -> Shelf {
        if let cached { return cached }
        do {
            let s: Shelf
            if let bytes = try backing.load() {
                guard bytes.count <= EncryptedCreatorShelf.limit else { throw CreatorFeedError.storage }
                s = try JSONDecoder().decode(Shelf.self,from:bytes)
                guard s.version == 1, s.creators.count <= 512, s.feeds.count <= 128,
                      Set(s.creators.map(\.id)).count == s.creators.count, Set(s.feeds.map(\.id)).count == s.feeds.count,
                      s.feeds.allSatisfy({ $0.items.count <= CreatorFeedInput.maxRemembered && Set($0.items.map(\.id)).count == $0.items.count && ($0.observedIDs?.count ?? 0) <= CreatorFeedInput.maxEntries && ($0.staged?.items.count ?? 0) <= CreatorFeedInput.maxEntries && ($0.readIDs?.count ?? 0) <= CreatorFeedInput.maxRemembered }) else { throw CreatorFeedError.storage }
            } else { s = Shelf() }
            cached = s; return s
        } catch { throw CreatorFeedError.storage }
    }
    private func put(_ s: Shelf) throws {
        do {
            let bytes = try JSONEncoder().encode(s)
            guard bytes.count <= EncryptedCreatorShelf.limit else { throw CreatorFeedError.limit }
            try backing.save(bytes); cached = s
        } catch let e as CreatorFeedError { throw e } catch { throw CreatorFeedError.storage }
    }
    func creators() async throws -> [CreatorListing] {
        try await authorize(); return try shelf().creators.map { .init(id:$0.id, name:$0.name) }
    }
    func subscriptions() async throws -> [CreatorFeedListing] {
        try await authorize(); return try shelf().feeds.map { .init(id:$0.id,name:$0.name,itemCount:$0.items.count) }
    }
    /// Editor-only read. Revalidate saved bookmarks without opening them or exposing URLs in list rows.
    func creatorHomepage(for id: UUID) async throws -> URL {
        try await authorize()
        guard let creator = try shelf().creators.first(where: { $0.id == id }) else { throw CreatorFeedError.notFound }
        guard let url = CreatorFeedInput.url(creator.url.absoluteString) else { throw CreatorFeedError.invalidURL }
        return url
    }

    /// Editor-only reads. A feed URL can carry a private query; keep it out of listings and logs.
    func feedAddress(for id: UUID) async throws -> URL {
        try await authorize()
        guard let feed = try shelf().feeds.first(where: { $0.id == id }) else { throw CreatorFeedError.notFound }
        guard let url = CreatorFeedInput.url(feed.url.absoluteString, isFeed: true) else { throw CreatorFeedError.invalidURL }
        return url
    }

    func authorizedRecoveryHomepage(for id: UUID) async throws -> URL? {
        try await authorize()
        guard let feed = try shelf().feeds.first(where: { $0.id == id }) else { throw CreatorFeedError.notFound }
        guard let home = feed.policy?.publicHomepage else { return nil }
        guard let valid = CreatorPublicURL.clean(home.absoluteString, origin: feed.url) else {
            throw CreatorFeedError.authorizationRequired
        }
        return valid
    }

    func items(for id: UUID) async throws -> [CreatorItemListing] {
        try await authorize()
        guard let feed = try shelf().feeds.first(where: { $0.id == id }) else { throw CreatorFeedError.notFound }
        let read=Set(feed.readIDs ?? [])
        return feed.items.map { item in var row=item.listing;row.isRead=read.contains(item.id);return row }
    }
    /// Separate from activation: the UI decides when an entry is marked as read.
    func setItemRead(_ read:Bool, feed id:UUID, item:String) async throws {
        try await authorize();var s=try shelf()
        guard let i=s.feeds.firstIndex(where:{ $0.id==id }), s.feeds[i].items.contains(where:{$0.id==item}) else { throw CreatorFeedError.notFound }
        var ids=Set(s.feeds[i].readIDs ?? [])
        if read { guard ids.insert(item).inserted else { return } } else { guard ids.remove(item) != nil else { return } }
        s.feeds[i].readIDs=ids.sorted();try put(s)
    }
    /// No network, no private feed addresses: this view reveals only the already-authorized, clean same-origin candidate.
    func replacementCandidate(for id:UUID) async throws -> CreatorRecoveryPreview? {
        try await authorize();guard let f=try shelf().feeds.first(where:{ $0.id==id }) else { throw CreatorFeedError.notFound }
        guard f.policy?.enabled != false else { throw CreatorFeedError.sourceDisabled }
        guard let p=f.staged, now().timeIntervalSince(p.discovered)<=86400 else { return nil }
        return .init(id:p.id,address:p.address,itemCount:p.items.count,discovered:p.discovered)
    }
    /// Dismiss only the reviewed snapshot. Do not spend or reset the recovery budget.
    func dismissReplacement(feed id: UUID, candidate: UUID) async throws {
        try await authorize()
        var s = try shelf()
        guard let i = s.feeds.firstIndex(where: { $0.id == id }) else { throw CreatorFeedError.notFound }
        guard s.feeds[i].staged?.id == candidate else { throw CreatorFeedError.stale }
        s.feeds[i].staged = nil
        if s.feeds[i].health?.lastError == .reviewCandidate { s.feeds[i].health?.lastError = nil }
        try put(s)
        cancel(id)
    }

    /// Accept the exact staged snapshot locally. Does not bypass server backoff or issue another request.
    func confirmReplacement(feed id:UUID, candidate:UUID) async throws -> CreatorRefresh {
        try await authorize();let s=try shelf()
        guard let f=s.feeds.first(where:{ $0.id==id }) else { throw CreatorFeedError.notFound }
        guard f.policy?.enabled != false else { throw CreatorFeedError.sourceDisabled }
        if let until=f.health?.rateLimitedUntil, now()<until { throw CreatorFeedError.rateLimited }
        guard let p=f.staged, p.id==candidate, now().timeIntervalSince(p.discovered)<=86400,
              let home=f.policy?.publicHomepage, CreatorPublicURL.clean(p.address.absoluteString,origin:home) != nil else { throw CreatorFeedError.stale }
        cancel(id)
        return try publish(.init(status:200,items:p.items,etag:nil,modified:nil,route:.advertisedFeed,endpoint:p.address),
                           id:id,expectedURL:f.url,confirmed:p.address)
    }
    @discardableResult
    func saveCreator(id: UUID? = nil, name: String, homepage: String) async throws -> UUID {
        try await authorize()
        let name = try CreatorFeedInput.name(name)
        guard let url = CreatorFeedInput.url(homepage) else { throw CreatorFeedError.invalidURL }
        var s = try shelf()
        // Fragments can designate different creator profiles on the same SPA.
        let key = CreatorFeedInput.addressKey(url)
        guard !s.creators.contains(where: { $0.id != id && CreatorFeedInput.addressKey($0.url) == key && $0.url.fragment == url.fragment }) else { throw CreatorFeedError.duplicate }
        let finalID: UUID
        if let id {
            guard let i = s.creators.firstIndex(where: { $0.id == id }) else { throw CreatorFeedError.notFound }
            s.creators[i].name = name; s.creators[i].url = url; finalID = id
        } else {
            guard s.creators.count < 512 else { throw CreatorFeedError.limit }
            finalID = UUID(); s.creators.append(.init(id:finalID,name:name,url:url))
        }
        try put(s); return finalID
    }
    func removeCreator(_ id: UUID) async throws {
        try await authorize(); var s = try shelf()
        guard let i = s.creators.firstIndex(where: { $0.id == id }) else { throw CreatorFeedError.notFound }
        s.creators.remove(at:i); try put(s)
    }
    /// Adding or editing a subscription does NOT fetch it.
    @discardableResult
    func subscribe(_ address: String, name label: String? = nil, replacing id: UUID? = nil) async throws -> UUID {
        try await authorize()
        guard let url = CreatorFeedInput.url(address,isFeed:true) else { throw CreatorFeedError.invalidURL }
        let name = try CreatorFeedInput.name(label ?? url.host ?? FL("订阅")), key = CreatorFeedInput.addressKey(url)
        var s = try shelf()
        guard !s.feeds.contains(where: { $0.id != id && CreatorFeedInput.addressKey($0.url) == key }) else { throw CreatorFeedError.duplicate }
        if let id {
            guard let i = s.feeds.firstIndex(where: { $0.id == id }) else { throw CreatorFeedError.notFound }
            if CreatorFeedInput.addressKey(s.feeds[i].url) != key {
                s.feeds[i] = .init(id:id,name:name,url:url); try put(s); cancel(id)
            } else { s.feeds[i].name = name; try put(s) }
            return id
        }
        guard s.feeds.count < 128 else { throw CreatorFeedError.limit }
        let id = UUID(); s.feeds.append(.init(id:id,name:name,url:url)); try put(s); return id
    }
    /// Save a new endpoint without replacing the user's subscription. Compare the address
    /// shown in the editor, but merge against the latest shelf (including any new read marks).
    func changeAddress(of id: UUID, to address: String, expecting current: URL) async throws {
        try await authorize()
        var s = try shelf()
        guard let i = s.feeds.firstIndex(where: { $0.id == id }) else { throw CreatorFeedError.notFound }
        var feed = s.feeds[i]
        guard feed.url == current else { throw CreatorFeedError.stale }
        guard let url = CreatorFeedInput.url(address, isFeed: true) else { throw CreatorFeedError.invalidURL }
        let key = CreatorFeedInput.addressKey(url)
        guard !s.feeds.contains(where: { $0.id != id && CreatorFeedInput.addressKey($0.url) == key })
        else { throw CreatorFeedError.duplicate }
        // A spelling-only edit must not discard validators, reset a cooldown or interrupt a refresh.
        guard CreatorFeedInput.addressKey(feed.url) != key else { return }

        let sameHost = feed.url.host?.lowercased() == url.host?.lowercased()
        let backoff = sameHost ? feed.health?.rateLimitedUntil : nil
        feed.health = backoff.map { CreatorSourceHealth(rateLimitedUntil: $0) }
        feed.etag = nil
        feed.modified = nil
        feed.staged = nil
        feed.approvedReplacement = nil
        // Keep the snapshot for the bounded merge; it is not evidence that the new feed worked.
        feed.verifiedDirect = false
        if var policy = feed.policy {
            let keepHome = policy.publicHomepage.map { home in
                CreatorPublicURL.sameOrigin(home, current) && CreatorPublicURL.clean(home.absoluteString, origin: url) != nil
            } ?? false
            if !keepHome {
                policy.publicHomepage = nil
                policy.usePageIndex = false
            }
            policy.revision = UUID()
            feed.policy = policy
        }
        feed.url = url
        s.feeds[i] = feed
        // No suspension between commit and cancellation: no old response can publish in between.
        try put(s)
        cancel(id)
    }
    func unsubscribe(_ id: UUID) async throws {
        try await authorize(); var s = try shelf()
        guard let i = s.feeds.firstIndex(where: { $0.id == id }) else { throw CreatorFeedError.notFound }
        s.feeds.remove(at:i); try put(s); cancel(id)
    }
    /// An independently controlled, explicitly public publisher. Never infer a homepage from an account/feed URL.
    func configureSource(_ id: UUID, enabled: Bool, authorizedPublicHomepage: String? = nil,
                         confirmPublicPublisher: Bool = false, usePageIndex: Bool = false) async throws {
        try await authorize(); var s = try shelf()
        guard let i=s.feeds.firstIndex(where:{ $0.id==id }) else { throw CreatorFeedError.notFound }
        let previous = s.feeds[i].policy ?? .init(), primary=s.feeds[i].url
        let home: URL?
        if let raw=authorizedPublicHomepage {
            guard confirmPublicPublisher, CreatorPublicURL.clean(primary.absoluteString) != nil,
                  let u=CreatorPublicURL.clean(raw,origin:primary) else { throw CreatorFeedError.authorizationRequired }
            home=u
        } else { guard !usePageIndex else { throw CreatorFeedError.authorizationRequired };home=nil }
        if previous.enabled==enabled && previous.publicHomepage==home && previous.usePageIndex==usePageIndex { return }
        s.feeds[i].policy = .init(enabled:enabled,publicHomepage:home,usePageIndex:usePageIndex)
        s.feeds[i].staged=nil;s.feeds[i].approvedReplacement=nil
        // Changing the policy cannot clear server backoff/a previous recovery budget.
        try put(s); cancel(id)
    }
    func sourceStatus(_ id: UUID) async throws -> CreatorSourceStatus {
        try await authorize()
        guard let f=try shelf().feeds.first(where:{ $0.id==id }) else { throw CreatorFeedError.notFound }
        let p=f.policy ?? .init(), h=f.health ?? .init()
        return .init(enabled:p.enabled,recoveryEnabled:p.publicHomepage != nil,pageIndexEnabled:p.usePageIndex,
                     cachedItems:f.items.count,lastRoute:h.lastRoute,lastError:h.lastError,lastSuccess:h.lastSuccess,
                     nextRecovery:h.nextRecovery,rateLimitedUntil:h.rateLimitedUntil)
    }
    private func checkFlight(_ id:UUID, _ ticket:UUID, _ epoch:UInt64, _ revision:UUID?) async throws {
        guard try await authorize()==epoch, flights[id]?.ticket==ticket,
              let f=try shelf().feeds.first(where:{ $0.id==id }), f.policy?.revision==revision,
              f.policy?.enabled != false else { throw CreatorFeedError.stale }
    }
    private func reserveRecovery(_ id:UUID,_ ticket:UUID,_ epoch:UInt64,_ revision:UUID?) async throws {
        try await checkFlight(id,ticket,epoch,revision)
        var s=try shelf()
        guard let i=s.feeds.firstIndex(where:{ $0.id==id }) else { throw CreatorFeedError.stale }
        var h=s.feeds[i].health ?? .init();let stamp=now()
        if let after=h.nextRecovery, stamp<after { throw CreatorFeedError.cooldown }
        h.nextRecovery=stamp.addingTimeInterval(3600); s.feeds[i].health=h;try put(s)
    }
    func cancel(_ id: UUID) { flights.removeValue(forKey:id)?.job.cancel() }
    func revoke(_ epoch: UInt64) { for id in flights.filter({ $0.value.epoch == epoch }).keys { cancel(id) } }
    func cancelAll() { let pending = flights.values.map(\.job); flights.removeAll(); pending.forEach { $0.cancel() } }

    func creatorAction(_ id: UUID) async throws -> CreatorAction {
        try await authorize()
        guard let c = try shelf().creators.first(where: { $0.id == id }),
              let safe = CreatorFeedInput.url(c.url.absoluteString) else { throw CreatorFeedError.notFound }
        return .website(safe)
    }
    func itemAction(feed: UUID, item: String, originalOnly: Bool = false) async throws -> CreatorAction {
        try await authorize()
        guard let f=try shelf().feeds.first(where:{ $0.id==feed }) else { throw CreatorFeedError.notFound }
        guard f.policy?.enabled != false else { throw CreatorFeedError.sourceDisabled }
        guard let v=f.items.first(where:{ $0.id==item }) else { throw CreatorFeedError.notFound }
        let page = v.original.flatMap { CreatorFeedInput.url($0.absoluteString) }
        if !originalOnly, let media = v.media.flatMap({ CreatorFeedInput.url($0.absoluteString) }) { return .media(media,title:v.title,original:page) }
        if let page { return .website(page) }
        throw CreatorFeedError.noAction
    }
    /// Per-feed single-flight; caller cancellation, unsubscribe, replacement or revocation cannot publish a late result.
    func refresh(_ id: UUID) async throws -> CreatorRefresh {
        let epoch = try await authorize()
        guard let feed = try shelf().feeds.first(where: { $0.id == id }) else { throw CreatorFeedError.notFound }
        guard feed.policy?.enabled != false else { throw CreatorFeedError.sourceDisabled }
        if let d=feed.health?.rateLimitedUntil, now()<d { throw CreatorFeedError.rateLimited }
        guard flights[id] == nil else { throw CreatorFeedError.busy }
        guard let url = CreatorFeedInput.url(feed.url.absoluteString,isFeed:true) else { throw CreatorFeedError.invalidURL }
        var req = URLRequest(url:url); req.httpMethod = "GET"
        req.setValue(CreatorSourceAdapters.accept, forHTTPHeaderField:"Accept")
        if let v = CreatorFeedInput.validator(feed.etag) { req.setValue(v,forHTTPHeaderField:"If-None-Match") }
        if let v = CreatorFeedInput.validator(feed.modified) { req.setValue(v,forHTTPHeaderField:"If-Modified-Since") }
        let request=req, http=self.http, ticket=UUID(), gate=self.enabled, clock=self.now, publicHTTP=self.publicHTTP
        let revision=feed.policy?.revision, home=feed.policy?.publicHomepage, index=feed.policy?.usePageIndex==true
        let job=Task.detached(priority:.utility) { [self] () throws -> Download in
            try Task.checkCancellation();guard await gate()==epoch else { throw CreatorFeedError.disabled }
            try Task.checkCancellation()
            let r = try await http.fetch(request)
            try Task.checkCancellation()
            guard r.data.count<=CreatorFeedInput.maxBody else { throw CreatorFeedError.tooLarge }
            try CreatorPublicRecovery.enforce(r,now:clock())
            let etag=CreatorFeedInput.validator(r.etag), mod=CreatorFeedInput.validator(r.modified)
            if r.status==304 {
                guard feed.hasSnapshot && (request.value(forHTTPHeaderField:"If-None-Match") != nil || request.value(forHTTPHeaderField:"If-Modified-Since") != nil) else { throw CreatorFeedError.invalidResponse }
                return .init(status:304,items:[],etag:etag,modified:mod)
            }
            var qualifies=false, legacyDeclared:URL?
            if r.status==200 {
                if ["text/html","application/xhtml+xml"].contains(CreatorPublicURL.mime(r.mime)) {
                    // Some honest publishers mislabel valid XML/JSON as HTML. A structurally valid
                    // feed still goes through the direct adapter; actual web pages are never run.
                    do { let items=try CreatorSourceAdapters.parse(r.data,at:r.finalURL)
                        return .init(status:200,items:items,etag:etag,modified:mod)
                    } catch let e as CreatorFeedError where e == .unsupportedFeed || e == .invalidXML {}
                    // Require a previously healthy feed AND positive structured publisher markers, not an
                    // arbitrary HTML login/challenge/error. Never treat damaged XML or a broken connection as format loss.
                    guard feed.verifiedDirect ?? (feed.hasSnapshot && (feed.health?.lastRoute == nil || feed.health?.lastRoute == .directFeed)), home != nil else { throw CreatorFeedError.unsupportedFeed }
                    let page=try CreatorPublisherPage(data:r.data,page:r.finalURL,readIndex:index)
                    guard page.alternate != nil || !page.items.isEmpty else { throw CreatorFeedError.unsupportedFeed }
                    legacyDeclared=page.uniqueAlternate ? page.alternate : nil; qualifies=true
                } else {
                    return .init(status:200,items:try CreatorSourceAdapters.parse(r.data,at:r.finalURL),etag:etag,modified:mod)
                }
            } else if r.status==410 { qualifies=true }
            else if r.status==404 {
                guard let first=feed.health?.missingSince, clock().timeIntervalSince(first)>=300 else { throw CreatorSourceFault(.missing,missing:true) }
                qualifies=true
            } else { throw CreatorFeedError.httpFailure }
            guard qualifies, let home, CreatorPublicURL.sameOrigin(url,r.finalURL) else {
                throw CreatorSourceFault(r.status==200 ? .unsupportedFeed : .missing,missing:r.status==404)
            }
            try await reserveRecovery(id,ticket,epoch,revision)
            let result=try await CreatorPublicRecovery.run(home:home,primary:url,usePageIndex:index,transport:publicHTTP,now:clock,
                check:{ try await self.checkFlight(id,ticket,epoch,revision) })
            // IDs from different feed documents are NOT globally unique. Keep "1" from a
            // replacement or metadata page distinct, including its read status and cached title.
            let lane=CreatorFeedInput.addressKey(result.endpoint)
            let rows=result.items.map { item in var copy=item;copy.id=CreatorFeedInput.hash("published:"+lane+"|"+item.id);return copy }
            return .init(status:200,items:rows,etag:nil,modified:nil,route:result.route,endpoint:result.endpoint,
                         directDeclaration:legacyDeclared.map(CreatorFeedInput.addressKey)==lane)
        }
        flights[id] = .init(ticket:ticket,epoch:epoch,job:job)
        defer { if flights[id]?.ticket == ticket { flights.removeValue(forKey:id) } }
        let r: Download
        do { r = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() } }
        catch is CancellationError { throw CancellationError() }
        catch {
            let fault=(error as? CreatorSourceFault) ?? .init((error as? CreatorFeedError) ?? .network)
            try await checkFlight(id,ticket,epoch,revision)
            var s=try shelf();guard let i=s.feeds.firstIndex(where:{ $0.id==id }) else { throw CreatorFeedError.stale }
            var h=s.feeds[i].health ?? .init();if fault.reason != .cooldown || h.lastError==nil { h.lastError=fault.reason }
            if fault.missing { if h.missingSince==nil { h.missingSince=now() } }
            else if fault.reason != .cooldown { h.missingSince=nil }
            if let retry=fault.retry { h.rateLimitedUntil=retry }
            let dropCandidate = s.feeds[i].staged != nil && [.robotsDenied,.accessDenied,.tls,.rateLimited].contains(fault.reason)
            // The first failure and every actual transition remain durable. An unchanged failure
            // must not re-encode, encrypt, fsync and rename the entire shelf on each retry.
            if s.feeds[i].health != h || dropCandidate {
                if dropCandidate { s.feeds[i].staged=nil }
                s.feeds[i].health=h; try put(s)
            }
            throw fault.reason
        }
        guard try await authorize() == epoch else { throw CreatorFeedError.stale }
        guard flights[id]?.ticket == ticket else { throw CreatorFeedError.stale }
        if r.route == .advertisedFeed, let endpoint=r.endpoint, !r.directDeclaration,
           feed.approvedReplacement.map(CreatorFeedInput.addressKey) != CreatorFeedInput.addressKey(endpoint) {
            // A home page can advertise a different column. Same origin is authorization to check
            // metadata, not an identity assertion. Cache separately; do not rewrite any visible item.
            var s=try shelf();guard let i=s.feeds.firstIndex(where:{ $0.id==id }) else { throw CreatorFeedError.stale }
            s.feeds[i].staged = .init(id:UUID(),address:endpoint,items:r.items,discovered:now())
            var h=s.feeds[i].health ?? .init();h.lastError = .reviewCandidate;s.feeds[i].health=h
            try put(s);throw CreatorFeedError.reviewCandidate
        }
        return try publish(r,id:id,expectedURL:feed.url,confirmed:r.directDeclaration ? r.endpoint : nil)
    }
    private func publish(_ r:Download,id:UUID,expectedURL:URL,confirmed:URL?) throws -> CreatorRefresh {
        var s=try shelf()
        guard let i=s.feeds.firstIndex(where:{ $0.id==id && $0.url==expectedURL }) else { throw CreatorFeedError.stale }
        var f=s.feeds[i], h=s.feeds[i].health ?? .init()
        f.staged=nil;if let confirmed { f.approvedReplacement=confirmed }
        f.verifiedDirect = r.route == .directFeed || (f.verifiedDirect ?? (f.hasSnapshot && (h.lastRoute == nil || h.lastRoute == .directFeed)))
        h.lastRoute=r.route;h.lastSuccess=now();h.lastError=nil;h.rateLimitedUntil=nil
        if r.route == .directFeed { h.missingSince=nil }
        f.health=h
        if r.status == 304 {
            if let v = r.etag { f.etag = v }; if let v = r.modified { f.modified = v }
            s.feeds[i]=f;try put(s)
            return .init(notModified:true,inserted:0,total:f.items.count)
        }
        let previous = Dictionary(uniqueKeysWithValues:f.items.enumerated().map { ($0.element.id,$0.offset) })
        let known = Set(f.observedIDs ?? []).union(previous.keys)
        let observed = r.items.map(\.id), incoming = Set(observed)
        let published = r.items.map { item in
            var row = item
            row.route = r.route
            return row
        }
        let combined = published + f.items.filter { !incoming.contains($0.id) }
        f.items = Self.rememberedWindow(combined, previous: previous, known: known, hasSnapshot: f.hasSnapshot)
        let visible=Set(f.items.map(\.id));f.readIDs=f.readIDs?.filter(visible.contains)
        let inserted = f.items.filter { !known.contains($0.id) && incoming.contains($0.id) }.count
        f.hasSnapshot = true; f.observedIDs = observed; f.etag = r.etag; f.modified = r.modified
        s.feeds[i] = f; try put(s)
        return .init(notModified:false,inserted:inserted,total:f.items.count)
    }

    /// RSS/Atom order is not guaranteed. Preserve chronological order among dated entries and
    /// surface genuinely new undated entries, without assigning invented publication dates.
    private static func rememberedWindow(_ combined: [CreatorFeedItem], previous: [String: Int],
                                         known: Set<String>, hasSnapshot: Bool) -> [CreatorFeedItem] {
        func tier(_ e: CreatorFeedItem) -> Int {
            if e.date != nil { return 1 }
            if hasSnapshot, !known.contains(e.id) { return 0 }
            return previous[e.id] == nil ? 3 : 2
        }
        let ordered = combined.enumerated().sorted { a,b in
            let x = tier(a.element), y = tier(b.element)
            if x != y { return x < y }
            if let ad = a.element.date, let bd = b.element.date, ad != bd { return ad > bd }
            if x == 2, let ai = previous[a.element.id], let bi = previous[b.element.id], ai != bi { return ai < bi }
            return a.offset < b.offset
        }.map(\.element)

        // A second 200 with the same mixed feed must not demote yesterday's new undated
        // entry below a full window of dated entries and erase its read flag. Carry its old
        // position forward, shifted by arrivals at the head. Only IDs in the prior visible
        // window have slots; already-seen off-screen rows never count as new arrivals.
        let cap = CreatorFeedInput.maxRemembered
        let shift = ordered.prefix { !known.contains($0.id) }.count
        var remaining = ordered.lazy.filter { tier($0) != 2 }.makeIterator()
        var result: [CreatorFeedItem] = []
        result.reserveCapacity(min(cap, ordered.count))
        for row in ordered where tier(row) == 2 {
            guard let position = previous[row.id] else { continue }
            let target = min(cap, position + shift)
            while result.count < target, let next = remaining.next() { result.append(next) }
            if result.count == cap { return result }
            result.append(row)
        }
        while result.count < cap, let next = remaining.next() { result.append(next) }
        return result
    }
}
