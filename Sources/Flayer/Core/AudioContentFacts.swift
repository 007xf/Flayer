import Foundation

/// The `channels` string, `channel-count` and `samplerate` of mpv's `audio-params`.
public struct AudioParamsReading: Equatable, Sendable {
    public var channels: String?
    public var count: Int?
    public var sampleRate: Int?

    public init(channels: String?, count: Int?, sampleRate: Int? = nil) {
        self.channels = channels; self.count = count; self.sampleRate = sampleRate
    }

    public init?(_ value: MPVPropertyValue) {
        let text = value["channels"].text, count = value["channel-count"].double.map(Int.init)
        guard text != nil || count != nil else { return nil }
        self.init(channels: text, count: count, sampleRate: value["samplerate"].double.map(Int.init).flatMap { $0 > 0 ? $0 : nil })
    }
}

/// What the coordinator already has. Reading only: nothing here changes playback.
@MainActor
public protocol AudioContentFactsInputs: AnyObject {
    /// `model.media`: nil when nothing is open.
    var contentMedia: FlayerMediaInfo? { get }
    /// `model.live`.
    var contentLive: FlayerLiveState? { get }
    /// The observed `audio-params` of the mpv core, nil on the system engine or before the first audio frame.
    func contentAudioParams() async -> AudioParamsReading?
}

extension PlaybackCoordinator: AudioContentFactsInputs {
    public var contentMedia: FlayerMediaInfo? { model.media }
    public var contentLive: FlayerLiveState? { model.live }
    public func contentAudioParams() async -> AudioParamsReading? {
        guard let core = mpv, let value = try? await core.propertyJSON("audio-params") else { return nil }
        return AudioParamsReading(value)
    }
}

/// Assembles `AudioContentFacts` (defined with the other policy inputs) for the item being played. Genre facts reach it in three ways, none of which sends anything:
/// a stored TMDB match (a lookup closure the integration points at `ArtworkStore.contentFacts(forMediaID:)`), pushed TMDB facts
/// and pushed media-server genres. Pushed facts are keyed by the source URL and forgotten when another item opens, like the
/// picture side does with its hints.
@MainActor
public final class AudioContentFactsProvider {
    private let inputs: any AudioContentFactsInputs
    private let storedFacts: (FlayerMediaInfo) -> PosterContentFacts?
    private var serverGenres: (url: URL?, kind: AudioContentKind)?
    private var pushedFacts: (url: URL?, facts: PosterContentFacts)?

    public init(inputs: any AudioContentFactsInputs, storedFacts: @escaping (FlayerMediaInfo) -> PosterContentFacts? = { _ in nil }) {
        self.inputs = inputs
        self.storedFacts = storedFacts
    }

    /// Genres of a media-server item, for the item with this source URL.
    public func noteMediaServerGenres(_ names: [String], media url: URL?) {
        serverGenres = (url, AudioContentKindTable.kind(genreNames: names))
    }

    /// TMDB facts known from a match made just now, for the item with this source URL.
    public func notePosterFacts(_ facts: PosterContentFacts, media url: URL?) {
        pushedFacts = (url, facts)
    }

    /// The facts of the open item, nil when nothing is open. `channelCount` is 0 until the layout is known.
    public func current() async -> AudioContentFacts? {
        guard let media = inputs.contentMedia else { return nil }
        let params = await inputs.contentAudioParams()
        let layout = AudioContentFacts.layout(mpvChannels: params?.channels, count: params?.count ?? media.audioChannels)
        let url = media.sourceURL
        if serverGenres != nil, serverGenres?.url != url { serverGenres = nil }
        if pushedFacts != nil, pushedFacts?.url != url { pushedFacts = nil }

        var kind = AudioContentKind.unknown
        var source = AudioContentKindSource.none
        if let server = serverGenres?.kind, server != .unknown {
            kind = server; source = .mediaServer
        } else if let facts = pushedFacts?.facts ?? storedFacts(media) {
            kind = AudioContentKindTable.kind(of: facts); source = .tmdb
        }
        if kind == .unknown, media.isAudioOnly { kind = .music; source = .audioOnly }
        let online = url.map { !$0.isFileURL } ?? false
        return AudioContentFacts(channelCount: layout?.channelCount ?? 0, layoutName: layout?.name, kind: kind, kindSource: source,
                                 isLive: inputs.contentLive != nil, isOnlineVideo: online && !media.isAudioOnly,
                                 isAudioOnly: media.isAudioOnly, sampleRate: params?.sampleRate ?? 48000)
    }
}
