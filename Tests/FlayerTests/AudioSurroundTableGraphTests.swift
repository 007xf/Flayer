import Testing
@testable import Flayer

/// The four surround graphs of `scripts/runtime-diff-filters.json` that no other test pins as a whole. The runtime
/// comparison runs them with a path in place of the paths used here; `scripts/tests/test_compare_runtimes.py` looks for
/// each graph text in the Swift tests (a path and a sample rate count as free), so the literal strings below are what ties
/// those table entries to the application's recipe functions.
@Suite("Surround graphs of the runtime comparison table")
struct AudioSurroundTableGraphTests {
    private typealias R = AudioEffectRecipes

    private static let speakerFiles = ["FL": "/hrir/FL.wav", "FR": "/hrir/FR.wav", "FC": "/hrir/FC.wav", "BL": "/hrir/BL.wav", "BR": "/hrir/BR.wav",
                                       "SL": "/hrir/SL.wav", "SR": "/hrir/SR.wav"]

    @Test func sofalizerForEightChannelsAtTheContentRate() {
        #expect(R.sofalizer(channels: 8, sofaPath: "/data/a.sofa", sampleRate: 48000)
                == "sofalizer=sofa=/data/a.sofa:type=freq:gain=18.7:lfegain=-6,aformat=sample_rates=48000:channel_layouts=stereo")
    }

    @Test func theMultichannelHeadphoneFallbackForSixChannels() throws {
        let graph = try #require(R.headphoneFallback(channels: 6, hrirPath: "/hrir/multich6.wav", sampleRate: 48000))
        #expect(graph == "amovie=filename=/hrir/multich6.wav[h];[in]aresample=48000[a];[a][h]headphone=map=FL|FR|FC|LFE|BL|BR:hrir=multich:gain=12.8:lfe=-6,aformat=sample_rates=48000:channel_layouts=stereo")
    }

    @Test func theMultichannelHeadphoneFallbackForEightChannels() throws {
        let graph = try #require(R.headphoneFallback(channels: 8, hrirPath: "/hrir/multich8.wav", sampleRate: 48000))
        #expect(graph == "amovie=filename=/hrir/multich8.wav[h];[in]aresample=48000[a];[a][h]headphone=map=FL|FR|FC|LFE|BL|BR|SL|SR:hrir=multich:gain=18.3:lfe=-6,aformat=sample_rates=48000:channel_layouts=stereo")
    }

    @Test func thePerSpeakerHeadphoneFallbackForEightChannels() throws {
        let graph = try #require(R.headphoneSpeakers(channels: 8, files: Self.speakerFiles, sampleRate: 48000))
        #expect(graph == "amovie=filename=/hrir/FL.wav[h0];amovie=filename=/hrir/FR.wav[h1];amovie=filename=/hrir/FC.wav[h2];amovie=filename=/hrir/FC.wav[h3];amovie=filename=/hrir/BL.wav[h4];amovie=filename=/hrir/BR.wav[h5];amovie=filename=/hrir/SL.wav[h6];amovie=filename=/hrir/SR.wav[h7];[in]aresample=48000[a];[a][h0][h1][h2][h3][h4][h5][h6][h7]headphone=map=FL|FR|FC|LFE|BL|BR|SL|SR:hrir=stereo:gain=18.3:lfe=-6,aformat=sample_rates=48000:channel_layouts=stereo")
    }
}
