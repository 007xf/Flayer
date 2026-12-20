import Foundation

// The one place that takes recognised items out of what would otherwise be opened or queued. Every entry point (typed or pasted
// text, dropped or chosen files, an open request, the command line, the clipboard switch, a link from outside, the command catalog)
// calls these and goes on with `rest` only. Pure: no UI, no state, no network.

/// What is left of a text once its recognised items are taken out.
struct HandoffTextSplit: Equatable, Sendable {
    /// The recognised items, in order of appearance (magnet links, share links when the cloud mode is on, `.torrent` paths).
    var items: [HandoffItem]
    /// The lines that held nothing recognised, joined with line breaks. A line that held a magnet link (valid or not), a share
    /// link, a `.torrent` path, or the extraction code a share link was followed by, is not part of it.
    var rest: String
    /// Lines that look like a magnet link but are not valid ones (no info-hash, or over the length cap).
    var invalidMagnetLines: Int

    /// Whether anything in the text was taken out or refused.
    var tookSomething: Bool { !items.isEmpty || invalidMagnetLines > 0 }
}

/// What is left of a list of files or addresses once the recognised ones are taken out.
struct HandoffFileSplit: Equatable, Sendable {
    var items: [HandoffItem]
    var rest: [URL]
    /// Magnet URLs in the list that are not valid links.
    var invalidMagnets: Int

    var tookSomething: Bool { !items.isEmpty || invalidMagnets > 0 }
}

/// What is left of an open request.
struct HandoffRequestSplit {
    var items: [HandoffItem]
    /// The request to go on with, nil when nothing is left of it.
    var remaining: FlayerOpenRequest?
    var invalidMagnets: Int
}

extension HandoffItem {
    /// What two items are compared by: the info-hash, the share id, or the file's path.
    var identityKey: String {
        switch self {
        case .magnet(let magnet): return magnet.identity
        case .shareLink(let share): return "share:" + share.shareID.lowercased()
        case .torrentFile(let url): return url.path
        }
    }
}

extension HandoffRecogniser {
    /// Keep first-seen order. A later code can fill a missing one, but never replace a different code.
    static func uniqued(_ items: [HandoffItem]) -> [HandoffItem] {
        var first: [String: Int] = [:], otherCodes: [String: Set<String>] = [:]
        var result: [HandoffItem] = []
        for item in items {
            let key = item.identityKey
            if let index = first[key] {
                guard case .shareLink(let share) = item, let code = share.extractionCode,
                      case .shareLink(let previous) = result[index], previous.extractionCode != code else { continue }
                if previous.extractionCode == nil {
                    result[index] = item
                    continue
                }
                guard otherCodes[key, default: []].insert(code).inserted else { continue }
            } else {
                first[key] = result.count
            }
            result.append(item)
        }
        return result
    }

    /// Whether `text` names the host share links live on (a cheap test that decides whether the cloud mode needs to be looked up).
    static func mentionsShareHost(_ text: String) -> Bool {
        text.range(of: shareHost, options: .caseInsensitive) != nil
    }

    // MARK: Text

    /// Splits `text` line by line. `cloudAvailable` turns share links on. With `torrentPaths` a line that is the path of a
    /// `.torrent` file (absolute, `~/…` or `file:`) is an item too, which is what text that lists files needs.
    static func split(text: String, cloudAvailable: Bool, torrentPaths: Bool = true) -> HandoffTextSplit {
        var links = occurrences(in: text, cloudAvailable: cloudAvailable)[...]
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var items: [HandoffItem] = [], kept: [Substring] = [], invalid = 0
        var offset = 0, skipNext = false
        for (index, line) in lines.enumerated() {
            // Positions in the recogniser count scalars. A CRLF separator is one Character but two scalars.
            let end = offset + line.unicodeScalars.count
            offset = end + (line.endIndex == text.endIndex ? 0 : text[line.endIndex].unicodeScalars.count)
            if skipNext { skipNext = false; continue }
            if let first = links.first, first.position < end {
                while let link = links.first, link.position < end {
                    items.append(link.item)
                    skipNext = link.takesNextLine
                    links.removeFirst()
                }
                continue
            }
            // As before, links beyond the search limit cannot enter the playlist either.
            if end > maximumTextBytes, !recognise(in: String(line), cloudAvailable: cloudAvailable).isEmpty {
                if cloudAvailable, index + 1 < lines.count, isExtractionCodeLine(String(lines[index + 1])) {
                    let pair = String(line) + "\n" + String(lines[index + 1])
                    skipNext = occurrences(in: pair, cloudAvailable: true).last?.takesNextLine == true
                }
                continue
            }
            if torrentPaths, let torrent = torrentItem(inLine: line) {
                items.append(torrent)
                continue
            }
            if mentionsMagnet(in: String(line)) { invalid += 1; continue }
            kept.append(line)
        }
        return HandoffTextSplit(items: Array(uniqued(items).prefix(maximumItems)),
                                rest: kept.joined(separator: "\n"), invalidMagnetLines: invalid)
    }

    /// The `.torrent` file a line names as a path, nil for any other line.
    private static func torrentItem(inLine line: Substring) -> HandoffItem? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let url: URL
        if trimmed.hasPrefix("/") { url = URL(fileURLWithPath: trimmed) }
        else if trimmed.hasPrefix("~/") { url = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath) }
        else if trimmed.lowercased().hasPrefix("file:"), let parsed = URL(string: trimmed), parsed.isFileURL { url = parsed }
        else { return nil }
        return item(forFile: url)
    }

    // MARK: Files and addresses

    /// Splits a list of files and addresses: `.torrent` files, magnet URLs and (with `cloudAvailable`) share-link addresses
    /// become items; everything else stays in `rest`, order kept.
    static func split(files urls: [URL], cloudAvailable: Bool) -> HandoffFileSplit {
        var items: [HandoffItem] = [], rest: [URL] = [], invalid = 0
        for url in urls {
            if url.scheme?.lowercased() == "magnet" {
                let found = recognise(in: url.absoluteString, cloudAvailable: false)
                if found.isEmpty { invalid += 1 } else { items.append(contentsOf: found) }
            } else if let torrent = item(forFile: url) {
                items.append(torrent)
            } else if cloudAvailable, !url.isFileURL, url.host?.lowercased() == shareHost {
                let shares = recognise(in: url.absoluteString, cloudAvailable: true).filter { $0.kind == .shareLink }
                if shares.isEmpty { rest.append(url) } else { items.append(contentsOf: shares) }
            } else {
                rest.append(url)
            }
        }
        return HandoffFileSplit(items: uniqued(items), rest: rest, invalidMagnets: invalid)
    }

    // MARK: Requests

    /// Splits an open request. `cloudAvailable` is asked only when the request names the share host.
    static func split(request: FlayerOpenRequest, cloudAvailable: () -> Bool) -> HandoffRequestSplit {
        switch request.source {
        case .text(let text):
            let split = Self.split(text: text, cloudAvailable: mentionsShareHost(text) && cloudAvailable())
            guard split.tookSomething else { return HandoffRequestSplit(items: [], remaining: request, invalidMagnets: 0) }
            // The ordinary lines go on as a text request, as the rest of a file list does.
            var left: FlayerOpenRequest?
            if !split.rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                var rest = request
                rest.source = .text(split.rest)
                left = rest
            }
            return HandoffRequestSplit(items: split.items, remaining: left, invalidMagnets: split.items.isEmpty ? split.invalidMagnetLines : 0)
        case .url(let url):
            return Self.split(request: request, urls: [url], cloudAvailable: cloudAvailable) { _ in nil }
        case .playlist(let url):
            return Self.split(request: request, urls: [url], cloudAvailable: cloudAvailable) { _ in nil }
        case .files(let urls):
            return Self.split(request: request, urls: urls, cloudAvailable: cloudAvailable) { rest in
                var left = request
                left.source = .files(rest)
                return left
            }
        case .folder:
            return HandoffRequestSplit(items: [], remaining: request, invalidMagnets: 0)
        }
    }

    private static func split(request: FlayerOpenRequest, urls: [URL], cloudAvailable: () -> Bool,
                              remainder: ([URL]) -> FlayerOpenRequest?) -> HandoffRequestSplit {
        let cloud = urls.contains { mentionsShareHost($0.absoluteString) } && cloudAvailable()
        let split = Self.split(files: urls, cloudAvailable: cloud)
        guard split.tookSomething else { return HandoffRequestSplit(items: [], remaining: request, invalidMagnets: 0) }
        return HandoffRequestSplit(items: split.items, remaining: split.rest.isEmpty ? nil : remainder(split.rest),
                                   invalidMagnets: split.invalidMagnets)
    }
}
