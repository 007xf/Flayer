import Foundation
import CryptoKit

/// One media file that belongs to a title.
public struct ArtworkItem: Equatable, Sendable {
    public var mediaID: Int64?
    public var url: URL
    /// The library's own title, used only when the name says nothing.
    public var libraryTitle: String

    public init(mediaID: Int64? = nil, url: URL, libraryTitle: String = "") {
        self.mediaID = mediaID
        self.url = url
        self.libraryTitle = libraryTitle
    }
}

/// An item after identification (name and folders, then any NFO file).
public struct IdentifiedItem: Sendable {
    public var item: ArtworkItem
    public var parsed: ParsedMediaTitle
    public var usedNFO: Bool
    /// The name (or an NFO file) gave a title. False when the title shown is only the raw file name, which says
    /// nothing about the film and is never sent to an online provider.
    public var hasNameTitle = true
    /// `stat` of a local file, taken off the resolver's actor with the rest of the identification.
    public var fileSize: Int64 = 0
    public var fileModified: Date?

    /// The second title of a dual-title name, when it may be asked about as well: it is held to the same rule as the
    /// title (no stamp, counter or long number).
    var alternateTitleForOnline: String? {
        guard let text = parsed.alternateTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, PreparedTitle.looksLikeATitle(text) else { return nil }
        return text
    }
}

/// Everything known about the title whose poster is wanted: one or more files that share a title key.
public struct PreparedTitle: Sendable {
    public var key: String
    public var items: [IdentifiedItem]
    public var isSeries: Bool
    public var representative: IdentifiedItem { items[0] }
    /// The cleaned title the poster shows.
    public var displayTitle: String
    /// The smaller line on a generated poster (the year of a film). Series posters carry none: one poster stands
    /// for every season and episode of the series.
    public var displayDetail: String?

    /// Whether the title may be asked about online (brief section 4): the name must really identify a film or a
    /// series. Camera and screen-recording files, hash-like or generic names, and titles that are only the raw file
    /// name are never sent anywhere.
    public var isOnlineEligible: Bool {
        let parsed = representative.parsed
        guard representative.hasNameTitle else { return false }
        switch parsed.kind {
        case .movie, .episode, .special, .seriesFolder: break
        case .unknown: guard representative.usedNFO else { return false }
        case .extra, .homeVideo, .recording: return false
        }
        return Self.looksLikeATitle(displayTitle)
    }

    /// A cleaned title that is really a stamp or a counter (a date and time, an epoch, a camera counter, a bare long
    /// number) is a raw file name in disguise and never leaves the machine. Real titles may be short numbers ("1917",
    /// "300") but do not carry a run of six or more digits, a leading-zero number, or a few capitals glued to a long
    /// counter.
    static func looksLikeATitle(_ title: String) -> Bool {
        let letters = title.filter(\.isLetter).count
        let digits = title.filter(\.isNumber).count
        guard letters + digits >= 2 else { return false }
        var run = 0
        for ch in title + " " {
            if ch.isNumber { run += 1; continue }
            if run >= 6 { return false }
            run = 0
        }
        let tokens = title.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        for token in tokens {
            let digitCount = token.filter(\.isNumber).count
            if digitCount == token.count, token.hasPrefix("0"), token.count > 1 { return false }
            let lead = token.prefix(while: { $0.isLetter && $0.isASCII })
            if !lead.isEmpty, lead.count <= 4, token.dropFirst(lead.count).count >= 4, token.dropFirst(lead.count).allSatisfy(\.isNumber) {
                return false
            }
        }
        // Nothing but digits and separators: only a short number can be a title.
        if letters == 0, digits > 4 { return false }
        return true
    }
}

public enum ArtworkIdentifier {
    public static let maximumItems = 16

    /// A name with no letters or digits at all: a stable key from the name, never the path itself.
    public static func fallbackKey(forTitle title: String) -> String {
        let digest = SHA256.hash(data: Data(title.utf8))
        return "untitled-" + digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// Name, folders and NFO files, read off the caller's actor. `seriesKey` overrides the computed key (merging
    /// tiles whose files disagree on the year).
    public static func prepare(items: [ArtworkItem], key overrideKey: String? = nil) async -> PreparedTitle? {
        guard !items.isEmpty else { return nil }
        let limited = Array(items.prefix(maximumItems))
        let identified: [IdentifiedItem] = await Task.detached(priority: .utility) {
            limited.map { item in
                var parsed = item.url.isFileURL ? MediaTitleParser.parse(url: item.url) : MediaTitleParser.parse(path: item.url.path)
                var usedNFO = false
                var size: Int64 = 0
                var modified: Date?
                if item.url.isFileURL {
                    if let values = try? item.url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) {
                        size = Int64(values.fileSize ?? 0)
                        modified = values.contentModificationDate
                    }
                    let applied = NFOReader.apply(to: parsed, videoURL: item.url)
                    usedNFO = applied != parsed
                    parsed = applied
                }
                let hasNameTitle = !parsed.title.isEmpty
                if parsed.title.isEmpty {
                    let fallback = item.libraryTitle.isEmpty ? item.url.deletingPathExtension().lastPathComponent : item.libraryTitle
                    parsed.title = fallback
                }
                return IdentifiedItem(item: item, parsed: parsed, usedNFO: usedNFO, hasNameTitle: hasNameTitle, fileSize: size, fileModified: modified)
            }
        }.value
        let first = identified[0].parsed
        var key = overrideKey ?? first.titleKey
        if key.isEmpty { key = fallbackKey(forTitle: first.title) }
        let isSeries = identified.contains { [.episode, .special, .seriesFolder].contains($0.parsed.kind) }
        let detail = (!isSeries && first.year != nil) ? String(first.year!) : nil
        return PreparedTitle(key: key, items: identified, isSeries: isSeries, displayTitle: first.title, displayDetail: detail)
    }
}

/// A poster ready to be stored, and where it came from.
public struct PosterProduction: Sendable {
    public var artwork: NormalizedArtwork
    public var source: ArtworkSource
    public var provider: String
    public var providerID: String
    public var stamp: String
    public var expiresAt: Date?
    public var contentFacts: PosterContentFacts? = nil
}

/// What the producer did and found, for reports, the headless command and tests.
public struct PosterProductionReport: Sendable {
    public var timingsMilliseconds: [String: Double] = [:]
    /// Which frame was used, how it was handled, or why none was.
    public var frameNote: String?
    public var framePosition: Double?
    public var frameHandling: PosterFrameHandling?
    /// `none` (online matching off or no provider), `miss`, `partial` (a miss, but a provider of the chain was skipped),
    /// `error`, `hit`.
    public var onlineState = "none"
    /// Provider lookups made (each is one or more HTTP requests).
    public var networkRequests = 0
    /// HTTP requests that really went out, in total and per service (`bangumi`, `tvmaze`, `tmdb`), counted by the request
    /// queue. Never carries an address or a key.
    public var httpRequests = 0
    public var httpRequestsByService: [String: Int] = [:]
    /// The service whose picture was used, when the answer came from online.
    public var onlineProvider: String?
}

public struct PosterProducerResult: Sendable {
    /// The existing record is still right; nothing to write.
    public var kept: ArtworkRecord?
    public var production: PosterProduction?
    public var report: PosterProductionReport
}

/// Runs the source order of brief section 3 for one title and returns a picture, or says that the existing
/// record is still the right one. It does not touch the store: the resolver (database) and the headless
/// command (no database) both use it.
///
/// 1 user image (the resolver, before this runs)  2 side-car  3 embedded cover  4 online (only when enabled and a
/// provider is installed)  5 generated poster, always.
public struct ArtworkProducer: Sendable {
    public var probe: LocalArtworkProbe
    public var tools: EmbeddedCoverTools
    public var providers: [String: any ArtworkProvider]
    public var onlineEnabled: Bool
    public var sampleFrames: Bool

    public init(probe: LocalArtworkProbe = LocalArtworkProbe(), tools: EmbeddedCoverTools = .locate(),
                providers: [any ArtworkProvider] = [], onlineEnabled: Bool = false, sampleFrames: Bool = true) {
        self.probe = probe
        self.tools = tools
        self.providers = Dictionary(providers.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
        self.onlineEnabled = onlineEnabled
        self.sampleFrames = sampleFrames
    }

    public var canAskOnline: Bool { onlineEnabled && !providers.isEmpty }

    /// `existing` must be a record whose picture is present and not expired (or nil). `skipOnline` is set when a
    /// remembered miss says the title was asked about recently.
    public func produce(_ title: PreparedTitle, existing: ArtworkRecord?, force: Bool = false, skipOnline: Bool = false,
                        now: Date = Date()) async -> PosterProducerResult {
        var report = PosterProductionReport()
        let started = DispatchTime.now().uptimeNanoseconds
        func lap(_ label: String, since: UInt64) { report.timingsMilliseconds[label] = Double(DispatchTime.now().uptimeNanoseconds - since) / 1_000_000 }
        defer { lap("total", since: started) }
        let locals = title.items.filter { $0.item.url.isFileURL }

        // 2. Side-car artwork beside a local file.
        var t = DispatchTime.now().uptimeNanoseconds
        for identified in locals.prefix(8) {
            guard let match = await probe.lookup(for: identified.item.url, parsed: identified.parsed, role: .poster) else { continue }
            let stamp = "sc|\(match.size)-\(Int(match.modified.timeIntervalSince1970))|\(match.url.lastPathComponent)"
            if !force, let existing, existing.source == .sidecar, existing.sourceStamp == stamp {
                lap("sidecar", since: t)
                return PosterProducerResult(kept: existing, production: nil, report: report)
            }
            if let artwork = await normalize(fileAt: match.url) {
                lap("sidecar", since: t)
                return PosterProducerResult(kept: nil, production: PosterProduction(artwork: artwork, source: .sidecar, provider: "", providerID: "", stamp: stamp, expiresAt: nil), report: report)
            }
        }
        lap("sidecar", since: t)

        // Keep what is there when it is still the right answer.
        let versionPart = title.isSeries ? "s" : (locals.first.map { PosterFrameSampler.fileStamp(of: $0.item.url) } ?? "-")
        let generatedPrefix = "g\(GeneratedPosterRenderer.version)|\(versionPart)|\(Self.hash(title.displayTitle + "\u{1}" + (title.displayDetail ?? "")))"
        if !force, let existing {
            switch existing.source {
            case .online, .user:
                return PosterProducerResult(kept: existing, production: nil, report: report)
            case .embedded:
                if existing.sourceStamp == "em|" + versionPart { return PosterProducerResult(kept: existing, production: nil, report: report) }
            case .generated:
                if existing.sourceStamp.hasPrefix(generatedPrefix), !onlineRetryDue(existing, now: now, skip: skipOnline || !title.isOnlineEligible) {
                    return PosterProducerResult(kept: existing, production: nil, report: report)
                }
            case .sidecar, .miss:
                break
            }
        }

        // 3. Embedded cover.
        t = DispatchTime.now().uptimeNanoseconds
        for identified in locals.prefix(3) {
            if let artwork = await EmbeddedCoverExtractor.normalizedCover(from: identified.item.url, tools: tools) {
                lap("embedded", since: t)
                return PosterProducerResult(kept: nil, production: PosterProduction(artwork: artwork, source: .embedded, provider: "", providerID: "", stamp: "em|" + versionPart, expiresAt: nil), report: report)
            }
        }
        lap("embedded", since: t)

        // 4. Online match: nothing here unless it is switched on and a provider exists.
        t = DispatchTime.now().uptimeNanoseconds
        if canAskOnline, !skipOnline, title.isOnlineEligible {
            let representative = title.representative.parsed
            // The other half of a dual-title name goes through the same check as the title.
            let alternate = title.representative.alternateTitleForOnline
            let query = ArtworkQuery(title: title.displayTitle, alternateTitle: alternate, year: representative.year, kind: representative.kindGuess, providerIDs: representative.providerIDs)
            var answered = false, failed = false, skipped = false
            let tally = ArtworkRequestTally()
            defer {
                report.httpRequests = tally.total
                report.httpRequestsByService = Dictionary(uniqueKeysWithValues: tally.byService.map { ($0.key.rawValue, $0.value) })
            }
            for identifier in ArtworkProviderChain.order(for: query.kind) {
                // TMDB is the one provider that is legitimately absent (no key): its steps are skipped silently, but a miss
                // without it is looked at again when a key appears.
                guard let provider = providers[identifier] else { if identifier == "tmdb" { skipped = true }; continue }
                guard provider.isAvailable else { skipped = true; continue }
                do {
                    let poster = try await ArtworkRequestTally.$current.withValue(tally) { try await provider.poster(for: query) }
                    answered = true
                    report.networkRequests += 1
                    guard let poster, let artwork = await normalize(data: poster.data) else { continue }
                    lap("online", since: t)
                    report.onlineState = "hit"
                    report.onlineProvider = poster.provider
                    report.httpRequests = tally.total
                    report.httpRequestsByService = Dictionary(uniqueKeysWithValues: tally.byService.map { ($0.key.rawValue, $0.value) })
                    return PosterProducerResult(kept: nil, production: PosterProduction(artwork: artwork, source: .online, provider: poster.provider, providerID: poster.providerID,
                                                                                       stamp: "on", expiresAt: poster.expiresAt, contentFacts: poster.contentFacts), report: report)
                } catch is CancellationError {
                    break
                } catch let error as ArtworkOnlineError where error == .unavailable || error == .disabled {
                    skipped = true
                } catch {
                    answered = true
                    report.networkRequests += 1
                    failed = true
                }
            }
            report.onlineState = failed ? "error" : (skipped ? "partial" : (answered ? "miss" : "none"))
        }
        lap("online", since: t)

        // 5. Generated poster.
        t = DispatchTime.now().uptimeNanoseconds
        var frame: RGBFrame?
        if sampleFrames {
            var lastNote = "no local file"
            for identified in locals.prefix(2) {
                switch await PosterFrameSampler.choose(from: identified.item.url, tools: tools) {
                case .chosen(let choice):
                    frame = choice.frame
                    report.framePosition = choice.position
                    report.frameHandling = choice.handling
                    report.frameNote = "frame at \(String(format: "%.1f", choice.position)) s"
                case .none(let reason, _):
                    lastNote = reason
                }
                if frame != nil { break }
            }
            if frame == nil { report.frameNote = lastNote }
        } else {
            report.frameNote = "frame sampling off"
        }
        lap("frames", since: t)
        t = DispatchTime.now().uptimeNanoseconds
        let content = GeneratedPosterContent(title: title.displayTitle, frame: frame, seed: title.key)
        let artwork: NormalizedArtwork? = await Task.detached(priority: .utility) {
            guard let png = GeneratedPosterRenderer.pngData(content) else { return nil }
            return try? ArtworkImageNormalizer.normalize(png)
        }.value
        lap("render", since: t)
        guard let artwork else { return PosterProducerResult(kept: nil, production: nil, report: report) }
        let stateCode: String
        switch report.onlineState { case "miss": stateCode = "m"; case "error": stateCode = "e"; case "partial": stateCode = "p"; default: stateCode = "n" }
        return PosterProducerResult(kept: nil, production: PosterProduction(artwork: artwork, source: .generated, provider: "", providerID: "",
                                                                            stamp: generatedPrefix + "|" + stateCode + (frame == nil ? "t" : "f"), expiresAt: nil), report: report)
    }

    /// A generated poster made while online matching could not run (or found nothing long ago) is looked at again.
    func onlineRetryDue(_ record: ArtworkRecord, now: Date, skip: Bool) -> Bool {
        guard canAskOnline, !skip else { return false }
        let age = now.timeIntervalSince(record.fetchedAt)
        let state = record.sourceStamp.split(separator: "|").last.flatMap { $0.first.map(String.init) } ?? "n"
        switch state {
        case "m": return age > ArtworkExpiry.miss
        case "p": return age > ArtworkExpiry.miss || providers["tmdb"]?.isAvailable == true
        case "e": return age > 3_600
        default: return true
        }
    }

    // MARK: Helpers

    private func normalize(fileAt url: URL) async -> NormalizedArtwork? {
        await Task.detached(priority: .utility) { try? ArtworkImageNormalizer.normalize(fileAt: url) }.value
    }

    private func normalize(data: Data) async -> NormalizedArtwork? {
        await Task.detached(priority: .utility) { try? ArtworkImageNormalizer.normalize(data) }.value
    }

    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(5).map { String(format: "%02x", $0) }.joined()
    }
}
