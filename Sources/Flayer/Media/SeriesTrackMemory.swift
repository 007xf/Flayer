import CryptoKit
import Foundation

/// This value is the entire persistent track payload. Never store stream IDs, filenames or free-form track titles.
struct SeriesTrackSignature: Codable, Equatable, Sendable {
  let language: String
  let role: UInt8
  private static let iso: Set<String> = Set(Locale.LanguageCode.isoLanguageCodes.map(\.identifier))
  private static let aliases = [
    "eng": "en", "jpn": "ja", "jap": "ja", "chi": "zh", "zho": "zh", "cmn": "zh", "chs": "zh-hans",
    "cht": "zh-hant",
    "kor": "ko", "fra": "fr", "fre": "fr", "ger": "de", "deu": "de", "spa": "es", "ita": "it",
    "por": "pt",
    "rus": "ru", "ara": "ar", "dut": "nl", "nld": "nl", "cze": "cs", "ces": "cs", "wel": "cy",
    "cym": "cy",
    "gre": "el", "ell": "el", "rum": "ro", "ron": "ro", "per": "fa", "fas": "fa", "tha": "th",
    "vie": "vi",
  ]
  private static func languageTag(_ raw: String, title: String, kind: FlayerTrackKind) -> String? {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(
      of: "_", with: "-")
    guard s.utf8.count <= 32, !s.isEmpty, !s.hasPrefix("-"), !s.hasSuffix("-"), !s.contains("--"),
      s.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 })
    else { return nil }
    var parts = s.split(separator: "-").map(String.init)
    let first = parts.removeFirst()
    guard !["und", "mul", "zxx", "mis", "unk"].contains(first) else { return nil }
    let alias = aliases[first] ?? first
    let a = alias.split(separator: "-").map(String.init)
    guard let base = a.first, iso.contains(base) || ["yue", "nan", "hak", "wuu"].contains(base)
    else { return nil }
    parts = Array(a.dropFirst()) + parts
    guard parts.count <= 2, parts.allSatisfy({ (2...4).contains($0.count) }) else { return nil }
    if base == "zh" && kind == .subtitle {
      // MPV commonly returns "zho" for both scripts. Only use explicit labels, never infer a system default.
      let labels = Set(title.components(separatedBy: CharacterSet.alphanumerics.inverted))
      let simplified =
        parts.contains("hans") || !Set(parts).isDisjoint(with: ["cn", "sg"])
        || !labels.isDisjoint(with: ["chs", "hans", "simplified", "gb2312"]) || title.contains("简体") // l10n-ignore: match external media track labels verbatim.
        || title.contains("簡體") || title.contains("简中") || title.contains("簡中") // l10n-ignore: match external media track labels verbatim.
      let traditional =
        parts.contains("hant") || !Set(parts).isDisjoint(with: ["tw", "hk", "mo"])
        || !labels.isDisjoint(with: ["cht", "hant", "traditional", "big5"]) || title.contains("繁体") // l10n-ignore: match external media track labels verbatim.
        || title.contains("繁體") || title.contains("繁中") // l10n-ignore: match external media track labels verbatim.
      if simplified && traditional { return nil }
      if simplified { return "zh-hans" }
      if traditional { return "zh-hant" }
    }
    s = ([base] + parts).joined(separator: "-")
    return s
  }
  init?(
    language: String, title raw: String, forced: Bool = false, hearing: Bool = false,
    described: Bool = false,
    commentary: Bool = false, kind: FlayerTrackKind
  ) {
    guard kind == .audio || kind == .subtitle else { return nil }
    let title = String(raw.prefix(192)).lowercased()
    guard var tag = Self.languageTag(language, title: title, kind: kind) else { return nil }
    let words = Set(title.components(separatedBy: CharacterSet.alphanumerics.inverted))
    func named(_ tags: String...) -> Bool { !words.isDisjoint(with: tags) }
    var role: UInt8 = 0
    if forced || named("forced", "signs", "songs") || title.contains("强制") || title.contains("強制") { // l10n-ignore: match external media track labels verbatim.
      role |= 1
    }
    if hearing || named("sdh", "cc", "hoh") || title.contains("hearing impaired")
      || title.contains("closed caption")
    {
      role |= 2
    }
    if described || named("descriptive") || title.contains("audio description")
      || title.contains("described video")
    {
      role |= 4
    }
    if commentary || named("commentary", "commentaire") || title.contains("评论音轨") // l10n-ignore: match external media track labels verbatim.
      || title.contains("評論音軌") // l10n-ignore: match external media track labels verbatim.
    {
      role |= 8
    }
    if kind == .audio {
      if named("dub", "dubbed") || title.contains("配音") { role |= 16 } // l10n-ignore: match external media track labels verbatim.
      if named("original") || title.contains("原声") || title.contains("原聲") { role |= 32 } // l10n-ignore: match external media track labels verbatim.
      if tag == "zh", named("cantonese") || title.contains("粤语") || title.contains("粵語") { // l10n-ignore: match external media track labels verbatim.
        tag = "yue"
      }
    }
    self.language = tag
    self.role = role
  }
}
enum SeriesTrackChoice: Codable, Equatable, Sendable {
  case off
  case match(SeriesTrackSignature)
}
struct SeriesTrackCandidate: Equatable, Sendable {
  let id: FlayerTrackID
  let signature: SeriesTrackSignature?
  init(_ id: FlayerTrackID, _ signature: SeriesTrackSignature?) {
    self.id = id
    self.signature = signature
  }
  init?(_ t: MPVTrack) {
    guard let k = FlayerTrackKind(rawValue: t.kind == "sub" ? "subtitle" : t.kind), k != .video
    else { return nil }
    id = .init(kind: k, raw: String(t.id))
    signature = .init(
      language: t.language, title: t.title, forced: t.forced, hearing: t.hearingImpaired,
      described: t.visualImpaired, kind: k)
  }
  static func uniqueMatch(_ sig: SeriesTrackSignature, kind: FlayerTrackKind, in tracks: [Self])
    -> FlayerTrackID?
  {
    var result: FlayerTrackID?
    for t in tracks where t.id.kind == kind && t.signature == sig {
      guard result == nil else { return nil }  // No guessing among same-language editions.
      result = t.id
    }
    return result
  }
}
struct SeriesTrackKey: Hashable, Sendable {
  let hash: String
  init(_ namespace: String, _ components: [String]) {
    var payload = Data()
    for s in [namespace] + components {
      let d = Data(s.utf8)
      payload.append(contentsOf: String(d.count).utf8)
      payload.append(58)
      payload.append(d)
    }
    hash = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
  }
  /// VOD has its own validated stable identity. Plain HTTP URLs, movie entries, and ambiguous filenames are never show keys.
  @MainActor static func resolve(_ url: URL, library: MediaLibrary) -> Self? {
    if let id = VodURLCodec.decode(url), id.episodeNumber > 0 {
      return .init("vod-v1", [id.titleKey])
    }
    guard url.isFileURL, url.query == nil, url.fragment == nil else { return nil }
    let file = url.standardizedFileURL
    let parsed = MediaTitleParser.parse(name: file.lastPathComponent)
    let record = library.item(for: file).flatMap { library.artworkStore?.identity(mediaID: $0.id) }
    let key: String
    if let record {
      guard record.kind == .episode, (record.episode ?? 0) > 0, !record.seriesKey.isEmpty else {
        return nil
      }
      if record.fileSize > 0 || record.fileModified != nil {
        guard
          let stamp = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]
          ),
          record.fileSize <= 0 || stamp.fileSize.map(Int64.init) == record.fileSize,
          record.fileModified.map({ expected in
            stamp.contentModificationDate.map({ abs($0.timeIntervalSince(expected)) < 0.001 })
              == true
          }) ?? true
        else { return nil }
      }
      key = record.seriesKey
    } else {
      guard parsed.kind == .episode, (parsed.episode ?? 0) > 0, !parsed.title.isEmpty,
        !parsed.titleKey.isEmpty
      else { return nil }
      key = parsed.titleKey
    }
    var root = file.deletingLastPathComponent()
    // Group ordinary season directories; keep identical series names in unrelated roots separate.
    if root.lastPathComponent.range(
      of: #"^(?:season[\s._-]*\d{1,3}|s\d{1,3}|第[0-9零一二三四五六七八九十百]+季)$"#, // l10n-ignore: existing season-directory names, not interface copy.
      options: [.regularExpression, .caseInsensitive]) != nil
    {
      root.deleteLastPathComponent()
    }
    return .init("library-v1", [root.path, key])
  }
}
@MainActor enum SeriesTrackStore {
  static let table = "playback_series_tracks"
  static func choices(for key: SeriesTrackKey, database d: SQLiteDatabase) throws
    -> [FlayerTrackKind: SeriesTrackChoice]
  {
    guard d.tableExists(table) else { return [:] }
    var out: [FlayerTrackKind: SeriesTrackChoice] = [:]
    for row in try d.query(
      "SELECT kind,body FROM playback_series_tracks WHERE show_key=? AND length(body)<=512",
      [.text(key.hash)])
    {
      guard let k = row["kind"]?.stringValue.flatMap(FlayerTrackKind.init(rawValue:)), k != .video,
        let bytes = row["body"]?.dataValue,
        let choice = try? JSONDecoder().decode(SeriesTrackChoice.self, from: bytes)
      else { continue }
      out[k] = choice
    }
    return out
  }
  static func save(
    _ choice: SeriesTrackChoice?, kind: FlayerTrackKind, key: SeriesTrackKey,
    database d: SQLiteDatabase
  ) throws {
    guard kind == .audio || kind == .subtitle else { return }
    if let choice {
      let body = try JSONEncoder().encode(choice)
      guard body.count <= 512 else { return }
      try d.execute(
        "CREATE TABLE IF NOT EXISTS playback_series_tracks(show_key TEXT NOT NULL,kind TEXT NOT NULL,body BLOB NOT NULL, PRIMARY KEY(show_key,kind))"
      )
      try d.run(
        "INSERT INTO playback_series_tracks(show_key,kind,body) VALUES(?,?,?) ON CONFLICT(show_key,kind) DO UPDATE SET body=excluded.body",
        [.text(key.hash), .text(kind.rawValue), .blob(body)])
    } else if d.tableExists(table) {
      try d.run(
        "DELETE FROM playback_series_tracks WHERE show_key=? AND kind=?",
        [.text(key.hash), .text(kind.rawValue)])
    }
  }
  static func clear(_ d: SQLiteDatabase) throws {
    if d.tableExists(table) { try d.run("DELETE FROM playback_series_tracks") }
  }
}
/// Synchronous per-open arbitration. Explicit choices (including opaque ones), and explicit subtitle attachments,
/// always win over delayed inventory/restore work. Only bound local track IDs live in this object's memory.
@MainActor final class SeriesTrackContext {
  var key: SeriesTrackKey?
  let generation, history: UInt64
  var choices: [FlayerTrackKind: SeriesTrackChoice] = [:]
  var touched: Set<FlayerTrackKind> = []
  var used: Set<FlayerTrackKind> = []
  var lastMPV: [MPVTrack]?
  var lastAV: [SeriesTrackCandidate]?
  var pending: [FlayerTrackKind: MPVPropertyTransactionFence] = [:]
  init(generation: UInt64, history: UInt64) {
    self.generation = generation
    self.history = history
  }
  func hold(_ kind: FlayerTrackKind) {
    pending.removeValue(forKey: kind)?.cancel()
    touched.insert(kind)
  }
  func invalidate() {
    for f in pending.values { f.cancel() }
    pending.removeAll()
  }
}
