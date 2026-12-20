import Foundation

/// The last line of defence for the playlist: whatever the entry point, a magnet link or a `.torrent` file never becomes a
/// playlist source. Those items are handed to another application (see `Flayer/Handoff`); a playlist that held one would
/// save it to disk and offer it to the player. The entry points split recognised items off before they get here, so this
/// only catches what an entry point missed (and what an older saved playlist or a playlist file still holds).
enum PlaylistHandoffGuard {
    /// A magnet URL, or a file the hand-off takes for a `.torrent` file (extension and a look at the first bytes).
    static func isRecognised(_ url: URL) -> Bool {
        if url.scheme?.lowercased() == "magnet" { return true }
        return HandoffRecogniser.isTorrentFile(url)
    }

    /// Whether a playlist line (a path, an address or a line of a playlist file) holds something the hand-off takes: a magnet link
    /// (valid or not: its tracker addresses are not media), or the extraction code line that follows a share link.
    static func isRecognised(location text: String) -> Bool {
        HandoffRecogniser.mentionsMagnet(in: text) || HandoffRecogniser.isExtractionCodeLine(text)
    }

    /// `sources` without the recognised ones, order kept.
    static func allowed(_ sources: [MediaSource]) -> [MediaSource] {
        sources.filter { !isRecognised($0.url) }
    }

    /// `urls` without the recognised ones, order kept.
    static func allowed(_ urls: [URL]) -> [URL] {
        urls.filter { !isRecognised($0) }
    }
}
