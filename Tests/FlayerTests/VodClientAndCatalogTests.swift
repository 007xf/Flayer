import Foundation
import os
import Testing
@testable import Flayer

@Suite("VOD MacCMS client and catalog")
struct VodClientAndCatalogTests {
    @Test func searchAndDetailCarryExactPathQueryGenericUAAndNoCookiesOrExtraHeaders() async throws {
        let server = try LoopbackHTTPServer { request in
            if request.query["ac"] == "videolist" {
                return .init(
                    status: 200,
                    headers: [
                        "Content-Type": "application/json",
                        "Set-Cookie": "sid=secretcookie123; Path=/",
                    ],
                    body: try! JSONSerialization.data(withJSONObject: [
                        "code": "1",
                        "msg": "数据列表",
                        "page": "1",
                        "pagecount": "2",
                        "limit": "20",
                        "total": "25",
                        "list": [[
                            "vod_id": 101,
                            "vod_name": "时轨之门",
                            "vod_year": "2024",
                            "vod_remarks": "全 24 集",
                            "vod_pic": "https://poster.example.invalid/101.jpg",
                            "vod_content": "<p>简介&nbsp;测试</p>",
                            "vod_play_from": "hls_m3u8",
                            "vod_play_url": "第01集$https://cdn.example.invalid/1.m3u8",
                        ]],
                    ])
                )
            }
            if request.query["ac"] == "detail" {
                return .json([
                    "code": 1,
                    "page": 1,
                    "pagecount": 1,
                    "limit": "20",
                    "total": 1,
                    "list": [[
                        "vod_id": "101",
                        "vod_name": "时轨之门",
                        "vod_year": 2024,
                        "vod_play_from": "hls_m3u8",
                        "vod_play_url": "第01集$https://cdn.example.invalid/1.m3u8#第02集$https://cdn.example.invalid/2.m3u8",
                    ]],
                ])
            }
            return .notFound
        }
        let base = try await server.start()
        defer { server.stop() }

        let source = VodSource(name: "示例源 A", baseURL: base)
        let client = VodCMSClient(timeout: 5)

        let page = try await client.search(source: source, query: "时轨之门", page: 1)
        #expect(page.page == 1 && page.pageCount == 2 && page.limit == 20 && page.total == 25 && page.hasMore)
        #expect(page.items.count == 1)
        #expect(page.items[0].vodID == "101")
        #expect(page.items[0].name == "时轨之门" && page.items[0].year == 2024)
        #expect(page.items[0].overview == "简介 测试")
        #expect(page.items[0].posterURL?.absoluteString == "https://poster.example.invalid/101.jpg")

        // Follow-up request must NOT echo the Set-Cookie sent by the first response.
        let detail = try await client.detail(source: source, ids: ["101"])
        #expect(detail.count == 1 && detail[0].parsedLines.first?.episodes.count == 2)

        let requests = server.requests
        #expect(requests.count == 2)
        #expect(requests[0].method == "GET")
        #expect(requests[0].path == "/api.php/provide/vod/")
        #expect(requests[0].query == ["ac": "videolist", "wd": "时轨之门", "pg": "1"])
        #expect(requests[0].header("user-agent") == VodCMSClient.defaultUserAgent)
        #expect(requests[0].header("cookie") == nil && requests[0].header("authorization") == nil)
        #expect(requests[0].header("referer") == nil)

        #expect(requests[1].method == "GET")
        #expect(requests[1].path == "/api.php/provide/vod/")
        #expect(requests[1].query == ["ac": "detail", "ids": "101"])
        #expect(requests[1].header("cookie") == nil && requests[1].header("authorization") == nil)

        // Check no unexpected custom headers were sent (only standard URLSession transport headers + User-Agent).
        let allowedHeaders: Set<String> = [
            "host", "user-agent", "accept", "accept-language", "accept-encoding", "connection",
        ]
        for req in requests {
            let unexpected = Set(req.headers.keys).subtracting(allowedHeaders)
            #expect(unexpected.isEmpty, "Unexpected headers: \(unexpected)")
        }
    }

    @Test func searchURLEncodesPlusAndReservedQueryCharactersForPHP() throws {
        let source = try VodSource(address: "https://a.example.invalid")
        let url = try #require(VodCMSClient.searchURL(for: source, query: "C++ A+B & = # %", page: 2))
        let rawQuery = try #require(url.query)
        #expect(!rawQuery.contains("+"), "Literal `+` must be encoded as `%2B` for PHP urldecode: \(rawQuery)")
        #expect(rawQuery.contains("wd=C%2B%2B%20A%2BB%20%26%20%3D%20%23%20%25"))
        #expect(rawQuery.contains("ac=videolist") && rawQuery.contains("pg=2"))
    }

    @Test func decodingToleratesOversizedJSONNumbersRejectsNonMacCMSAndStripsCredentialedPosters() throws {
        // Huge JSON numbers outside Int64 range must never trap FlexibleInt / FlexibleString.
        let hugeJSON = """
        {
          "code": 1,
          "page": 1,
          "pagecount": 1,
          "limit": 20,
          "total": 1e30,
          "list": [
            {
              "vod_id": 9223372036854775808,
              "vod_name": "时轨之门",
              "vod_year": -1e30,
              "vod_pic": "https://user:pass@poster.example.invalid/1.jpg"
            },
            {
              "vod_id": 1e30,
              "vod_name": "星环战记",
              "vod_pic": "https://poster.example.invalid/2.jpg?token=secret123"
            },
            {
              "vod_id": "3",
              "vod_name": "雾港的回声",
              "vod_pic": "https://poster.example.invalid/3.jpg?X-Amz-Signature=abc"
            },
            {
              "vod_id": "4",
              "vod_name": "晴空物语",
              "vod_pic": "https://poster.example.invalid/4.jpg"
            }
          ]
        }
        """
        let page = try VodCMSClient.decodePage(data: Data(hugeJSON.utf8), contentType: "application/json")
        #expect(page.items.count == 4)
        #expect(page.items[0].posterURL == nil, "Userinfo poster URL must be dropped")
        #expect(page.items[1].posterURL == nil, "Token-signed poster URL must be dropped")
        #expect(page.items[2].posterURL == nil, "X-Amz-signed poster URL must be dropped")
        #expect(page.items[3].posterURL?.absoluteString == "https://poster.example.invalid/4.jpg")

        // Non-MacCMS JSON shapes and MacCMS `code: 0` error envelopes must fail as `.unsupportedEndpoint`.
        let rejectedPayloads = [
            #"{"list": [{"id": 1, "title": "not-maccms"}]}"#,
            #"{"code": 0, "msg": "api closed", "list": []}"#,
            #"{"list": []}"#,
            #"{"status": "ok"}"#,
        ]
        for payload in rejectedPayloads {
            #expect(throws: VodClientError.unsupportedEndpoint) {
                _ = try VodCMSClient.decodePage(data: Data(payload.utf8), contentType: "application/json")
            }
        }
    }

    @Test func redirectsLoopCapCrossOriginAndStatusErrorsAreHandledSafely() async throws {
        let other = try LoopbackHTTPServer { _ in
            .json(["code": 1, "page": 1, "pagecount": 1, "limit": 20, "total": 0, "list": []])
        }
        let otherBase = try await other.start()
        defer { other.stop() }

        let origin = try LoopbackHTTPServer { request in
            switch request.query["wd"] {
            case "cross":
                return .redirect(otherBase.appendingPathComponent("api.php/provide/vod/").absoluteString)
            case "cross-host":
                return .redirect("https://other.example.invalid/api.php/provide/vod/")
            case "cross-scheme":
                let host = request.header("host") ?? "127.0.0.1"
                return .redirect("https://\(host)/api.php/provide/vod/")
            case "loop":
                return .redirect("/api.php/provide/vod/?ac=videolist&wd=loop&pg=1")
            case "notfound":
                return .notFound
            case "servererr":
                return .init(status: 500, headers: ["Content-Type": "text/plain"], body: Data("boom".utf8))
            default:
                if request.path == "/api.php/provide/vod/" {
                    return .redirect("/v1/vod")
                }
                if request.path == "/v1/vod" {
                    return .json(["code": 1, "page": 1, "pagecount": 1, "limit": 20, "total": 0, "list": []])
                }
                return .notFound
            }
        }
        let originBase = try await origin.start()
        defer { origin.stop() }

        let source = VodSource(name: "示例源 A", baseURL: originBase)
        let client = VodCMSClient(timeout: 5)

        do {
            _ = try await client.search(source: source, query: "cross")
            Issue.record("Expected cross-origin redirect to be refused")
        } catch let error as VodClientError {
            #expect(error == .redirectRefused)
            let desc = error.localizedDescription
            #expect(!desc.contains("127.0.0.1") && !desc.contains(otherBase.absoluteString) && !desc.contains("cross"))
        }
        #expect(other.requests.isEmpty, "Client must not contact the foreign redirect target")

        // Cross-host and cross-scheme redirects are refused without contacting the target.
        await #expect(throws: VodClientError.redirectRefused) {
            _ = try await client.search(source: source, query: "cross-host")
        }
        await #expect(throws: VodClientError.redirectRefused) {
            _ = try await client.search(source: source, query: "cross-scheme")
        }

        // Exceeding maxRedirects (3) fails with `.redirectRefused`.
        await #expect(throws: VodClientError.redirectRefused) {
            _ = try await client.search(source: source, query: "loop")
        }

        // HTTP 404 -> `.unsupportedEndpoint`, HTTP 500 -> `.httpStatus(500)`.
        await #expect(throws: VodClientError.unsupportedEndpoint) {
            _ = try await client.search(source: source, query: "notfound")
        }
        await #expect(throws: VodClientError.httpStatus(500)) {
            _ = try await client.search(source: source, query: "servererr")
        }

        // Same-origin redirect succeeds.
        let sameOrigin = try await client.search(source: source, query: "same")
        #expect(sameOrigin.items.isEmpty)

        // Non-finite timeouts clamp safely without crashing.
        let clampedClient = VodCMSClient(timeout: .infinity)
        let okWithInfinity = try await clampedClient.search(source: source, query: "same", timeout: .nan)
        #expect(okWithInfinity.items.isEmpty)
    }

    @Test func oversizedFixedAndChunkedBodiesAndXMLAreRefusedWithoutLeakingURLOrBody() async throws {
        let secretBodyMarker = "SECRET-RESPONSE-PAYLOAD-XYZ987"
        let server = try LoopbackHTTPServer { request in
            switch request.query["wd"] {
            case "oversized":
                return .text(String(repeating: "A", count: 8_192), type: "application/json")
            case "chunked-oversized":
                return .init(
                    status: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data(String(repeating: "B", count: 8_192).utf8),
                    chunked: true
                )
            case "xml":
                let xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?><rss version=\"5.0\"><list>\(secretBodyMarker)</list></rss>"
                return .text(xml, type: "application/xml; charset=utf-8")
            case "html":
                return .text("<!DOCTYPE html><html><body>\(secretBodyMarker)</body></html>", type: "text/html")
            case "badjson":
                return .text("{not-json \(secretBodyMarker)", type: "application/json")
            default:
                return .notFound
            }
        }
        let base = try await server.start()
        defer { server.stop() }

        let source = VodSource(name: "示例源 A", baseURL: base)
        let client = VodCMSClient(timeout: 5, maxBytes: 2_048)

        await #expect(throws: VodClientError.tooLarge) {
            _ = try await client.search(source: source, query: "oversized")
        }
        await #expect(throws: VodClientError.tooLarge) {
            _ = try await client.search(source: source, query: "chunked-oversized")
        }

        do {
            _ = try await client.search(source: source, query: "xml")
            Issue.record("Expected XML response to be refused")
        } catch let error as VodClientError {
            #expect(error == .unsupportedXML)
            let desc = error.localizedDescription
            #expect(!desc.contains(secretBodyMarker) && !desc.contains("127.0.0.1"))
        }

        do {
            _ = try await client.search(source: source, query: "html")
            Issue.record("Expected HTML response to be refused")
        } catch let error as VodClientError {
            #expect(error == .unsupportedEndpoint)
            let desc = error.localizedDescription
            #expect(!desc.contains(secretBodyMarker) && !desc.contains("127.0.0.1"))
        }

        do {
            _ = try await client.search(source: source, query: "badjson")
            Issue.record("Expected invalid JSON to fail")
        } catch let error as VodClientError {
            #expect(error == .invalidJSON)
            let desc = error.localizedDescription
            #expect(!desc.contains(secretBodyMarker) && !desc.contains("127.0.0.1"))
        }
    }

    @Test func testConnectionClassifiesAllOutcomesDeterministically() async throws {
        let okServer = try LoopbackHTTPServer { _ in
            .json(["code": 1, "page": 1, "pagecount": 1, "limit": "20", "total": 0, "list": []])
        }
        let xmlServer = try LoopbackHTTPServer { _ in
            .text("<?xml version=\"1.0\"?><rss version=\"5.0\"><list/></rss>", type: "application/xml")
        }
        let closedServer = try LoopbackHTTPServer { _ in
            .json(["code": 0, "msg": "closed", "list": []])
        }
        let badJSONServer = try LoopbackHTTPServer { _ in
            .text("{corrupt-json", type: "application/json")
        }
        let error500Server = try LoopbackHTTPServer { _ in
            .init(status: 500, headers: ["Content-Type": "text/plain"], body: Data("fail".utf8))
        }
        let slowServer = try LoopbackHTTPServer { _ in
            .init(status: 200, headers: ["Content-Type": "application/json"], body: Data(repeating: 0x20, count: 64), truncatedAfter: 8)
        }
        let okBase = try await okServer.start()
        let xmlBase = try await xmlServer.start()
        let closedBase = try await closedServer.start()
        let badJSONBase = try await badJSONServer.start()
        let error500Base = try await error500Server.start()
        let slowBase = try await slowServer.start()
        defer {
            okServer.stop()
            xmlServer.stop()
            closedServer.stop()
            badJSONServer.stop()
            error500Server.stop()
            slowServer.releaseTruncated()
            slowServer.stop()
        }

        // Generous 5s timeout for healthy servers avoids CPU-contention flakes; short 0.4s timeout only for slowServer.
        let healthyClient = VodCMSClient(timeout: 5)
        let okResult = await healthyClient.testConnection(source: VodSource(name: "示例源 A", baseURL: okBase))
        if case .reachable(let ms) = okResult {
            #expect(ms >= 1)
        } else {
            Issue.record("Expected .reachable, got \(okResult)")
        }

        #expect(await healthyClient.testConnection(source: VodSource(name: "XML", baseURL: xmlBase)) == .unsupportedEndpoint)
        #expect(await healthyClient.testConnection(source: VodSource(name: "Closed", baseURL: closedBase)) == .unsupportedEndpoint)
        #expect(await healthyClient.testConnection(source: VodSource(name: "BadJSON", baseURL: badJSONBase)) == .invalidResponse)
        #expect(await healthyClient.testConnection(source: VodSource(name: "Err500", baseURL: error500Base)) == .unreachable)

        let timeoutResult = await healthyClient.testConnection(source: VodSource(name: "Slow", baseURL: slowBase), timeout: 0.4)
        #expect(timeoutResult == .timeout)
    }

    @Test func catalogMergesByNormalizedTitleSeasonAndEqualYearAndLoadsDetailLazily() async throws {
        let serverA = try LoopbackHTTPServer { request in
            if request.query["ac"] == "videolist" {
                // Intentionally omits `vod_play_url` (and `vod_year` on id 5) to exercise lazy detail loading & year propagation.
                return .json([
                    "code": 1, "page": 1, "pagecount": 1, "limit": "20", "total": 6,
                    "list": [
                        ["vod_id": "1", "vod_name": "时轨之门 第二季", "vod_year": "2024", "vod_remarks": "全 12 集", "vod_pic": "https://img.example.invalid/a1.jpg"],
                        ["vod_id": "2", "vod_name": "时轨之门 第一季", "vod_year": "2024", "vod_remarks": "全 12 集"],
                        ["vod_id": "3", "vod_name": "雾港的回声", "vod_year": "", "vod_remarks": "HD"],
                        ["vod_id": "4", "vod_name": "晴空物语", "vod_year": "2021", "vod_remarks": "HD"],
                        ["vod_id": "5", "vod_name": "星环战记", "vod_year": "", "vod_remarks": "HD"],
                        ["vod_id": "6", "vod_name": "幽灵条目", "vod_year": "2020", "vod_remarks": "HD"],
                    ],
                ])
            }
            if request.query["ac"] == "detail" {
                switch request.query["ids"] {
                case "1":
                    return .json([
                        "code": 1, "page": 1, "pagecount": 1, "limit": "20", "total": 1,
                        "list": [[
                            "vod_id": "1",
                            "vod_name": "时轨之门 第二季",
                            "vod_year": "2024",
                            "vod_content": "<p>第二季简介</p>",
                            "vod_play_from": "alpha_m3u8",
                            "vod_play_url": "第01集$https://cdn-a.example.invalid/ep1.m3u8#第02集$https://cdn-a.example.invalid/ep2.m3u8",
                        ]],
                    ])
                case "5":
                    return .json([
                        "code": 1, "page": 1, "pagecount": 1, "limit": "20", "total": 1,
                        "list": [[
                            "vod_id": "5",
                            "vod_name": "星环战记",
                            "vod_year": "2025",
                            "vod_play_from": "alpha_m3u8",
                            "vod_play_url": "正片$https://cdn-a.example.invalid/star.m3u8",
                        ]],
                    ])
                case "6":
                    // HTTP 200 with empty list: item missing on detail -> must mark detailLoaded = true so it terminates.
                    return .json(["code": 1, "page": 1, "pagecount": 1, "limit": "20", "total": 0, "list": []])
                default:
                    return .notFound
                }
            }
            return .notFound
        }
        let serverB = try LoopbackHTTPServer { _ in
            .json([
                "code": 1, "page": 1, "pagecount": 1, "limit": "20", "total": 3,
                "list": [
                    // Traditional Chinese + CJK-adjacent "S02" + same year 2024 -> MUST merge with serverA's "时轨之门 第二季" (2024)!
                    [
                        "vod_id": "201",
                        "vod_name": "時軌之門S02",
                        "vod_year": 2024,
                        "vod_play_from": "beta_m3u8",
                        "vod_play_url": "第01集$https://cdn-b.example.invalid/ep1.m3u8#第02集$https://cdn-b.example.invalid/ep2.m3u8",
                    ],
                    // Missing year on both sides -> MUST NOT merge AND must receive distinct titleKeys!
                    ["vod_id": "202", "vod_name": "雾港的回声", "vod_year": "", "vod_play_from": "beta_m3u8", "vod_play_url": "正片$https://cdn-b.example.invalid/m.m3u8"],
                    // Different year -> MUST NOT merge with serverA's "晴空物语" (2021)!
                    ["vod_id": "203", "vod_name": "晴空物语", "vod_year": "2022", "vod_play_from": "beta_m3u8", "vod_play_url": "正片$https://cdn-b.example.invalid/q.m3u8"],
                ],
            ])
        }
        let failingServer = try LoopbackHTTPServer { _ in
            .text("<?xml version=\"1.0\"?><rss/>", type: "application/xml")
        }
        let baseA = try await serverA.start()
        let baseB = try await serverB.start()
        let baseFail = try await failingServer.start()
        defer { serverA.stop(); serverB.stop(); failingServer.stop() }

        let sourceA = VodSource(name: "示例源 A", baseURL: baseA, enabled: true)
        let sourceB = VodSource(name: "示例源 B", baseURL: baseB, enabled: true)
        let sourceFail = VodSource(name: "示例源 C", baseURL: baseFail, enabled: true)
        let sourceDisabled = VodSource(name: "已停用源", baseURL: baseFail, enabled: false)

        let catalog = VodCatalog(client: VodCMSClient(timeout: 5), maxConcurrency: 2, perSourceTimeout: 5)

        // Empty/whitespace query reports queriedSourceCount == 0.
        let emptyResult = await catalog.search(query: "   ", sources: [sourceA, sourceB])
        #expect(emptyResult.queriedSourceCount == 0 && emptyResult.titles.isEmpty)

        // Duplicate source entries in search() must not trap or double-query.
        let result = await catalog.search(query: "时轨", sources: [sourceA, sourceA, sourceB, sourceFail, sourceDisabled])

        #expect(result.queriedSourceCount == 3, "Disabled and duplicate sources must not be double-queried")
        #expect(result.failures.count == 1 && result.failures[0].source.id == sourceFail.id && result.failures[0].error == .unsupportedXML)

        // Merged "时轨之门 第二季" (2024) has both offers in source order [sourceA, sourceB].
        let season2 = try #require(result.titles.first { $0.season == 2 && $0.year == 2024 })
        #expect(season2.sourceCount == 2)
        #expect(season2.offers.map(\.source.id) == [sourceA.id, sourceB.id])
        #expect(season2.offers[0].detailLoaded == false && season2.offers[1].detailLoaded == true)
        #expect(season2.needsDetailLoad == true)

        // Season 1 (2024) stays distinct from Season 2 (2024).
        let season1 = try #require(result.titles.first { $0.season == 1 && $0.year == 2024 })
        #expect(season1.id != season2.id && season1.sourceCount == 1)

        // Missing-year items never merge AND have distinct titleKeys so they never collide in history/selection.
        let undatedEchoes = result.titles.filter { $0.title == "雾港的回声" }
        #expect(undatedEchoes.count == 2 && undatedEchoes.allSatisfy { $0.sourceCount == 1 })
        #expect(undatedEchoes[0].titleKey != undatedEchoes[1].titleKey)

        // Different years never merge.
        let clearSkies = result.titles.filter { $0.title == "晴空物语" }
        #expect(Set(clearSkies.compactMap(\.year)) == [2021, 2022] && clearSkies.count == 2)

        // Lazy detail load fetches only sourceA (sourceB already had vod_play_url).
        let (detailed, detailFailures) = await catalog.loadDetail(for: season2)
        #expect(detailFailures.isEmpty)
        #expect(!detailed.needsDetailLoad)
        #expect(detailed.offers[0].lines.first?.episodes.count == 2)
        #expect(detailed.overview == "第二季简介")
        #expect(serverB.requests.filter { $0.query["ac"] == "detail" }.isEmpty)

        // Detail load propagates newly discovered year to VodTitle and updates titleKey.
        let undatedStar = try #require(result.titles.first { $0.title == "星环战记" })
        #expect(undatedStar.year == nil)
        let (detailedStar, starFailures) = await catalog.loadDetail(for: undatedStar)
        #expect(starFailures.isEmpty && !detailedStar.needsDetailLoad)
        #expect(detailedStar.year == 2025)
        #expect(detailedStar.titleKey == VodNormalizedTitle.titleKey(title: "星环战记", year: 2025))

        // HTTP 200 with omitted vod_id marks detailLoaded = true (no infinite retry).
        let ghost = try #require(result.titles.first { $0.title == "幽灵条目" })
        let (detailedGhost, ghostFailures) = await catalog.loadDetail(for: ghost)
        #expect(ghostFailures.isEmpty && !detailedGhost.needsDetailLoad && detailedGhost.offers[0].lines.isEmpty)
    }

    @Test func visibleFallbackAndUnplayableListingsGetOneSuccessfulDetailOpportunity() async throws {
        let server = try LoopbackHTTPServer { request in
            let row: [String: Any]
            if request.query["ac"] == "detail" {
                row = ["vod_id": 7, "vod_name": "Fixture", "vod_play_from": "direct",
                       "vod_play_url": "https://media.example.invalid/watch.html"]
            } else if request.query["wd"] == "進擊" {
                row = ["vod_id": 3, "vod_name": "Hidden", "type_name": "成人"]
            } else if request.query["wd"] == "进击" {
                row = ["vod_id": 7, "vod_name": "Fixture", "type_name": "动画", "vod_play_from": "direct",
                       "vod_play_url": "https://media.example.invalid/watch.html"]
            } else { return .notFound }
            return .json(["code": 1, "page": 1, "pagecount": request.query["wd"] == "進擊" ? 3 : 1, "list": [row]])
        }
        let base = try await server.start(); defer { server.stop() }
        let source = VodSource(name: "Fixture", baseURL: base)
        let catalog = VodCatalog()
        var options = VodSupplyOptions(); options.variantSearch = true; options.hideAdult = true; options.maxPages = 3
        let result = await catalog.search(query: "進擊", sources: [source], options: options)
        let item = try #require(result.titles.first)
        #expect(result.failures.isEmpty && result.titles.count == 1 && result.hasMore)
        #expect(item.title == "Fixture" && item.hasVariantMatches && item.needsDetailLoad)
        let first = await catalog.loadDetail(for: item)
        #expect(first.failures.isEmpty && !first.title.needsDetailLoad && first.title.maxEpisodeCount == 0)
        let again = await catalog.loadDetail(for: first.title)
        #expect(again.title == first.title && again.failures.isEmpty)
        #expect(server.requests.compactMap { $0.query["wd"] } == ["進擊", "进击"])
        #expect(server.requests.filter { $0.query["ac"] == "detail" }.count == 1)
    }

    @Test func explicitIssueSeasonNormalizesWithoutMergingYearsOrUndatedOffers() throws {
        let a = try VodSource(address: "https://a.example.invalid"), b = try VodSource(address: "https://b.example.invalid")
        let one = VodOffer(source: a, vodID: "1", title: "Fixture 第十二期", year: 2025)
        var other = VodOffer(source: b, vodID: "2", title: "Fixture S12", year: 2025)
        #expect(VodCatalog.merge(offers: [one, other], sourceOrder: [a.id, b.id]).count == 1)
        other.year = 2024
        #expect(VodCatalog.merge(offers: [one, other], sourceOrder: [a.id, b.id]).count == 2)
        other.year = nil
        #expect(VodCatalog.merge(offers: [one, other], sourceOrder: [a.id, b.id]).count == 2)
        #expect(VodNormalizedTitle.parse("Fixture 第二期待").season == nil)
        #expect(VodNormalizedTitle.parse("第十二期").season == nil)
    }

    @Test func normalizedTitleSeasonPatternsMergeSafetyAndSeededPropertyTest() throws {
        // Season extraction positive and negative edge cases (#24).
        #expect(VodNormalizedTitle.parse("时轨之门S02") == VodNormalizedTitle(normalizedTitle: "时轨之门", season: 2))
        #expect(VodNormalizedTitle.parse("时轨之门[S02]") == VodNormalizedTitle(normalizedTitle: "时轨之门", season: 2))
        #expect(VodNormalizedTitle.parse("Show (Season 2)") == VodNormalizedTitle(normalizedTitle: "show", season: 2))
        #expect(VodNormalizedTitle.parse("Show Season_03") == VodNormalizedTitle(normalizedTitle: "show", season: 3))
        #expect(VodNormalizedTitle.parse("PS2") == VodNormalizedTitle(normalizedTitle: "ps2", season: nil))
        #expect(VodNormalizedTitle.parse("iOS15") == VodNormalizedTitle(normalizedTitle: "ios15", season: nil))
        #expect(VodNormalizedTitle.parse("(Season 2)").season == nil)

        // Duplicate sourceOrder / duplicate existing IDs never trap (#21), and year <= 0 never merges (#23).
        let s1 = try VodSource(address: "https://a.example.invalid")
        let s2 = try VodSource(address: "https://b.example.invalid")
        let badYearA = VodOffer(source: s1, vodID: "1", title: "时轨之门", year: 0)
        let badYearB = VodOffer(source: s2, vodID: "2", title: "时轨之门", year: 0)
        let unmergedBadYear = VodCatalog.merge(offers: [badYearA, badYearB], sourceOrder: [s1.id, s1.id, s2.id])
        #expect(unmergedBadYear.count == 2)
        #expect(unmergedBadYear[0].titleKey != unmergedBadYear[1].titleKey)

        let dupExisting = VodTitle(id: "m:dup|s0|2024", titleKey: "abcdef012345", title: "时轨之门", year: 2024, offers: [
            VodOffer(source: s1, vodID: "10", title: "时轨之门", year: 2024),
        ])
        let mergedWithDupExisting = VodCatalog.merge(
            existing: [dupExisting, dupExisting],
            offers: [VodOffer(source: s2, vodID: "20", title: "时轨之门", year: 2024)],
            sourceOrder: [s1.id, s1.id, s2.id]
        )
        #expect(!mergedWithDupExisting.isEmpty)

        // Seeded property test for VodNormalizedTitle + VodCatalog.merge (CLAUDE.md 2.2):
        // equivalent title variants with equal valid years always merge regardless of offer arrival order,
        // and offers within each merged card always follow `sourceOrder`.
        let seed: UInt64 = ProcessInfo.processInfo.environment["FLAYER_PROP_SEED"].flatMap(UInt64.init) ?? 0x564F_444D_5247
        var rng = VodTestLCG(seed: seed)
        let sources = try (0..<4).map { try VodSource(name: "源\($0)", address: "https://s\($0).example.invalid") }
        let sourceOrder = sources.map(\.id)
        let families: [[String]] = [
            ["时轨之门 第二季", "時軌之門 S02", "时轨之门S02", "时轨之门 [S02]", "時軌之門 (Season 2)"],
            ["星环战记", "星環戰記", "星环战记 (2024)", "星环战记　"],
            ["晴空物语 第一季", "晴空物語 S01", "晴空物语 Season_01"],
            ["雾港的回声", "霧港的回聲"],
        ]

        for iteration in 0..<100 {
            var offers: [VodOffer] = []
            for (sIdx, src) in sources.enumerated() {
                let count = 1 + rng.nextInt(upperBound: 4)
                for itemIdx in 0..<count {
                    let family = families[rng.nextInt(upperBound: families.count)]
                    let spelling = family[rng.nextInt(upperBound: family.count)]
                    let hasYear = rng.nextBool()
                    let year: Int? = hasYear ? (2022 + rng.nextInt(upperBound: 3)) : nil
                    offers.append(VodOffer(source: src, vodID: "\(sIdx)-\(itemIdx)", title: spelling, year: year))
                }
            }

            let forward = VodCatalog.merge(offers: offers, sourceOrder: sourceOrder)
            let reversed = VodCatalog.merge(offers: offers.reversed(), sourceOrder: sourceOrder)

            // Same merge groups (card IDs) and identical per-card offer ordering regardless of arrival order.
            #expect(Set(forward.map(\.id)) == Set(reversed.map(\.id)), "seed=\(seed) iter=\(iteration)")
            let rank = Dictionary(uniqueKeysWithValues: sourceOrder.enumerated().map { ($0.element, $0.offset) })
            for card in forward {
                let ranks = card.offers.map { rank[$0.source.id] ?? Int.max }
                #expect(ranks == ranks.sorted(), "seed=\(seed) iter=\(iteration) offers out of sourceOrder")
                if card.year == nil {
                    #expect(card.offers.count == 1, "seed=\(seed) iter=\(iteration) undated card must never merge")
                }
            }
            // Idempotency: re-merging the same offers adds nothing.
            let again = VodCatalog.merge(existing: forward, offers: offers, sourceOrder: sourceOrder)
            #expect(again == forward, "seed=\(seed) iter=\(iteration) merge must be idempotent")
        }
    }

    @Test func catalogRespectsMaxConcurrencyBound() async throws {
        final class Barrier: @unchecked Sendable {
            let condition = NSCondition()
            var active = 0
            var peak = 0
            var arrived = 0

            func readPeak() -> Int {
                condition.lock()
                defer { condition.unlock() }
                return peak
            }
        }
        let barrier = Barrier()
        var servers: [LoopbackHTTPServer] = []
        var sources: [VodSource] = []
        for idx in 0..<6 {
            let server = try LoopbackHTTPServer { _ in
                barrier.condition.lock()
                barrier.active += 1
                barrier.peak = max(barrier.peak, barrier.active)
                barrier.arrived += 1
                if barrier.arrived % 2 == 0 {
                    barrier.condition.broadcast()
                } else {
                    let target = barrier.arrived + 1
                    let limit = Date().addingTimeInterval(2)
                    while barrier.arrived < target && Date() < limit {
                        barrier.condition.wait(until: limit)
                    }
                }
                barrier.active -= 1
                barrier.condition.unlock()
                return .json(["code": 1, "page": 1, "pagecount": 1, "limit": 20, "total": 0, "list": []])
            }
            let base = try await server.start()
            servers.append(server)
            sources.append(VodSource(name: "示例源 \(idx + 1)", baseURL: base))
        }
        defer { servers.forEach { $0.stop() } }

        let catalog = VodCatalog(client: VodCMSClient(timeout: 5), maxConcurrency: 2, perSourceTimeout: 5)
        let result = await catalog.search(query: "星环战记", sources: sources)
        #expect(result.failures.isEmpty && result.queriedSourceCount == 6)
        let peak = barrier.readPeak()
        #expect(peak == 2, "Peak concurrency \(peak) should equal bound 2")
    }
}
