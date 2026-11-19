import Foundation
import Testing
@testable import Flayer

@Suite("Huya native Tars danmaku")
struct HuyaDanmakuTests {
    @Test func knownHeartbeatAndGroupRegistrationWireFormat() throws {
        #expect(HuyaDanmakuProtocol.heartbeat.base64EncodedString() == "ABQdAAwsNgBM")
        var reader = try HuyaTarsReader(HuyaDanmakuProtocol.registration(uid:123456))
        let command = try reader.fields()
        #expect(command[0]?.integer == 16)
        var body = try HuyaTarsReader(#require(command[1]?.bytes))
        let groups = try body.fields()[0]?.list?.compactMap { $0.text }
        #expect(groups == ["live:123456","chat:123456"])
        #expect(throws:NativeLiveError.self) { try HuyaDanmakuProtocol.registration(uid:0) }
    }
    @Test func decodesLegacyAndBatch1400MessagesAndPreservesServerID() throws {
        var color = HuyaTarsWriter(); color.integer(0x00FF00,tag:0)
        var message = HuyaTarsWriter(); message.text("夹具弹幕",tag:3); message.fields(color.data,tag:6)
        var push = HuyaTarsWriter(); push.integer(1400,tag:1); push.bytes(message.data,tag:2)
        let old = try HuyaDanmakuProtocol.decode(HuyaDanmakuProtocol.command(7,payload:push.data))
        #expect(old.count == 1 && old.first?.text == "夹具弹幕")
        #expect(old.first?.colorRGB == 0x00FF00)
        var item = HuyaTarsWriter(); item.integer(1400,tag:0); item.bytes(message.data,tag:1); item.integer(99,tag:2)
        var batch = HuyaTarsWriter(); batch.text("chat:123456",tag:0); batch.header(tag:1,type:9); batch.integer(1,tag:0); batch.fields(item.data,tag:0)
        let current = try HuyaDanmakuProtocol.decode(HuyaDanmakuProtocol.command(22,payload:batch.data))
        #expect(current.first?.id == "huya.99")
        #expect(current.first?.text == "夹具弹幕")
        #expect(try HuyaDanmakuProtocol.decode(HuyaDanmakuProtocol.command(20,payload:Data())).isEmpty)
    }
    @Test func rejectsTruncationOversizeListsAndDeepStructures() throws {
        for value in [Data([0x0D,0]),Data([0x0D,0,2,0x7F,0xFF,0xFF,0xFF]),Data(repeating:0x0A,count:40)] {
            #expect(throws:NativeLiveError.self) { try HuyaDanmakuProtocol.decode(value) }
        }
        var reader = try HuyaTarsReader(Data([0x00,0xFF,0x1C]))
        let decoded = try reader.fields()
        #expect(decoded[0]?.integer == -1)
        #expect(decoded[1]?.integer == 0)
    }
    @Test(arguments: [UInt8(8), UInt8(9)])
    func nestedCollectionCountUsesRemainingDepth(terminalType: UInt8) throws {
        func nestedCollection(at depth: Int) throws -> [Int: HuyaTarsValue] {
            var writer = HuyaTarsWriter()
            for _ in 0..<depth {
                writer.header(tag: 0, type: 9)
                writer.integer(1, tag: 0)
            }
            // End the nested lists with an empty map or list.
            writer.header(tag: 0, type: terminalType)
            writer.integer(0, tag: 0)
            var reader = try HuyaTarsReader(writer.data)
            return try reader.fields()
        }

        #expect(try nestedCollection(at: 15)[0]?.list?.count == 1)
        #expect(throws: NativeLiveError.self) { try nestedCollection(at: 16) }
    }

    @Test(arguments: [UInt8(9), UInt8(8), UInt8(10), UInt8(13)])
    func collectionHeadersInCountFieldsRespectRemainingDepth(countType: UInt8) throws {
        var writer = HuyaTarsWriter()
        writer.header(tag: 0, type: 9)
        writer.header(tag: 0, type: countType)  // The outer list's count must be an integer.
        if countType == 13 { writer.header(tag: 0, type: 0) }  // Byte collection subtype.
        writer.header(tag: 0, type: 9)
        writer.integer(0, tag: 0)
        if countType == 10 { writer.header(tag: 0, type: 11) }
        var reader = try HuyaTarsReader(writer.data)
        #expect(throws: NativeLiveError.self) { try reader.fields(depth: 15) }

        // The depth check must stop before reading the contents of the innermost list.
        let remainder = try reader.fields(untilEnd: countType == 10)
        if countType == 10 {
            #expect(remainder[0]?.list?.isEmpty == true)
        } else {
            #expect(remainder[0]?.integer == 0)
        }
    }

    @Test func rejectsCountsWithinTheLimitWhenThePayloadIsTooShort() throws {
        var list = HuyaTarsWriter()
        list.header(tag: 0, type: 9)
        list.integer(4096, tag: 0)
        list.integer(1, tag: 0)
        var listReader = try HuyaTarsReader(list.data)
        #expect(throws: NativeLiveError.self) { try listReader.fields() }

        var bytes = HuyaTarsWriter()
        bytes.header(tag: 0, type: 13)
        bytes.header(tag: 0, type: 0)
        bytes.integer(4 * 1024 * 1024, tag: 0)
        bytes.integer(1, tag: 0)
        var bytesReader = try HuyaTarsReader(bytes.data)
        #expect(throws: NativeLiveError.self) { try bytesReader.fields() }
    }

    @Test func closedConnectorDoesNotStartANetworkSession() async {
        let room = LiveRoomInfo(platform:LivePlatformMatcher.info("huya"),roomID:"660000",pageURL:URL(string:"https://www.huya.com/660000")!,title:"")
        let source = HuyaDanmakuConnector(room:room)
        await source.close()
        var count = 0
        for await _ in source.stream() { count += 1 }
        #expect(count == 0)
        #expect((await source.status()).state == .closed)
    }
}

@Suite("Huya online danmaku acceptance", .serialized)
struct HuyaDanmakuOnlineTests {
    @Test(.enabled(if:ProcessInfo.processInfo.environment["FLAYER_HUYA_DANMAKU_SMOKE"] == "1"), .timeLimit(.minutes(2)))
    func realPublicRoomMessagesAndConnectionCleanup() async throws {
        let url = try LiveURLPolicy.validatedURL(ProcessInfo.processInfo.environment["FLAYER_HUYA_DANMAKU_ROOM"] ?? "https://www.huya.com/660000")
        let seconds = min(90,max(10,Int(ProcessInfo.processInfo.environment["FLAYER_HUYA_DANMAKU_SECONDS"] ?? "60") ?? 60))
        let adapter = HuyaLiveAdapter(), session = LiveHTTPSession(store:LiveSessionStore())
        let match = try #require(adapter.match(url))
        let room = try await adapter.resolveRoom(match,session:session)
        let source = HuyaDanmakuConnector(room:room,session:session)
        let counts = HuyaMessageCounts()
        let task = Task { for await item in source.stream() { await counts.add(item.id) } }
        for second in 0..<seconds {
            try await Task.sleep(nanoseconds:1_000_000_000)
            if second % 15 == 0 {
                let status = await source.status()
                print("HUYA_DANMAKU elapsed=\(second+1) state=\(status.state.rawValue) packets=\(status.receivedPackets) messages=\(status.receivedMessages) retries=\(status.reconnectionAttempts)")
            }
        }
        await source.close(); await task.value
        let status = await source.status(), result = await counts.result()
        let diagnostic = await source.diagnostics()
        try await Task.sleep(nanoseconds:2_000_000_000)
        let after = await source.status()
        #expect(after.receivedPackets == status.receivedPackets)
        #expect(diagnostic.transportReleased)
        print("HUYA_REGISTRATION code=\(diagnostic.registrationCode.map(String.init) ?? "none")")
        print("HUYA_DANMAKU_FINAL room=\(room.roomID) state=\(status.state.rawValue) packets=\(status.receivedPackets) messages=\(status.receivedMessages) unique=\(result.0) duplicate=\(result.1) error=\(status.lastErrorCategory?.rawValue ?? "none") receiveFailures=\(diagnostic.receiveFailures) decodeFailures=\(diagnostic.decodeFailures) failureStage=\(diagnostic.lastFailureStage) receiveCode=\(diagnostic.lastReceiveCode) closeCode=\(diagnostic.lastCloseCode) transportReleased=\(diagnostic.transportReleased) silentAfterClose=\(after.receivedPackets == status.receivedPackets)")
        #expect(status.state == .closed)
        #expect(status.receivedMessages > 0 && result.0 > 0)
        #expect(result.1 == 0)
        #expect(status.lastErrorCategory == nil)
        #expect(status.reconnectionAttempts == 0)
        #expect(diagnostic.receiveFailures == 0 && diagnostic.decodeFailures == 0)
    }
}
private actor HuyaMessageCounts {
    var values = Set<String>(), duplicate = 0
    func add(_ id:String) { if !values.insert(id).inserted { duplicate += 1 } }
    func result() -> (Int,Int) { (values.count,duplicate) }
}
