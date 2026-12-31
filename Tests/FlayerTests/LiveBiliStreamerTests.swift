import Combine
import Foundation
import Testing
@testable import Flayer

extension DriveStubSerial {
    @MainActor @Suite(.serialized, OfflineDiskIsolation())
    struct LiveBiliStreamerTests {
        private typealias Answer = DriveStubProtocol.Answer
        private nonisolated static let known = "星环战记" // l10n-ignore
        private nonisolated static let answer = Data(#"{"code":0,"data":{"info":{"uname":"  星\u0001环战记  "}}}"#.utf8) // l10n-ignore
        private nonisolated static let profilePath = "/live_user/v1/Master/info"

        // The real adapter reads the stubbed room_init/get_info. Stream selection really runs,
        // but candidate bytes and the line probe are local, not a platform/CDN or installed helper.
        private struct Adapter: LiveSiteAdapter {
            let native = BilibiliLiveAdapter(), media: URL
            var platform: FlayerLivePlatformInfo { native.platform }
            func match(_ url: URL) -> FlayerLivePlatformMatch? { native.match(url) }
            func resolveRoom(_ match: FlayerLivePlatformMatch, session: LiveHTTPSession) async throws -> LiveRoomInfo {
                try await native.resolveRoom(match, session: session)
            }
            func fetchStreams(_ room: LiveRoomInfo, session: LiveHTTPSession) async throws -> [LiveStreamCandidate] {
                [.init(id: "local", variantID: "local", label: "fixture", url: media, transport: .http, lineID: "first", confirmedQualityRank: 720, height: 720),
                 .init(id: "alternative", variantID: "alternate", label: "fixture", url: media, transport: .http, lineID: "second", confirmedQualityRank: 480, height: 480)]
            }
        }

        private static func install(_ profile: Answer? = nil, uidJSON: String? = "710", retryInit: Bool = false,
                                    profileStarted: AsyncStream<URLRequest>.Continuation? = nil) {
            let answer = profile ?? .init(body: Self.answer)
            DriveStubProtocol.install { request in
                switch request.url?.lastPathComponent {
                case "room_init":
                    if retryInit && DriveStubProtocol.requests.filter({ $0.url?.lastPathComponent == "room_init" }).count == 1 {
                        return .init(failure: .timedOut)
                    }
                    let other = request.url?.query == "id=7"
                    let uid = other ? nil : uidJSON
                    let field = uid.map { ",\"uid\":" + $0 } ?? ""
                    return .init(body: Data("{\"code\":0,\"data\":{\"room_id\":\(other ? 700000 : 600000),\"live_status\":1\(field)}}".utf8))
                case "get_info": return .init(body: Data(#"{"code":0,"data":{"title":"时轨之门"}}"#.utf8)) // l10n-ignore
                case "info": profileStarted?.yield(request); return answer
                default: return .init(body: Data("{}".utf8))
                }
            }
        }
        private static var profiles: [URLRequest] { DriveStubProtocol.requests.filter { $0.url?.path == profilePath } }

        /// The app's own lookup with only its network replaced. One that does not take the network it is given is stopped here,
        /// before it can ask the real platform.
        private static func lookup(of given: LiveRoomStreamer? = nil,
                                   _ configure: @escaping (URLSessionConfiguration) -> Void = { $0.protocolClasses = [DriveStubProtocol.self] }) throws -> LiveRoomStreamer.Fetch {
            let streamer = given ?? LiveRoomStreamer()
            var configured = false
            streamer.configureSession = { configure($0); configured = true }
            let fetch = streamer.fetch
            try #require(configured, "the lookup has a network of its own")
            return fetch
        }
        private static func request(_ address: String = "https://api.live.bilibili.com/live_user/v1/Master/info?uid=710") throws -> URLRequest {
            URLRequest(url: try #require(URL(string: address)))
        }

        // Park an already-delivered response. It ignores cancellation, so stale data is actually
        // handed back to the production task. release() may be called before enter().
        private actor Gate {
            private var released = false, arrived = false, ended = false
            private var parked: [CheckedContinuation<Void, Never>] = [], observed: CheckedContinuation<Void, Never>?
            func enter() async {
                arrived = true; observed?.resume(); observed = nil
                if !released { await withCheckedContinuation { parked.append($0) } }
            }
            func finish() { ended = true; observed?.resume(); observed = nil }
            func waitForArrival() async -> Bool {
                if !arrived && !ended { await withCheckedContinuation { observed = $0 } }
                return arrived
            }
            func release() { released = true; let all = parked; parked.removeAll(); for waiter in all { waiter.resume() } }
        }

        @MainActor private struct Rig {
            let c: PlaybackCoordinator, store: LiveSessionStore, page: URL, media: URL, gate: Gate
            func open(_ url: URL? = nil) async throws {
                try await c.open(.init(source: .url(url ?? page), autoplay: false, enginePreference: .mpv))
            }
            @MainActor func job() throws -> Task<Void, Never> { try #require(c.liveRoomStreamer.task) }
            @MainActor func arrived() async throws -> Task<Void, Never> {
                let job = try job(), gate = gate
                Task { await job.value; await gate.finish() }
                try #require(await gate.waitForArrival())
                return job
            }
        }
        private func withRig(video: Bool = false, hold: Bool = false, _ body: @MainActor (Rig) async throws -> Void) async throws {
            let dir = try AudioTestSupport.makeFolder("live-bili-streamer")
            defer { try? FileManager.default.removeItem(at: dir) }
            let c = LiveRecentRoomTests.player(dir), store = LiveSessionStore(), page = try LiveRecentRoomTests.page()
            defer { c.library.close() }
            let media: URL
            if video { media = try await ArtworkTestSupport.makeVideo(at: dir.appendingPathComponent("clip.mkv"), size: "240x160") }
            else {
                media = dir.appendingPathComponent("fixture.wav")
                try Data(SurroundFixtures.wav(channels: 1, rate: 8000, data: [UInt8](repeating: 0, count: 64000))).write(to: media)
            }
            let transport = URLSession(configuration: DriveStubProtocol.configuration)
            defer { transport.invalidateAndCancel() }
            let lookup = try Self.lookup(of: c.liveRoomStreamer), gate = Gate()
            c.liveRoomStreamer.fetch = { req, cap in
                #expect(cap == 65_536 && req.timeoutInterval == 10 && !req.httpShouldHandleCookies)
                #expect(req.httpMethod == "GET" && req.httpBody == nil && req.url?.scheme == "https")
                #expect(req.allHTTPHeaderFields?.keys.map { $0.lowercased() }.sorted() == ["user-agent"])
                #expect(req.value(forHTTPHeaderField: "User-Agent") == "Flayer")
                let data = try await lookup(req, cap)
                if hold { await gate.enter() }
                return data
            }
            Self.install()
            c.liveResolver = NativeLiveResolver(registry: .init(adapters: [Adapter(media: media)]),
                session: .init(store: store, session: transport), selector: .init(probe: { _,_ in 1 }), capabilities: .init())
            do { try await body(Rig(c: c, store: store, page: page, media: media, gate: gate)) }
            catch { await gate.release(); await c.shutdown(); throw error }
            await gate.release(); await c.shutdown()
        }

        @Test(.timeLimit(.minutes(1))) func openedBiliRoomPublishesPublicNameToPlayerAndDurableHistory() async throws {
            try await withRig { rig in
                let c = rig.c, page = rig.page
                let domain = try #require(LivePlatformMatcher.cookieDomains["bilibili"]?.first)
                let cookie = try #require(HTTPCookie(properties: [.name:"fixtureSession", .value:UUID().uuidString, .domain:domain, .path:"/"]))
                await rig.store.importCookies([cookie], platformID: "bilibili")
                Self.install(.init(body: Self.answer, headers: ["Set-Cookie":"fixtureReturn=\(UUID().uuidString); Path=/"]))
                // Control the *engine*, not the enrichment, so an early response really precedes recordOpened.
                c.scriptedEngineOpen = { _,_ in let job = try rig.job(); await job.value }
                c.willCommitOpen = {
                    #expect(c.library.item(for: page) == nil)
                    #expect(c.model.live?.streamer == Self.known)
                }
                var published: [String] = []
                let receipt = c.library.$recentItems.dropFirst().sink { rows in
                    if let row = rows.first(where: { $0.url == page }) { published.append(row.artist) }
                }
                defer { receipt.cancel(); c.scriptedEngineOpen = nil; c.willCommitOpen = nil }
                try await rig.open()
                #expect(Self.profiles.count == 1)
                let request = try #require(Self.profiles.first)
                let url = try #require(request.url)
                #expect(VodPublicMetadataTransport().permitted(url))
                #expect(url.host == "api." + (page.host ?? "") && url.query == "uid=710")
                #expect(request.value(forHTTPHeaderField: "Cookie") == nil && request.value(forHTTPHeaderField: "Authorization") == nil)
                #expect(DriveStubProtocol.requests.contains { $0.url?.lastPathComponent == "room_init" && $0.value(forHTTPHeaderField: "Cookie") != nil })
                #expect(await rig.store.cookiesForPlatform("bilibili").map(\.name) == ["fixtureSession"])
                #expect(published == [Self.known])
                #expect(c.model.live?.streamer == Self.known)
                let reader = MediaLibrary(databaseURL: c.library.databaseURL)
                defer { reader.close() }
                #expect(reader.item(for: page)?.artist == Self.known)
            }
        }

        @Test(.timeLimit(.minutes(1))) func lateNameAllowsRealFrameThenPublishesExactlyOnceWithoutBackfillingEvents() async throws {
            try await withRig(video: true, hold: true) { rig in
                let c = rig.c, page = rig.page
                c.livePictureEncode = { _ in nil } // this test counts metadata, not unrelated thumbnail publications
                let (frames, signal) = AsyncStream<URL>.makeStream(bufferingPolicy: .bufferingNewest(1))
                c.acceptedLiveEarlyFrame = { signal.yield($0) }
                defer { signal.finish() }
                var observed = frames.makeAsyncIterator()
                // A past history event predates this visit.
                c.library.noteOpened(source: MediaSource(url: page))
                try await rig.open()
                let job = try await rig.arrived()
                try #require(await observed.next() == page)
                #expect(c.model.phase == .paused && c.model.live?.streamer == nil)
                let first = try #require(c.library.item(for: page))
                let events = c.library.historyEntries(limit: 4).map { ($0.id, $0.title) }
                #expect(first.artist.isEmpty && events.count == 2)
                let reader = MediaLibrary(databaseURL: c.library.databaseURL)
                defer { reader.close() }
                var publishes = 0
                let receipt = c.library.$recentItems.dropFirst().sink { _ in publishes += 1 }
                defer { receipt.cancel() }
                await rig.gate.release(); await job.value
                #expect(c.model.live?.streamer == Self.known)
                #expect(reader.item(for: page)?.artist == Self.known && publishes == 1)
                let after = c.library.historyEntries(limit: 4)
                #expect(after.map(\.id) == events.map { $0.0 } && after.map(\.title) == events.map { $0.1 })
            }
        }

        @Test(.timeLimit(.minutes(1)), arguments: ["401","403","429","timeout","stall","stalledBody","redirect","nonzero","broken","missing","blank","oversize"])
        func refusedOrInvalidAnswersNeverAffectOpeningOrCauseASecondAttempt(_ scenario: String) async throws {
            let reply: Answer
            switch scenario {
            case "401","403","429": reply = .init(status: Int(scenario)!)
            case "timeout": reply = .init(failure: .timedOut)
            case "stall": reply = .init(holdResponse: true)
            case "stalledBody": reply = .init(holdBody: true)
            case "redirect": reply = .init(status: 302, location: "https://other.invalid/profile")
            case "nonzero": reply = .init(body: Data(#"{"code":-1,"data":{"info":{"uname":"星环战记"}}}"#.utf8)) // l10n-ignore
            case "broken": reply = .init(body: Data("{".utf8))
            case "missing": reply = .init(body: Data(#"{"code":0,"data":{}}"#.utf8))
            case "blank": reply = .init(body: Data(#"{"code":0,"data":{"info":{"uname":"  \u0001 \n "}}}"#.utf8))
            default: reply = .init(body: Self.answer + Data(repeating: 32, count: 65_536))
            }
            try await withRig { rig in
                let c = rig.c
                Self.install(reply)
                try await rig.open()
                let job = try rig.job(); await job.value
                #expect(c.model.phase == .paused && c.model.live?.streamer == nil)
                #expect(c.library.item(for: rig.page)?.artist == "")
                #expect(c.liveResolution?.warnings.isEmpty == true)
                // A sentinel after the finished enrichment bounds the actual player event stream.
                let marker = UUID().uuidString
                c.announceMessage(marker, symbol: nil)
                var events = c.events.makeAsyncIterator()
                notices: while let event = await events.next() {
                    switch event {
                    case .message(let text, _): if text == marker { break notices }; Issue.record("unexpected player message")
                    case .error: Issue.record("unexpected player error")
                    default: break
                    }
                }
                try await c.recoverLive(token: c.generation, refreshOnly: true)
                try await c.selectLiveVariant("alternate")
                #expect(c.model.live?.selectedVariantID == "alternate" && c.model.live?.streamer == nil)
                #expect(Self.profiles.count == 1)
                #expect(!DriveStubProtocol.requests.contains { $0.url?.host == "other.invalid" })
            }
        }

        @Test(.timeLimit(.minutes(1)), arguments: [false, true])
        func retryRefreshQualityAndLineOnlySpendOneRequest(_ hold: Bool) async throws {
            try await withRig(hold: hold) { rig in
                let c = rig.c
                Self.install(retryInit: true)
                try await rig.open()
                func initCount() -> Int { DriveStubProtocol.requests.filter { $0.url?.lastPathComponent == "room_init" }.count }
                #expect(initCount() == 2)
                let job = try rig.job()
                if hold { _ = try await rig.arrived() } else { await job.value }
                try await c.recoverLive(token: c.generation, refreshOnly: true)
                #expect(initCount() == 3)
                // Feed an expired lease into the existing recovery fixture; switching quality must
                // resolve the real room again, not just rebuild presentation from the previous stream.
                let current = try #require(c.liveResolution)
                let old = current.candidates.map { value in var v = value; v.expiresAt = .distantPast; return v }
                let expired = LiveRoomResolution(room: current.room, candidates: old, selected: old[0],
                    warnings: [], resolvedAt: current.resolvedAt, timing: current.timing)
                c.installLiveRecoveryFixtureForTesting(core: try #require(c.mpv), original: MediaSource(url: rig.page),
                    resolution: expired, retryBudget: .init(), deadline: .distantFuture)
                try await c.selectLiveVariant("alternate")
                #expect(initCount() == 4)
                try await c.selectLiveLine("second")
                #expect(c.model.live?.selectedLineID == "second")
                #expect(c.model.live?.streamer == (hold ? nil : Self.known))
                await rig.gate.release(); await job.value
                #expect(Self.profiles.count == 1 && c.model.live?.streamer == Self.known)
                #expect(c.library.item(for: rig.page)?.artist == Self.known)
            }
        }

        @Test(.timeLimit(.minutes(1)), arguments: ["clear","addresses","remove","delete","offThenOn","offAtOpen","laterVisit"])
        func delayedNameHonoursPrivacyAndExactVisit(_ change: String) async throws {
            try await withRig(hold: true) { rig in
                let c = rig.c, page = rig.page
                if change == "offAtOpen" { c.configuration.persistHistory = false }
                try await rig.open()
                let job = try await rig.arrived()
                let reader = MediaLibrary(databaseURL: c.library.databaseURL)
                defer { reader.close() }
                if change == "offAtOpen" {
                    #expect(reader.item(for: page) == nil)
                    c.configuration.persistHistory = true
                } else {
                    let id = try #require(c.library.item(for: page)?.id)
                    #expect(try c.library.toggleFavoritePersisted(url: page))
                    switch change {
                    case "clear": _ = c.library.clearHistory()
                    case "addresses": c.library.clearURLHistory()
                    case "remove": c.library.removeFromRecent(mediaIDs: [id])
                    case "delete": c.library.deleteItem(url: page)
                    case "offThenOn": c.configuration.persistHistory = false; c.configuration.persistHistory = true
                    default: reader.noteOpened(source: MediaSource(url: page)) // new history ID through an independent connection
                    }
                }
                let before = reader.item(for: page)
                var published = 0
                let receipt = c.library.$recentItems.dropFirst().sink { _ in published += 1 }
                defer { receipt.cancel() }
                await rig.gate.release(); await job.value
                #expect(c.model.live?.streamer == Self.known && published == 0)
                #expect(reader.item(for: page)?.artist == before?.artist)
                if ["delete","offAtOpen"].contains(change) { #expect(reader.item(for: page) == nil) }
                else { #expect(reader.item(for: page)?.artist == "") }
            }
        }

        @Test(.timeLimit(.minutes(1)), arguments: ["otherRoom","close","quit"])
        func supersededOrClosedVisitCancelsEvenWhenTheTransportAnswersAnyway(_ change: String) async throws {
            try await withRig(hold: true) { rig in
                let c = rig.c, second = try LiveRecentRoomTests.page(number: "7")
                try await rig.open()
                let stale = try await rig.arrived()
                switch change {
                case "otherRoom": try await rig.open(second)
                case "close": c.close()
                default: await c.shutdown()
                }
                #expect(stale.isCancelled)
                await rig.gate.release(); await stale.value
                #expect(c.model.live?.streamer == nil)
                #expect(c.library.item(for: rig.page)?.artist == "")
                if change == "otherRoom" {
                    #expect(c.model.live?.roomID == "700000" && c.library.item(for: second)?.artist == "")
                }
                #expect(Self.profiles.count == 1)
            }
        }

        @Test(.timeLimit(.minutes(1)), arguments: [false, true])
        func unansweredProfileHasTenSecondLimitButCancelsOnClose(_ stopsInTheBody: Bool) async throws {
            try await withRig { rig in
                let c = rig.c
                let started = AsyncStream<URLRequest>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let cancelled = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
                defer { started.continuation.finish(); cancelled.continuation.finish() }
                // Observe the existing offline transport at both ends, without replacing its deadline
                // or releasing the response. Cancellation, not a timeout, must finish the transfer.
                let fetch = c.liveRoomStreamer.fetch
                c.liveRoomStreamer.fetch = { request, limit in
                    defer { cancelled.continuation.finish() }
                    do {
                        let data = try await fetch(request, limit)
                        cancelled.continuation.yield(false)
                        return data
                    } catch {
                        cancelled.continuation.yield(error is CancellationError || (error as? URLError)?.code == .cancelled)
                        throw error
                    }
                }
                Self.install(.init(holdBody: stopsInTheBody, holdResponse: !stopsInTheBody), profileStarted: started.continuation)
                try await rig.open()
                var requests = started.stream.makeAsyncIterator()
                let request = try #require(await requests.next())
                #expect(request.timeoutInterval == 10)
                #expect(c.model.phase == .paused && c.model.live?.streamer == nil)
                let job = try rig.job()
                c.close()
                #expect(job.isCancelled)
                await job.value
                var result = cancelled.stream.makeAsyncIterator()
                #expect(await result.next() == true)
                #expect(c.model.live == nil && c.library.item(for: rig.page)?.artist == "")
                #expect(Self.profiles.count == 1)
            }
        }

        @Test(.timeLimit(.minutes(1))) func aReopenedSameRoomOnlyAcceptsTheNewVisitsAnswer() async throws {
            try await withRig(hold: true) { rig in
                try await rig.open()
                let old = try await rig.arrived()
                #expect(Self.profiles.count == 1)
                let second = "晴空物语" // l10n-ignore
                let nextBody = try JSONSerialization.data(withJSONObject: ["code": 0, "data": ["info": ["uname": second]]])
                Self.install(.init(body: nextBody))
                try await rig.open()
                let fresh = try rig.job()
                #expect(old.isCancelled && rig.c.model.live?.streamer == nil)
                var published: [String] = []
                let receipt = rig.c.library.$recentItems.dropFirst().sink { rows in
                    if let row = rows.first(where: { $0.url == rig.page }) { published.append(row.artist) }
                }
                defer { receipt.cancel() }
                await rig.gate.release(); await old.value; await fresh.value
                #expect(Self.profiles.count == 1 && published == [second])
                #expect(rig.c.model.live?.streamer == second && rig.c.library.item(for: rig.page)?.artist == second)
            }
        }

        @Test(.timeLimit(.minutes(1))) func knownNameSurvivesAMissingAnswerAndUnchangedLateNameDoesNotPublish() async throws {
            try await withRig(hold: true) { rig in
                let c = rig.c, page = rig.page
                let bili = c.liveResolver
                // Seed a prior successful visit through the same production history path.
                try await LiveRecentRoomTests.open(c, page: page, file: rig.media, title: "时轨之门", streamer: Self.known) // l10n-ignore
                c.liveResolver = bili
                try await rig.open()
                let job = try await rig.arrived()
                #expect(c.library.item(for: page)?.artist == Self.known && c.model.live?.streamer == nil)
                var published = 0
                let receipt = c.library.$recentItems.dropFirst().sink { _ in published += 1 }
                await rig.gate.release(); await job.value
                receipt.cancel()
                #expect(c.model.live?.streamer == Self.known && published == 0)
                Self.install(.init(failure: .timedOut))
                try await rig.open()
                let failed = try rig.job(); await failed.value
                #expect(c.model.live?.streamer == nil && c.library.item(for: page)?.artist == Self.known)
            }
        }

        @Test(.timeLimit(.minutes(1)), arguments: ["absent","0","-1","true","3.5","\"12X\"","18446744073709551616"])
        func missingOrInvalidUIDNeverAsks(_ uid: String) async throws {
            try await withRig { rig in
                Self.install(uidJSON: uid == "absent" ? nil : uid)
                try await rig.open()
                #expect(rig.c.liveRoomStreamer.task == nil && Self.profiles.isEmpty)
                #expect(rig.c.model.phase == .paused && rig.c.model.live?.streamer == nil && rig.c.library.item(for: rig.page)?.artist == "")
            }
        }

        @Test(.timeLimit(.minutes(1))) func resolverAndPlaylistAppendDoNotFetchAName() async throws {
            try await withRig { rig in
                Self.install(uidJSON: "\"000710\"")
                let resolved = try await rig.c.liveResolver.resolve(url: rig.page, probe: false)
                #expect(resolved.room.biliStreamerUID == 710 && resolved.room.streamer == nil)
                try await rig.c.open(.init(source: .url(rig.page), autoplay: false, appendToPlaylist: true))
                #expect(rig.c.liveRoomStreamer.task == nil && Self.profiles.isEmpty)
            }
        }

        @Test(.timeLimit(.minutes(1))) func theLookupCarriesNothingPrivateAndKeepsNoCookie() async throws {
            let domain = try #require(LivePlatformMatcher.cookieDomains["bilibili"]?.first)
            let cookie = try #require(HTTPCookie(properties: [.name: "fixtureSession", .value: UUID().uuidString, .domain: domain, .path: "/"]))
            var jar: HTTPCookieStorage?
            let fetch = try Self.lookup {
                $0.protocolClasses = [DriveStubProtocol.self]
                jar = $0.httpCookieStorage; jar?.setCookie(cookie)
            }
            Self.install(.init(body: Self.answer, headers: ["Set-Cookie": "fixtureReturn=\(UUID().uuidString); Path=/"]))
            var asked = try Self.request()
            asked.setValue("fixtureSession=1", forHTTPHeaderField: "Cookie")
            asked.setValue("Bearer fixture", forHTTPHeaderField: "Authorization")
            for _ in 0..<2 { #expect(try await fetch(asked, 65_536) == Self.answer) }
            #expect(Self.profiles.count == 2)
            for sent in Self.profiles {
                #expect(sent.url == asked.url && sent.httpMethod == "GET" && sent.timeoutInterval == 10 && !sent.httpShouldHandleCookies)
                #expect(sent.value(forHTTPHeaderField: "Cookie") == nil && sent.value(forHTTPHeaderField: "Authorization") == nil)
                #expect(sent.value(forHTTPHeaderField: "User-Agent") == "Flayer")
            }
            #expect(try #require(jar).cookies?.map(\.name) == ["fixtureSession"])
        }

        /// The address that is connected to is not checked, so nothing but the one public address may be asked.
        @Test(.timeLimit(.minutes(1))) func onlyThePublicProfileAddressIsAsked() async throws {
            let fetch = try Self.lookup(), good = try #require(try Self.request().url?.absoluteString)
            Self.install()
            let addresses = ["http" + good.dropFirst(5), good.replacingOccurrences(of: ".com/", with: ".com:443/"),
                good.replacingOccurrences(of: "//", with: "//someone@"), good.replacingOccurrences(of: "api.live.bilibili.com", with: "127.0.0.1"),
                good.replacingOccurrences(of: ".com/", with: ".com.example.org/"), good.replacingOccurrences(of: "info?", with: "other?"),
                good + "#a", good + "&a=1", good + "&uid=7", good + "%30", good + "%20", good + "x"]
                + ["", "0", "0710", "+710", "-710", "18446744073709551616"].map { good.replacingOccurrences(of: "=710", with: "=" + $0) }
            for address in addresses {
                #expect(address != good)
                let request = try Self.request(address)
                await #expect(throws: VodClientError.unsupportedEndpoint, "\(address)") { _ = try await fetch(request, 65_536) }
            }
            var post = try Self.request(); post.httpMethod = "POST"
            var body = try Self.request(); body.httpBody = Data("a".utf8)
            var stream = try Self.request(); stream.httpBodyStream = InputStream(data: Data("a".utf8))
            for request in [post, body, stream] {
                await #expect(throws: VodClientError.unsupportedEndpoint) { _ = try await fetch(request, 65_536) }
            }
            for limit in [0, -1] {
                await #expect(throws: VodClientError.unsupportedEndpoint) { _ = try await fetch(Self.request(), limit) }
            }
            #expect(DriveStubProtocol.requests.isEmpty)
        }

        @Test(.timeLimit(.minutes(1))) func anAnswerIsASuccessOfAtMost64KiBAskedForOnce() async throws {
            let fetch = try Self.lookup(), full = Data(repeating: 32, count: 65_536), over = full + Data([32])
            for (status, body, limit, passes) in [(200, full, 65_536, true), (299, Self.answer, 65_536, true), (200, full, .max, true),
                (200, over, 65_536, false), (200, over, .max, false), (200, full, 65_535, false), (302, Self.answer, 65_536, false), (401, Self.answer, 65_536, false),
                (403, Self.answer, 65_536, false), (429, Self.answer, 65_536, false), (500, Self.answer, 65_536, false)] {
                for declared in [false, true] {
                    // Also a redirect to the same place is not followed.
                    Self.install(.init(status: status, location: status == 302 ? "/live_user/v1/Master/info?uid=711" : nil, body: body,
                                       headers: declared ? ["Content-Length": "\(body.count)"] : [:]))
                    let data = try? await fetch(Self.request(), limit)
                    #expect(data == (passes ? body : nil), "\(status) \(body.count) of \(limit), declared \(declared)")
                    #expect(DriveStubProtocol.requests.count == 1)
                }
            }
        }

        /// The proxy refuses, so nothing goes further than this machine.
        @Test(.timeLimit(.minutes(1))) func theLookupGoesThroughTheProxyThatIsSet() async throws {
            let proxy = try LoopbackHTTPServer { _ in .init(status: 403) }
            defer { proxy.stop() }
            let port = try #require(try await proxy.start().port)
            let fetch = try Self.lookup {
                $0.connectionProxyDictionary = [kCFNetworkProxiesHTTPSEnable as String: 1, kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
                                                kCFNetworkProxiesHTTPSPort as String: port]
            }
            await #expect(throws: (any Error).self) { _ = try await fetch(Self.request(), 65_536) }
            #expect(proxy.requests.first.map { $0.method + " " + $0.target } == "CONNECT api.live.bilibili.com:443")
        }

        private struct Neighbour: LiveSiteAdapter {
            let platform: FlayerLivePlatformInfo, page: URL, media: URL
            func match(_ url: URL) -> FlayerLivePlatformMatch? {
                url == page ? .init(platform: platform, roomID: "6", normalizedURL: page) : nil
            }
            func resolveRoom(_ match: FlayerLivePlatformMatch, session: LiveHTTPSession) async throws -> LiveRoomInfo {
                var room = LiveRoomInfo(platform: platform, roomID: "6", pageURL: page, title: "时轨之门", streamer: LiveBiliStreamerTests.known, status: .live) // l10n-ignore
                room.biliStreamerUID = 710 // even an over-generous adapter cannot request another platform's profile
                return room
            }
            func fetchStreams(_ room: LiveRoomInfo, session: LiveHTTPSession) async throws -> [LiveStreamCandidate] {
                [.init(id: "local", variantID: "local", label: "fixture", url: media, transport: .http, lineID: "local")]
            }
        }
        @Test(.timeLimit(.minutes(1)), arguments: ["huya","douyu","douyin"])
        func otherPlatformsKeepTheirExistingNameAndSendNoProfileTraffic(_ platform: String) async throws {
            try await withRig { rig in
                let c = rig.c, page = try LiveRecentRoomTests.page(platform)
                let adapter = Neighbour(platform: LivePlatformMatcher.info(platform), page: page, media: rig.media)
                c.liveResolver = NativeLiveResolver(registry: .init(adapters: [adapter]), session: .init(store: rig.store), capabilities: .init())
                try await rig.open(page)
                #expect(c.model.live?.streamer == Self.known && c.liveRoomStreamer.task == nil)
                #expect(DriveStubProtocol.requests.isEmpty)
            }
        }
    }
}
