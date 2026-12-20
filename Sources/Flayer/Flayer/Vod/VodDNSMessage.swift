import Darwin
import Foundation

/// RFC 1035 wire messages carried in RFC 8484 HTTPS POSTs. No search suffixes, ECS or ambient resolver.
enum VodDNSMessage {
  static func query(_ host: String, type: UInt16) throws -> Data {
    guard VodRouteAddress.host(host) == host, VodRouteAddress.ip(host) == nil,
      [1, 28].contains(type)
    else { throw VodNetworkPolicyError.invalidTarget }
    var bytes: [UInt8] = [0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0]
    for label in host.split(separator: ".") {
      bytes.append(UInt8(label.utf8.count))
      bytes.append(contentsOf: label.utf8)
    }
    bytes += [0, 0, UInt8(type), 0, 1]
    return Data(bytes)
  }
  static func addresses(_ data: Data, host: String, type: UInt16) throws -> [String] {
    let bytes = [UInt8](data)
    let bad = VodNetworkPolicyError.invalidDNSResponse
    guard bytes.count >= 12, bytes.count <= 65535 else { throw bad }
    func word(_ i: Int) throws -> Int {
      guard i >= 0, i < bytes.count - 1 else { throw bad }
      return Int(bytes[i]) << 8 | Int(bytes[i + 1])
    }
    func name(_ cursor: inout Int) throws -> String {
      var i = cursor
      var after: Int?
      var seen = Set<Int>()
      var labels = [String]()
      var width = 1
      for _ in 0..<128 {
        guard i < bytes.count, seen.insert(i).inserted else { throw bad }
        let n = Int(bytes[i])
        i += 1
        if n == 0 {
          cursor = after ?? i
          return labels.joined(separator: ".").lowercased()
        }
        if n & 192 == 192 {
          guard i < bytes.count else { throw bad }
          let ptr = (n & 63) << 8 | Int(bytes[i])
          guard ptr >= 12, ptr < i - 1 else { throw bad }
          if after == nil { after = i + 1 }
          i = ptr
          continue
        }
        guard n <= 63, i + n <= bytes.count, width + n + 1 <= 255,
          let label = String(bytes: bytes[i..<i + n], encoding: .ascii),
          label.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
          })
        else { throw bad }
        labels.append(label)
        i += n
        width += n + 1
      }
      throw bad
    }
    let flags = try word(2)
    let count = try word(6)
    guard try word(0) == 0, flags & 0x8000 != 0, flags & 0x7800 == 0, flags & 0x0200 == 0,
      try word(4) == 1, count <= 128
    else { throw bad }
    var pos = 12
    guard try name(&pos) == host, try word(pos) == Int(type), try word(pos + 2) == 1 else {
      throw bad
    }
    pos += 4
    guard flags & 15 == 0 else { throw VodNetworkPolicyError.resolveFailed }
    var aliases = [String: String]()
    var records = [String: [String]]()
    for _ in 0..<count {
      let owner = try name(&pos)
      let kind = try word(pos)
      let cls = try word(pos + 2)
      let size = try word(pos + 8)
      pos += 10
      let end = pos + size
      guard end <= bytes.count else { throw bad }
      if cls == 1 && kind == 5 {
        var p = pos
        let target = try name(&p)
        guard !target.isEmpty, p == end, aliases[owner].map({ $0 == target }) ?? true else {
          throw bad
        }
        aliases[owner] = target
      } else if cls == 1 && kind == Int(type) {
        guard size == (type == 1 ? 4 : 16) else { throw bad }
        var out = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let ok = bytes.withUnsafeBytes { buf in
          inet_ntop(
            type == 1 ? AF_INET : AF_INET6, buf.baseAddress!.advanced(by: pos), &out,
            socklen_t(out.count)) != nil
        }
        guard ok else { throw bad }
        records[owner, default: []].append(String(cString: out))
      }
      pos = end
    }
    var current = host
    var seen = Set<String>()
    for _ in 0..<16 {
      guard seen.insert(current).inserted else { throw bad }
      if let next = aliases[current] {
        guard records[current] == nil else { throw bad }
        current = next
      } else {
        return records[current] ?? []
      }
    }
    throw bad
  }
}
