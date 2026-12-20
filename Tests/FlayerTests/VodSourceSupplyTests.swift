import Foundation
import Testing
@testable import Flayer

#if DEBUG
@MainActor
@Suite("VOD source imports, subscriptions, health, discovery and selection")
struct VodSourceSupplyTests {
    private func data(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
    private func make(_ folder: URL, _ origin: URL? = nil, enabled: Bool = true, optIn: Bool = true) -> (VodStore,FlayerPreferencesStore) {
        let p = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json")), lib = MediaLibrary(databaseURL: folder.appendingPathComponent("media.sqlite"))
        p.value.vodEnabled = enabled
        if optIn {
            var options = p.value.vodSupply.options
            options.importEnabled = true; options.subscriptionsEnabled = true; options.healthEnabled = true
            options.variantSearch = true; options.browsingEnabled = true; options.explanationsEnabled = true; options.streamSearchResults = true
            p.value.vodSupply.options = options
        }
        var client = VodCMSClient()
        if let origin { client.publicTransport = VodPublicMetadataTransport(loopbackFixture: origin) }
        return (VodStore(preferences: { p }, library: lib, client: client, automaticSourceMaintenance: false),p)
    }
    @Test func tvboxFieldPatternsImportOnceWithoutCrawlersOrSourceAssets() throws {
        let rows: [Any] = [
            ["key":"a","name":"Archive","type":1,"api":"https://alpha.example.invalid/api.php/provide/vod/","searchable":1,"quickSearch":1],
            ["key":"b","name":"Archive duplicate","type":"1","api":"https://ALPHA.example.invalid:443/api.php/provide/vod/at/json"],
            ["key":"x","type":3,"api":"csp_Fixture","jar":"./fixture.jar"],
            ["key":"y","type":1,"api":"https://alpha.example.invalid/f.js"],
            ["type":0,"api":"https://alpha.example.invalid/xml"],
            ["type":4,"api":"https://alpha.example.invalid/t4"],
            ["type":1,"api":"https://alpha.example.invalid/home"],
            ["type":1,"api":"https://beta.example.invalid/api.php/provide/vod/","searchable":"0"],
            ["type":1,"api":"https://gamma.example.invalid/inc/apijson.php?at=json","name":"试验集"],
            ["type":true,"api":"https://beta.example.invalid/api.php/provide/vod/"],
            ["type":1,"api":"https://beta.example.invalid/api.php/provide/vod/","headers":["Authorization":"omitted"]],
            ["type":1,"api":"https://d.example.invalid/api.php/provide/vod/?token=not-a-token"],
            ["type":1,"api":"http://localhost/api.php/provide/vod/"]
        ]
        let r = try VodTVBoxImport.parse(data(["sites":rows,"spider":"./ignored.jar","parses":[["name":"unused"]]]))
        #expect(r.accepted.count == 2 && r.skipped.count == rows.count-2)
        #expect(r.skipped.map(\.reason) == [.duplicate,.scriptOrPlugin,.scriptOrPlugin,.xmlNotSupported,.unsupportedProtocol,
                                           .notDirectCMS,.searchDisabled,.malformed,.notDirectCMS,.unsafeEndpoint,.unsafeEndpoint])
        let other = try #require(r.accepted.last)
        #expect(other.publicNetworkOnly && other.apiEndpointURL.path == "/inc/apijson.php")
        #expect(VodCMSClient.searchURL(for: other, query: "ABC")?.query?.contains("at=json") == true)
        let restored = try JSONDecoder().decode(VodSource.self, from: JSONEncoder().encode(other))
        #expect(restored == other)
    }
    @Test func genericJSONContainersAreDeterministicAndCommentsNeverChangeQuotedData() throws {
        let input = #"""
        {
            // The serializer leaves section notes and trailing commas.
            "api_site": {
                "second": {"api":"https://two.example.invalid/provide/vod/from/publichd/at/json/"},
                "first": {
                    "name":"Literal \"//\" and /* in a string */,]",
                    "api":"https://one.example.invalid/inc/apijson.php?ac=list&at=json",
                }, /* not a row */
            },
        }
        """#
        let payload = Data([0xef, 0xbb, 0xbf]) + Data(input.utf8)
        let report = try VodTVBoxImport.parse(payload)
        #expect(report.skipped.isEmpty)
        #expect(report.accepted.map(\.name) == [#"Literal "//" and /* in a string */,]"#, "second"])
        #expect(report.accepted.map(\.apiEndpointURL.absoluteString) == [
            "https://one.example.invalid/inc/apijson.php?at=json",
            "https://two.example.invalid/provide/vod/from/publichd/at/json/",
        ])
        for key in ["apiSites", "sources"] {
            let rows = ["z": ["api": "https://z.example.invalid/api/provide/vod"],
                        "a": ["api": "https://a.example.invalid/provide/vod/at/json"]]
            #expect(try VodTVBoxImport.parse(data([key: rows])).accepted.map(\.name) == ["a", "z"])
        }
        let row = ["api": "https://one.example.invalid/provide/vod"]
        #expect(try VodTVBoxImport.parse(data([row])).accepted.count == 1)
        #expect(throws: VodSupplyError.tooManySources) {
            let oversized = Dictionary(uniqueKeysWithValues: (0...VodTVBoxImport.siteLimit).map { ("s\($0)", row) })
            _ = try VodTVBoxImport.parse(data(["sources": oversized]))
        }
        for malformed in ["[/*", "[,]", "[{},,]", "[{api:'x'}]", "[];run()", "[tr/* split */ue]", "[\"unterminated]"] {
            #expect(throws: VodSupplyError.invalidConfig) { _ = try VodTVBoxImport.parse(Data(malformed.utf8)) }
        }
    }

    @Test func onlyDeclarativeEndpointsSurviveTheNewShapes() throws {
        let origin = "https://source.example.invalid"
        let api = origin + "/api.php/provide/vod/from/publichd/at/json"
        let rows: [[String: Any]] = [
            ["type": 1, "api": api + "?ac=detail&at=json", "playUrl": "https://unused.example.invalid/parser/"],
            ["api": api, "type": NSNull()], ["api": api, "type": true], ["api": api, "type": "one"],
            ["api": api, "headers": ["X-Fixture": "unused"]], ["api": api, "playUrl": "not-direct"],
            ["api": origin + "/home"], ["api": origin + "/provide/vod/from/a.b"],
            ["api": api + "?ac=other"], ["api": api + "?at=xml"], ["api": api + "?extra=1"],
            ["api": api + "?at=json&at=json"], ["api": api + "?token=placeholder"],
            ["api": "http://127.0.0.1/provide/vod"], ["type": 3, "api": api],
        ]
        let report = try VodTVBoxImport.parse(data(rows))
        let only = try #require(report.accepted.first)
        #expect(report.accepted.count == 1 && only.publicNetworkOnly)
        #expect(only.apiEndpointURL.absoluteString == api + "?at=json")
        #expect(report.skipped.map(\.index) == Array(1..<rows.count))
        #expect(report.skipped.prefix(3).allSatisfy { $0.reason == .malformed })
        #expect(!String(decoding: try JSONEncoder().encode(only), as: UTF8.self).contains("unused.example.invalid"))
        #expect(try JSONDecoder().decode(VodSource.self, from: JSONEncoder().encode(only)) == only)
    }

    @Test func zyfunSchemaAndRedactedRoundtripProperty() throws {
        // Independent, redacted instances of documented zyfun.site and TVBox.sites, not an upstream source list.
        for count in 1...35 {
            let input: [[String:Any]] = (0..<count).map { i in
                ["id":"id\(i)","name":"Fixture \(i)","api":"https://source-\(i).example.invalid/api.php/provide/vod/",
                 "type":1,"search":true,"isActive":i % 2 == 0,"ext":"","headers":[:],"categories":i % 3 == 0 ? "成人" : "学习,教育"]
            }
            let r = try VodTVBoxImport.parse(data(["site":input,"channel":[]]))
            let again = try VodTVBoxImport.parse(VodTVBoxImport.export(r.accepted))
            #expect(r.accepted.count == count && again.skipped.isEmpty && r.skipped.isEmpty)
            #expect(r.accepted.map(\.enabled) == again.accepted.map(\.enabled))
            #expect(r.accepted.map(\.adult) == again.accepted.map(\.adult))
            #expect(r.accepted.map(\.apiEndpointURL) == again.accepted.map(\.apiEndpointURL))
            let publicOnly = r.accepted.allSatisfy { $0.publicNetworkOnly }
            #expect(publicOnly)
        }
    }
    @Test func sourceExportRoundTripsAtTheSiteLimitAndRejectsOneMore() throws {
        let sources = try (0...VodTVBoxImport.siteLimit).map { i in
            var source = try VodSource(name: "Fixture \(i)", address: "https://source-\(i).example.invalid")
            source.enabled = i % 2 == 0
            return source
        }
        let allowed = Array(sources.dropLast())
        let decoded = try VodTVBoxImport.parse(VodTVBoxImport.export(allowed))
        #expect(decoded.skipped.isEmpty)
        #expect(decoded.accepted.count == 256)
        #expect(decoded.accepted.map(\.apiEndpointURL) == allowed.map(\.apiEndpointURL))
        #expect(decoded.accepted.map(\.enabled) == allowed.map(\.enabled))
        #expect(throws: VodSupplyError.tooManySources) { _ = try VodTVBoxImport.export(sources) }
    }

    @Test func sourceExportRejectsOversizedJSONWithoutTruncation() throws {
        let segment = String(repeating: "a", count: 4_000)
        let sources = try (0..<VodTVBoxImport.siteLimit).map { i in
            try VodSource(name: "Fixture \(i)", address: "https://source-\(i).example.invalid/\(segment)")
        }
        #expect(VodSource.sanitized(sources).count == 256)
        #expect(throws: VodSupplyError.tooLarge) { _ = try VodTVBoxImport.export(sources) }
    }

    @Test func malformedAndOverLimitListsAreRejectedBeforeAnyMutation() throws {
        let d = try ArtworkTestSupport.scratchFolder("vod-bounds"); defer { try? FileManager.default.removeItem(at:d) }
        let (store,_) = make(d)
        #expect(throws: VodSupplyError.tooLarge) { _ = try store.importSourceJSON(Data(repeating:32,count:1024*1024+1)) }
        #expect(throws: VodSupplyError.tooManySources) { _ = try store.importSourceJSON(data(["sites":Array(repeating:1,count:257)])) }
        #expect(throws: VodSupplyError.invalidConfig) { _ = try store.importSourceJSON(Data("{}".utf8)) }
        #expect(store.sources.isEmpty)
    }
    @Test func masterAndFeatureSwitchesFailBeforeFetchingAndNeverShipSources() async throws {
        let d = try ArtworkTestSupport.scratchFolder("vod-master"); defer { try? FileManager.default.removeItem(at:d) }
        let server = try LoopbackHTTPServer { _ in .notFound }; let u = try await server.start(); defer { server.stop() }
        let (store,_) = make(d,u,enabled:false)
        #expect(FlayerPreferences().vodSources.isEmpty && !FlayerPreferences().vodEnabled)
        await #expect(throws: VodSupplyError.disabled) { _ = try await store.importSourceList(at:u.absoluteString) }
        await #expect(throws: VodSupplyError.disabled) { _ = try await store.subscribeSourceList(u.absoluteString) }
        await #expect(throws: VodSupplyError.disabled) { _ = try await store.browseTitles(sourceID:UUID()) }
        #expect(throws: VodSupplyError.disabled) { _ = try store.exportSourceJSON() }
        store.isEnabled = true
        var opt = store.supplyOptions; opt.importEnabled = false; opt.healthEnabled = false; opt.browsingEnabled = false
        try store.setSupplyOptions(opt)
        await #expect(throws: VodSupplyError.disabled) { _ = try await store.subscribeSourceList(u.absoluteString) }
        #expect(throws: VodSupplyError.disabled) { try store.restoreSource(id:UUID()) }
        #expect(server.requests.isEmpty)
    }
    @Test func publicTransportNeverFollowsRedirectOrRetainsOversizedChunk() async throws {
        let d = try ArtworkTestSupport.scratchFolder("vod-bounded-http"); defer { try? FileManager.default.removeItem(at:d) }
        let server = try LoopbackHTTPServer { q in
            if q.path == "/redirect" { return .redirect("/target") }
            return .init(body:Data(repeating:65,count:100),chunked:true)
        }
        let u = try await server.start(); defer { server.stop() }
        let transport = VodPublicMetadataTransport(loopbackFixture:u)
        await #expect(throws: VodClientError.redirectRefused) { _ = try await transport.get(u.appendingPathComponent("redirect"),timeout:1,cap:200) }
        await #expect(throws: VodClientError.tooLarge) { _ = try await transport.get(u.appendingPathComponent("large"),timeout:1,cap:10) }
        await #expect(throws: VodClientError.unsupportedEndpoint) { _ = try await VodPublicMetadataTransport().get(u,timeout:1,cap:100) }
        #expect(server.requests.map(\.path) == ["/redirect","/large"])
        #expect(server.requests.allSatisfy { $0.header("cookie") == nil && $0.header("authorization") == nil })
    }
    @Test func subscriptionFeedsPreserveManualEntriesRemoveOnlyOrphansAndKeepLastGoodOnFailure() async throws {
        let d = try ArtworkTestSupport.scratchFolder("vod-feed"); defer { try? FileManager.default.removeItem(at:d) }
        let server = try LoopbackHTTPServer { _ in .notFound }; let base = try await server.start(); defer { server.stop() }
        let (store,p) = make(d,base)
        let manual = try store.addSource(address:base.appendingPathComponent("manual").absoluteString,name:"my label",testImmediately:false)
        let installFeed: @Sendable ([String]) -> Void = { keys in
            server.setRoute { _ in .json(["sites":keys.map { ["type":1,"name":$0,"api":"\(base.absoluteString)/\($0)/api.php/provide/vod/"] }]) }
        }
        installFeed(["manual","other","shared"])
        let f = try await store.subscribeSourceList(base.appendingPathComponent("first.json").absoluteString,everyDays:2)
        let old = try #require(store.sources.first { $0.name == "other" })
        installFeed(["shared"])
        let g = try await store.subscribeSourceList(base.appendingPathComponent("second.json").absoluteString)
        installFeed(["new"])
        let r = try await store.refreshSourceList(id:f.id)
        #expect(r.added == 1 && !store.sources.contains { $0.id == old.id })
        #expect(store.sources.contains(manual) && store.sources.contains { $0.name == "shared" })
        let saved = store.sources
        installFeed([])
        await #expect(throws: VodSupplyError.invalidConfig) { _ = try await store.refreshSourceList(id:g.id) }
        #expect(store.sources == saved && store.sourceFeeds.first { $0.id == g.id }?.lastFailure == .malformed)
        try store.unsubscribeSourceList(id:g.id)
        #expect(store.sources == saved)
        let reopened = FlayerPreferencesStore(fileURL:d.appendingPathComponent("prefs.json"))
        #expect(reopened.value.vodSources == saved && reopened.value.vodSupply.feeds.count == 1)
        let export = d.appendingPathComponent("selected.json"); try store.exportSourceJSON(to:export)
        let exported = try String(contentsOf:export,encoding:.utf8)
        #expect(!exported.contains("first.json") && !exported.contains("health") && exported.contains("sites"))
        let portable = d.appendingPathComponent("portable.json"); try p.export(to:portable)
        let generic = try String(contentsOf:portable,encoding:.utf8)
        #expect(!generic.contains("first.json") && !generic.contains("vodSupply") && !generic.contains("vodSources"))
    }
    @Test func searchFallsBackToSimplifiedStreamsThroughExistingStoreAndCreatesPlaybackIdentity() async throws {
        let d = try ArtworkTestSupport.scratchFolder("vod-cms-flow"); defer { try? FileManager.default.removeItem(at:d) }
        let server = try LoopbackHTTPServer { _ in .notFound }; let base = try await server.start(); defer { server.stop() }
        server.setRoute { q in
            if q.path == "/tvbox" { return .json(["sites":[["name":"Fixture","type":1,"api":"/archive/api.php/provide/vod/"]]]) }
            guard q.path == "/archive/api.php/provide/vod/" else { return .notFound }
            let matches = q.query["wd"] == "进击" && q.query["pg"] == "1"
            let list: [[String:Any]] = matches ? [
                ["vod_id":7,"vod_name":"进击","vod_year":"2025","type_name":"动画","vod_play_from":"fixture","vod_play_url":"02$https://media.example.invalid/02.mp4"],
                ["vod_id":8,"vod_name":"hidden","vod_year":"2025","type_name":"成人"]] : []
            return .json(["code":1,"page":1,"pagecount":matches ? 9 : 1,"list":list])
        }
        let (store,p) = make(d,base)
        let report = try await store.importSourceList(at:base.appendingPathComponent("tvbox").absoluteString)
        let source = try #require(report.accepted.first)
        try store.configureSource(id:source.id, timeout:2,maximumPages:1,adult:false)
        await store.search("進擊").value
        #expect(store.results.map(\.title) == ["进击"] && !store.hasMoreResults)
        #expect(store.sourceHealth[source.id]?.successes == 1)
        let title = try #require(store.results.first)
        let target = try #require(store.playbackSource(for:title))
        #expect(target.url.scheme == "flayer-vod")
        await store.loadMore().value
        #expect(server.requests.compactMap { $0.query["wd"] } == ["進擊","进击"])
        #expect(!String(decoding:try JSONEncoder().encode(p.value.vodSupply),as:UTF8.self).contains("进击"))
        var o = store.supplyOptions; o.variantSearch = false; o.hideAdult = false; try store.setSupplyOptions(o)
        await store.search("进击").value
        #expect(store.results.count == 2)
        o.hideAdult = true; try store.setSupplyOptions(o)
        #expect(store.results.isEmpty)
    }
    @Test func classificationAndBrowseCheckBothQueryAndReturnedRows() async throws {
        let d = try ArtworkTestSupport.scratchFolder("vod-browse"); defer { try? FileManager.default.removeItem(at:d) }
        let server = try LoopbackHTTPServer { q in
            let classes: [[String:Any]] = [["type_id":"1","type_pid":0,"type_name":"电影"],["type_id":2,"type_pid":0,"type_name":"成人"],
                                           ["type_id":3,"type_pid":2,"type_name":"栏目"],["type_id":"bad","type_name":"anything"]]
            let rows: [[String:Any]] = [["vod_id":1,"vod_name":"戏","vod_year":"2025","type_id":"1","vod_class":"冒险,剧情"],
                                       ["vod_id":2,"vod_name":"old","vod_year":"2007","type_id":1,"vod_class":"剧情"],
                                       ["vod_id":3,"vod_name":"wrong","vod_year":"2025","type_id":4,"vod_class":"剧情"],
                                       ["vod_id":4,"vod_name":"hidden","vod_year":"2025","type_id":3,"vod_class":"剧情"]]
            return .json(["code":1,"page":1,"pagecount":"99","class":classes,"list":rows])
        }
        let base = try await server.start(); defer { server.stop() }
        let (store,_) = make(d)
        let source = try store.addSource(address:base.absoluteString,name:"fixture",testImmediately:false)
        let categories = try await store.browseCategories(sourceID:source.id)
        #expect(categories.map(\.id) == [1])
        let result = try await store.browseTitles(sourceID:source.id,filter:.init(categoryID:1,year:2025,genre:"劇情"))
        #expect(result.items.map(\.name) == ["戏"] && result.pageCount == 8)
        #expect(server.requests[0].query["ac"] == "list")
        #expect(server.requests[1].query == ["ac":"videolist","pg":"1","t":"1","year":"2025"])
        await #expect(throws: VodSupplyError.invalidOptions) { _ = try await store.browseTitles(sourceID:source.id,page:9) }
        #expect(server.requests.count == 2)
        #expect(!VodContentClassification.adultLabel("成人教育"))
    }
    @Test func cooldownUsesOneProbePerLevelSurvivesRestartAndManualRestorePreservesHistory() async throws {
        let d = try ArtworkTestSupport.scratchFolder("vod-health"); defer { try? FileManager.default.removeItem(at:d) }
        let server = try LoopbackHTTPServer { _ in .json(["code":0]) }; let base = try await server.start(); defer { server.stop() }
        let (store,_) = make(d)
        let s = try store.addSource(address:base.absoluteString,testImmediately:false)
        for _ in 0..<3 { _ = await store.testSource(id:s.id).value }
        let h1 = try #require(store.sourceHealth[s.id]), half = try #require(h1.retryAt)
        #expect(h1.cooldownLevel == 1 && h1.failures == 3 && h1.lastFailure == .unsupported)
        #expect(store.enabledSources.isEmpty)
        await store.search("ignored").value; await store.runSourceMaintenance(at:half.addingTimeInterval(-1))
        #expect(server.requests.count == 3)
        await store.runSourceMaintenance(at:half)
        let h2 = try #require(store.sourceHealth[s.id]), day = try #require(h2.retryAt)
        #expect(h2.cooldownLevel == 2 && abs(day.timeIntervalSince(half)-86400)<1)
        await store.runSourceMaintenance(at:day)
        let h3 = try #require(store.sourceHealth[s.id]), week = try #require(h3.retryAt)
        #expect(h3.cooldownLevel == 3 && abs(week.timeIntervalSince(day)-604800)<1)
        let (reopened,_) = make(d)
        #expect(reopened.sourceHealth[s.id] == h3 && reopened.enabledSources.isEmpty)
        try reopened.restoreSource(id:s.id)
        #expect(reopened.enabledSources.count == 1 && reopened.sourceHealth[s.id]?.failures == 5)
        server.setRoute { _ in .json(["code":1,"list":[]]) }
        _ = await reopened.testSource(id:s.id).value
        #expect(reopened.sourceHealth[s.id]?.successes == 1 && reopened.sourceHealth[s.id]?.consecutiveFailures == 0)
    }
    @Test func decisionsUseTheChosenOrderHealthAndExactEpisodeWithDefensibleScores() async throws {
        let d = try ArtworkTestSupport.scratchFolder("vod-decisions"); defer { try? FileManager.default.removeItem(at:d) }
        let (store,_) = make(d)
        let a = try store.addSource(address:"https://a.example.invalid",testImmediately:false)
        let b = try store.addSource(address:"https://b.example.invalid",testImmediately:false)
        store.recordSupplyHealth([(a.id,.timeout),(b.id,nil)])
        let url = URL(string:"https://movie.example.invalid/test.mp4")!
        func offer(_ s: VodSource,_ numbers:[Int]) -> VodOffer {
            .init(source:s,vodID:"1",title:"fixture",lines:[.init(index:0,name:"line",
                episodes:numbers.map { .init(number:$0,label:String($0),streamURL:url) })],detailLoaded:true)
        }
        let title = VodTitle(id:"id",titleKey:"key",title:"fixture",offers:[offer(a,[1]),offer(b,[1,2])])
        let r = try store.explainLines(for:title,episode:1)
        #expect(r.first?.sourceID == b.id && r.first?.line == store.chosenLine(for:title,episode:1))
        #expect(r.map(\.rankScorePercent) == [100,50] && r.map(\.healthPercent) == [60,40])
        let e = try store.explainLines(for:title,episode:2)
        #expect(e.last?.reason == .missingEpisode && e.last?.rankScorePercent == 0)
        var opts = store.supplyOptions; opts.minimumBitrate = 1; try store.setSupplyOptions(opts)
        #expect(try store.explainLines(for:title).allSatisfy { $0.reason == .qualityUnknown })
        #expect(store.chosenLine(for:title) == nil)
    }

    @Test func sourceSpecificTimeoutAndStreamingReturnBeforeSlowSourceThenRespectItsLimit() async throws {
        let d = try ArtworkTestSupport.scratchFolder("vod-limits"); defer { try? FileManager.default.removeItem(at:d) }
        let fast = try LoopbackHTTPServer { _ in .json(["code":1,"page":1,"pagecount":4,"list":[["vod_id":1,"vod_name":"Fast","vod_year":"2024"]]]) }
        let slow = try LoopbackHTTPServer { _ in .init(headers:["Content-Type":"application/json"],body:Data(repeating:32,count:10000),truncatedAfter:0) }
        let a = try await fast.start(), b = try await slow.start(); defer { fast.stop(); slow.stop() }
        let (store,_) = make(d)
        let s1 = try store.addSource(address:a.absoluteString,testImmediately:false)
        let s2 = try store.addSource(address:b.absoluteString,testImmediately:false)
        try store.configureSource(id:s1.id,timeout:3,maximumPages:1,adult:false)
        try store.configureSource(id:s2.id,timeout:0.8,maximumPages:1,adult:false)
        let search = store.search("fixture")
        let deadline = ContinuousClock.now.advanced(by:.seconds(3))
        var sawPartial = false
        while ContinuousClock.now < deadline {
            if store.searchPhase == .searching && store.results.map(\.title) == ["Fast"] { sawPartial = true; break }
            if store.searchPhase == .loaded { break }
            try await Task.sleep(for:.milliseconds(8))
        }
        await search.value
        #expect(sawPartial && store.results.map(\.title) == ["Fast"])
        let fastTitle = try #require(store.results.first)
        let excluded = try store.explainLines(for:fastTitle).first { $0.sourceID == s2.id }
        #expect(excluded?.reason == .timeout && excluded?.line == nil)
        #expect(store.searchFailures.first?.error == .timeout && !store.hasMoreResults)
        #expect(store.sourceHealth[s1.id]?.successes == 1 && store.sourceHealth[s2.id]?.failures == 1)
    }
    @Test func sourceClassGateHidesRowsAndSkipsAutomaticQueriesAndConnectivity() async throws {
        let d = try ArtworkTestSupport.scratchFolder("vod-labelled"); defer { try? FileManager.default.removeItem(at:d) }
        let server = try LoopbackHTTPServer { _ in .json(["code":1,"list":[]]) }
        let u = try await server.start(); defer { server.stop() }
        let (store,_) = make(d)
        let privateGenre = try store.addSource(address:u.absoluteString,name:"Tagged",testImmediately:false)
        try store.configureSource(id:privateGenre.id,timeout:nil,maximumPages:nil,adult:true)
        #expect(store.sources.count == 1 && store.sourceRowsForDisplay.isEmpty)
        await store.search("fixture").value; await store.testAllSources().value
        #expect(server.requests.isEmpty)
        var opts = store.supplyOptions; opts.hideAdult = false; opts.streamSearchResults = false
        try store.setSupplyOptions(opts)
        await store.search("fixture").value
        #expect(server.requests.count == 1 && store.sourceRowsForDisplay.count == 1)
    }
    @Test func categoryHierarchyFromListProtectsLegacyVideolistWithNoClassEnvelope() async throws {
        let d = try ArtworkTestSupport.scratchFolder("vod-recorded-class"); defer { try? FileManager.default.removeItem(at:d) }
        let server = try LoopbackHTTPServer { q in
            if q.query["ac"] == "list" { return .json(["code":1,"list":[],"class":[
                ["type_id":2,"type_name":"成人"],["type_id":3,"type_pid":2,"type_name":"栏目"]]]) }
            return .json(["code":1,"list":[["vod_id":71,"vod_name":"x","type_id":3,"type_name":"栏目"],
                                            ["vod_id":72,"vod_name":"y","type_id":5,"type_name":"学习"]]])
        }
        let u = try await server.start(); defer { server.stop() }
        let (store,_) = make(d)
        let s = try store.addSource(address:u.absoluteString,testImmediately:false)
        #expect(try await store.browseCategories(sourceID:s.id).isEmpty)
        await store.search("fixture").value
        #expect(store.results.map(\.title) == ["y"])
        let old = VodTitle(id:"old",titleKey:"x",title:"x",offers:[.init(source:s,vodID:"71",title:"x")])
        let (checked,_) = await store.supplyCatalogSnapshot.loadDetail(for:old)
        #expect(checked.offers.isEmpty)

        #expect(try await store.browseTitles(sourceID:s.id).items.map(\.name) == ["y"])
    }

    @Test func actualProbeProducesBitrateResolutionReasonsAndHonoursQualityGates() async throws {
        let d = try ArtworkTestSupport.scratchFolder("vod-quality-reasons"); defer { try? FileManager.default.removeItem(at:d) }
        let server = try LoopbackHTTPServer { q in
            switch q.path {
            case "/master.m3u8": return .text("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=600000,RESOLUTION=854x480\n/media.m3u8",type:"application/vnd.apple.mpegurl")
            case "/media.m3u8": return .text("#EXTM3U\n#EXT-X-TARGETDURATION:3\n#EXTINF:3,\n/frame.ts\n#EXT-X-ENDLIST",type:"application/vnd.apple.mpegurl")
            case "/frame.ts": return .init(headers:["Content-Type":"video/mp2t"],body:Data(repeating:0x47,count:188*300))
            default: return .notFound
            }
        }
        let u = try await server.start(); defer {server.stop()}
        let (store,_) = make(d)
        let s = try store.addSource(address:u.absoluteString,testImmediately:false)
        let line = VodPlayLine(index:0,name:"fixture",episodes:[.init(number:1,label:"one",streamURL:u.appendingPathComponent("master.m3u8"))])
        let t = VodTitle(id:"t",titleKey:"fixture",title:"T",offers:[.init(source:s,vodID:"1",title:"T",lines:[line],detailLoaded:true)])
        await store.probeLines(for:t,forceRefresh:true).value
        let baseline = try #require(store.explainLines(for:t).first)
        #expect(baseline.resolutionHeight == 480 && baseline.bitrate == 600_000 && baseline.reason == .chosen)
        var opt = store.supplyOptions; opt.minimumBitrate = 1_000_000; try store.setSupplyOptions(opt)
        let bitrate = try #require(store.explainLines(for:t).first)
        #expect(bitrate.reason == .lowBitrate && store.chosenLine(for:t) == nil)
        opt.minimumBitrate = 0; opt.minimumHeight = 720; try store.setSupplyOptions(opt)
        let height = try #require(store.explainLines(for:t).first)
        #expect(height.reason == .lowResolution && height.rankScorePercent == 0)
    }
    @Test func disablingDuringFeedDownloadDiscardsInFlightResult() async throws {
        let d = try ArtworkTestSupport.scratchFolder("vod-feed-cancel"); defer { try? FileManager.default.removeItem(at:d) }
        let server = try LoopbackHTTPServer { _ in .init(body:Data(repeating:32,count:4096),truncatedAfter:1) }
        let base = try await server.start(); defer {server.stop()}
        let (store,_) = make(d,base)
        let started = Task { try await store.subscribeSourceList(base.absoluteString) }
        let until = ContinuousClock.now.advanced(by:.seconds(4))
        while server.requests.isEmpty && ContinuousClock.now < until { try await Task.sleep(for:.milliseconds(10)) }
        #expect(server.requests.count == 1)
        store.isEnabled = false; store.isEnabled = true
        do { _ = try await started.value; Issue.record("revoked task succeeded") } catch {}
        #expect(store.sources.isEmpty && store.sourceFeeds.isEmpty)
    }
    @Test func autoSchedulerCatchesUpOverdueSubscriptionAfterRestart() async throws {
        let d = try ArtworkTestSupport.scratchFolder("vod-feed-timer"); defer { try? FileManager.default.removeItem(at:d) }
        let server = try LoopbackHTTPServer { _ in .notFound }; let u = try await server.start(); defer {server.stop()}
        server.setRoute { _ in .json(["sites":[["type":1,"name":"Old","api":"/old/api.php/provide/vod/"]]]) }
        let (store,p) = make(d,u)
        _ = try await store.subscribeSourceList(u.absoluteString)
        var st = p.value.vodSupply; st.feeds[0].nextCheck = Date().addingTimeInterval(-60); p.value.vodSupply = st
        server.setRoute { _ in .json(["sites":[["type":1,"name":"New","api":"/new/api.php/provide/vod/"]]]) }
        let reopened = FlayerPreferencesStore(fileURL:d.appendingPathComponent("prefs.json"))
        var client = VodCMSClient(); client.publicTransport = .init(loopbackFixture:u)
        let next = VodStore(preferences:{reopened},library:MediaLibrary(databaseURL:d.appendingPathComponent("second.sqlite")),client:client)
        let until = ContinuousClock.now.advanced(by:.seconds(4))
        while next.sources.first?.name != "New" && ContinuousClock.now < until { try await Task.sleep(for:.milliseconds(15)) }
        #expect(next.sources.map(\.name) == ["New"] && server.requests.count == 2)
        next.isEnabled = false
    }

    @Test func bulkSourceConnectivityCapsFanoutAndCancellationClearsBusy() async throws {
        let d = try ArtworkTestSupport.scratchFolder("vod-fanout"); defer { try? FileManager.default.removeItem(at:d) }
        let server = try LoopbackHTTPServer { _ in .init(body:Data(repeating:32,count:4096),truncatedAfter:1) }
        let u = try await server.start(); defer {server.stop()}
        let (store,_) = make(d)
        for i in 0..<12 { _ = try store.addSource(address:u.appendingPathComponent("slot\(i)").absoluteString,testImmediately:false) }
        let task = store.testAllSources()
        let deadline = ContinuousClock.now.advanced(by:.seconds(5))
        while server.requests.count < VodCatalog.defaultMaxConcurrency && ContinuousClock.now < deadline {
            try await Task.sleep(for:.milliseconds(8))
        }
        let inFlight = store.sourceTestStates.values.filter { $0 == .testing }.count
        #expect(inFlight == VodCatalog.defaultMaxConcurrency && server.requests.count == inFlight)
        server.setRoute { _ in .json(["code":1,"list":[]]) }
        server.releaseTruncated()
        await task.value
        #expect(server.requests.count == 12 && !store.isTestingAnySource)
        server.setRoute { _ in .init(body:Data(repeating:32,count:4096),truncatedAfter:1) }
        let id = try #require(store.sources.first?.id), check = store.testSource(id:id)
        let deadline2 = ContinuousClock.now.advanced(by:.seconds(3))
        while server.requests.count < 13 && ContinuousClock.now < deadline2 { try await Task.sleep(for:.milliseconds(8)) }
        check.cancel()
        let cancelled = await check.value
        #expect(cancelled == nil && store.sourceTestStates[id] == .idle)
    }
    @Test func staleAndDisabledSourcesCannotBeAutomaticallySelected() throws {
        let d = try ArtworkTestSupport.scratchFolder("vod-stale-selection"); defer { try? FileManager.default.removeItem(at:d) }
        let (store,_) = make(d)
        let s = try store.addSource(address:"https://metadata.example.invalid",testImmediately:false)
        let stream = try #require(URL(string:"https://asset.example.invalid/fixture.mp4"))
        let line = VodPlayLine(index:0,name:"fixture",episodes:[.init(number:1,label:"正片",streamURL:stream)])
        let t = VodTitle(id:"fixture",titleKey:"fixture",title:"Fixture",offers:[.init(source:s,vodID:"1",title:"Fixture",lines:[line],detailLoaded:true)])
        #expect(store.chosenLine(for:t) != nil && store.playbackSource(for:t) != nil)
        store.isEnabled = false
        #expect(store.chosenLine(for:t) == nil && store.playbackSource(for:t) == nil)
        store.isEnabled = true; store.removeSource(id:s.id)
        #expect(store.chosenLine(for:t) == nil && store.playbackSource(for:t) == nil)
    }

    @Test func defaultAndMissingPreferenceFieldsRequireIndividualOptIn() async throws {
        let d = try ArtworkTestSupport.scratchFolder("vod-options-defaults"); defer { try? FileManager.default.removeItem(at:d) }
        let server = try LoopbackHTTPServer { _ in .json(["code":1,"list":[]]) }
        let base = try await server.start(); defer { server.stop() }
        let (store,_) = make(d,base,optIn:false)
        let absent = try JSONDecoder().decode(VodSupplyOptions.self,from:Data("{}".utf8))
        #expect(absent == store.supplyOptions)
        #expect(absent.hideAdult && !absent.importEnabled && !absent.subscriptionsEnabled && !absent.healthEnabled)
        #expect(!absent.variantSearch && !absent.browsingEnabled && !absent.explanationsEnabled && !absent.streamSearchResults)
        await #expect(throws: VodSupplyError.disabled) { _ = try await store.importSourceList(at:base.absoluteString) }
        await #expect(throws: VodSupplyError.disabled) { _ = try await store.subscribeSourceList(base.absoluteString) }
        await #expect(throws: VodSupplyError.disabled) { _ = try await store.browseTitles(sourceID:UUID()) }
        let s = try store.addSource(address:base.absoluteString,testImmediately:false)
        #expect(throws: VodSupplyError.disabled) { try store.restoreSource(id:s.id) }
        await store.runSourceMaintenance()
        #expect(server.requests.isEmpty && store.sourceHealth.isEmpty)
        // Legacy hand-entered sources still work; exact one-script lookup, no optional fallback or health log.
        await store.search("進擊").value
        #expect(server.requests.compactMap { $0.query["wd"] } == ["進擊"] && store.sourceHealth.isEmpty)
        let configured = try JSONDecoder().decode(VodSupplyOptions.self,from:Data(#"{"importEnabled":true,"healthEnabled":"bad"}"#.utf8))
        #expect(configured.importEnabled && !configured.healthEnabled && configured.hideAdult)
    }

}
#endif
