import Foundation
import Testing
@testable import Flayer

@Suite("Audio content facts: genre table")
struct AudioContentKindTableTests {
    /// (genre ids, media flag, expected kind). Animation wins over everything, documentary over music, music over film / series.
    @Test(arguments: [
        ([Int](), TMDBMediaType.movie, AudioContentKind.film), ([], .tv, .series),
        ([18, 53, 35], .movie, .film), ([10759, 18], .tv, .series),
        ([16], .movie, .animation), ([16], .tv, .animation), ([16, 10751, 14], .movie, .animation),
        ([99], .movie, .documentary), ([99, 18], .tv, .documentary),
        ([10402], .movie, .music), ([10402, 99], .movie, .documentary), ([10402, 16], .movie, .animation),
        ([99, 16], .tv, .animation), ([10402, 99, 16], .movie, .animation),
        ([10770], .movie, .film), ([10763, 10767], .tv, .series), ([10764], .tv, .series),
        ([999_999], .movie, .film), ([999_999], .tv, .series),
    ])
    func theFlagAndTheGenresGiveTheKind(ids: [Int], media: TMDBMediaType, expected: AudioContentKind) {
        #expect(AudioContentKindTable.kind(genreIDs: ids, media: media) == expected)
    }

    @Test func tvDoesNotReadTheMovieOnlyMusicGenre() {
        // 10402 is a movie genre; on the tv list it is not a genre of its own.
        #expect(AudioContentKindTable.kind(genreIDs: [10402], media: .tv) == .series)
        #expect(AudioContentKindTable.tv[10402] == nil)
    }

    @Test func withoutAFlagBothListsAreReadAndNothingMatchedIsUnknown() {
        #expect(AudioContentKindTable.kind(genreIDs: [], media: nil) == .unknown)
        #expect(AudioContentKindTable.kind(genreIDs: [18, 35], media: nil) == .unknown)
        #expect(AudioContentKindTable.kind(genreIDs: [16], media: nil) == .animation)
        #expect(AudioContentKindTable.kind(genreIDs: [99], media: nil) == .documentary)
        #expect(AudioContentKindTable.kind(genreIDs: [10402], media: nil) == .music)
        #expect(AudioContentKindTable.kind(genreIDs: [10770], media: nil) == .film)
    }

    @Test func theTablesOnlyHoldTheDecidedIDs() {
        #expect(AudioContentKindTable.movie == [16: .animation, 99: .documentary, 10402: .music, 10770: .film])
        #expect(AudioContentKindTable.tv == [16: .animation, 99: .documentary])
    }

    @Test(arguments: [
        (["Drama", "Anime"], AudioContentKind.animation), (["动画", "剧情"], .animation), (["Animation"], .animation),
        (["Documentary"], .documentary), (["纪录片"], .documentary), (["Music"], .music), (["音乐"], .music),
        (["Documentary", "Music"], .documentary), (["Music", "Animation"], .animation),
        (["Drama", "Thriller"], .unknown), ([String](), .unknown),
    ])
    func mediaServerGenreNamesFeedTheSameInput(names: [String], expected: AudioContentKind) {
        #expect(AudioContentKindTable.kind(genreNames: names) == expected)
    }
}

@Suite("Audio content facts: stored form")
struct PosterContentFactsFormTests {
    @Test func genreIDsAreReadDefensivelyFromASearchRow() {
        #expect(PosterContentFacts.genreIDs(from: [18, 53, 35]) == [18, 53, 35])
        #expect(PosterContentFacts.genreIDs(from: [18, 18, "53", 2.0, -4, true, NSNull(), "x"] as [Any]) == [18, 53, 2])
        #expect(PosterContentFacts.genreIDs(from: nil) == [] && PosterContentFacts.genreIDs(from: "18") == [] && PosterContentFacts.genreIDs(from: [Any]()) == [])
        #expect(PosterContentFacts.genreIDs(from: Array(1...200)).count == 32)
    }

    @Test func theColumnsRoundTripAndAKnownEmptyListIsNotAMissingOne() {
        let facts = PosterContentFacts(media: .tv, genreIDs: [16, 10759])
        let columns = facts.columnValues
        #expect(columns.media == "tv" && columns.genres == "16,10759")
        #expect(PosterContentFacts.fromColumns(media: columns.media, genres: columns.genres) == facts)
        let empty = PosterContentFacts(media: .movie, genreIDs: [])
        #expect(PosterContentFacts.fromColumns(media: empty.columnValues.media, genres: empty.columnValues.genres) == empty)
        #expect(PosterContentFacts.fromColumns(media: nil, genres: "16") == nil, "no flag, no facts")
        #expect(PosterContentFacts.fromColumns(media: "podcast", genres: "16") == nil)
        #expect(PosterContentFacts.fromColumns(media: "movie", genres: nil) == empty)
        #expect(PosterContentFacts.fromColumns(media: "movie", genres: "16,x,,35") == PosterContentFacts(media: .movie, genreIDs: [16, 35]))
    }
}

@Suite("Audio content facts: channel layout")
struct AudioChannelLayoutTests {
    private typealias Layout = (channelCount: Int, name: String?)
    private func same(_ a: Layout?, _ count: Int, _ name: String?) -> Bool { a?.channelCount == count && a?.name == name }

    /// (mpv `channels` string, `channel-count`, expected count, expected canonical name)
    @Test(arguments: [
        ("mono", 1, 1, "mono" as String?), ("stereo", 2, 2, "stereo"), ("5.1", 6, 6, "5.1"), ("5.1(side)", 6, 6, "5.1(side)"),
        ("5.1(back)", 6, 6, "5.1"), ("7.1", 8, 8, "7.1"), ("7.1(wide)", 8, 8, "7.1"), ("7.1(wide-side)", 8, 8, "7.1"),
        ("7.1(rear)", 8, 8, "7.1"), ("3.0", 3, 3, nil), ("4.0", 4, 4, nil), ("5.0(side)", 5, 5, nil),
        ("6.1", 7, 7, nil), ("hexagonal", 6, 6, "5.1"), ("unknown10", 10, 10, nil), ("22.2", 24, 24, nil),
        ("STEREO", 2, 2, "stereo"), (" 5.1(side) ", 6, 6, "5.1(side)"),
        // a count that disagrees with the name: the count is trusted
        ("stereo", 6, 6, "5.1"), ("5.1", 2, 2, "stereo"),
    ])
    func mpvStringAndCountGiveTheLayout(text: String, count: Int, expectedCount: Int, expectedName: String?) {
        #expect(same(AudioContentFacts.layout(mpvChannels: text, count: count), expectedCount, expectedName), "\(text) / \(count)")
    }

    @Test(arguments: [
        (1, "mono" as String?), (2, "stereo"), (3, nil), (4, nil), (5, nil), (6, "5.1"), (7, nil), (8, "7.1"), (12, nil),
    ])
    func aCountAloneIsEnoughOnTheSystemEngine(count: Int, name: String?) {
        #expect(same(AudioContentFacts.layout(mpvChannels: nil, count: count), count, name))
        #expect(same(AudioContentFacts.layout(mpvChannels: "", count: count), count, name))
        #expect(same(AudioContentFacts.layout(count: count), count, name))
    }

    @Test func aNameAloneIsEnoughWhenTheCountIsMissing() {
        #expect(same(AudioContentFacts.layout(mpvChannels: "5.1(side)", count: nil), 6, "5.1(side)"))
        #expect(same(AudioContentFacts.layout(mpvChannels: "stereo", count: nil), 2, "stereo"))
        #expect(same(AudioContentFacts.layout(mpvChannels: "6.1", count: nil), 7, nil))
        #expect(same(AudioContentFacts.layout(mpvChannels: "unknown3", count: nil), 3, nil))
    }

    @Test func noInformationIsNil() {
        #expect(AudioContentFacts.layout(mpvChannels: nil, count: nil) == nil)
        #expect(AudioContentFacts.layout(mpvChannels: "", count: 0) == nil)
        #expect(AudioContentFacts.layout(mpvChannels: "nonsense", count: nil) == nil)
        #expect(AudioContentFacts.layout(mpvChannels: nil, count: -2) == nil)
        #expect(AudioContentFacts.layout(count: 0) == nil)
    }

    @Test func countsAndLabelsAgree() {
        let all = [AudioContentFacts(channelCount: 1, layoutName: "mono"), .stereo, AudioContentFacts(channelCount: 6, layoutName: "5.1"),
                   AudioContentFacts(channelCount: 6, layoutName: "5.1(side)"), AudioContentFacts(channelCount: 8, layoutName: "7.1"),
                   AudioContentFacts(channelCount: 5)]
        #expect(all.map(\.channelCount) == [1, 2, 6, 6, 8, 5])
        #expect(all.map(\.layoutLabel) == ["1", "2", "5.1", "5.1", "7.1", "5.0"])
        #expect(all.map(\.hasLayout) == [true, true, true, true, true, true] && !AudioContentFacts(channelCount: 0).hasLayout)
    }

    @Test func anMPVAudioParamsObjectIsRead() {
        let value = MPVPropertyValue.object(["channels": .string("5.1(side)"), "channel-count": .number(6), "samplerate": .number(48000)])
        #expect(AudioParamsReading(value) == AudioParamsReading(channels: "5.1(side)", count: 6, sampleRate: 48000))
        #expect(AudioParamsReading(.object(["channel-count": .number(2)])) == AudioParamsReading(channels: nil, count: 2))
        #expect(AudioParamsReading(.null) == nil && AudioParamsReading(.object([:])) == nil)
    }
}

private func liveOnline(_ f: AudioContentFacts?) -> String { f.map { "\($0.isLive)/\($0.isOnlineVideo)" } ?? "nil" }
private func kindSource(_ f: AudioContentFacts?) -> String { f.map { "\($0.kind.rawValue)/\($0.kindSource.rawValue)" } ?? "nil" }

@MainActor
private final class FakeContentInputs: AudioContentFactsInputs {
    var contentMedia: FlayerMediaInfo?
    var contentLive: FlayerLiveState?
    var params: AudioParamsReading?
    func contentAudioParams() async -> AudioParamsReading? { params }

    func open(_ text: String, audioOnly: Bool = false, channels: Int? = nil, engine: FlayerEngineKind = .mpv) {
        contentMedia = FlayerMediaInfo(title: "t", sourceURL: URL(string: text), isLive: false, isAudioOnly: audioOnly, audioChannels: channels,
                                       engine: engine, renderer: "fake")
        contentLive = nil
    }
}

@MainActor
@Suite("Audio content facts: assembler")
struct AudioContentFactsProviderTests {
    private let file = "file:///Volumes/Media/Quiet.Salt.2020.mkv"

    @Test func nothingOpenGivesNothing() async {
        let inputs = FakeContentInputs()
        #expect((await AudioContentFactsProvider(inputs: inputs).current()) == nil)
    }

    @Test func aLocalFileWithAnMPVLayoutAndNoGenresIsUnknownKind() async {
        let inputs = FakeContentInputs()
        inputs.open(file, channels: 6)
        inputs.params = AudioParamsReading(channels: "5.1(side)", count: 6)
        let facts = (await AudioContentFactsProvider(inputs: inputs).current())
        #expect(facts == AudioContentFacts(channelCount: 6, layoutName: "5.1(side)", kind: .unknown, kindSource: .none, isLive: false, isOnlineVideo: false, isAudioOnly: false))
    }

    @Test func theSystemEngineHasOnlyACount() async {
        let inputs = FakeContentInputs()
        inputs.open(file, channels: 2, engine: .avfoundation)
        let stereo = await AudioContentFactsProvider(inputs: inputs).current()
        #expect(stereo?.channelCount == 2 && stereo?.layoutName == "stereo")
        inputs.open(file, channels: nil)
        let unknown = await AudioContentFactsProvider(inputs: inputs).current()
        #expect(unknown?.hasLayout == false)
    }

    @Test func aLayoutChangeMidStreamIsSeenOnTheNextRead() async {
        let inputs = FakeContentInputs()
        inputs.open("https://example.test/stream.m3u8", channels: 2)
        inputs.params = AudioParamsReading(channels: "stereo", count: 2)
        let provider = AudioContentFactsProvider(inputs: inputs)
        let before = await provider.current()
        #expect(before?.channelCount == 2 && before?.layoutName == "stereo")
        inputs.params = AudioParamsReading(channels: "5.1", count: 6, sampleRate: 44100)
        let after = await provider.current()
        #expect(after?.channelCount == 6 && after?.layoutName == "5.1")
        #expect(after?.sampleRate == 44100, "the rate of audio-params reaches the facts the policy reads")
        let fresh = await AudioContentFactsProvider(inputs: inputs).current()
        #expect(fresh?.sampleRate == 44100)
    }

    @Test func liveAndOnlineAreSeparateFacts() async {
        let inputs = FakeContentInputs()
        inputs.open("https://video.example.test/watch?v=1", channels: 2)
        let provider = AudioContentFactsProvider(inputs: inputs)
        #expect(liveOnline(await provider.current()) == "false/true", "video on demand is online, not live")
        inputs.contentLive = FlayerLiveState(platform: FlayerLivePlatformInfo(id: "x", displayName: "X", brandColorHex: 0), roomID: "1", roomTitle: "r")
        #expect(liveOnline(await provider.current()) == "true/true")
        inputs.open(file, channels: 2)
        #expect(liveOnline(await provider.current()) == "false/false")
        inputs.open("https://radio.example.test/live.aac", audioOnly: true, channels: 2)
        #expect((await provider.current())?.isOnlineVideo == false, "an online radio stream is not a video")
    }

    @Test func anAudioOnlyFileIsMusicUnlessAGenreSaysOtherwise() async {
        let inputs = FakeContentInputs()
        inputs.open("file:///Volumes/Media/track.flac", audioOnly: true, channels: 2)
        let provider = AudioContentFactsProvider(inputs: inputs)
        #expect(kindSource(await provider.current()) == "music/audioOnly")
        provider.noteMediaServerGenres(["Documentary"], media: inputs.contentMedia?.sourceURL)
        #expect(kindSource(await provider.current()) == "documentary/mediaServer")
    }

    @Test func storedTMDBFactsGiveTheKindAndMediaServerGenresWinOverThem() async {
        let inputs = FakeContentInputs()
        inputs.open(file, channels: 6)
        var asked = 0
        let provider = AudioContentFactsProvider(inputs: inputs, storedFacts: { _ in asked += 1; return PosterContentFacts(media: .movie, genreIDs: [18]) })
        #expect(kindSource(await provider.current()) == "film/tmdb")
        provider.noteMediaServerGenres(["Anime"], media: inputs.contentMedia?.sourceURL)
        #expect(kindSource(await provider.current()) == "animation/mediaServer")
        // server genres that decide nothing leave the TMDB answer standing
        provider.noteMediaServerGenres(["Drama"], media: inputs.contentMedia?.sourceURL)
        #expect(kindSource(await provider.current()) == "film/tmdb")
        #expect(asked >= 2)
    }

    @Test func pushedFactsBelongToTheirItemAndAreForgottenWhenAnotherOpens() async {
        let inputs = FakeContentInputs()
        inputs.open(file, channels: 2)
        let provider = AudioContentFactsProvider(inputs: inputs)
        provider.notePosterFacts(PosterContentFacts(media: .tv, genreIDs: [16]), media: inputs.contentMedia?.sourceURL)
        provider.noteMediaServerGenres(["Documentary"], media: URL(string: "file:///other.mkv"))
        #expect((await provider.current())?.kind == .animation, "genres pushed for another item are not used")
        inputs.open("file:///Volumes/Media/Next.mkv", channels: 2)
        #expect((await provider.current())?.kind == .unknown)
        inputs.open(file, channels: 2)
        #expect((await provider.current())?.kind == .unknown, "forgotten, not restored")
    }
}
