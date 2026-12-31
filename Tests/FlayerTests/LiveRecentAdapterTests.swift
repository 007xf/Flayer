import Foundation
import Testing
@testable import Flayer

extension DriveStubSerial {
    @Suite(.serialized, OfflineDiskIsolation()) struct LiveRecentAdapterTests {
        private struct FixtureRunner: LiveToolRunning {
            let data: Data
            func run(executable: URL, arguments: [String], timeout: TimeInterval, privateDirectory: URL?) async throws -> LiveToolOutput {
                .init(stdout: data, exitCode: 0)
            }
        }

        @MainActor @Test(arguments: [false,true])
        func adaptersKeepReportedFieldsSeparateFromTheirDisplayFallback(_ known: Bool) async throws {
            let title = "时轨之门", artist = "晴空物语" // l10n-ignore
            let fixtureCover = try #require(URL(string: "https://posters.example.org/snapshot.jpg"))
            let temp = try AudioTestSupport.makeFolder("adapter-room")
            defer { try? FileManager.default.removeItem(at: temp) }
            let lib = MediaLibrary(databaseURL: temp.appendingPathComponent("media.sqlite"))
            defer { lib.close() }
            let session = URLSession(configuration: DriveStubProtocol.configuration)
            defer { session.invalidateAndCancel() }
            let http = LiveHTTPSession(store: .init(), session: session)
            func check(_ room: LiveRoomInfo, page: URL, hasStreamer: Bool = true) throws {
                let visit = lib.notePlaybackOpened(source: .init(url: page, kind: .url), resumeSource: nil, liveRoom: room)
                #expect(visit != nil)
                let item = try #require(lib.item(for: page))
                #expect(item.title == (known ? title : "6"))
                #expect(item.artist == (known && hasStreamer ? artist : ""))
                if !known { #expect(room.titleIsFallback) }
            }
            func json(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value) }

            let biliPage = try LiveRecentRoomTests.page(), bili = BilibiliLiveAdapter()
            let roomInit = try json(["code": 0, "data": ["room_id": 600000, "live_status": 1]])
            var b: [String:Any] = ["user_cover":fixtureCover.absoluteString]
            if known { b["title"] = title }
            let bInfo = try json(["code":0, "data":b])
            DriveStubProtocol.install { req in
                switch req.url?.lastPathComponent {
                case "room_init": return .init(body: roomInit)
                case "get_info": return .init(body: bInfo)
                default: return .init(body: Data("{}".utf8)) // existing unrelated housekeeping, never leaves the stub
                }
            }
            let room = try await bili.resolveRoom(try #require(bili.match(biliPage)), session: http)
            #expect(room.roomID == "600000" && room.avatarURL == fixtureCover && room.coverURL == fixtureCover)
            try check(room, page: biliPage, hasStreamer: false)

            let hyPage = try LiveRecentRoomTests.page("huya")
            var hy: [String:Any] = ["liveId":123]
            if known { hy["roomName"] = title; hy["nick"] = artist }
            let huya = try HuyaLiveAdapter.decodeRoom(["data":[["gameLiveInfo":hy, "gameStreamInfoList":[["id":"one"]]]]],
                                                      pageURL:hyPage, roomID:"6")
            #expect(huya.coverURL == nil); try check(huya, page:hyPage)

            let dyuPage = try LiveRecentRoomTests.page("douyu"), dyu = DouyuLiveAdapter()
            var dyuRoom: [String:Any] = ["show_status":1, "room_id":600000]
            if known { dyuRoom["room_name"] = title; dyuRoom["nickname"] = artist }
            let dyuBody = try json(["room":dyuRoom])
            DriveStubProtocol.install { _ in .init(body:dyuBody) }
            let douyu = try await dyu.resolveRoom(try #require(dyu.match(dyuPage)), session:http)
            #expect(douyu.coverURL == nil); try check(douyu,page:dyuPage)

            let dynPage = try LiveRecentRoomTests.page("douyin"), dyn = DouyinLiveAdapter()
            var dynRoom: [String:Any] = ["status":2,"id_str":"600000"]
            if known { dynRoom["title"] = title; dynRoom["owner"] = ["nickname":artist] }
            let hydration = try json([["state":["roomStore":["roomInfo":["room":dynRoom]]]]])
            let encoded = String(decoding:try JSONEncoder().encode("a:" + String(decoding: hydration, as:UTF8.self)), as:UTF8.self)
            let html = Data("<script>self.__pace_f.push([1,\(encoded)])</script>".utf8)
            DriveStubProtocol.install { _ in .init(body:html) }
            let douyin = try await dyn.resolveRoom(try #require(dyn.match(dynPage)), session:http)
            #expect(douyin.coverURL == nil); try check(douyin,page:dynPage)

            var payload: [String:Any] = ["ok":true,"is_live":true,"formats":[["format_id":"f","url":"https://cdn.example.com/sample.flv","acodec":"unknown","vcodec":"unknown"]]]
            if known { payload["title"] = title; payload["uploader"] = artist }
            let bridge = StreamGetLiveBridge(executable:temp.appendingPathComponent("unused"), runner:FixtureRunner(data:try json(payload)))
            let yyPage = try LiveRecentRoomTests.page("yy"), yy = try #require(StreamGetLiveAdapter(platformID:"yy",bridge:bridge))
            let yyRoom = try await yy.resolveRoom(try #require(yy.match(yyPage)),session:http)
            #expect(yyRoom.coverURL == nil); try check(yyRoom,page:yyPage)

            // Helper-only platforms share the same localized placeholder source. Do not persist its translation.
            for adapter in LiveSiteRegistry.standard.adapters.compactMap({ $0 as? HelperLiveAdapter }) {
                let page = try #require(URL(string: "https://example.com/6"))
                let r = try await adapter.resolveRoom(.init(platform:adapter.platform,roomID:"6",normalizedURL:page),session:http)
                #expect(r.titleIsFallback && r.title == adapter.platform.displayName && r.coverURL == nil)
            }
        }
    }
}
