import Foundation
import Testing
@testable import Flayer

/// The data locator, the file checks, the provider's decision and the surround recipes: everything about the surround
/// provider that needs no libmpv. Files are made in a scratch folder; nothing outside it is read.
enum SurroundFixtures {
    /// A folder of the shape the locator expects. `sofa`: the SOFA file's bytes; `hrir`: speaker name -> WAV bytes.
    @discardableResult
    static func makeData(in root: URL, sofa: [UInt8]? = nil, hrir: [String: [UInt8]] = [:]) throws -> URL {
        let data = root.appendingPathComponent("AudioData", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        if let sofa { try Data(sofa).write(to: AudioDataLocator.sofaFile(in: data)) }
        if !hrir.isEmpty {
            let folder = AudioDataLocator.hrirDirectory(in: data)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (name, bytes) in hrir { try Data(bytes).write(to: AudioDataLocator.speakerFile(name, in: folder)) }
        }
        return data
    }

    static let goodSOFA: [UInt8] = AudioDataValidation.hdf5Signature + Array(repeating: 0, count: 64)

    /// A WAV header (and `data` as the data chunk) with the given channels and rate; `listFirst` puts a LIST chunk in front of `fmt `; a `formatTag`
    /// other than 1 (PCM) makes a file that passes the header checks and that no decoder can open.
    static func wav(channels: Int = 2, rate: Int = 48000, listFirst: Bool = false, formatTag: Int = 1, data: [UInt8] = Array(repeating: 0, count: 16)) -> [UInt8] {
        func le32(_ v: Int) -> [UInt8] { [UInt8(v & 255), UInt8((v >> 8) & 255), UInt8((v >> 16) & 255), UInt8((v >> 24) & 255)] }
        func le16(_ v: Int) -> [UInt8] { [UInt8(v & 255), UInt8((v >> 8) & 255)] }
        var body: [UInt8] = Array("WAVE".utf8)
        if listFirst { body += Array("LIST".utf8) + le32(5) + [1, 2, 3, 4, 5, 0] }   // odd size: one pad byte
        body += Array("fmt ".utf8) + le32(16) + le16(formatTag) + le16(channels) + le32(rate) + le32(rate * channels * 2) + le16(channels * 2) + le16(16)
        body += Array("data".utf8) + le32(data.count) + data
        return Array("RIFF".utf8) + le32(body.count) + body
    }

    static var fullHRIR: [String: [UInt8]] {
        Dictionary(uniqueKeysWithValues: ["FL", "FR", "FC", "BL", "BR", "SL", "SR"].map { ($0, wav()) })
    }
}

@Suite("Audio data locator")
struct AudioDataLocatorTests {
    @Test func theEnvironmentVariableWinsOverTheBundle() throws {
        let root = try AudioTestSupport.makeFolder("locator"); defer { try? FileManager.default.removeItem(at: root) }
        let env = root.appendingPathComponent("env", isDirectory: true), bundle = root.appendingPathComponent("res", isDirectory: true)
        try FileManager.default.createDirectory(at: env, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("AudioData"), withIntermediateDirectories: true)
        let found = AudioDataLocator.directory(environment: [AudioDataLocator.environmentVariable: env.path], resourceURL: bundle)
        #expect(found?.path == env.path)
    }

    @Test func withoutTheVariableTheBundlesAudioDataFolderIsUsed() throws {
        let root = try AudioTestSupport.makeFolder("locator"); defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appendingPathComponent("res", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("AudioData"), withIntermediateDirectories: true)
        #expect(AudioDataLocator.directory(environment: [:], resourceURL: bundle)?.lastPathComponent == "AudioData")
        #expect(AudioDataLocator.directory(environment: [AudioDataLocator.environmentVariable: "  "], resourceURL: bundle)?.lastPathComponent == "AudioData",
                "a blank variable counts as unset")
    }

    @Test func aVariableThatNamesNoFolderGivesNothingNotTheBundle() throws {
        let root = try AudioTestSupport.makeFolder("locator"); defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appendingPathComponent("res", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("AudioData"), withIntermediateDirectories: true)
        let file = root.appendingPathComponent("a-file"); try Data([1]).write(to: file)
        #expect(AudioDataLocator.directory(environment: [AudioDataLocator.environmentVariable: root.appendingPathComponent("missing").path], resourceURL: bundle) == nil)
        #expect(AudioDataLocator.directory(environment: [AudioDataLocator.environmentVariable: file.path], resourceURL: bundle) == nil, "a file is not a folder")
    }

    @Test func nothingWhenThereIsNoVariableAndNoBundleFolder() throws {
        let root = try AudioTestSupport.makeFolder("locator"); defer { try? FileManager.default.removeItem(at: root) }
        #expect(AudioDataLocator.directory(environment: [:], resourceURL: nil) == nil)
        #expect(AudioDataLocator.directory(environment: [:], resourceURL: root) == nil)
    }

    @Test func theFileNamesAreTheOnesTheDataRecordPins() {
        #expect(AudioDataLocator.environmentVariable == "FLAYER_AUDIO_DATA_DIR")
        #expect(AudioDataLocator.sofaFileName == "SADIE-II-D1-KU100-48k-subset.sofa")
        let dir = URL(fileURLWithPath: "/x/AudioData")
        #expect(AudioDataLocator.sofaFile(in: dir).path == "/x/AudioData/SADIE-II-D1-KU100-48k-subset.sofa")
        #expect(AudioDataLocator.speakerFile("FL", in: AudioDataLocator.hrirDirectory(in: dir)).path == "/x/AudioData/hrir/FL.wav")
    }
}

@Suite("Audio data validation")
struct AudioDataValidationTests {
    private func write(_ bytes: [UInt8], in folder: URL, _ name: String = "f") throws -> URL {
        let url = folder.appendingPathComponent(name); try Data(bytes).write(to: url); return url
    }

    @Test func aSOFAFileMustExistBeReadableAndStartLikeHDF5() throws {
        let folder = try AudioTestSupport.makeFolder("validate"); defer { try? FileManager.default.removeItem(at: folder) }
        #expect(AudioDataValidation.isSOFAFile(try write(SurroundFixtures.goodSOFA, in: folder, "good")))
        #expect(!AudioDataValidation.isSOFAFile(try write(Array("not a sofa file at all".utf8), in: folder, "text")))
        #expect(!AudioDataValidation.isSOFAFile(try write([0x89, 0x48, 0x44], in: folder, "short")))
        #expect(!AudioDataValidation.isSOFAFile(try write([], in: folder, "empty")))
        #expect(!AudioDataValidation.isSOFAFile(folder.appendingPathComponent("missing")))
        #expect(!AudioDataValidation.isSOFAFile(folder), "a folder is not a file")
        let locked = try write(SurroundFixtures.goodSOFA, in: folder, "locked")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path) }
        if !FileManager.default.isReadableFile(atPath: locked.path) { #expect(!AudioDataValidation.isSOFAFile(locked), "an unreadable file is not used") }
    }

    @Test func aWAVHeaderGivesChannelsAndRateAndSurvivesALeadingChunk() throws {
        let folder = try AudioTestSupport.makeFolder("validate"); defer { try? FileManager.default.removeItem(at: folder) }
        #expect(AudioDataValidation.wavFormat(try write(SurroundFixtures.wav(), in: folder, "a")) == .init(channels: 2, sampleRate: 48000))
        #expect(AudioDataValidation.wavFormat(try write(SurroundFixtures.wav(channels: 12, rate: 44100, listFirst: true), in: folder, "b")) == .init(channels: 12, sampleRate: 44100))
        #expect(AudioDataValidation.wavFormat(try write(Array("RIFFxxxxAVI LIST".utf8), in: folder, "c")) == nil)
        #expect(AudioDataValidation.wavFormat(try write(Array("this is not a wave file".utf8), in: folder, "d")) == nil)
        #expect(AudioDataValidation.wavFormat(try write(Array("RIFF\0\0\0\0WAVE".utf8), in: folder, "e")) == nil, "no fmt chunk")
        #expect(AudioDataValidation.wavFormat(folder.appendingPathComponent("missing")) == nil)
    }
}

@Suite("Audio surround provider decision")
struct AudioSurroundResolverTests {
    private func resolve(sofalizer: Bool, headphone: Bool, sofa: [UInt8]? = nil, hrir: [String: [UInt8]] = [:], noFolder: Bool = false) throws -> AudioSurroundResolution {
        let root = try AudioTestSupport.makeFolder("resolve"); defer { try? FileManager.default.removeItem(at: root) }
        let data = try SurroundFixtures.makeData(in: root, sofa: sofa, hrir: hrir)
        return AudioSurroundResolver.resolve(filters: .init(sofalizer: sofalizer, headphoneFallback: headphone), dataDirectory: noFolder ? nil : data)
    }

    @Test func sofalizerAndTheDataFileGiveTheFullSurround() throws {
        let result = try resolve(sofalizer: true, headphone: true, sofa: SurroundFixtures.goodSOFA)
        guard case .sofalizer(let path) = result.provider else { Issue.record("expected sofalizer, got \(result.provider)"); return }
        #expect(path.hasSuffix("/" + AudioDataLocator.sofaFileName) && result.availability == .available)
    }

    @Test func sofalizerWinsOverTheFallbackFiles() throws {
        let result = try resolve(sofalizer: true, headphone: true, sofa: SurroundFixtures.goodSOFA, hrir: SurroundFixtures.fullHRIR)
        #expect(result.availability == .available)
    }

    @Test func aMissingDataFileWithSofalizerIsUnavailableAndSaysSo() throws {
        let result = try resolve(sofalizer: true, headphone: false)
        #expect(result.provider == .unavailable && result.availability == .dataMissing && result.dataFileName == AudioDataLocator.sofaFileName)
    }

    @Test func aCorruptDataFileCountsAsMissing() throws {
        let result = try resolve(sofalizer: true, headphone: false, sofa: Array("garbage, not HDF5".utf8))
        #expect(result.provider == .unavailable && result.availability == .dataMissing)
    }

    @Test func theDataFileWithoutTheFilterIsUnavailableWithItsOwnReason() throws {
        let result = try resolve(sofalizer: false, headphone: false, sofa: SurroundFixtures.goodSOFA)
        #expect(result.provider == .unavailable && result.availability == .filterMissing && result.sofaFile != nil)
    }

    @Test func neitherFilterNorDataIsUnavailable() throws {
        #expect(try resolve(sofalizer: false, headphone: false).availability == .bothMissing)
        let noFolder = try resolve(sofalizer: true, headphone: true, noFolder: true)
        #expect(noFolder.provider == .unavailable && noFolder.availability == .dataMissing, "no data folder at all")
    }

    @Test func withoutSofalizerTheSpeakerFilesGiveTheFallback() throws {
        let result = try resolve(sofalizer: false, headphone: true, hrir: SurroundFixtures.fullHRIR)
        guard case .headphoneSpeakers(let files) = result.provider else { Issue.record("expected the fallback, got \(result.provider)"); return }
        #expect(result.availability == .fallback && Set(files.keys) == ["FL", "FR", "FC", "BL", "BR", "SL", "SR"])
        #expect(result.provider.serves(channels: 6) && result.provider.serves(channels: 8) && !result.provider.serves(channels: 2))
    }

    @Test func aSetWithoutTheSideSpeakersServesFiveOneOnly() throws {
        var files = SurroundFixtures.fullHRIR; files["SL"] = nil; files["SR"] = nil
        let result = try resolve(sofalizer: false, headphone: true, hrir: files)
        #expect(result.availability == .fallback && result.provider.serves(channels: 6) && !result.provider.serves(channels: 8))
    }

    @Test func fallbackFilesThatAreNotStereoAt48kHzAreIgnored() throws {
        var files = SurroundFixtures.fullHRIR
        files["FC"] = SurroundFixtures.wav(rate: 44100)
        files["BL"] = SurroundFixtures.wav(channels: 1)
        files["BR"] = Array("not a wav".utf8)
        let result = try resolve(sofalizer: false, headphone: true, hrir: files)
        #expect(result.provider == .unavailable, "5.1 needs FC, BL and BR, so nothing is served")
    }

    @Test func theFallbackNeedsItsFilters() throws {
        let result = try resolve(sofalizer: false, headphone: false, hrir: SurroundFixtures.fullHRIR)
        #expect(result.provider == .unavailable)
    }

    @Test func aBrokenSOFAFileStillAllowsTheFallbackWhenItsFilesAreThere() throws {
        let result = try resolve(sofalizer: true, headphone: true, sofa: Array("junk".utf8), hrir: SurroundFixtures.fullHRIR)
        #expect(result.availability == .fallback)
    }

    @Test func filtersAreReadFromTheRuntimeAndUnknownStaysUnknown() {
        #expect(AudioSurroundFilters.read { _ in nil } == nil, "no libavfilter loaded yet")
        #expect(AudioSurroundFilters.read { $0 == "sofalizer" ? false : nil } == nil, "a half answer is not an answer")
        #expect(AudioSurroundFilters.read { _ in true } == .init(sofalizer: true, headphoneFallback: true))
        #expect(AudioSurroundFilters.read { $0 == "amovie" ? false : true } == .init(sofalizer: true, headphoneFallback: false))
        #expect(AudioSurroundFilters.read { $0 == "sofalizer" ? false : true } == .init(sofalizer: false, headphoneFallback: true))
    }
}

@MainActor
@Suite("Launch surround provider")
struct LaunchSurroundProviderTests {
    private final class Lookup {
        var answer: [String: Bool]? = nil
        var calls = 0
        func callAsFunction(_ name: String) -> Bool? { calls += 1; return answer?[name] }
    }

    private func makeData(_ build: (URL) throws -> URL) throws -> (root: URL, data: URL) {
        let root = try AudioTestSupport.makeFolder("launch")
        return (root, try build(root))
    }

    @Test func nothingIsAvailableOrRememberedWhileNoLibavfilterIsLoaded() throws {
        let (root, data) = try makeData { try SurroundFixtures.makeData(in: $0, sofa: SurroundFixtures.goodSOFA) }
        defer { try? FileManager.default.removeItem(at: root) }
        let lookup = Lookup()
        let provider = LaunchSurroundProvider(lookup: { lookup($0) }, dataDirectory: { data })
        #expect(provider.provider == .unavailable)
        lookup.answer = ["sofalizer": true, "headphone": true, "amovie": true, "aresample": true]
        guard case .sofalizer = provider.provider else { Issue.record("the answer did not arrive once the filters could be asked"); return }
    }

    @Test func theStateIsDecidedOncePerLaunch() throws {
        let (root, data) = try makeData { try SurroundFixtures.makeData(in: $0, sofa: SurroundFixtures.goodSOFA) }
        defer { try? FileManager.default.removeItem(at: root) }
        let lookup = Lookup()
        lookup.answer = ["sofalizer": true, "headphone": true, "amovie": true, "aresample": true]
        let provider = LaunchSurroundProvider(lookup: { lookup($0) }, dataDirectory: { data })
        _ = provider.provider
        let calls = lookup.calls
        // Later changes of the world do not change the decision: the runtime "loses" the filter and the file goes.
        try FileManager.default.removeItem(at: AudioDataLocator.sofaFile(in: data))
        lookup.answer = ["sofalizer": false]
        for _ in 0..<5 { _ = provider.provider }
        #expect(lookup.calls == calls, "asked the runtime once")
        #expect(provider.resolution.availability == .available, "the decision stands; only the use of a file that went missing is withheld")
    }

    @Test func aRefusalGivesTheProviderUpForTheRestOfTheLaunch() throws {
        let (root, data) = try makeData { try SurroundFixtures.makeData(in: $0, sofa: SurroundFixtures.goodSOFA) }
        defer { try? FileManager.default.removeItem(at: root) }
        let lookup = Lookup()
        lookup.answer = ["sofalizer": true, "headphone": true, "amovie": true, "aresample": true]
        let provider = LaunchSurroundProvider(lookup: { lookup($0) }, dataDirectory: { data })
        #expect(provider.reportRefusal(), "something changed")
        #expect(provider.provider == .unavailable && provider.resolution.availability == .refused)
        #expect(!provider.reportRefusal(), "nothing left to give up")
    }

    @Test func theDryRunHappensOncePerGraph() async throws {
        let (root, data) = try makeData { try SurroundFixtures.makeData(in: $0, sofa: SurroundFixtures.goodSOFA) }
        defer { try? FileManager.default.removeItem(at: root) }
        let lookup = Lookup()
        lookup.answer = ["sofalizer": true, "headphone": true, "amovie": true, "aresample": true]
        var asked: [String] = []
        let provider = LaunchSurroundProvider(lookup: { lookup($0) }, dataDirectory: { data }, dryRun: { graph, _, _ in asked.append(graph); return graph.hasPrefix("ok") ? .passed : .failed })
        #expect(await provider.preflight(graph: "ok-1", channels: 6, sampleRate: 48000) == .passed)
        #expect(await provider.preflight(graph: "ok-1", channels: 6, sampleRate: 48000) == .passed)
        #expect(await provider.preflight(graph: "bad", channels: 6, sampleRate: 48000) == .failed)
        #expect(await provider.preflight(graph: "bad", channels: 6, sampleRate: 48000) == .failed)
        #expect(asked == ["ok-1", "bad"])
    }

    @Test func aDryRunThatCouldNotRunIsNotCachedAndDoesNotGiveTheProviderUp() async throws {
        let (root, data) = try makeData { try SurroundFixtures.makeData(in: $0, sofa: SurroundFixtures.goodSOFA) }
        defer { try? FileManager.default.removeItem(at: root) }
        let lookup = Lookup()
        lookup.answer = ["sofalizer": true, "headphone": true, "amovie": true, "aresample": true]
        var clock = Date(timeIntervalSince1970: 1000)
        var outcomes: [AudioSurroundPreflight.Outcome] = [.couldNotRun, .passed]
        var asked = 0
        let provider = LaunchSurroundProvider(lookup: { lookup($0) }, dataDirectory: { data },
                                              dryRun: { _, _, _ in asked += 1; return outcomes.removeFirst() }, now: { clock })
        #expect(await provider.preflight(graph: "g", channels: 6, sampleRate: 48000) == .couldNotRun)
        #expect(provider.resolution.availability != .refused, "no proof against the graph: the provider stays")
        #expect(await provider.preflight(graph: "g", channels: 6, sampleRate: 48000) == .couldNotRun, "inside the pause the helper is not asked again")
        #expect(asked == 1)
        clock = clock.addingTimeInterval(LaunchSurroundProvider.retryAfterCouldNotRun + 1)
        #expect(await provider.preflight(graph: "g", channels: 6, sampleRate: 48000) == .passed, "later it is tried again and the answer is kept")
        #expect(await provider.preflight(graph: "g", channels: 6, sampleRate: 48000) == .passed)
        #expect(asked == 2)
    }

    @Test func aFileThatWentMissingAfterTheDecisionIsNotUsedForThePlanButNotGivenUpForGood() throws {
        let (root, data) = try makeData { try SurroundFixtures.makeData(in: $0, sofa: SurroundFixtures.goodSOFA) }
        defer { try? FileManager.default.removeItem(at: root) }
        let lookup = Lookup()
        lookup.answer = ["sofalizer": true, "headphone": true, "amovie": true, "aresample": true]
        let provider = LaunchSurroundProvider(lookup: { lookup($0) }, dataDirectory: { data })
        guard case .sofalizer = provider.provider else { Issue.record("expected sofalizer"); return }
        let file = AudioDataLocator.sofaFile(in: data)
        let bytes = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: file)
        #expect(provider.provider == .unavailable, "the file is gone: no graph may name it")
        try bytes.write(to: file)
        guard case .sofalizer = provider.provider else { Issue.record("the file is back, so is the provider"); return }
        try Data("damaged".utf8).write(to: file)
        #expect(provider.provider == .unavailable, "a file that no longer starts like a SOFA is not used")
    }

    @Test func aProviderThatIsUnavailableHasNothingToGiveUp() throws {
        let lookup = Lookup()
        lookup.answer = ["sofalizer": false, "headphone": false, "amovie": true, "aresample": true]
        let provider = LaunchSurroundProvider(lookup: { lookup($0) }, dataDirectory: { nil })
        #expect(provider.provider == .unavailable && !provider.reportRefusal())
        #expect(provider.resolution.availability == .bothMissing)
    }
}

@Suite("Audio surround dry run")
struct AudioSurroundPreflightArgumentTests {
    @Test func theArgumentsRunTheGraphOnSilenceOfTheStreamsLayout() throws {
        let five = try #require(AudioSurroundPreflight.arguments(graph: "g1", channels: 6, sampleRate: 44100))
        #expect(five == ["-hide_banner", "-nostdin", "-loglevel", "error", "-f", "lavfi", "-i", "anullsrc=r=44100:cl=5.1:d=0.25", "-af", "g1", "-f", "null", "-"])
        #expect(try #require(AudioSurroundPreflight.arguments(graph: "g", channels: 8, sampleRate: 0)).contains("anullsrc=r=48000:cl=7.1:d=0.25"))
        #expect(AudioSurroundPreflight.arguments(graph: "g", channels: 2, sampleRate: 48000) == nil)
        #expect(AudioSurroundPreflight.arguments(graph: "", channels: 6, sampleRate: 48000) == nil)
    }
}

@Suite("Audio surround recipes")
struct AudioSurroundRecipeTests {
    private typealias R = AudioEffectRecipes
    private static let files = ["FL": "/d/hrir/FL.wav", "FR": "/d/hrir/FR.wav", "FC": "/d/hrir/FC.wav", "BL": "/d/hrir/BL.wav",
                                "BR": "/d/hrir/BR.wav", "SL": "/d/hrir/SL.wav", "SR": "/d/hrir/SR.wav"]

    /// Paths with a space, a comma, a colon, quotes, brackets, `=;`, a backslash and non-ASCII.
    static let awkwardPaths = ["/plain/a.sofa", "/with space/a b.sofa", "/a,b/c.sofa", "/a:b/c.sofa", "/it's/a.sofa", "/q\"uote/a.sofa", "/声音 文件/数据.sofa",
                               "/a[1]/b.sofa", "/a=b;c/d.sofa", "/back\\slash/a.sofa"]

    @Test func theSofalizerInstanceEndsInStereoAtTheContentRate() {
        for rate in [44100, 48000, 96000] {
            let graph = R.sofalizer(channels: 6, sofaPath: "/d/a.sofa", sampleRate: rate)
            #expect(graph == "sofalizer=sofa=/d/a.sofa:type=freq:gain=13.2:lfegain=-6,aformat=sample_rates=\(rate):channel_layouts=stereo")
        }
        #expect(R.sofalizer(channels: 6, sofaPath: "/d/a.sofa", sampleRate: 0) == R.sofalizer(channels: 6, sofaPath: "/d/a.sofa"), "no usable rate: no tail")
    }

    @Test(arguments: AudioSurroundRecipeTests.awkwardPaths)
    func aSofalizerPathSurvivesTheChainTextAndTheReaderThatVerifiesIt(path: String) throws {
        var chain = AudioFilterChain()
        chain.set(.sur, graph: R.sofalizer(channels: 6, sofaPath: path, sampleRate: 48000))
        let text = chain.render(base: "")
        let entry = try #require(MPVFilterList.parse(text)?.first)
        #expect(entry.label == "sur" && entry.enabled)
        #expect(entry.value == chain[.sur]?.graph, "the graph comes back byte for byte: \(text)")
        // Brackets in the path (escaped) make the entry use the byte-length form %N%, which needs no escaping at all.
        if path.contains("[") { #expect(text.hasPrefix("@sur:lavfi=%")) }
    }

    @Test func theSpeakerFallbackReadsOneStereoFilePerSpeakerAndTheCentreStandsInForTheLFE() throws {
        let five = try #require(R.headphoneSpeakers(channels: 6, files: Self.files, sampleRate: 44100))
        #expect(five == "amovie=filename=/d/hrir/FL.wav[h0];amovie=filename=/d/hrir/FR.wav[h1];amovie=filename=/d/hrir/FC.wav[h2];"
                + "amovie=filename=/d/hrir/FC.wav[h3];amovie=filename=/d/hrir/BL.wav[h4];amovie=filename=/d/hrir/BR.wav[h5];"
                + "[in]aresample=48000[a];[a][h0][h1][h2][h3][h4][h5]headphone=map=FL|FR|FC|LFE|BL|BR:hrir=stereo:gain=12.8:lfe=-6,"
                + "aformat=sample_rates=44100:channel_layouts=stereo")
        let seven = try #require(R.headphoneSpeakers(channels: 8, files: Self.files))
        #expect(seven.contains("amovie=filename=/d/hrir/SL.wav[h6];amovie=filename=/d/hrir/SR.wav[h7]"))
        #expect(seven.contains("[a][h0][h1][h2][h3][h4][h5][h6][h7]headphone=map=FL|FR|FC|LFE|BL|BR|SL|SR:hrir=stereo:gain=18.3:lfe=-6"))
        #expect(!seven.contains("aformat"), "no tail without a rate")
    }

    @Test func theSpeakerFallbackNeedsEveryFileItsLayoutUses() {
        var without = Self.files; without["BR"] = nil
        #expect(R.headphoneSpeakers(channels: 6, files: without) == nil)
        var noSides = Self.files; noSides["SL"] = nil
        #expect(R.headphoneSpeakers(channels: 6, files: noSides) != nil && R.headphoneSpeakers(channels: 8, files: noSides) == nil)
        #expect(R.headphoneSpeakers(channels: 2, files: Self.files) == nil && R.headphoneSpeakers(channels: 5, files: Self.files) == nil)
    }

    @Test(arguments: AudioSurroundRecipeTests.awkwardPaths)
    func aSpeakerFilePathSurvivesTheChainText(path: String) throws {
        var files = Self.files; files["FL"] = path
        let graph = try #require(R.headphoneSpeakers(channels: 6, files: files, sampleRate: 48000))
        var chain = AudioFilterChain()
        chain.set(.sur, graph: graph)
        let text = chain.render(base: "")
        #expect(text.hasPrefix("@sur:lavfi=%\(graph.utf8.count)%"), "pad labels need the byte-length form")
        #expect(MPVFilterList.parse(text)?.first?.value == graph)
    }

    @Test func theLFEIsBroughtInBelowUnity() {
        #expect(R.surroundLFEGainDB == -6)
        #expect(R.sofalizer(channels: 6, sofaPath: "/a.sofa").contains(":lfegain=-6"))
        #expect(R.headphoneFallback(channels: 6, hrirPath: "/a.wav")?.contains(":lfe=-6") == true)
    }

    // MARK: Rules the plan keeps (the policy decides; these use the provider of this stage)

    private static let wired = AudioDeviceFacts(deviceClass: .wiredHeadphones, transport: .builtIn, name: "Headphones", uid: "w")
    private static let speakers = AudioDeviceFacts(deviceClass: .builtInSpeakers, transport: .builtIn, name: "Speakers", uid: "s")
    private static let hdmi = AudioDeviceFacts(deviceClass: .externalSpeakers, transport: .hdmi, name: "TV", uid: "h")

    private func plan(_ channels: Int, _ device: AudioDeviceFacts, provider: AudioSurroundProvider, rate: Int = 48000,
                      _ edit: (inout AudioEffectInputs) -> Void = { _ in }) -> AudioEffectPlan {
        var i = AudioEffectInputs(content: AudioContentFacts(channelCount: channels, kind: .film, sampleRate: rate), device: device)
        i.surroundProvider = provider
        edit(&i)
        return AudioEffectPolicy.plan(i)
    }

    @Test func surroundRunsOnlyOnHeadphonesForMoreThanTwoChannelsWithAProvider() {
        let sofa = AudioSurroundProvider.sofalizer(sofaPath: "/d/a.sofa"), speakerSet = AudioSurroundProvider.headphoneSpeakers(files: Self.files)
        for provider in [sofa, speakerSet] {
            #expect(plan(6, Self.wired, provider: provider).instances[.sur] != nil && plan(8, Self.wired, provider: provider).instances[.sur] != nil)
            #expect(plan(2, Self.wired, provider: provider).instances[.sur] == nil, "stereo needs no surround")
            #expect(plan(6, Self.speakers, provider: provider).instances[.sur] == nil && plan(6, Self.hdmi, provider: provider).instances[.sur] == nil)
            #expect(plan(6, Self.wired, provider: provider) { $0.passthrough = true }.instances.isEmpty, "never in passthrough")
            #expect(plan(6, Self.wired, provider: provider) { $0.systemSpatialActive = true }.instances[.sur] == nil, "never with the system-spatial switch")
            #expect(plan(6, Self.wired, provider: provider) { $0.userChannelsAutomatic = false }.instances[.sur] == nil, "the user's own layout rules")
        }
    }

    @Test func thePerDeviceOverrideIsRespectedBothWays() {
        let sofa = AudioSurroundProvider.sofalizer(sofaPath: "/d/a.sofa")
        #expect(plan(6, Self.wired, provider: sofa) { $0.deviceSurroundOverride = false }.instances[.sur] == nil)
        #expect(plan(6, Self.wired, provider: sofa) { $0.settings.surround = false; $0.deviceSurroundOverride = true }.instances[.sur] != nil)
        #expect(plan(6, Self.speakers, provider: sofa) { $0.deviceSurroundOverride = true }.instances[.sur] == nil, "an override cannot make speakers headphones")
    }

    @Test func withoutAProviderThePlanUsesTheDialogueFirstDownmixAndSaysSo() {
        let result = plan(6, Self.wired, provider: .unavailable)
        #expect(result.instances[.sur] == nil && result.instances[.dmx] == R.downmix(channels: 6, .dialogueFirst))
        #expect(result.surround == .blocked(.noProvider))
        #expect(result.reasons.contains(.surroundUnavailable) && result.statusLine.contains("耳机环绕不可用"))
        #expect(result.statusLine.contains("对白优先的立体声"))
    }

    @Test func aFallbackThatLacksTheSideFilesStillServesFiveOneAndDownmixesSevenOne() {
        var files = Self.files; files["SL"] = nil; files["SR"] = nil
        let provider = AudioSurroundProvider.headphoneSpeakers(files: files)
        #expect(plan(6, Self.wired, provider: provider).instances[.sur] != nil)
        let seven = plan(8, Self.wired, provider: provider)
        #expect(seven.instances[.sur] == nil && seven.instances[.dmx] != nil && seven.statusLine.contains("耳机环绕不可用"))
    }

    @Test func theSurroundGraphKeepsTheContentRate() {
        let graph = plan(6, Self.wired, provider: .sofalizer(sofaPath: "/d/a.sofa"), rate: 44100).instances[.sur]
        #expect(graph?.hasSuffix(",aformat=sample_rates=44100:channel_layouts=stereo") == true)
        let speakerGraph = plan(8, Self.wired, provider: .headphoneSpeakers(files: Self.files), rate: 96000).instances[.sur]
        #expect(speakerGraph?.hasSuffix(",aformat=sample_rates=96000:channel_layouts=stereo") == true)
    }
}
