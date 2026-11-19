import Foundation

/// Splits files that arrive together (drag and drop, Finder, Dock, command line) into
/// media to open and subtitles to attach. A subtitle file is never opened as media: it
/// would stop the current video, and the similar-files expansion could swap it for a
/// sibling episode.
enum SubtitleImportRouting {
    static func isSubtitle(_ url: URL) -> Bool {
        url.isFileURL && !url.hasDirectoryPath && !PlaylistCodec.isPlaylistFile(url) && !PlaylistStore.isPlaylistFile(url)
            && FlayerSystemCommandService.subtitleExtensions.contains(url.pathExtension.lowercased())
    }

    /// Order is kept within each group. A VobSub pair (.idx + .sub with the same stem)
    /// contributes only the .idx, which mpv opens together with its .sub.
    static func partition(_ urls: [URL]) -> (media: [URL], subtitles: [URL]) {
        var media: [URL] = [], subtitles: [URL] = []
        for url in urls { if isSubtitle(url) { subtitles.append(url) } else { media.append(url) } }
        let indexStems = Set(subtitles.filter { $0.pathExtension.lowercased() == "idx" }.map { $0.deletingPathExtension().standardizedFileURL.path })
        subtitles.removeAll { $0.pathExtension.lowercased() == "sub" && indexStems.contains($0.deletingPathExtension().standardizedFileURL.path) }
        return (media, subtitles)
    }

    /// Where the subtitles of one batch go. `byItem` holds every media item's subtitles, the
    /// first item's included; `skipped` are named after an item that is not in the batch.
    struct Assignment: Equatable {
        var first: [URL] = []
        var byItem: [URL: [URL]] = [:]
        var skipped: [URL] = []
    }

    /// One media item takes every subtitle. With several, a subtitle named after an item goes
    /// with that item, so ep02.ass is not loaded (and selected) over ep01.mkv; one named after
    /// none of them (chs.srt) goes with the first item; one that names another episode of the
    /// same series (ep10.ass among ep01 and ep02) goes nowhere.
    static func assign(_ subtitles: [URL], to media: [URL]) -> Assignment {
        guard let first = media.first, !subtitles.isEmpty else { return Assignment() }
        guard media.count > 1 else { return Assignment(first: subtitles, byItem: [first: subtitles]) }
        let names = Names(media)
        var result = Assignment()
        for subtitle in subtitles {
            switch names.owner(of: subtitle) {
            case .item(let index): result.byItem[media[index], default: []].append(subtitle)
            case .none: result.byItem[first, default: []].append(subtitle)
            case .otherEpisode: result.skipped.append(subtitle)
            }
        }
        result.first = result.byItem[first] ?? []
        return result
    }

    /// The words of each media name and the position of the word that tells it from its closest
    /// sibling (the episode or part number), computed once per batch.
    private struct Names {
        enum Owner: Equatable { case item(Int), none, otherEpisode }
        let media: [URL]
        let words: [[String]]
        let slots: [Int]
        /// That word of each item when it holds a number.
        let numbers: [NumberedWord?]

        init(_ media: [URL]) {
            self.media = media
            let words = media.map(SubtitleImportRouting.words)
            self.words = words
            let slots = words.indices.map { index in
                words.indices.filter { $0 != index }.map { SubtitleImportRouting.sharedPrefix(words[index], words[$0]) }.max() ?? 0
            }
            self.slots = slots
            numbers = words.indices.map { slots[$0] < words[$0].count ? NumberedWord(words[$0][slots[$0]]) : nil }
        }

        func owner(of subtitle: URL) -> Owner {
            if let index = media.firstIndex(where: { SubtitleImportRouting.belongs(subtitle, to: $0) }) { return .item(index) }
            let name = SubtitleImportRouting.words(subtitle)
            // "Show.S01E02.zh" carries the word that sets "Show.S01E02.1080p" apart from its siblings.
            let carriers = words.indices.filter { slots[$0] < words[$0].count && name.contains(words[$0][slots[$0]]) }
            if carriers.count == 1 { return .item(carriers[0]) }
            guard carriers.isEmpty else { return .none }
            return episodeOwner(name)
        }

        /// Finds the episode number by its shape anywhere in the name and compares it by value:
        /// "[Sub] Frieren [3]" names episode 03 of "[Group] Frieren [01]" and "S1E1" is "S01E01".
        /// Of several such words, the one that follows the words before the number in the media
        /// names counts ("Season 2 - 03" is episode 03). A number that is none of the items' is an
        /// episode outside the batch.
        private func episodeOwner(_ name: [String]) -> Owner {
            var found: [(number: NumberedWord, item: Int, aligned: Int)] = []
            for (position, word) in name.enumerated() {
                guard let number = NumberedWord(word) else { continue }
                for item in numbers.indices where numbers[item]?.shape == number.shape {
                    found.append((number, item, SubtitleImportRouting.sharedSuffix(name[..<position], words[item][..<slots[item]])))
                }
            }
            guard let best = found.map(\.aligned).max() else { return .none }
            let matched = Set(found.filter { $0.aligned == best && $0.number == numbers[$0.item] }.map(\.item))
            if matched.count == 1, let item = matched.first { return .item(item) }
            return matched.isEmpty ? .otherEpisode : .none
        }
    }

    /// A word holding a number, compared by value: "1" and "01" are ("#", ["1"]); "S1E2" and
    /// "s01e02" are ("s#e#", ["1", "2"]).
    struct NumberedWord: Equatable {
        let shape: String
        let values: [String]

        init?(_ word: String) {
            var shape = "", values: [String] = [], digits = ""
            func endDigits() {
                guard !digits.isEmpty else { return }
                let value = digits.drop { $0 == "0" }
                shape.append("#"); values.append(value.isEmpty ? "0" : String(value)); digits = ""
            }
            for character in word {
                if character.isNumber { digits.append(character) } else { endDigits(); shape.append(character) }
            }
            endDigits()
            guard !values.isEmpty else { return nil }
            self.shape = shape; self.values = values
        }
    }

    /// Lowercased runs of letters and digits of the name without its extension. A decimal number
    /// ("5.1", "AAC2.0", episode "12.5") stays one word: neither half is an episode number.
    static func words(_ url: URL) -> [String] {
        let stem = url.deletingPathExtension().lastPathComponent.lowercased()
        let joiner: Character = "\u{2024}"
        let joined = stem.replacingOccurrences(of: #"(?<!\d)(\d+)\.(\d+)(?![\p{L}\p{N}])"#, with: "$1\u{2024}$2", options: .regularExpression)
        return joined.split { !$0.isLetter && !$0.isNumber && $0 != joiner }
            .map { String($0).replacingOccurrences(of: String(joiner), with: ".") }
    }

    static func sharedPrefix(_ a: [String], _ b: [String]) -> Int {
        zip(a, b).prefix { $0 == $1 }.count
    }

    static func sharedSuffix(_ a: ArraySlice<String>, _ b: ArraySlice<String>) -> Int {
        zip(a.reversed(), b.reversed()).prefix { $0 == $1 }.count
    }

    /// One name equals the other or extends it at a separator, ignoring case: "ep01.chs" and
    /// "Show - 01 [1080p]" go with "ep01" and "Show - 01"; "ep10" does not go with "ep1".
    static func belongs(_ subtitle: URL, to media: URL) -> Bool {
        let a = subtitle.deletingPathExtension().lastPathComponent.lowercased()
        let b = media.deletingPathExtension().lastPathComponent.lowercased()
        func extends(_ long: String, _ short: String) -> Bool {
            guard !short.isEmpty, long.hasPrefix(short) else { return false }
            guard let next = long.dropFirst(short.count).first else { return true }
            return ".-_ ".contains(next)
        }
        return extends(a, b) || extends(b, a)
    }

    /// True when every item is a subtitle: the request attaches to the current video.
    static func isSubtitleOnly(_ urls: [URL]) -> Bool {
        !urls.isEmpty && urls.allSatisfy(isSubtitle)
    }
}

/// Collects the file URLs of one drop (each provider loads asynchronously) so the session
/// receives the whole drop as one request: a video and its subtitle dropped together stay together.
final class DroppedFileBatch: @unchecked Sendable {
    private let lock = NSLock()
    private let group = DispatchGroup()
    private var items: [(index: Int, url: URL)] = []

    func expect() { group.enter() }

    func add(_ url: URL?, at index: Int) {
        if let url { lock.lock(); items.append((index, url)); lock.unlock() }
        group.leave()
    }

    /// Runs on the main actor once every expected item arrived, with the URLs in drop order.
    func whenComplete(_ body: @escaping @MainActor @Sendable ([URL]) -> Void) {
        group.notify(queue: .main) { [self] in
            lock.lock(); let urls = items.sorted { $0.index < $1.index }.map(\.url); lock.unlock()
            Task { @MainActor in body(urls) }
        }
    }
}
