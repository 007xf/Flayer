import Foundation
import Testing
import zlib
@testable import Flayer

@Suite("Live danmaku protocols")
struct LiveDanmakuTests {
    @Test func bilibiliPacketsAndZlib() throws {
        let json: [String: Any] = ["cmd": "DANMU_MSG", "info": [[0, 5, 25, 16711680, 1700000000000], "测试弹幕", [0, "匿名"]]]
        let packet = LiveDanmakuDecoder.packet(operation: 5, body: try JSONSerialization.data(withJSONObject: json))
        let decoded = try LiveDanmakuDecoder.bilibiliPacket(packet + packet)
        #expect(decoded.count == 2)
        #expect(decoded[0].text == "测试弹幕")
        #expect(decoded[0].mode == .top)
        #expect(decoded[0].colorRGB == 0xFF0000)
        #expect(decoded[0].time == 1700000000)
        #expect(decoded[0].id == decoded[1].id)
        var size = compressBound(uLong(packet.count)), compressed = Data(count: Int(compressBound(uLong(packet.count))))
        let result = compressed.withUnsafeMutableBytes { dst in packet.withUnsafeBytes { src in
            compress2(dst.bindMemory(to: Bytef.self).baseAddress, &size, src.bindMemory(to: Bytef.self).baseAddress, uLong(packet.count), Z_BEST_COMPRESSION)
        } }
        #expect(result == Z_OK); compressed.count = Int(size)
        var outer = LiveDanmakuDecoder.packet(operation: 5, body: compressed); outer[7] = 2
        #expect(try LiveDanmakuDecoder.bilibiliPacket(outer).first?.text == "测试弹幕")
        #expect(throws: NativeLiveError.self) { try LiveDanmakuDecoder.bilibiliPacket(Data([0, 0, 0, 255])) }
        var bad = packet; bad[0] = 255
        #expect(throws: NativeLiveError.self) { try LiveDanmakuDecoder.bilibiliPacket(bad) }
    }
    @Test func douyuEscapesAndStableID() throws {
        let packet = DouyuDanmakuProtocol.packet("type@=chatmsg/cid@=abc123/txt@=hello@Sworld@A/col@=1/")
        let messages = try DouyuDanmakuProtocol.decode(packet + packet)
        #expect(messages.count == 2)
        #expect(messages[0].text == "hello/world@")
        #expect(messages[0].id == "abc123")
        #expect(messages[0].colorRGB == 0xFF0000)
        #expect(throws: NativeLiveError.self) { try DouyuDanmakuProtocol.decode(Data([0, 0])) }
    }
    @Test func twitchTagsAndText() {
        let item = TwitchDanmakuProtocol.decode("@color=#123456;id=message123;tmi-sent-ts=1700000000000 :nickname!name@host PRIVMSG #room :Hello : world")
        #expect(item?.text == "Hello : world")
        #expect(item?.id == "message123")
        #expect(item?.time == 1700000000)
        #expect(item?.colorRGB == 0x123456)
        #expect(TwitchDanmakuProtocol.decode("PING :tmi.twitch.tv") == nil)
    }
    @Test func xmlAndASSFiles() throws {
        let xml = Data(#"<i><d p="2.5,1,25,16777215,0,0,x,id1">hello &amp; bye</d><d p="1,5,30,16711680,0,0,x,id2">top</d><d p="2.5,1,25,16777215,0,0,x,id1">duplicate</d></i>"#.utf8)
        let items = try FileDanmakuSource.parseBilibiliXML(xml)
        #expect(items.count == 2)
        #expect(items[0].time == 1)
        #expect(items[0].mode == .top)
        #expect(items[1].text == "hello & bye")
        let ass = #"Dialogue: 0,0:00:02.50,0:00:05.00,Default,,0,0,0,,{\move(1920,100,-100,100)}scroll\Nsecond"#
        let parsed = try FileDanmakuSource.parseASS(ass)
        #expect(parsed.first?.time == 2.5)
        #expect(parsed.first?.text == "scroll second")
    }
    @Test func unsupportedAndClosedSource() async {
        let info = LiveRoomInfo(platform: LivePlatformMatcher.info("youtube"), roomID: "1", pageURL: URL(string: "https://www.youtube.com/@fixture/live")!, title: "")
        #expect(LiveDanmakuSources.connector(for: info) == nil)
        let huya = LiveRoomInfo(platform: LivePlatformMatcher.info("huya"), roomID: "1", pageURL: URL(string: "https://www.huya.com/1")!, title: "")
        #expect(LiveDanmakuSources.connector(for: huya) is HuyaDanmakuConnector)
        let bili = LiveRoomInfo(platform: LivePlatformMatcher.info("bilibili"), roomID: "1", pageURL: URL(string: "https://live.bilibili.com/1")!, title: "")
        let source = BilibiliDanmakuConnector(room: bili)
        await source.close(); await source.close()
        var count = 0
        for await _ in source.stream() { count += 1 }
        #expect(count == 0)
    }
}

@Suite("Online danmaku acceptance")
struct LiveDanmakuOnlineTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_NATIVE_DANMAKU_SMOKE"] != nil))
    func bilibiliFiveMinuteConnectionAndCleanup() async throws {
        let roomID = ProcessInfo.processInfo.environment["FLAYER_NATIVE_DANMAKU_ROOM"] ?? "7734200"
        let seconds = Int(ProcessInfo.processInfo.environment["FLAYER_NATIVE_DANMAKU_SECONDS"] ?? "300") ?? 300
        let room = LiveRoomInfo(platform: LivePlatformMatcher.info("bilibili"), roomID: roomID,
            pageURL: URL(string: "https://live.bilibili.com/\(roomID)")!, title: "", status: .live)
        let source = BilibiliDanmakuConnector(room: room)
        let counter = DanmakuAcceptanceCounter()
        let consumer = Task {
            for await item in source.stream() { await counter.add(item.id) }
        }
        for second in 0..<max(1, seconds) {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            let status = await source.status()
            if second % 30 == 0 {
                print("DANMAKU_SMOKE elapsed=\(second + 1)s state=\(status.state.rawValue) packets=\(status.receivedPackets) messages=\(status.receivedMessages) retries=\(status.reconnectionAttempts)")
            }
            if second > 15, status.receivedPackets == 0, status.lastErrorCategory != nil { break }
        }
        await source.close(); consumer.cancel(); await consumer.value
        let status = await source.status()
        let counts = await counter.values()
        print("DANMAKU_FINAL state=\(status.state.rawValue) packets=\(status.receivedPackets) messages=\(status.receivedMessages) unique=\(counts.unique) duplicate=\(counts.duplicates) error=\(status.lastErrorCategory?.rawValue ?? "none")")
        #expect(status.state == .closed)
        #expect(status.receivedPackets > 0)
        #expect(status.receivedMessages > 0)
        #expect(counts.duplicates == 0)
    }
}
private actor DanmakuAcceptanceCounter {
    private var seen = Set<String>(), duplicates = 0
    func add(_ id: String) { if !seen.insert(id).inserted { duplicates += 1 } }
    func values() -> (unique: Int, duplicates: Int) { (seen.count, duplicates) }
}
