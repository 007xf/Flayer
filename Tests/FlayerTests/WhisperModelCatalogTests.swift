import CryptoKit
import Foundation
import Testing
@testable import Flayer

/// The catalogue of downloadable Whisper models, the provisioning decision and the user-visible text of the download feature.
/// No test touches the network, a real model folder or the real home folder.
@Suite("Whisper model catalogue and provisioning")
struct WhisperModelCatalogTests {
    // MARK: Catalogue

    @Test func theCatalogueConstantsAreWellFormed() throws {
        let hex = try NSRegularExpression(pattern: "^[0-9a-f]{64}$")
        var names = Set<String>()
        var ids = Set<String>()
        var hashes = Set<String>()
        let allowedRepositories: Set<String> = [
            "ggerganov/whisper.cpp", "ggml-org/whisper-vad",
            "kotoba-tech/kotoba-whisper-v2.0-ggml", "kotoba-tech/kotoba-whisper-bilingual-v1.0-ggml",
            "distil-whisper/distil-large-v3-ggml", "distil-whisper/distil-large-v3.5-ggml",
        ]
        #expect(WhisperModelCatalog.allowedRepositoryPrefixes == Set(allowedRepositories.map { "https://huggingface.co/\($0)/resolve/main/" }))
        for entry in WhisperModelCatalog.allFiles {
            #expect(hex.firstMatch(in: entry.sha256, range: NSRange(entry.sha256.startIndex..., in: entry.sha256)) != nil, "\(entry.fileName): sha256")
            #expect(entry.url.scheme == "https", "\(entry.fileName): https")
            #expect(WhisperModelCatalog.isAllowedDownloadHost(entry.url), "\(entry.fileName): host")
            let expectedRemoteName = entry.fileName == "ggml-distil-large-v3.5.bin" ? "ggml-model.bin" : entry.fileName
            #expect(entry.remoteFileName == expectedRemoteName, "\(entry.fileName): the publisher's path ends with the remote filename")
            #expect(allowedRepositories.contains(entry.repository))
            #expect(entry.url.absoluteString == "https://huggingface.co/\(entry.repository)/resolve/main/\(expectedRemoteName)")
            #expect(entry.fileName.hasSuffix(".bin") && !entry.fileName.contains("/"), "\(entry.fileName): a plain file name")
            #expect(entry.bytes > 0)
            #expect(names.insert(entry.fileName).inserted, "\(entry.fileName): unique")
            #expect(ids.insert(entry.id).inserted, "\(entry.id): unique")
            #expect(hashes.insert(entry.sha256).inserted, "\(entry.fileName): unique hash")
            #expect(!entry.displayName.isEmpty && !entry.hint.isEmpty)
        }
        for entry in WhisperModelCatalog.entries {
            #expect(entry.url.host == "huggingface.co")
            #expect(entry.kind == .speech)
            #expect(((1 << 20)...(8 << 30) as ClosedRange<Int64>).contains(entry.bytes))
        }
        #expect(WhisperModelCatalog.vad.url.absoluteString == "https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v5.1.2.bin")
        #expect(WhisperModelCatalog.vad.kind == .vad)
    }

    @Test func theCatalogueHasTheSpecifiedFilesInTheOwnersOrder() {
        #expect(WhisperModelCatalog.entries.map(\.fileName) == [
            "ggml-small-q5_1.bin", "ggml-large-v3-turbo-q5_0.bin", "ggml-large-v3-turbo-q8_0.bin", "ggml-large-v3-turbo.bin",
            "ggml-medium-q5_0.bin", "ggml-base-q5_1.bin", "ggml-tiny-q5_1.bin",
            "ggml-large-v3-q5_0.bin", "ggml-large-v3.bin", "ggml-large-v2-q5_0.bin", "ggml-medium-q8_0.bin", "ggml-medium.bin",
            "ggml-small-q8_0.bin", "ggml-small.bin", "ggml-base-q8_0.bin", "ggml-tiny-q8_0.bin",
            "ggml-kotoba-whisper-v2.0-q5_0.bin", "ggml-kotoba-whisper-v2.0.bin", "ggml-kotoba-whisper-bilingual-v1.0-q5_0.bin",
            "ggml-distil-large-v3.bin", "ggml-distil-large-v3.5.bin"])
        #expect(WhisperModelCatalog.entries.map(\.bytes) == [
            190_085_487, 574_041_195, 874_188_075, 1_624_555_275, 539_212_467, 59_707_625, 32_152_673,
            1_081_140_203, 3_095_033_483, 1_080_732_091, 823_369_779, 1_533_763_059, 264_464_607, 487_601_967, 81_768_585, 43_537_433,
            537_819_875, 1_519_521_155, 537_819_875, 1_519_521_155, 1_519_521_155])
        #expect(WhisperModelCatalog.vad.bytes == 885_098)
        #expect(WhisperModelCatalog.entries[0].sha256 == "ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb")
        #expect(WhisperModelCatalog.entries[1].sha256 == "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2")
        #expect(WhisperModelCatalog.vad.sha256 == "29940d98d42b91fbd05ce489f3ecf7c72f0a42f027e4875919a28fb4c04ea2cf")
        #expect(WhisperModelCatalog.vadEntries.map(\.fileName) == ["ggml-silero-v5.1.2.bin", "ggml-silero-v6.2.0.bin"])
        #expect(WhisperModelCatalog.vadEntries.map(\.bytes) == [885_098, 885_098])
        #expect(WhisperModelCatalog.vadEntries.last?.sha256 == "2aa269b785eeb53a82983a20501ddf7c1d9c48e33ab63a41391ac6c9f7fb6987")
    }

    @Test func groupsCarryPublisherLicenceLanguagesAndOnlyKnownDTWPresets() throws {
        let groups = WhisperModelCatalog.groups(for: WhisperModelCatalog.allFiles)
        #expect(groups.map(\.group) == [.recommended, .general, .japanese, .english, .addOn])
        #expect(groups.flatMap(\.entries) == WhisperModelCatalog.allFiles)
        let official = try #require(WhisperModelCatalog.entry(forFileName: "ggml-large-v3-q5_0.bin"))
        #expect(official.publisher == "ggerganov" && official.licenceIdentifier == "mit" && official.languages == .multilingual)
        #expect(official.dtwPreset == "large.v3")
        let japanese = try #require(WhisperModelCatalog.entry(forFileName: "ggml-kotoba-whisper-v2.0.bin"))
        #expect(japanese.publisher == "Kotoba Technologies" && japanese.licenceIdentifier == "apache-2.0" && japanese.languages == .specific(["ja"]))
        let bilingual = try #require(WhisperModelCatalog.entry(forFileName: "ggml-kotoba-whisper-bilingual-v1.0-q5_0.bin"))
        #expect(bilingual.languages == .specific(["ja", "en"]))
        let english = try #require(WhisperModelCatalog.entry(forFileName: "ggml-distil-large-v3.5.bin"))
        #expect(english.publisher == "Hugging Face" && english.licenceIdentifier == "mit" && english.languages == .specific(["en"]))
        let addOns = try #require(groups.last?.entries)
        #expect(addOns.allSatisfy { $0.kind == .vad && $0.licenceIdentifier == "mit" && $0.languages == .independent })
        #expect(groups.filter { [.japanese, .english, .addOn].contains($0.group) }.flatMap(\.entries).allSatisfy { $0.dtwPreset == nil })
    }

    @Test func onlySmallIsRecommendedAndLargeTurboCarriesNoBadge() {
        #expect(WhisperModelCatalog.entries.filter(\.isRecommended).map(\.fileName) == ["ggml-small-q5_1.bin"])
        #expect(WhisperModelCatalog.recommended.fileName == "ggml-small-q5_1.bin")
        #expect(WhisperModelCatalog.entries[1].isRecommended == false)
        #expect(WhisperModelCatalog.entry(forFileName: "ggml-tiny-q5_1.bin")?.id == "ggml-tiny-q5_1")
        #expect(WhisperModelCatalog.entry(forFileName: WhisperModelLayout.vadModelName)?.kind == .vad)
        #expect(WhisperModelCatalog.entry(forFileName: "my-own.bin") == nil)
    }

    @Test func theSizeGoesThroughTheApplicationsByteFormatting() {
        for bytes: Int64 in [885_098, 190_085_487, 1_624_555_275] {
            #expect(WhisperModelCatalog.sizeText(bytes) == FlayerFileFacts.size(bytes))
        }
        FlayerL10n.$override.withValue(.en) {
            #expect(WhisperModelCatalog.sizeText(190_085_487) == "190.1 MB")
            #expect(WhisperModelCatalog.sizeText(1_624_555_275) == "1.62 GB")
        }
    }

    @Test func downloadHostsAreOnlyHuggingFace() {
        func allowed(_ text: String) -> Bool { WhisperModelCatalog.isAllowedDownloadHost(URL(string: text)!) }
        #expect(allowed("https://huggingface.co/ggerganov/whisper.cpp/resolve/main/x.bin"))
        #expect(allowed("https://cdn-lfs.huggingface.co/repos/x"))
        #expect(allowed("https://cas-bridge.xethub.hf.co/xet-bridge-us/abc"))
        #expect(allowed("https://CDN-LFS.HuggingFace.co/x"))
        #expect(!allowed("http://huggingface.co/x"))
        #expect(!allowed("https://evil.example/x"))
        #expect(!allowed("https://huggingface.co.evil.example/x"))
        #expect(!allowed("https://evilhuggingface.co/x"))
        #expect(!allowed("https://nothf.co/x"))
        #expect(!allowed("https://hf.co/x"))
        #expect(!allowed("https://huggingface.co:8443/x"))
        #expect(!allowed("https://user:pass@huggingface.co/x"))
        #expect(!allowed("ftp://huggingface.co/x"))
    }

    // MARK: Layout

    @Test func theVADFileNameIsTheOfficialOneAndTheLegacyNameStillCounts() throws {
        #expect(WhisperModelLayout.vadModelName == "ggml-silero-v5.1.2.bin")
        #expect(WhisperModelLayout.legacyVADModelName == "silero-vad-16k.bin")
        #expect(WhisperModelLayout.isVADModelFile("silero-vad-16k.bin") && WhisperModelLayout.isVADModelFile("ggml-silero-v5.1.2.bin"))
        #expect(WhisperModelLayout.isVADModelFile("ggml-silero-v6.2.0.bin"))
        #expect(!WhisperModelLayout.isSpeechModelFile("silero-vad-16k.bin"))
        #expect(WhisperModelLayout.isSpeechModelFile("ggml-small-q5_1.bin"))
        #expect(!WhisperModelLayout.isSpeechModelFile("ggml-small-q5_1.bin.partial"))
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Flayer-VADLayout-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(WhisperModelLayout.existingVADModel(in: folder) == nil)
        let fixture = Data("lmgg".utf8) + Data(count: 100_000)
        try fixture.write(to: folder.appendingPathComponent("silero-vad-16k.bin"))
        #expect(WhisperModelLayout.existingVADModel(in: folder)?.lastPathComponent == "silero-vad-16k.bin")
        try fixture.write(to: folder.appendingPathComponent("ggml-silero-v5.1.2.bin"))
        #expect(WhisperModelLayout.existingVADModel(in: folder)?.lastPathComponent == "ggml-silero-v5.1.2.bin")
        try fixture.write(to: folder.appendingPathComponent("ggml-silero-v6.2.0.bin"))
        #expect(WhisperModelLayout.existingVADModel(in: folder)?.lastPathComponent == "ggml-silero-v6.2.0.bin")
    }

    // MARK: Provisioning decision

    private static let folder = URL(fileURLWithPath: "/tmp/flayer-models-fixture", isDirectory: true)
    private static func file(_ name: String, _ bytes: Int64 = 100) -> WhisperFolderFile { WhisperFolderFile(name: name, bytes: bytes) }
    private static func decide(_ names: [String], chosen: String? = nil, offerVAD: Bool = true, outside: Set<String> = []) -> WhisperProvisioningDecision {
        WhisperProvisioning.decide(folder: folder, files: names.map { file($0) },
                                   chosen: chosen.map { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : folder.appendingPathComponent($0) },
                                   chosenExists: { outside.contains($0.path) },
                                   resolveVAD: { _ in WhisperModelLayout.vadModelNames.first(where: names.contains).map { folder.appendingPathComponent($0) } },
                                   offerVAD: offerVAD)
    }

    @Test func anEmptyFolderAsksForTheRecommendedModelAndTheVADModel() {
        guard case .download(let requirement) = Self.decide([]) else { Issue.record("expected a download"); return }
        #expect(requirement.needsModel && requirement.needsVAD)
        #expect(requirement.choices == Array(WhisperModelCatalog.entries.prefix(8)))
        #expect(requirement.preselected?.fileName == "ggml-small-q5_1.bin")
        #expect(requirement.readyModel == nil && requirement.existingVAD == nil)
        #expect(requirement.folder == Self.folder)
    }

    @Test func aChosenModelAndAVADModelThatArePresentAreReady() {
        let decision = Self.decide(["ggml-small-q5_1.bin", "ggml-silero-v5.1.2.bin"], chosen: "ggml-small-q5_1.bin")
        #expect(decision == .ready(model: Self.folder.appendingPathComponent("ggml-small-q5_1.bin"), vad: Self.folder.appendingPathComponent("ggml-silero-v5.1.2.bin")))
    }

    @Test func theLegacyVADFileCountsAsTheVADModel() {
        let decision = Self.decide(["ggml-base-q5_1.bin", "silero-vad-16k.bin"], chosen: "ggml-base-q5_1.bin")
        #expect(decision == .ready(model: Self.folder.appendingPathComponent("ggml-base-q5_1.bin"), vad: Self.folder.appendingPathComponent("silero-vad-16k.bin")))
        // The official file wins when both are there.
        let both = Self.decide(["ggml-base-q5_1.bin", "silero-vad-16k.bin", "ggml-silero-v5.1.2.bin"], chosen: "ggml-base-q5_1.bin")
        #expect(both == .ready(model: Self.folder.appendingPathComponent("ggml-base-q5_1.bin"), vad: Self.folder.appendingPathComponent("ggml-silero-v5.1.2.bin")))
    }

    @Test func aMissingVADModelAloneIsOfferedAndCanBeDeclined() {
        guard case .download(let requirement) = Self.decide(["ggml-small-q5_1.bin"], chosen: "ggml-small-q5_1.bin") else { Issue.record("expected a download"); return }
        #expect(!requirement.needsModel && requirement.needsVAD)
        #expect(requirement.readyModel == Self.folder.appendingPathComponent("ggml-small-q5_1.bin"))
        #expect(requirement.choices.isEmpty)
        // The person declined the VAD model before: the run is ready without it.
        let declined = Self.decide(["ggml-small-q5_1.bin"], chosen: "ggml-small-q5_1.bin", offerVAD: false)
        #expect(declined == .ready(model: Self.folder.appendingPathComponent("ggml-small-q5_1.bin"), vad: nil))
    }

    @Test func aChosenModelThatIsMissingPreselectsItsCatalogueEntry() {
        guard case .download(let requirement) = Self.decide(["ggml-base-q5_1.bin", "ggml-silero-v5.1.2.bin"], chosen: "ggml-medium-q5_0.bin") else { Issue.record("expected a download"); return }
        #expect(requirement.needsModel)
        #expect(requirement.preselected?.fileName == "ggml-medium-q5_0.bin")
        #expect(!requirement.needsVAD)
        #expect(requirement.existingVAD == Self.folder.appendingPathComponent("ggml-silero-v5.1.2.bin"))
        // A file of the person's own that is gone falls back to the recommended model.
        guard case .download(let other) = Self.decide([], chosen: "my-finetune.bin") else { Issue.record("expected a download"); return }
        #expect(other.preselected?.fileName == "ggml-small-q5_1.bin")
    }

    @Test func withoutAChoiceAnyModelInTheFolderIsUsedCatalogueOrderFirst() {
        let decision = Self.decide(["zzz-mine.bin", "ggml-tiny-q5_1.bin", "ggml-medium-q5_0.bin", "ggml-silero-v5.1.2.bin"])
        #expect(decision == .ready(model: Self.folder.appendingPathComponent("ggml-medium-q5_0.bin"), vad: Self.folder.appendingPathComponent("ggml-silero-v5.1.2.bin")))
        let own = Self.decide(["b-mine.bin", "a-mine.bin", "silero-vad-16k.bin"])
        #expect(own == .ready(model: Self.folder.appendingPathComponent("a-mine.bin"), vad: Self.folder.appendingPathComponent("silero-vad-16k.bin")))
    }

    @Test func vadFilesAndPartialDownloadsAreNotSpeechModels() {
        guard case .download(let requirement) = Self.decide(["silero-vad-16k.bin", "ggml-small-q5_1.bin.partial", "notes.txt"]) else { Issue.record("expected a download"); return }
        #expect(requirement.needsModel)
        #expect(!requirement.needsVAD, "the legacy VAD file is the VAD model")
    }

    @Test func aChosenFileOutsideTheFolderIsJudgedByItsOwnExistence() {
        let outside = "/Volumes/Models/ggml-custom.bin"
        let present = Self.decide(["ggml-silero-v5.1.2.bin"], chosen: outside, outside: [outside])
        #expect(present == .ready(model: URL(fileURLWithPath: outside), vad: Self.folder.appendingPathComponent("ggml-silero-v5.1.2.bin")))
        guard case .download = Self.decide(["ggml-silero-v5.1.2.bin"], chosen: outside) else { Issue.record("a missing outside file needs a download"); return }
    }

    @Test func theManualDownloadOffersWhatTheFolderLacks() {
        let none = WhisperProvisioning.manualRequirement(folder: Self.folder, files: [], existingVAD: nil)
        #expect(none?.needsModel == true && none?.choices == WhisperModelCatalog.entries && none?.needsVAD == true)
        #expect(none?.preselected?.fileName == "ggml-small-q5_1.bin")
        let withSmall = WhisperProvisioning.manualRequirement(folder: Self.folder, files: [Self.file("ggml-small-q5_1.bin"), Self.file("silero-vad-16k.bin")],
                                                              existingVAD: Self.folder.appendingPathComponent("silero-vad-16k.bin"))
        #expect(withSmall?.choices.map(\.fileName) == WhisperModelCatalog.entries.dropFirst().map(\.fileName))
        #expect(withSmall?.preselected?.fileName == "ggml-large-v3-turbo-q5_0.bin")
        #expect(withSmall?.needsVAD == false)
        let everything = WhisperModelCatalog.entries.map { Self.file($0.fileName) } + [Self.file(WhisperModelLayout.vadModelName)]
        #expect(WhisperProvisioning.manualRequirement(folder: Self.folder, files: everything, existingVAD: Self.folder.appendingPathComponent(WhisperModelLayout.vadModelName)) == nil)
        let vadOnly = WhisperProvisioning.manualRequirement(folder: Self.folder, files: WhisperModelCatalog.entries.map { Self.file($0.fileName) }, existingVAD: nil)
        #expect(vadOnly?.needsModel == false && vadOnly?.needsVAD == true)
    }

    @Test func theFolderListingReadsNamesAndSizes() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-ModelListing-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(count: 1234).write(to: folder.appendingPathComponent("ggml-base-q5_1.bin"))
        let files = WhisperProvisioning.files(in: folder)
        #expect(files == [WhisperFolderFile(name: "ggml-base-q5_1.bin", bytes: 1234)])
        #expect(WhisperProvisioning.files(in: folder.appendingPathComponent("missing")).isEmpty)
    }

    // MARK: Speed meter and progress

    @Test func theSpeedMeterAveragesOverItsWindow() {
        var meter = WhisperSpeedMeter(window: 4)
        #expect(meter.bytesPerSecond == 0)
        meter.add(time: 0, bytes: 0)
        #expect(meter.bytesPerSecond == 0)
        meter.add(time: 1, bytes: 1_000_000)
        meter.add(time: 2, bytes: 3_000_000)
        #expect(meter.bytesPerSecond == 1_500_000)
        // The first samples fall out of the window: a stall shows.
        meter.add(time: 7, bytes: 3_000_000)
        meter.add(time: 9, bytes: 3_000_000)
        #expect(meter.bytesPerSecond == 0)
    }

    @Test func progressKnowsItsFractionAndTimeLeft() {
        let progress = WhisperDownloadProgress(receivedBytes: 50, expectedBytes: 200, bytesPerSecond: 10)
        #expect(progress.fraction == 0.25)
        #expect(progress.secondsRemaining == 15)
        #expect(WhisperDownloadProgress(receivedBytes: 0, expectedBytes: 200, bytesPerSecond: 0).secondsRemaining == nil)
        #expect(WhisperDownloadProgress(receivedBytes: 300, expectedBytes: 200, bytesPerSecond: 10).fraction == 1)
        #expect(WhisperDownloadProgress(receivedBytes: 5, expectedBytes: 0, bytesPerSecond: 1).fraction == 0)
    }

    // MARK: Strings

    /// Every Chinese literal of the feature's files has a value in all nine tables; the value of a language that does not write Han
    /// has none, and its placeholders are the English ones.
    @Test func everyNewStringIsInAllNineTables() throws {
        let files = ["Sources/Flayer/Subtitles/WhisperModelCatalog.swift", "Sources/Flayer/Subtitles/WhisperModelDownloader.swift",
                     "Sources/Flayer/Subtitles/WhisperModelStore.swift", "Sources/Flayer/Subtitles/WhisperModelProvisioning.swift",
                     "Sources/Flayer/Subtitles/Translation/WhisperCLITranscriber.swift",
                     "Sources/Flayer/Flayer/Panels/WhisperModelDownloadDialog.swift", "Sources/Flayer/Flayer/Settings/WhisperModelsSettingsSection.swift"]
        var keys = Set<String>()
        for path in files {
            let text = try String(contentsOf: FlayerLocalizationTests.root.appendingPathComponent(path), encoding: .utf8)
            for literal in SwiftLiteralScanner.literals(in: text) where FlayerLocalizationTests.hasCJK(literal.key) && literal.wrappedInFL { keys.insert(literal.context.map { literal.key + "|" + $0 } ?? literal.key) }
        }
        #expect(keys.count >= 40, "the scanner found the feature's strings")
        let english = FlayerL10n.table(for: .en)
        for language in FlayerL10n.Language.allCases where !language.usesSourceText {
            let table = FlayerL10n.table(for: language)
            for key in keys.sorted() {
                guard let value = table[key], !value.isEmpty else { Issue.record("\(language.rawValue): no value for \(key)"); continue }
                if language != .zhHant && language != .ja { #expect(!FlayerLocalizationTests.hasCJK(value), "\(language.rawValue): Chinese left in the value for \(key)") }
                #expect(FlayerLocalizationTests.specifiers(key) == FlayerLocalizationTests.specifiers(value), "\(language.rawValue): placeholders of \(key)")
                #expect(FlayerL10n.placeholderCount(value) == FlayerL10n.placeholderCount(english[key] ?? ""), "\(language.rawValue): placeholder count of \(key)")
            }
        }
    }

    @Test func theCatalogueTextsAreTranslatedInEveryLanguage() {
        for language in FlayerL10n.Language.allCases {
            FlayerL10n.$override.withValue(language) {
                for entry in WhisperModelCatalog.allFiles {
                    #expect(!entry.displayName.isEmpty && !entry.hint.isEmpty)
                    if ![.zhHans, .zhHant, .ja].contains(language) {
                        #expect(!FlayerLocalizationTests.hasCJK(entry.displayName), "\(language.rawValue) \(entry.fileName) name: \(entry.displayName)")
                        #expect(!FlayerLocalizationTests.hasCJK(entry.hint), "\(language.rawValue) \(entry.fileName) hint: \(entry.hint)")
                    }
                }
            }
        }
        FlayerL10n.$override.withValue(.en) {
            #expect(WhisperModelCatalog.recommended.displayName == "small (quantized)")
            #expect(WhisperModelCatalog.entries[1].displayName == "large-v3-turbo (quantized q5_0)")
        }
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(WhisperModelCatalog.recommended.displayName == "small 量化版")
            #expect(WhisperModelCatalog.vad.displayName == "语音检测模型")
        }
    }
}
