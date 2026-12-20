import Foundation
import CommonCrypto
import Compression

/// Data helpers backing the classic Host* API implementation.
public enum ScriptDataUtils {
    // MARK: Hashes

    public enum HashAlgorithm: String {
        case md5, sha1, sha256, sha384, sha512
    }

    public static func hashHex(_ data: Data, algorithm: HashAlgorithm) -> String {
        var digest = [UInt8](repeating: 0, count: 64)
        let length: Int
        switch algorithm {
        case .md5:
            _ = data.withUnsafeBytes { CC_MD5($0.baseAddress, CC_LONG(data.count), &digest) }
            length = 16
        case .sha1:
            _ = data.withUnsafeBytes { CC_SHA1($0.baseAddress, CC_LONG(data.count), &digest) }
            length = 20
        case .sha256:
            _ = data.withUnsafeBytes { CC_SHA256($0.baseAddress, CC_LONG(data.count), &digest) }
            length = 32
        case .sha384:
            _ = data.withUnsafeBytes { CC_SHA384($0.baseAddress, CC_LONG(data.count), &digest) }
            length = 48
        case .sha512:
            _ = data.withUnsafeBytes { CC_SHA512($0.baseAddress, CC_LONG(data.count), &digest) }
            length = 64
        }
        return digest.prefix(length).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Base64 / URL

    public static func base64Encode(_ string: String) -> String {
        Data(string.utf8).base64EncodedString()
    }

    public static func base64Decode(_ string: String) -> String {
        guard let data = Data(base64Encoded: string, options: [.ignoreUnknownCharacters]) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    public static func urlEncode(_ string: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return string.addingPercentEncoding(withAllowedCharacters: allowed) ?? string
    }

    public static func urlDecode(_ string: String) -> String {
        string.removingPercentEncoding ?? string
    }

    // MARK: Compression / gzip

    public static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ (0xEDB88320 & (0 &- (crc & 1)))
            }
        }
        return ~crc
    }

    /// Raw deflate (COMPRESSION_ZLIB) compression used by HostGzipDeflate.
    public static func deflateRaw(_ data: Data) -> Data? {
        guard !data.isEmpty else { return Data() }
        var capacity = max(128, data.count * 2)
        let maxCapacity = max(1024, data.count * 128)
        while capacity <= maxCapacity {
            var output = [UInt8](repeating: 0, count: capacity)
            let written: Int = data.withUnsafeBytes { input in
                guard let source = input.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(&output, capacity, source, data.count, nil, COMPRESSION_ZLIB)
            }
            if written > 0 { return Data(output.prefix(written)) }
            capacity *= 2
        }
        return nil
    }

    /// Raw deflate decompression.
    public static func inflateRaw(_ data: Data, maximumBytes: Int = 32 * 1024 * 1024) -> Data? {
        guard maximumBytes >= 0 else { return nil }
        guard !data.isEmpty else { return Data() }
        let placeholderDst = UnsafeMutablePointer<UInt8>.allocate(capacity: 0)
        defer { placeholderDst.deallocate() }
        let placeholderSrc = UnsafePointer<UInt8>(bitPattern: 1)!
        var stream = compression_stream(dst_ptr: placeholderDst, dst_size: 0,
                                        src_ptr: placeholderSrc, src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(&stream) }
        let bufferSize = 64 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        var output = Data()
        var finished = false
        var failed = false
        data.withUnsafeBytes { rawBuffer in
            guard let source = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
            stream.src_ptr = source
            stream.src_size = data.count
            repeat {
                stream.dst_ptr = buffer
                stream.dst_size = bufferSize
                let before = stream.src_size
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let count = bufferSize - stream.dst_size
                guard count <= maximumBytes - output.count,
                      status != COMPRESSION_STATUS_OK || count > 0 || stream.src_size < before else {
                    failed = true; break
                }
                switch status {
                case COMPRESSION_STATUS_OK:
                    output.append(buffer, count: bufferSize - stream.dst_size)
                case COMPRESSION_STATUS_END:
                    output.append(buffer, count: bufferSize - stream.dst_size)
                    finished = true
                default:
                    failed = true
                }
            } while !finished && !failed
        }
        return finished ? output : nil
    }

    /// Gzip container compression (RFC 1952) used by HostGzipCompress.
    public static func gzipCompress(_ data: Data) -> Data? {
        guard let deflated = deflateRaw(data) else { return nil }
        var output = Data([0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff])
        output.append(deflated)
        var crc = crc32(data).littleEndian
        withUnsafeBytes(of: &crc) { output.append(contentsOf: $0) }
        var size = UInt32(truncatingIfNeeded: data.count).littleEndian
        withUnsafeBytes(of: &size) { output.append(contentsOf: $0) }
        return output
    }

    /// Decompresses gzip, zlib or raw deflate data (HostDecompress).
    public static func decompress(_ data: Data) -> Data? {
        guard data.count > 2 else { return nil }
        let bytes = [UInt8](data.prefix(4))
        if bytes.count >= 2, bytes[0] == 0x1f, bytes[1] == 0x8b {
            return gunzip(data)
        }
        if bytes.count >= 2, (bytes[0] & 0x0F) == 0x08,
           (UInt16(bytes[0]) * 256 + UInt16(bytes[1])) % 31 == 0 {
            let payload = Data(data.dropFirst(2).dropLast(4))
            return inflateRaw(payload)
        }
        return inflateRaw(data)
    }

    private static func gunzip(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count > 18, bytes[2] == 0x08 else { return nil }
        let flags = bytes[3]
        var offset = 10
        if flags & 0x04 != 0 {
            guard offset + 2 <= bytes.count else { return nil }
            let extraLength = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
            offset += 2 + extraLength
        }
        if flags & 0x08 != 0 {
            while offset < bytes.count, bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if flags & 0x10 != 0 {
            while offset < bytes.count, bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if flags & 0x02 != 0 { offset += 2 }
        guard offset < bytes.count - 8 else { return nil }
        let payload = Data(bytes[offset..<(bytes.count - 8)])
        return inflateRaw(payload)
    }

    // MARK: Regular expressions

    public static func regexGroup1(_ string: String, pattern: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return "" }
        let range = NSRange(string.startIndex..<string.endIndex, in: string)
        guard let match = regex.firstMatch(in: string, range: range), match.numberOfRanges == 2,
              let group = Range(match.range(at: 1), in: string) else { return "" }
        return String(string[group])
    }

    /// HostRegExpParse's array form: whole match plus "rest" for every match.
    public static func regexMatches(_ string: String, pattern: String) -> [(first: String, second: String)] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(string.startIndex..<string.endIndex, in: string)
        return regex.matches(in: string, range: range).compactMap { match in
            guard let full = Range(match.range, in: string) else { return nil }
            let rest = String(string[full.upperBound...])
            return (String(string[full]), rest)
        }
    }

    public static func regexRemove(_ string: String, pattern: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return string }
        let range = NSRange(string.startIndex..<string.endIndex, in: string)
        guard let match = regex.firstMatch(in: string, range: range), let swiftRange = Range(match.range, in: string) else {
            return string
        }
        var copy = string
        copy.removeSubrange(swiftRange)
        return copy
    }

    // MARK: File names

    public static func fixFileName(_ name: String) -> String {
        var invalid = CharacterSet(charactersIn: "\\/:*?\"<>|")
        invalid.insert(charactersIn: "\n\r\t")
        var cleaned = name.components(separatedBy: invalid).joined(separator: "_")
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count > 200 { cleaned = String(cleaned.prefix(200)) }
        return cleaned.isEmpty ? "file" : cleaned
    }

    public static func compareMovieNames(_ first: String, _ second: String) -> Bool {
        let a = normalizedMovieName(first)
        let b = normalizedMovieName(second)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        if a.count > 4 && b.count > 4 {
            return a.contains(b) || b.contains(a)
        }
        return false
    }

    private static func normalizedMovieName(_ name: String) -> String {
        var text = name.lowercased()
        if let dot = text.lastIndex(of: "."), text.distance(from: dot, to: text.endIndex) <= 5 {
            text = String(text[..<dot])
        }
        let allowed = CharacterSet.alphanumerics
        let filtered = text.unicodeScalars.map { allowed.contains($0) ? Character($0) : " " }
        let joined = String(filtered).components(separatedBy: .whitespaces).filter { !$0.isEmpty && $0 != "x264" && $0 != "x265" }.joined(separator: " ")
        return joined
    }

    // MARK: Misc

    public static func formatBitrate(_ bitrate: Int64) -> String {
        if bitrate >= 1_000_000_000 { return String(format: "%.2f Gbps", Double(bitrate) / 1_000_000_000) }
        if bitrate >= 1_000_000 { return String(format: "%.2f Mbps", Double(bitrate) / 1_000_000) }
        if bitrate >= 1_000 { return String(format: "%.0f Kbps", Double(bitrate) / 1_000) }
        return String(bitrate) + " bps"
    }

    public static func encoding(codePage: Int) -> String.Encoding? {
        switch codePage {
        case 0, 65001: return .utf8
        case 1200: return .utf16
        case 1201: return .utf16BigEndian
        case 949: return .init(rawValue: 0x80000422)
        case 936: return .init(rawValue: 0x80000631)
        case 18030: return .init(rawValue: 0x80000632)
        case 950: return .init(rawValue: 0x80000A03)
        case 932: return .shiftJIS
        case 20932, 51932: return .japaneseEUC
        case 1250: return .windowsCP1250
        case 1251: return .windowsCP1251
        case 1252: return .windowsCP1252
        case 1253: return .windowsCP1253
        case 1254: return .windowsCP1254
        case 1255: return .init(rawValue: 0x80000505)
        case 1256: return .init(rawValue: 0x80000506)
        case 1257: return .init(rawValue: 0x80000507)
        case 1258: return .init(rawValue: 0x80000508)
        default: return nil
        }
    }

    public static func convert(_ string: String, from source: String.Encoding, to target: String.Encoding) -> String {
        guard let data = string.data(using: source.replacingUnsupportedWithUTF8) else { return string }
        return String(data: data, encoding: target.replacingUnsupportedWithUTF8) ?? string
    }

    public static func mimeType(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "json": return "application/json"
        case "html", "htm": return "text/html"
        case "xml": return "application/xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        default: return "text/plain"
        }
    }
}

private extension String.Encoding {
    /// Some Windows codepages are not directly encodable; fall back to UTF-8.
    var replacingUnsupportedWithUTF8: String.Encoding {
        switch self {
        case .init(rawValue: 0x80000505), .init(rawValue: 0x80000506), .init(rawValue: 0x80000507), .init(rawValue: 0x80000508):
            return .windowsCP1252
        default:
            return self
        }
    }
}
