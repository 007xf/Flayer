import Foundation

/// Classic-style command line parser.
///
/// Supported switches: /filedlg /urldlg /folderdlg
/// /simple /cap /cam /atv[:ch] /dtv[:ch[-idx]] /dvd /cd[:drive] /add /insert
/// /autoplay /same /sort /randomize /new /current /clipboard /seek= /sub= /aud=
/// /user_agent= /referer= /headers= /title= /volume= config= plus positional
/// file/folder/URL arguments with wildcards, "-" stdin and "URL\title" syntax.
public enum CLIParser {
    // MARK: Known switches

    /// All switch names without the leading slash (lowercase).
    public static let knownSwitches: Set<String> = [
        "filedlg", "urldlg", "folderdlg", "simple", "cap", "cam",
        "atv", "dtv", "dvd", "cd", "add", "insert", "autoplay", "same",
        "sort", "randomize", "new", "current", "clipboard",
        "seek", "sub", "aud", "user_agent", "referer", "headers", "title",
        "volume", "config", "help", "h", "?"
    ]

    /// Switches that take a value (= or : form).
    private static let valueSwitches: Set<String> = [
        "seek", "sub", "aud", "user_agent", "referer", "headers", "title",
        "volume", "config", "atv", "dtv", "cd"
    ]

    // MARK: Entry point

    /// Directory relative paths resolve against (the sender's, for a forwarded command line).
    @TaskLocal static var directoryOverride: String?
    private static var currentDirectory: String { directoryOverride ?? FileManager.default.currentDirectoryPath }

    /// Parses a command line given in `directory` (default: this process's working directory),
    /// e.g. one forwarded from a second instance, exactly as that process would have.
    public static func parse(arguments: [String], currentDirectory directory: String?) -> LaunchOptions {
        $directoryOverride.withValue(directory) { parse(arguments: arguments) }
    }

    /// Parses argv (without the executable path) into LaunchOptions.
    public static func parse(arguments: [String]) -> LaunchOptions {
        var options = LaunchOptions()
        var index = 0
        var positional: [String] = []
        while index < arguments.count {
            let token = arguments[index]
            if token == "--classic-ui" { index += 1; continue }
            index += 1
            if token == "-" {
                options.files.append(stdinSource())
                continue
            }
            if token == "--" {
                break
            }
            if token.hasPrefix("-") && !token.hasPrefix("/") {
                if skipCocoaArgument(token, arguments: arguments, index: &index) { continue }
                if token == "-h" || token == "--help" { continue }
                if token.hasPrefix("--") {
                    let name = String(token.dropFirst(2))
                    _ = applySwitch(name.lowercased(), value: nil, options: &options)
                    continue
                }
                // Unknown dash flags are ignored like classic players do.
                continue
            }
            if token.hasPrefix("/"), let parsed = parseSlashSwitch(token, options: &options) {
                _ = parsed
                continue
            }
            positional.append(token)
        }

        for item in positional {
            ingest(positionalArgument: item, options: &options)
        }
        for item in arguments[index...] {
            ingest(positionalArgument: item, options: &options, recognizeConfigSwitch: false)
        }
        finalize(&options)
        return options
    }

    /// True when the arguments ask for usage/help.
    public static func requestedHelp(in arguments: [String]) -> Bool {
        var index = 0
        while index < arguments.count {
            let token = arguments[index]
            index += 1
            if token == "--" { break }
            if skipCocoaArgument(token, arguments: arguments, index: &index) { continue }
            let lower = token.lowercased()
            if lower == "/?" || lower == "/help" || lower == "/h" || lower == "--help" || lower == "-h" || lower == "help" {
                return true
            }
        }
        return false
    }

    // MARK: Switch parsing

    private static func slashSwitch(_ token: String) -> (name: String, value: String?)? {
        guard token.hasPrefix("/") else { return nil }
        let body = token.dropFirst()
        let nameEnd = body.firstIndex { $0 == "=" || $0 == ":" } ?? body.endIndex
        let name = body[..<nameEnd].trimmingCharacters(in: .whitespaces).lowercased()
        guard knownSwitches.contains(name) else { return nil }
        guard nameEnd < body.endIndex else { return (name, nil) }
        let value = body[body.index(after: nameEnd)...].trimmingCharacters(in: .whitespaces)
        return (name, unquote(value))
    }

    /// Parses "/name", "/name=value", "/name:value" or config=value.
    /// Returns nil when the token is not a recognized switch (e.g. /movies/file.mkv).
    private static func parseSlashSwitch(_ token: String, options: inout LaunchOptions) -> Bool? {
        guard let parsed = slashSwitch(token) else { return nil }
        return applySwitch(parsed.name, value: parsed.value, options: &options)
    }

    /// Applies a switch to the options. Returns true when recognized.
    @discardableResult
    private static func applySwitch(_ name: String, value rawValue: String?, options: inout LaunchOptions) -> Bool {
        let value = rawValue ?? ""
        switch name {
        case "filedlg": options.showFileDialog = true
        case "urldlg": options.showURLDialog = true
        case "folderdlg": options.showFolderDialog = true
        case "simple": options.simpleOpen = true
        case "cap": options.screenshot = true
        case "cam": options.camera = true
        case "atv": options.analogTVChannel = value
        case "dtv": options.digitalTVChannel = value
        case "dvd": options.dvd = true
        case "cd": options.cdDrive = value
        case "add": options.add = true
        case "insert": options.insert = true
        case "autoplay": options.autoplay = true; options.autoplayRequested = true
        case "same": options.same = true
        case "sort": options.sort = true
        case "randomize": options.randomize = true
        case "new": options.newInstance = true
        case "current": options.currentInstance = true
        case "clipboard": options.fromClipboard = true
        case "seek":
            if let seconds = parseTime(value) { options.seekTo = seconds }
        case "sub":
            if let url = mediaURL(from: value) { options.subtitleURLs.append(url) }
        case "aud":
            if let url = mediaURL(from: value) { options.audioURLs.append(url) }
        case "user_agent": options.userAgent = value
        case "referer": options.referer = value
        case "headers": mergeHeaders(parseHeaders(value), into: &options.headers)
        case "title": options.title = value
        case "volume":
            if let number = Double(value) {
                let normalized = number > 1 ? number / 100 : number
                options.volume = Float(max(0, min(1, normalized)))
            }
        case "config": options.configName = value
        case "help", "h", "?": break
        default: return false
        }
        return true
    }

    // MARK: Positional arguments

    /// Processes one positional file/folder/URL argument.
    private static func ingest(positionalArgument item: String, options: inout LaunchOptions, recognizeConfigSwitch: Bool = true) {
        var text = item.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }

        // config="name" without a leading slash.
        let lower = text.lowercased()
        if recognizeConfigSwitch, lower.hasPrefix("config=") {
            options.configName = unquote(String(text.dropFirst("config=".count)))
            return
        }

        // A magnet link is handed to another application, not played. Before the link and path rules below: its tracker
        // addresses would otherwise be taken for the link.
        let magnets = HandoffRecogniser.recognise(in: text, cloudAvailable: false)
        if !magnets.isEmpty {
            options.handoffInputs.append(contentsOf: magnets.map(LaunchHandoffInput.item))
            return
        }
        // Looks like a magnet link but is not a valid one (no info-hash, or over the length cap): refused, never read as a web address.
        if HandoffRecogniser.mentionsMagnet(in: text) {
            options.invalidMagnetCount += 1
            return
        }

        // An argument that names the share host may be a share link with its extraction code. It stays a web address here (the cloud
        // mode is only known once the app runs); the launch hands it off when the cloud mode is available.
        if HandoffRecogniser.mentionsShareHost(text) {
            options.handoffInputs.append(.share(text: text, address: remoteURL(from: text), playlist: nil))
        }

        // "http://...\title of this URL" syntax.
        var explicitTitle: String?
        if let backslash = text.range(of: "\\", options: .backwards),
           let schemeRange = text.range(of: "://"),
           backslash.lowerBound > schemeRange.lowerBound {
            explicitTitle = String(text[backslash.upperBound...]).trimmingCharacters(in: .whitespaces)
            text = String(text[..<backslash.lowerBound])
        }

        // Links first: the "?" of a query string (signed live and HLS links) is not a wildcard.
        if let url = remoteURL(from: text) {
            var source = MediaSource(url: url, kind: .url)
            source.title = explicitTitle ?? url.lastPathComponent
            if let explicitTitle, !explicitTitle.isEmpty { options.explicitTitles[url] = explicitTitle }
            options.files.append(source)
            options.directItems.append(url)
            return
        }

        if text.contains("*") || text.contains("?") {
            let expanded = expandWildcards(text)
            if expanded.isEmpty {
                appendFile(URL(fileURLWithPath: resolved((text as NSString).expandingTildeInPath)), title: explicitTitle, options: &options)
            } else {
                for url in expanded { appendFile(url, title: nil, options: &options) }
            }
            return
        }

        let path = (text as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: resolved(path), isDirectory: &isDirectory)
        if exists && isDirectory.boolValue {
            let folderURL = URL(fileURLWithPath: resolved(path))
            let files = PlaylistStore.mediaFiles(in: folderURL, recursive: false)
            if files.isEmpty {
                options.playlistFiles.append(folderURL)
                options.directItems.append(folderURL)
            }
            for file in files { appendFile(file, title: nil, options: &options) }
            return
        }
        let url: URL
        if path.hasPrefix("/") {
            url = URL(fileURLWithPath: path)
        } else if text.count >= 3, text[text.index(text.startIndex, offsetBy: 1)] == ":" {
            // Windows drive path: best effort volume mapping (C:\... -> /Volumes/C/...).
            if let mapped = PlaylistCodec.makeSource(text, sourceURL: nil) {
                appendFile(mapped.url, title: explicitTitle, options: &options)
                return
            }
            url = URL(fileURLWithPath: path)
        } else {
            url = URL(fileURLWithPath: (currentDirectory as NSString).appendingPathComponent(path))
        }
        appendFile(url, title: explicitTitle, options: &options)
    }

    /// Classifies a local file: playlist files expand into their entries.
    private static func appendFile(_ url: URL, title: String?, options: inout LaunchOptions) {
        if let torrent = HandoffRecogniser.item(forFile: url) {
            options.handoffInputs.append(.item(torrent))
            return
        }
        if PlaylistCodec.isPlaylistFile(url) {
            options.playlistFiles.append(url)
            options.directItems.append(url)
            var codeLines: [Int: String] = [:]
            if let entries = try? PlaylistCodec.parse(url: url, shareCodeLine: { codeLines[$0] = $1 }), !entries.isEmpty {
                for (index, entry) in entries.enumerated() {
                    var source = entry.source
                    if let title, !title.isEmpty { source.title = title; options.explicitTitles[source.url] = title }
                    options.files.append(source)
                    if !source.url.isFileURL, source.url.host?.lowercased() == HandoffRecogniser.shareHost {
                        let text = source.url.absoluteString + (codeLines[index].map { "\n" + $0 } ?? "")
                        options.handoffInputs.append(.share(text: text, address: source.url, playlist: url))
                    }
                }
            }
            return
        }
        var source = MediaSource(url: url)
        if let title, !title.isEmpty {
            source.title = title
            options.explicitTitles[url] = title
        } else {
            source.title = url.deletingPathExtension().lastPathComponent
        }
        options.files.append(source)
        options.directItems.append(url)
    }

    // MARK: Finalize

    private static func finalize(_ options: inout LaunchOptions) {
        if options.same { attachSameStreams(&options) }
        if options.sort {
            options.files.sort { $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending }
        }
        if options.randomize {
            options.files.shuffle()
        }
        if let title = options.title, options.files.count == 1 {
            options.files[0].title = title
            options.explicitTitles[options.files[0].url] = title
        }
        // Network options apply to URL items only.
        for index in options.files.indices where !options.files[index].url.isFileURL {
            if let userAgent = options.userAgent { options.files[index].userAgent = userAgent }
            if let referer = options.referer { options.files[index].referer = referer }
            if !options.headers.isEmpty { mergeHeaders(options.headers, into: &options.files[index].headers) }
        }
        if !options.subtitleURLs.isEmpty, var first = options.files.first {
            first.subtitleURL = options.subtitleURLs.first
            options.files[0] = first
        }
        if !options.audioURLs.isEmpty, var first = options.files.first {
            first.audioURL = options.audioURLs.first
            options.files[0] = first
        }
    }

    /// /same: the main item plays with the other local audio and subtitle files as its external
    /// streams (they join /aud= and /sub=) instead of being queued after it. Other items stay queued.
    private static func attachSameStreams(_ options: inout LaunchOptions) {
        func isAudio(_ url: URL) -> Bool { url.isFileURL && PlaylistStore.isAudioFile(url) }
        func isSubtitle(_ url: URL) -> Bool { url.isFileURL && SubtitleLocator.subtitleExtension(of: url) != nil }
        guard options.files.count > 1,
              let main = options.files.firstIndex(where: { !isAudio($0.url) && !isSubtitle($0.url) }) ?? options.files.indices.first else { return }
        var attached: Set<URL> = []
        for (index, source) in options.files.enumerated() where index != main {
            if isAudio(source.url) { options.audioURLs.append(source.url) }
            else if isSubtitle(source.url) { options.subtitleURLs.append(source.url) }
            else { continue }
            attached.insert(source.url)
        }
        guard !attached.isEmpty else { return }
        let mainURL = options.files[main].url
        options.files.removeAll { attached.contains($0.url) && $0.url != mainURL }
        options.directItems.removeAll { attached.contains($0) && $0 != mainURL }
    }

    // MARK: Value helpers

    /// Parses classic /seek time formats: hh:mm:ss.ms, mm:ss or seconds.
    public static func parseTime(_ value: String) -> Double? {
        let text = value.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        if !text.contains(":") {
            guard let seconds = Double(text) else { return nil }
            return seconds
        }
        let parts = text.replacingOccurrences(of: ",", with: ".").split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 4 else { return nil }
        var seconds = 0.0
        for part in parts {
            guard let number = Double(part) else { return nil }
            seconds = seconds * 60 + number
        }
        return seconds
    }

    private static func unquote(_ value: String) -> String {
        var text = value.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("\"") { text.removeFirst() }
        if text.hasSuffix("\"") { text.removeLast() }
        return text.trimmingCharacters(in: .whitespaces)
    }

    /// Parses /headers="A: b; C: d" or one header per line (a newline, or a literal "\n" or
    /// "\r\n"). A ";" separates headers only when a "Name:" follows it, so a value such as
    /// "Cookie: a=1; b=2" stays whole. A later header replaces an earlier one, ignoring case.
    public static func parseHeaders(_ value: String) -> [String: String] {
        var headers: [String: String] = [:]
        let text = value.replacingOccurrences(of: "\\r\\n", with: "\n").replacingOccurrences(of: "\\n", with: "\n")
        for line in text.components(separatedBy: .newlines) {
            var parts: [String] = []
            for segment in line.components(separatedBy: ";") {
                if parts.isEmpty || startsWithHeaderName(segment) { parts.append(segment) } else { parts[parts.count - 1] += ";" + segment }
            }
            for part in parts {
                let pieces = part.split(separator: ":", maxSplits: 1).map(String.init)
                guard pieces.count == 2 else { continue }
                let name = pieces[0].trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty else { continue }
                mergeHeaders([name: pieces[1].trimmingCharacters(in: .whitespaces)], into: &headers)
            }
        }
        return headers
    }

    /// Adds `new` over `headers`; names compare ignoring case and the new value wins.
    static func mergeHeaders(_ new: [String: String], into headers: inout [String: String]) {
        for (name, value) in new {
            headers = headers.filter { $0.key.lowercased() != name.lowercased() }
            headers[name] = value
        }
    }

    private static let headerNameCharacters = CharacterSet(charactersIn: "!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")

    private static func startsWithHeaderName(_ segment: String) -> Bool {
        guard let colon = segment.firstIndex(of: ":") else { return false }
        let name = segment[..<colon].trimmingCharacters(in: .whitespaces)
        return !name.isEmpty && name.unicodeScalars.allSatisfy(headerNameCharacters.contains)
    }

    private static let knownSchemes: Set<String> = [
        "http", "https", "ftp", "ftps", "sftp", "smb", "nfs", "rtsp", "rtsps", "rtmp",
        "rtmps", "rtmpe", "mms", "mmsh", "mmst", "udp", "rtp", "tcp", "file",
        "dvd", "dvdnav", "bluray", "stdin", "srt", "rist", "hls", "magnet"
    ]

    private static func remoteURL(from text: String) -> URL? {
        var candidate = text
        // An argument that carries a shared sentence (title, codes, tags) around a web address gives the address.
        if case .address(let found) = LinkExtractor.target(of: candidate) { return found }
        if candidate.lowercased().hasPrefix("www.") { candidate = "http://" + candidate }
        guard let url = URL(string: candidate), let scheme = url.scheme?.lowercased(),
              knownSchemes.contains(scheme) else { return nil }
        return url
    }

    private static func mediaURL(from value: String) -> URL? {
        let text = unquote(value)
        guard !text.isEmpty else { return nil }
        if let url = remoteURL(from: text) { return url }
        return URL(fileURLWithPath: resolved((text as NSString).expandingTildeInPath))
    }

    /// A relative path in the directory the command line was given in (see `parse(arguments:currentDirectory:)`).
    private static func resolved(_ path: String) -> String {
        path.hasPrefix("/") ? path : (currentDirectory as NSString).appendingPathComponent(path)
    }

    private static func stdinSource() -> MediaSource {
        if let url = URL(string: "stdin:pipe") {
            var source = MediaSource(url: url, kind: .url)
            source.title = "Standard input"
            source.isLiveStream = true
            return source
        }
        return MediaSource(url: URL(fileURLWithPath: "/dev/stdin"))
    }

    private static func skipCocoaArgument(_ token: String, arguments: [String], index: inout Int) -> Bool {
        let lower = token.lowercased()
        if lower.hasPrefix("-psn_") { return true }
        guard lower.hasPrefix("-apple") || lower.hasPrefix("-ns") else { return false }
        // Apple and NS keys take the next ordinary token as their value. Leave Flayer switches to the parser.
        if !token.contains("="), index < arguments.count {
            let next = arguments[index]
            if !next.hasPrefix("-"), slashSwitch(next) == nil, !next.lowercased().hasPrefix("config=") {
                index += 1
            }
        }
        return true
    }

    // MARK: Wildcards

    /// Expands shell-style wildcards (*, ?) in a file path.
    public static func expandWildcards(_ pattern: String) -> [URL] {
        let expanded = (pattern as NSString).expandingTildeInPath
        guard expanded.contains("*") || expanded.contains("?") else {
            let url = URL(fileURLWithPath: expanded)
            return FileManager.default.fileExists(atPath: url.path) ? [url] : []
        }
        let isAbsolute = expanded.hasPrefix("/")
        var current: [URL] = [URL(fileURLWithPath: isAbsolute ? "/" : currentDirectory)]
        let components = expanded.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        for component in components {
            var next: [URL] = []
            if component.contains("*") || component.contains("?") {
                for directory in current {
                    let entries = (try? FileManager.default.contentsOfDirectory(at: directory,
                                                                                includingPropertiesForKeys: nil,
                                                                                options: [.skipsHiddenFiles])) ?? []
                    next.append(contentsOf: entries.filter { wildcardMatches($0.lastPathComponent, pattern: component) })
                }
            } else {
                for directory in current {
                    let candidate = directory.appendingPathComponent(component)
                    var isDirectory: ObjCBool = false
                    if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory) {
                        next.append(candidate)
                    }
                }
            }
            current = next
            if current.isEmpty { break }
        }
        return current.filter { !$0.hasDirectoryPath }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    private static func wildcardMatches(_ name: String, pattern: String) -> Bool {
        var regex = "^"
        for character in pattern {
            switch character {
            case "*": regex += ".*"
            case "?": regex += "."
            default: regex += NSRegularExpression.escapedPattern(for: String(character))
            }
        }
        regex += "$"
        return name.range(of: regex, options: [.regularExpression, .caseInsensitive]) != nil
    }
}
