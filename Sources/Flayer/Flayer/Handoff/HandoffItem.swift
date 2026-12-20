import Foundation

// Hand-off of magnet links, .torrent files and cloud share links to an application the user already has.
// Flayer recognises these items and passes them on; it never downloads, seeds or talks to a BitTorrent client.
// Nothing in this folder stores, logs or sends a link, an info-hash, a display name or an extraction code anywhere:
// they live in memory for as long as a request is pending and are put on the pasteboard only when the user asked for that.

/// A magnet link found in text. `link` is exactly the text that was received (never rewritten).
struct HandoffMagnet: Equatable, Sendable {
    /// The link as received, byte for byte, without the text around it.
    let link: String
    /// Normalised identities of the `xt` values, in order: "btih:" plus lower-case hex, or "btmh:" plus lower-case hex.
    let hashes: [String]
    /// The `dn` name, percent-decoded and cleaned for display (see `HandoffRecogniser.cleanedDisplayName`).
    let displayName: String?
    /// What two links are compared by: the first identity.
    var identity: String { hashes[0] }
}

/// A cloud share link with the extraction code found next to it, if any.
struct HandoffShareLink: Equatable, Sendable {
    /// The link as received (including a `pwd=` query item when it had one).
    let link: String
    let shareID: String
    let extractionCode: String?
}

/// Something Flayer hands to another application instead of playing it.
enum HandoffItem: Equatable, Sendable {
    case magnet(HandoffMagnet)
    case torrentFile(URL)
    case shareLink(HandoffShareLink)

    /// A short name for the panel: the magnet's `dn`, the file's name, or nil (a share link has none).
    var displayName: String? {
        switch self {
        case .magnet(let magnet): return magnet.displayName
        case .torrentFile(let url): return url.lastPathComponent
        case .shareLink: return nil
        }
    }

    var kind: Kind {
        switch self {
        case .magnet: return .magnet
        case .torrentFile: return .torrentFile
        case .shareLink: return .shareLink
        }
    }

    enum Kind: Equatable, Sendable { case magnet, torrentFile, shareLink }
}

/// Where a request came from. A request from outside the application always asks first.
enum HandoffOrigin: Equatable, Sendable {
    /// Paste, drop, the open panel, the address field, the command line.
    case inApp
    /// The `flayer://` entry point and the Services menu.
    case external
}
