import Foundation

/// Sampling state lives in the generated poster's stamp. The last two characters still describe
/// online matching and whether the picture contains a frame.
struct ArtworkFrameAttempt: Equatable, Sendable {
    enum Reason: String, Sendable {
        case deferred, disabled, unsupported, playing, network, toolsUnavailable, noVideo, unsupportedColor, rejected, unreadable
    }

    let reason: Reason
    let at: Date

    init(reason: Reason, at: Date) {
        self.reason = reason
        self.at = at
    }

    init?(stamp: String) {
        let parts = stamp.split(separator: "|")
        guard parts.count >= 5 else { return nil }
        let fields = parts[parts.count - 2].split(separator: ":")
        guard fields.count == 3, fields[0] == "frame1", let reason = Reason(rawValue: String(fields[1])),
              let timestamp = Double(fields[2]), timestamp.isFinite else { return nil }
        self.init(reason: reason, at: Date(timeIntervalSince1970: timestamp))
    }

    var stamp: String { "frame1:\(reason.rawValue):\(at.timeIntervalSince1970)" }

    var retryAt: Date? {
        switch reason {
        case .disabled, .unsupported: nil
        case .deferred: at
        case .playing: at.addingTimeInterval(60)
        case .network: at.addingTimeInterval(600) // offline, metered or a slow drive: try again soon, not tomorrow
        case .toolsUnavailable, .noVideo, .unsupportedColor, .rejected, .unreadable:
            at.addingTimeInterval(ArtworkExpiry.day)
        }
    }

    static func isTitleOnly(_ record: ArtworkRecord) -> Bool {
        record.source == .generated && record.sourceStamp.split(separator: "|").last?.last == "t"
    }

    static func isDue(_ record: ArtworkRecord, at now: Date) -> Bool {
        guard isTitleOnly(record) else { return false }
        guard let attempt = Self(stamp: record.sourceStamp) else { return true } // pre-frame-policy poster
        return attempt.retryAt.map { $0 <= now } ?? false
    }

    static func reason(for note: String) -> Reason {
        switch note {
        case "ffmpeg tools unavailable": .toolsUnavailable
        case "no video stream": .noVideo
        case "dolby vision profile 5": .unsupportedColor
        case "every frame was black, white or flat": .rejected
        case "remote sampling deferred during playback": .playing
        case "network unavailable or metered", "drive sample timed out", PosterFrameSampler.localStatTimedOutReason: .network
        case "drive sent no data": .unreadable
        default: .unreadable
        }
    }
}
