import Foundation
import Observation

/// One quality a resolved non-live web video offers, by resolution and frame rate
/// ("2160p60", "1080p"). Several renditions (codecs, HLS and direct DASH, lines) share
/// an entry; `candidateID` names the one it plays.
public struct WebVideoQualityEntry: Identifiable, Equatable, Sendable {
    /// Also the label: "\(height)p" with the frame rate appended above 30 fps.
    public let id: String
    /// The quality class (`WebVideoQualityCatalog.qualityClass`), which is the pixel height
    /// for a landscape picture up to 16:9.
    public let height: Int
    /// Rounded frame rate above 30 fps; 0 for 30 fps or less and when unreported.
    public let framesPerSecond: Int
    public let candidateID: String
    public let codec: String?
    public let bitrate: Double?
    public let isHDR: Bool
    public var label: String { id }
}

/// The quality a web video plays at: the resolver's own choice (the highest), or a
/// resolution, which picks the same one when offered and otherwise the nearest lower one.
public enum WebVideoQualityChoice: Equatable, Sendable {
    case automatic
    /// `framesPerSecond` (an entry's frame-rate class) is matched when that resolution offers it;
    /// nil takes the highest frame rate at that resolution.
    case resolution(height: Int, framesPerSecond: Int?)
}

/// Groups the ranked renditions of a web video into quality entries.
public enum WebVideoQualityCatalog {
    /// Extractor metadata is untrusted (a crafted page can report any number): a picture side
    /// above this, or a frame rate above `maximumFrameRate`, counts as unreported.
    static let maximumDimension = 16_384
    static let maximumFrameRate = 1_000.0

    /// Frame-rate class of a rendition: rounded above 30 fps, else 0 (also when implausible).
    public static func frameRateClass(_ framesPerSecond: Double?) -> Int {
        guard let fps = framesPerSecond, fps.isFinite, fps > 30.5, fps <= maximumFrameRate else { return 0 }
        return Int(fps.rounded())
    }

    /// The classes sites name their renditions by (YouTube's rungs, with 5K's 2880).
    static let standardClasses = [144, 240, 360, 480, 720, 1080, 1440, 2160, 2880, 4320]

    /// The quality class a picture is labelled and chosen by, as sites and the Settings picker
    /// name classes. Up to 16:9 (9:16 for a portrait picture) it is the short side: 1080p for
    /// 1920×1080, 1440×1080 and a 1080×1920 Short. A wider (or, portrait, taller) picture takes
    /// the short side of the 16:9 frame that holds it: the class close to that (a 1920×804 film
    /// is 1080p), else the smallest class whose frame holds it (3440×1440 is 2160p, 886×1920 is
    /// 1080p). Without a width the height is the class; nil without a height. Sizes above
    /// `maximumDimension` count as unreported.
    public static func qualityClass(width: Int?, height: Int?) -> Int? {
        guard let height, (1...maximumDimension).contains(height) else { return nil }
        guard let width, (1...maximumDimension).contains(width) else { return height }
        let long = max(width, height), short = min(width, height)
        let equivalent = Int((Double(long) * 9 / 16).rounded())
        guard equivalent > short else { return short }
        let nearest = standardClasses.min { abs($0 - equivalent) < abs($1 - equivalent) } ?? equivalent
        if abs(nearest - equivalent) * 25 <= nearest { return nearest }
        return standardClasses.first { $0 >= equivalent } ?? equivalent
    }
    /// The quality class of a rendition (see `qualityClass(width:height:)`).
    public static func qualityClass(of candidate: LiveStreamCandidate) -> Int? {
        qualityClass(width: candidate.width, height: candidate.height)
    }

    /// The entry a rendition belongs to; nil when it reports no height.
    public static func entryID(of candidate: LiveStreamCandidate) -> String? {
        guard let height = qualityClass(of: candidate) else { return nil }
        let fps = frameRateClass(candidate.framesPerSecond)
        return "\(height)p" + (fps > 0 ? String(fps) : "")
    }

    /// Entries highest first (height, then frame rate). `ranked` is in the resolver's order;
    /// within an entry a rendition this Mac decodes in hardware comes first, then that order,
    /// so an entry never plays a software-only codec when another rendition of it decodes in
    /// hardware. Renditions without a height play only through the automatic choice.
    public static func entries(_ ranked: [LiveStreamCandidate], options: LiveRankingOptions) -> [WebVideoQualityEntry] {
        var best: [String: (candidate: LiveStreamCandidate, decodability: Int)] = [:]
        for candidate in ranked {
            guard let id = entryID(of: candidate) else { continue }
            let decodability = LiveStreamSelector.decodability(candidate, options: options)
            if let current = best[id], current.decodability >= decodability { continue }
            best[id] = (candidate, decodability)
        }
        return best.map { id, value in
            WebVideoQualityEntry(id: id, height: qualityClass(of: value.candidate) ?? 0,
                                 framesPerSecond: frameRateClass(value.candidate.framesPerSecond),
                                 candidateID: value.candidate.id, codec: value.candidate.codec,
                                 bitrate: value.candidate.bitrate, isHDR: value.candidate.isHDR)
        }.sorted { a, b in a.height != b.height ? a.height > b.height : a.framesPerSecond > b.framesPerSecond }
    }

    /// The entry `choice` plays; nil for automatic. A resolution takes the same height when
    /// offered, otherwise the nearest lower one, and the lowest entry when every entry is higher.
    public static func entry(for choice: WebVideoQualityChoice, in entries: [WebVideoQualityEntry]) -> WebVideoQualityEntry? {
        guard case .resolution(let height, let framesPerSecond) = choice, !entries.isEmpty else { return nil }
        guard let nearest = entries.filter({ $0.height <= height }).map(\.height).max() else { return entries.last }
        let sameHeight = entries.filter { $0.height == nearest }
        if let framesPerSecond, let exact = sameHeight.first(where: { $0.framesPerSecond == framesPerSecond }) { return exact }
        return sameHeight.first
    }

    /// The rendition `choice` plays from a resolution: the resolver's selection for automatic,
    /// or when no entry applies.
    public static func candidate(for choice: WebVideoQualityChoice, in resolution: LiveRoomResolution,
                                 options: LiveRankingOptions) -> LiveStreamCandidate {
        guard let entry = entry(for: choice, in: entries(resolution.candidates, options: options)),
              let candidate = resolution.candidates.first(where: { $0.id == entry.candidateID }) else { return resolution.selected }
        return candidate
    }

    /// The rendition of `choice` the system engine plays with sound: AVPlayer opens one URL, so a
    /// rendition whose audio is a separate stream would play silently there. The rendition the
    /// choice plays when it qualifies, otherwise another rendition of the same entry (hardware
    /// decoding first, then the resolver's order); nil when every rendition of it needs mpv.
    public static func systemCandidate(for choice: WebVideoQualityChoice, in resolution: LiveRoomResolution,
                                       options: LiveRankingOptions) -> LiveStreamCandidate? {
        let preferred = candidate(for: choice, in: resolution, options: options)
        func playable(_ item: LiveStreamCandidate) -> Bool {
            guard item.audioURL == nil, item.transport != .flv, item.transport != .dash else { return false }
            // Extractor addresses often have no extension (…/videoplayback?…); HLS is a playlist, the rest MP4.
            let container = item.url.pathExtension.isEmpty ? (item.transport == .hls ? "m3u8" : "mp4") : item.url.pathExtension
            return AirPlayRoutingPolicy.isSystemPlayable(containerExtension: container, scheme: item.url.scheme ?? "",
                                                         videoCodec: item.codec, decoders: options.decoders)
        }
        if playable(preferred) { return preferred }
        guard let id = entryID(of: preferred) else { return nil }
        let siblings = resolution.candidates.enumerated().filter { entryID(of: $0.element) == id }.sorted { a, b in
            let da = LiveStreamSelector.decodability(a.element, options: options), db = LiveStreamSelector.decodability(b.element, options: options)
            return da != db ? da > db : a.offset < b.offset
        }
        return siblings.first { playable($0.element) }?.element
    }

    /// The rendition an open on the system engine plays for `choice`: `systemCandidate(for:)` when the
    /// chosen quality has one, else that of the nearest lower quality that has one, else of the nearest
    /// higher one; nil when no rendition carries its own audio in a form the system engine plays.
    public static func systemOpenCandidate(for choice: WebVideoQualityChoice, in resolution: LiveRoomResolution,
                                           options: LiveRankingOptions) -> LiveStreamCandidate? {
        if let chosen = systemCandidate(for: choice, in: resolution, options: options) { return chosen }
        let list = entries(resolution.candidates, options: options)
        guard let reference = entry(for: choice, in: list)?.height ?? qualityClass(of: resolution.selected) ?? list.first?.height else { return nil }
        let order = list.filter { $0.height <= reference } + list.filter { $0.height > reference }.reversed()
        for entry in order {
            let quality = WebVideoQualityChoice.resolution(height: entry.height, framesPerSecond: entry.framesPerSecond)
            if let candidate = systemCandidate(for: quality, in: resolution, options: options) { return candidate }
        }
        return nil
    }

    /// `candidate` as a newer resolution of the same page lists it: the same rendition, else the
    /// same format (the rendition id names the CDN host, which can change between resolutions),
    /// else what its quality entry plays now, else the resolution's own choice.
    public static func counterpart(of candidate: LiveStreamCandidate, in resolution: LiveRoomResolution,
                                   options: LiveRankingOptions) -> LiveStreamCandidate {
        if let same = resolution.candidates.first(where: { $0.id == candidate.id })
            ?? resolution.candidates.first(where: { $0.variantID == candidate.variantID }) { return same }
        if let id = entryID(of: candidate), let entry = entries(resolution.candidates, options: options).first(where: { $0.id == id }),
           let same = resolution.candidates.first(where: { $0.id == entry.candidateID }) { return same }
        return resolution.selected
    }

    /// 网页视频默认清晰度 as a choice: a maximum height, nil for the highest.
    public static func defaultChoice(maximumHeight: Int?) -> WebVideoQualityChoice {
        maximumHeight.map { .resolution(height: $0, framesPerSecond: nil) } ?? .automatic
    }
}

/// Quality menu of the open non-live web video. The coordinator publishes it; the transport
/// bar and the inspector observe it. Empty for local files, live rooms and direct media links.
@MainActor @Observable
public final class PlaybackWebQuality {
    public internal(set) var entries: [WebVideoQualityEntry] = []
    /// What the user (or 网页视频默认清晰度) asked for.
    public internal(set) var choice: WebVideoQualityChoice = .automatic
    /// The entry of the rendition playing now; nil when it reports no height.
    public internal(set) var playingEntryID: String?
    public internal(set) var isSwitching = false
    /// Whether the video plays once the switch in progress has its stream ready: play/pause pressed
    /// during a switch counts, while the player can still show the stream being replaced or a new one
    /// loading paused. The play/pause control follows it while `isSwitching`.
    public internal(set) var playsAfterSwitch = false
    /// Whether the video counts as ended during the switch in progress, from when the switch takes over
    /// its stream (the model can then describe the stream being replaced or a new one loading): it had
    /// ended then and no Play or seek has moved it since, so Play restarts it. nil before that and
    /// outside a switch, while the model describes the video.
    public internal(set) var endedWhileSwitching: Bool?

    public init() {}

    /// There is something to choose: at least two entries.
    public var isAvailable: Bool { entries.count > 1 }
    /// The entry the choice names (the check mark); nil for automatic.
    public var selectedEntryID: String? { WebVideoQualityCatalog.entry(for: choice, in: entries)?.id }
    public var playingLabel: String? { entries.first { $0.id == playingEntryID }?.label }

    func publish(_ resolution: LiveRoomResolution, choice: WebVideoQualityChoice, playing: LiveStreamCandidate?, options: LiveRankingOptions) {
        let entries = WebVideoQualityCatalog.entries(resolution.candidates, options: options)
        if self.entries != entries { self.entries = entries }
        if self.choice != choice { self.choice = choice }
        let playingID = playing.flatMap(WebVideoQualityCatalog.entryID).flatMap { id in entries.contains { $0.id == id } ? id : nil }
        if playingEntryID != playingID { playingEntryID = playingID }
    }

    func reset() {
        if !entries.isEmpty { entries = [] }
        if choice != .automatic { choice = .automatic }
        if playingEntryID != nil { playingEntryID = nil }
        if isSwitching { isSwitching = false }
        if endedWhileSwitching != nil { endedWhileSwitching = nil }
    }
}
