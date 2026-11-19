import Foundation

/// Independent bounded implementation of the public Tars wire format.
/// Format reference: Tars Foundation documentation (BSD-3-Clause).
/// Huya field identities: BacooTang/huya-danmu, c79a99f (MIT package metadata).
indirect enum HuyaTarsValue {
    case integer(Int64), text(String), bytes(Data), list([HuyaTarsValue]), fields([Int: HuyaTarsValue]), ignored
    var integer: Int64? { if case .integer(let value) = self { return value }; return nil }
    var text: String? { if case .text(let value) = self { return value }; return nil }
    var bytes: Data? { if case .bytes(let value) = self { return value }; return nil }
    var fields: [Int: HuyaTarsValue]? { if case .fields(let value) = self { return value }; return nil }
    var list: [HuyaTarsValue]? { if case .list(let value) = self { return value }; return nil }
}

struct HuyaTarsReader {
    private let bytes: [UInt8]
    private var index = 0
    private var nodes = 0
    init(_ data: Data) throws {
        guard data.count <= 4 * 1024 * 1024 else { throw Self.invalid }
        bytes = Array(data)
    }
    mutating func fields(depth: Int = 0, untilEnd: Bool = false) throws -> [Int: HuyaTarsValue] {
        guard depth <= 16 else { throw Self.invalid }
        var result: [Int: HuyaTarsValue] = [:]
        while index < bytes.count {
            let (tag,type) = try header()
            if type == 11 { guard untilEnd else { throw Self.invalid }; return result }
            result[tag] = try value(type, depth: depth)
        }
        guard !untilEnd else { throw Self.invalid }
        return result
    }
    private mutating func header() throws -> (Int,Int) {
        let byte = try take(1).first!, type = Int(byte & 15)
        var tag = Int(byte >> 4)
        if tag == 15 { tag = Int(try take(1).first!) }
        return (tag,type)
    }
    private mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
        guard count >= 0, count <= bytes.count - index else { throw Self.invalid }
        let result = bytes[index..<(index + count)]; index += count; return result
    }
    private mutating func unsigned(_ count: Int) throws -> UInt64 {
        try take(count).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }
    private mutating func count(limit: Int, depth: Int) throws -> Int {
        let (_,type) = try header()
        guard let value = try value(type, depth: depth).integer, value >= 0, value <= limit else { throw Self.invalid }
        return Int(value)
    }
    private mutating func value(_ type: Int, depth: Int) throws -> HuyaTarsValue {
        nodes += 1
        guard nodes <= 32768, depth <= 16 else { throw Self.invalid }
        switch type {
        case 0...3:
            let count = 1 << type, raw = try unsigned(count), shift = 64 - count * 8
            return .integer(Int64(bitPattern: raw << shift) >> shift)
        case 4: _ = try take(4); return .ignored
        case 5: _ = try take(8); return .ignored
        case 6,7:
            let length = Int(try unsigned(type == 6 ? 1 : 4))
            return .text(String(decoding: try take(length), as: UTF8.self))
        case 8:
            let length = try count(limit: 4096, depth: depth + 1)
            for _ in 0..<(length * 2) { let (_,kind) = try header(); _ = try value(kind, depth: depth + 1) }
            return .ignored
        case 9:
            let length = try count(limit: 4096, depth: depth + 1)
            var result: [HuyaTarsValue] = []
            for _ in 0..<length { let (_,kind) = try header(); result.append(try value(kind, depth: depth + 1)) }
            return .list(result)
        case 10: return .fields(try fields(depth: depth + 1, untilEnd: true))
        case 12: return .integer(0)
        case 13:
            let (_,subtype) = try header()
            guard subtype == 0 else { throw Self.invalid }
            let length = try count(limit: 4 * 1024 * 1024, depth: depth + 1)
            return .bytes(Data(try take(length)))
        default: throw Self.invalid
        }
    }
    private static var invalid: NativeLiveError { .init(.network,FL("虎牙弹幕数据格式无效或超出限制")) }
}

struct HuyaTarsWriter {
    private(set) var data = Data()
    mutating func header(tag: Int, type: UInt8) {
        if tag < 15 { data.append(UInt8(tag << 4) | type) }
        else { data.append(0xF0 | type); data.append(UInt8(tag)) }
    }
    mutating func integer(_ value: Int64, tag: Int) {
        if value == 0 { header(tag:tag,type:12); return }
        let count: Int, kind: UInt8
        if (-128...127).contains(value) { count = 1; kind = 0 }
        else if (-32768...32767).contains(value) { count = 2; kind = 1 }
        else if (Int64(Int32.min)...Int64(Int32.max)).contains(value) { count = 4; kind = 2 }
        else { count = 8; kind = 3 }
        header(tag:tag,type:kind)
        let bits = UInt64(bitPattern:value)
        for shift in stride(from:(count - 1) * 8,through:0,by:-8) { data.append(UInt8(truncatingIfNeeded:bits >> shift)) }
    }
    mutating func text(_ value: String, tag: Int) {
        let content = Data(value.utf8)
        header(tag:tag,type:content.count < 256 ? 6 : 7)
        if content.count < 256 { data.append(UInt8(content.count)) }
        else { var length = UInt32(content.count).bigEndian; withUnsafeBytes(of:&length) { data.append(contentsOf:$0) } }
        data.append(content)
    }
    mutating func bytes(_ value: Data, tag: Int) {
        header(tag:tag,type:13); header(tag:0,type:0); integer(Int64(value.count),tag:0); data.append(value)
    }
    mutating func strings(_ values: [String], tag: Int) {
        header(tag:tag,type:9); integer(Int64(values.count),tag:0)
        for value in values { text(value,tag:0) }
    }
    mutating func fields(_ value: Data, tag: Int) { header(tag:tag,type:10); data.append(value); header(tag:0,type:11) }
}

public enum HuyaDanmakuProtocol {
    public static func anonymousSession(uid: Int64, channel: Int64, subchannel: Int64, guid: String) -> Data {
        var body = HuyaTarsWriter()
        body.integer(0,tag:0); body.integer(1,tag:1); body.text(guid,tag:2); body.text("",tag:3)
        body.integer(channel,tag:4); body.integer(subchannel,tag:5); body.integer(uid,tag:6); body.integer(3,tag:7)
        return command(1,payload:body.data)
    }
    public static func registrationResponseCode(_ data: Data) throws -> Int64? {
        var reader = try HuyaTarsReader(data)
        let root = try reader.fields()
        guard root[0]?.integer == 2, let payload = root[1]?.bytes else { return nil }
        var response = try HuyaTarsReader(payload)
        return try response.fields()[0]?.integer
    }
    public static func registration(uid: Int64) throws -> Data {
        guard uid > 0 else { throw NativeLiveError(.livePlatformChanged,FL("虎牙房间缺少弹幕标识")) }
        var body = HuyaTarsWriter(); body.strings(["live:\(uid)","chat:\(uid)"],tag:0); body.text("",tag:1)
        return command(16,payload:body.data)
    }
    public static var heartbeat: Data {
        var root = HuyaTarsWriter(); root.integer(20,tag:0); root.bytes(Data(),tag:1)
        root.integer(0,tag:2); root.text("",tag:3); root.integer(0,tag:4)
        return root.data
    }
    public static func command(_ type: Int64, payload: Data) -> Data {
        var root = HuyaTarsWriter(); root.integer(type,tag:0); root.bytes(payload,tag:1); return root.data
    }
    public static func decode(_ data: Data) throws -> [FlayerDanmakuItem] {
        var reader = try HuyaTarsReader(data)
        let root = try reader.fields()
        guard let type = root[0]?.integer, let payload = root[1]?.bytes else { return [] }
        guard type == 7 || type == 22 else { return [] }
        var bodyReader = try HuyaTarsReader(payload)
        let body = try bodyReader.fields()
        if type == 7 {
            guard body[1]?.integer == 1400, let notice = body[2]?.bytes else { return [] }
            return try message(notice, id:nil).map { [$0] } ?? []
        }
        if type == 22 {
            var result: [FlayerDanmakuItem] = []
            for node in body[1]?.list ?? [] {
                guard let fields = node.fields, fields[0]?.integer == 1400, let notice = fields[1]?.bytes else { continue }
                if let item = try message(notice,id:fields[2]?.integer) { result.append(item) }
            }
            return result
        }
        return []
    }
    private static func message(_ payload: Data, id: Int64?) throws -> FlayerDanmakuItem? {
        var reader = try HuyaTarsReader(payload)
        let fields = try reader.fields()
        guard let content = fields[3]?.text, !content.isEmpty, content.count <= 2000 else { return nil }
        let number = fields[6]?.fields?[0]?.integer ?? -1
        let color = number < 0 ? UInt32(0xFFFFFF) : UInt32(truncatingIfNeeded:number) & 0xFFFFFF
        let messageID = id.flatMap { $0 > 0 ? String($0) : nil } ?? LiveNativeUtilities.digest(payload.base64EncodedString())
        return .init(id:"huya." + messageID,text:content,colorRGB:color,time:Date().timeIntervalSince1970)
    }
}
