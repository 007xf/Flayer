import Foundation

extension VodItemStore {
    /// The store names the playing title; the stable identity, not a provider URL, names the episode.
    func subtitleQuery(for url: URL, playingTitle: VodTitle?) -> OpenSubtitleSearchMetadata? {
        guard let identity = VodURLCodec.decode(url) else { return nil }
        let row = record(forPath: url.absoluteString).flatMap { $0.titleKey == identity.titleKey ? $0 : nil }
        let current = playingTitle.flatMap { $0.titleKey == identity.titleKey ? $0 : nil }
        guard var item = OpenSubtitleSearchMetadata.parsed(row?.title, for: url)
                ?? OpenSubtitleSearchMetadata.parsed(current?.title, for: url)
                ?? OpenSubtitleSearchMetadata.parsed(identity.displayName, for: url) else { return nil }
        item.year = row?.year ?? current?.year ?? item.year
        item.season = current?.season ?? row.flatMap { VodNormalizedTitle.parse($0.title).season } ?? item.season
        item.episode = identity.episodeNumber > 0 ? identity.episodeNumber : nil
        return item
    }
}
