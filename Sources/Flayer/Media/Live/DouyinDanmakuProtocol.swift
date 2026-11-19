import Foundation
import zlib

/// Minimal protobuf reader for public Webcast PushFrame/Response/ChatMessage
/// fields. The browser owns authentication, heartbeat and acknowledgements.
/// Field reference: ymstar/dyhub src/proto/douyin.proto.ts (MIT project).
public enum DouyinDanmakuProtocol {
    public static func decode(_ data: Data, maximumExpandedBytes: Int = 4 * 1024 * 1024) throws -> [FlayerDanmakuItem] {
        let limit = max(1024,min(4 * 1024 * 1024,maximumExpandedBytes))
        guard data.count <= 4 * 1024 * 1024 else { throw invalid }
        let frame = try WebcastProtobuf.fields(data)
        guard let payload = frame[8]?.first?.bytes else { return [] }
        let type = frame[7]?.first?.text ?? ""
        guard type == "msg" || type == "push" || type.isEmpty else { return [] }
        var compressed = frame[6]?.first?.text?.lowercased() == "gzip" || payload.starts(with:[0x1F,0x8B])
        for header in frame[5] ?? [] {
            guard let bytes = header.bytes else { continue }
            let value = try WebcastProtobuf.fields(bytes)
            if value[1]?.first?.text == "compress_type", value[2]?.first?.text == "gzip" { compressed = true }
        }
        let body = compressed ? try gunzip(payload,limit:limit) : payload
        guard body.count <= limit else { throw invalid }
        let response = try WebcastProtobuf.fields(body)
        var output: [FlayerDanmakuItem] = []
        for entry in response[1] ?? [] {
            guard let messageBytes = entry.bytes else { continue }
            let message = try WebcastProtobuf.fields(messageBytes)
            guard message[1]?.first?.text == "WebcastChatMessage", let chatBytes = message[2]?.first?.bytes else { continue }
            let chat = try WebcastProtobuf.fields(chatBytes)
            guard let content = chat[3]?.first?.text, !content.isEmpty, content.count <= 2000 else { continue }
            let common = try chat[1]?.first?.bytes.map(WebcastProtobuf.fields) ?? [:]
            let id = message[3]?.first?.integer ?? common[2]?.first?.integer
            let identity = id.map(String.init) ?? LiveNativeUtilities.digest(messageBytes.base64EncodedString())
            let seconds = common[4]?.first?.integer.map { Double($0) } ?? Date().timeIntervalSince1970
            output.append(.init(id:"douyin." + identity,text:content,time:seconds > 10_000_000_000 ? seconds / 1000 : seconds))
        }
        return output
    }
    struct Summary {
        var payloadTypeMask = 0, nonemptyPayload = 0, envelopes = 0, chats = 0, likes = 0, members = 0, other = 0
    }
    /// Numeric-only diagnostics. No raw frame, method string or content escapes.
    static func summarize(_ data:Data) throws -> Summary {
        let frame = try WebcastProtobuf.fields(data)
        let type = frame[7]?.first?.text ?? ""
        var summary = Summary()
        summary.payloadTypeMask = type == "msg" ? 1:type == "ack" ? 2:type == "hb" ? 4:8
        guard let payload = frame[8]?.first?.bytes else { return summary }
        summary.nonemptyPayload = payload.isEmpty ? 0:1
        let compressed = frame[6]?.first?.text == "gzip" || payload.starts(with:[0x1F,0x8B])
        let body = compressed ? try gunzip(payload,limit:4 * 1024 * 1024):payload
        guard let response = try? WebcastProtobuf.fields(body) else { return summary }
        for entry in response[1] ?? [] {
            guard let bytes = entry.bytes else { continue }
            let message = try WebcastProtobuf.fields(bytes)
            guard let method = message[1]?.first?.text else { continue }
            summary.envelopes += 1
            switch method {
            case "WebcastChatMessage": summary.chats += 1
            case "WebcastLikeMessage": summary.likes += 1
            case "WebcastMemberMessage": summary.members += 1
            default: summary.other += 1
            }
        }
        return summary
    }
    private static func gunzip(_ data: Data, limit: Int) throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, 15 + 32, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw invalid }
        defer { inflateEnd(&stream) }
        return try data.withUnsafeBytes { input in
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating:input.bindMemory(to:Bytef.self).baseAddress)
            stream.avail_in = uInt(data.count)
            var result = Data(), buffer = [UInt8](repeating:0,count:32768)
            while true {
                let status: Int32 = buffer.withUnsafeMutableBytes { output in
                    stream.next_out = output.bindMemory(to:Bytef.self).baseAddress
                    stream.avail_out = uInt(output.count)
                    return inflate(&stream,Z_NO_FLUSH)
                }
                let written = buffer.count - Int(stream.avail_out)
                guard written <= limit - result.count else { throw invalid }
                result.append(contentsOf:buffer.prefix(written))
                if status == Z_STREAM_END { return result }
                guard status == Z_OK, written > 0 || stream.avail_in > 0 else { throw invalid }
            }
        }
    }
    private static var invalid: NativeLiveError { .init(.network,FL("抖音弹幕数据无效或超出大小限制")) }
}

private struct WebcastProtobuf {
    enum Value {
        case integer(UInt64), bytes(Data)
        var integer: UInt64? { if case .integer(let value) = self { return value }; return nil }
        var bytes: Data? { if case .bytes(let value) = self { return value }; return nil }
        var text: String? { bytes.flatMap { String(data:$0,encoding:.utf8) } }
    }
    static func fields(_ data: Data) throws -> [Int:[Value]] {
        guard data.count <= 4 * 1024 * 1024 else { throw invalid }
        let bytes = Array(data)
        var index = 0, result: [Int:[Value]] = [:], nodes = 0
        func varint() throws -> UInt64 {
            var value: UInt64 = 0
            for shift in stride(from:0,through:63,by:7) {
                guard index < bytes.count else { throw invalid }
                let byte = bytes[index]; index += 1
                if shift == 63, byte > 1 { throw invalid }
                value |= UInt64(byte & 127) << shift
                if byte & 128 == 0 { return value }
            }
            throw invalid
        }
        func advance(_ count: Int) throws -> Data {
            guard count >= 0, count <= bytes.count - index else { throw invalid }
            let result = Data(bytes[index..<(index + count)]); index += count; return result
        }
        while index < bytes.count {
            nodes += 1; guard nodes <= 16384 else { throw invalid }
            let key = try varint(), number = key >> 3, kind = key & 7
            guard number > 0, number <= 0x1FFFFFFF else { throw invalid }
            let value: Value?
            switch kind {
            case 0: value = .integer(try varint())
            case 1: _ = try advance(8); value = nil
            case 2:
                let size = try varint()
                guard size <= UInt64(bytes.count - index) else { throw invalid }
                value = .bytes(try advance(Int(size)))
            case 5: _ = try advance(4); value = nil
            default: throw invalid
            }
            if let value { result[Int(number),default:[]].append(value) }
        }
        return result
    }
    private static var invalid: NativeLiveError { .init(.network,FL("抖音弹幕 Protobuf 数据无效")) }
}
