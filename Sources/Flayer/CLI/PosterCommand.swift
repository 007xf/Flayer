import Foundation
import ImageIO
import UniformTypeIdentifiers

/// `backend poster`: identifies one file by its name, finds or draws its poster and writes it as a PNG, then
/// prints which source produced it. It uses no library and no database: nothing of the owner's data is read or
/// written. Without `--offline` it asks Bangumi, TVmaze and (when a key exists) TMDB for a poster, within the rules of
/// `ArtworkNetworkPolicy`; with `--offline`, or in a UI-test or snapshot run, no request is made and no secret store
/// is read. The JSON says which service answered and how many requests went out (never a key).
public enum PosterCommand {
    public struct Request: Equatable, Sendable {
        public var input = ""
        public var out = ""
        public var offline = false
        public var width = GeneratedPosterRenderer.defaultWidth
        public init() {}
    }

    public struct Failure: LocalizedError, Equatable {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    /// `args` are the arguments after `backend poster`.
    public static func parse(_ args: [String]) throws -> Request {
        var request = Request()
        var seen = Set<String>()
        var index = 0
        while index < args.count {
            guard args[index].hasPrefix("--") else { throw Failure("Unexpected argument '\(args[index])'.") }
            let name = String(args[index].dropFirst(2))
            guard seen.insert(name).inserted else { throw Failure("Duplicate option --\(name).") }
            if name == "offline" { request.offline = true; index += 1; continue }
            guard index + 1 < args.count else { throw Failure("Option --\(name) needs a value.") }
            let value = args[index + 1]
            index += 2
            switch name {
            case "input": request.input = value
            case "out": request.out = value
            case "width":
                guard let width = Int(value), (120...1200).contains(width) else { throw Failure("--width must be between 120 and 1200.") }
                request.width = width
            default: throw Failure("Unknown option --\(name) for 'backend poster'.")
            }
        }
        guard !request.input.isEmpty else { throw Failure("Missing --input.") }
        guard !request.out.isEmpty else { throw Failure("Missing --out.") }
        return request
    }

    static func inputURL(_ text: String) -> URL? {
        if text.contains("://") { return URL(string: text) }
        return URL(fileURLWithPath: text)
    }

    /// `online` replaces the real services (tests install one with a fake transport); it is ignored with `--offline`.
    public static func run(_ request: Request, online: OnlineArtworkService? = nil) async throws -> [String: Any] {
        guard let url = inputURL(request.input) else { throw Failure("--input is neither a file path nor a URL.") }
        if url.isFileURL {
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), !directory.boolValue else { throw Failure("--input is not a file.") }
        }
        let outURL = URL(fileURLWithPath: request.out)
        var outIsDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: outURL.path, isDirectory: &outIsDirectory), outIsDirectory.boolValue { throw Failure("--out is a folder.") }
        guard FileManager.default.fileExists(atPath: outURL.deletingLastPathComponent().path) else { throw Failure("The folder of --out does not exist.") }

        let started = DispatchTime.now().uptimeNanoseconds
        var timings: [String: Double] = [:]
        guard let title = await ArtworkIdentifier.prepare(items: [ArtworkItem(url: url)]) else { throw Failure("Nothing to identify.") }
        timings["identify"] = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000

        // Offline: no service object exists, so nothing can be asked and no secret store is touched.
        let service: OnlineArtworkService? = request.offline ? nil : (online ?? OnlineArtworkService(isSwitchOn: { true }))
        let askOnline = service.map { $0.isEnabled } ?? false
        let producer = ArtworkProducer(providers: askOnline ? service?.providers() ?? [] : [], onlineEnabled: askOnline)
        let result = await producer.produce(title, existing: nil)
        guard let production = result.production else { throw Failure("No poster could be produced.") }
        for (label, value) in result.report.timingsMilliseconds { timings[label] = value }

        guard let png = pngData(from: production.artwork.data) else { throw Failure("The poster could not be encoded.") }
        try png.write(to: outURL, options: .atomic)
        timings["total"] = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000

        let parsed = title.representative.parsed
        var json: [String: Any] = [
            "ok": true,
            "source": production.source.rawValue,
            "title": title.displayTitle,
            "year": parsed.year as Any? ?? NSNull(),
            "season": parsed.season as Any? ?? NSNull(),
            "episode": parsed.episode as Any? ?? NSNull(),
            "kind": parsed.kindGuess.rawValue,
            "titleKind": parsed.kind.rawValue,
            "seriesKey": title.key,
            "nfo": title.representative.usedNFO,
            "online": onlineJSON(result.report, enabled: askOnline && producer.canAskOnline, tmdbKey: askOnline ? service?.tmdbKeyOrigin : nil),
            "offline": request.offline,
            "width": production.artwork.width,
            "height": production.artwork.height,
            "out": outURL.path,
            "timingsMilliseconds": timings.mapValues { Double(String(format: "%.1f", $0)) ?? $0 },
        ]
        if let alternate = parsed.alternateTitle { json["alternateTitle"] = alternate }
        if let note = result.report.frameNote { json["frame"] = note }
        if let handling = result.report.frameHandling {
            switch handling {
            case .sdr: json["frameHandling"] = "sdr"
            case .toneMapped(let transfer): json["frameHandling"] = "tone-mapped-\(transfer.rawValue)"
            }
        }
        return json
    }

    private static func onlineJSON(_ report: PosterProductionReport, enabled: Bool, tmdbKey: MetadataKeyOrigin?) -> [String: Any] {
        var json: [String: Any] = ["enabled": enabled, "state": enabled ? report.onlineState : "off", "requests": report.httpRequests,
                                   "requestsByService": report.httpRequestsByService, "provider": report.onlineProvider as Any? ?? NSNull()]
        if enabled { json["tmdbKey"] = tmdbKey?.rawValue ?? "none" }
        return json
    }

    /// PNG bytes of a stored picture (the normaliser writes JPEG or PNG).
    static func pngData(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
