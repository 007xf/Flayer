import AppKit
import Combine
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// The consent dialog's view model against a scripted downloader, the 已下载模型 list model, the VAD arguments and the one fallback run
/// of `WhisperCLITranscriber`. No window is opened, no model is downloaded, no real folder is read.
@Suite("Whisper model dialog, settings list and VAD", .serialized)
struct WhisperModelDialogAndSettingsTests {
    // MARK: Scripted downloader

    private final class Scripted: WhisperModelDownloading, @unchecked Sendable {
        enum Step { case succeed, fail(WhisperDownloadError), hold }
        private let lock = NSLock()
        private var steps: [String: [Step]]
        private var started: [String] = []
        private var cancellations = 0
        private var callWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
        var calls: [String] { lock.withLock { started } }
        var cancelCount: Int { lock.withLock { cancellations } }
        private var held: CheckedContinuation<URL, Error>?
        private var cancelRequested = false
        let folder: URL

        init(folder: URL, steps: [String: [Step]] = [:]) { self.folder = folder; self.steps = steps }

        func download(_ entry: WhisperModelEntry, progress: @escaping @Sendable (WhisperDownloadProgress) -> Void) async throws -> URL {
            let (step, waiters): (Step, [CheckedContinuation<Void, Never>]) = lock.withLock {
                started.append(entry.fileName)
                cancelRequested = false
                let step: Step = steps[entry.fileName]?.isEmpty == false ? steps[entry.fileName]!.removeFirst() : .succeed
                return (step, callWaiters.removeValue(forKey: entry.fileName) ?? [])
            }
            progress(WhisperDownloadProgress(receivedBytes: entry.bytes / 2, expectedBytes: entry.bytes, bytesPerSecond: 1_000_000))
            for waiter in waiters { waiter.resume() }
            switch step {
            case .succeed: return folder.appendingPathComponent(entry.fileName)
            case .fail(let error): throw error
            case .hold:
                return try await withCheckedThrowingContinuation { continuation in
                    lock.lock()
                    if cancelRequested { lock.unlock(); continuation.resume(throwing: WhisperDownloadError.cancelled); return }
                    held = continuation
                    lock.unlock()
                }
            }
        }

        func waitForCall(_ name: String) async {
            await withCheckedContinuation { continuation in
                let alreadyStarted = lock.withLock {
                    guard !started.contains(name) else { return true }
                    callWaiters[name, default: []].append(continuation)
                    return false
                }
                if alreadyStarted { continuation.resume() }
            }
        }

        func cancel() {
            lock.lock(); cancellations += 1; cancelRequested = true; let continuation = held; held = nil; lock.unlock()
            continuation?.resume(throwing: WhisperDownloadError.cancelled)
        }
    }

    private static let folder = URL(fileURLWithPath: "/tmp/flayer-dialog-fixture/Models", isDirectory: true)
    private static func needsModel(vad: Bool = true, existingVAD: URL? = nil) -> WhisperDownloadRequirement {
        WhisperDownloadRequirement(folder: folder, readyModel: nil, choices: WhisperModelCatalog.entries, preselected: WhisperModelCatalog.recommended, needsVAD: vad, existingVAD: existingVAD)
    }
    private static let vadOnly = WhisperDownloadRequirement(folder: folder, readyModel: folder.appendingPathComponent("ggml-small-q5_1.bin"), choices: [], preselected: nil, needsVAD: true, existingVAD: nil)

    @MainActor private final class Outcomes { var list: [WhisperProvisionOutcome] = [] }

    @MainActor private static func model(_ requirement: WhisperDownloadRequirement, _ downloader: Scripted, _ outcomes: Outcomes) -> WhisperModelDownloadModel {
        WhisperModelDownloadModel(requirement: requirement, downloader: downloader, finish: { outcomes.list.append($0) })
    }

    // MARK: Consent state

    @MainActor @Test func nothingIsDownloadedBeforeTheClick() async {
        let downloader = Scripted(folder: Self.folder), outcomes = Outcomes()
        let model = Self.model(Self.needsModel(), downloader, outcomes)
        #expect(model.phase == .consent)
        model.selectedID = "ggml-large-v3-turbo-q5_0"
        #expect(model.selectedModel?.fileName == "ggml-large-v3-turbo-q5_0.bin")
        await Task.yield()
        #expect(downloader.calls.isEmpty && outcomes.list.isEmpty)
        model.cancel()
        #expect(outcomes.list == [.cancelled])
        #expect(downloader.calls.isEmpty)
    }

    @MainActor @Test func theConsentTextNamesSizeSourceAndFolder() {
        let model = Self.model(Self.needsModel(), Scripted(folder: Self.folder), Outcomes())
        FlayerL10n.$override.withValue(.zhHans) {
            let small = WhisperModelCatalog.sizeText(190_085_487), vad = WhisperModelCatalog.sizeText(885_098)
            #expect(model.sizeText == "\(small)，另加语音检测模型 \(vad)")
        }
        #expect(model.sourceText == "huggingface.co/ggerganov/whisper.cpp\nhuggingface.co/ggml-org/whisper-vad")
        #expect(model.folderText.hasSuffix("flayer-dialog-fixture/Models"))
        #expect(model.selectedModel?.isRecommended == true)
        model.selectedID = "ggml-medium-q5_0"
        #expect(model.selectedModel?.isRecommended == false)
        #expect(model.sizeText.contains(WhisperModelCatalog.sizeText(539_212_467)))
        let noVAD = Self.model(Self.needsModel(vad: false), Scripted(folder: Self.folder), Outcomes())
        #expect(noVAD.sizeText == WhisperModelCatalog.sizeText(190_085_487))
        #expect(noVAD.sourceText == "huggingface.co/ggerganov/whisper.cpp")
        let vadOnly = Self.model(Self.vadOnly, Scripted(folder: Self.folder), Outcomes())
        #expect(vadOnly.selectedModel == nil && vadOnly.sizeText == WhisperModelCatalog.sizeText(885_098))
        #expect(vadOnly.sourceText == "huggingface.co/ggml-org/whisper-vad")
    }

    @MainActor @Test func consentUsesTheSelectedPublishersAndLicencesAndDownloadsTheChosenAddOn() async throws {
        let vad = try #require(WhisperModelCatalog.entry(forFileName: "ggml-silero-v6.2.0.bin"))
        var requirement = Self.needsModel()
        requirement.vadEntry = vad
        let downloader = Scripted(folder: Self.folder), outcomes = Outcomes()
        let model = Self.model(requirement, downloader, outcomes)
        model.selectedID = "ggml-kotoba-whisper-v2.0"
        #expect(model.groupedChoices.map(\.group) == [.recommended, .general, .japanese, .english, .addOn])
        #expect(model.consentEntries.map(\.publisher) == ["Kotoba Technologies", "ggml-org"])
        #expect(model.licenceText == "apache-2.0\nmit")
        #expect(model.sourceText == "huggingface.co/kotoba-tech/kotoba-whisper-v2.0-ggml\nhuggingface.co/ggml-org/whisper-vad")
        #expect(model.pending.map(\.bytes) == [1_519_521_155, 885_098])
        model.start()
        await model.waitForDownload()
        #expect(downloader.calls == ["ggml-kotoba-whisper-v2.0.bin", "ggml-silero-v6.2.0.bin"])
        #expect(outcomes.list == [.ready(model: Self.folder.appendingPathComponent("ggml-kotoba-whisper-v2.0.bin"),
                                         vad: Self.folder.appendingPathComponent("ggml-silero-v6.2.0.bin"))])
    }

    // MARK: Downloading

    @MainActor @Test func theModelThenTheVADModelAreDownloadedAndTheRunCanStart() async {
        let downloader = Scripted(folder: Self.folder), outcomes = Outcomes()
        let model = Self.model(Self.needsModel(), downloader, outcomes)
        model.selectedID = "ggml-base-q5_1"
        model.start()
        #expect(model.phase == .downloading)
        await model.waitForDownload()
        #expect(downloader.calls == ["ggml-base-q5_1.bin", WhisperModelLayout.vadModelName])
        #expect(outcomes.list == [.ready(model: Self.folder.appendingPathComponent("ggml-base-q5_1.bin"), vad: Self.folder.appendingPathComponent(WhisperModelLayout.vadModelName))])
    }

    @MainActor @Test func anExistingVADModelIsHandedOnWithoutBeingFetched() async {
        let existing = Self.folder.appendingPathComponent("silero-vad-16k.bin")
        let downloader = Scripted(folder: Self.folder), outcomes = Outcomes()
        let model = Self.model(Self.needsModel(vad: false, existingVAD: existing), downloader, outcomes)
        model.start()
        await model.waitForDownload()
        #expect(downloader.calls == ["ggml-small-q5_1.bin"])
        #expect(outcomes.list == [.ready(model: Self.folder.appendingPathComponent("ggml-small-q5_1.bin"), vad: existing)])
    }

    @MainActor @Test func aVADOnlyRequirementFetchesOnlyTheVADModel() async {
        let downloader = Scripted(folder: Self.folder), outcomes = Outcomes()
        let model = Self.model(Self.vadOnly, downloader, outcomes)
        model.start()
        await model.waitForDownload()
        #expect(downloader.calls == [WhisperModelLayout.vadModelName])
        #expect(outcomes.list == [.ready(model: Self.vadOnly.readyModel!, vad: Self.folder.appendingPathComponent(WhisperModelLayout.vadModelName))])
    }

    @MainActor @Test func aFailureShowsItsStateAndRetryDownloadsAgainWithoutRepeatingFinishedFiles() async {
        let downloader = Scripted(folder: Self.folder, steps: ["ggml-small-q5_1.bin": [.fail(.checksumMismatch)], WhisperModelLayout.vadModelName: [.fail(.network)]])
        let outcomes = Outcomes()
        let model = Self.model(Self.needsModel(), downloader, outcomes)
        model.start()
        await model.waitForDownload()
        #expect(model.phase == .failed(.checksumMismatch))
        #expect(outcomes.list.isEmpty, "the dialog stays open on a failure")
        model.start()   // 重新下载
        await model.waitForDownload()
        #expect(model.phase == .failed(.network), "the model came through; the VAD model failed")
        model.start()
        await model.waitForDownload()
        #expect(downloader.calls == ["ggml-small-q5_1.bin", "ggml-small-q5_1.bin", WhisperModelLayout.vadModelName, WhisperModelLayout.vadModelName])
        #expect(outcomes.list == [.ready(model: Self.folder.appendingPathComponent("ggml-small-q5_1.bin"), vad: Self.folder.appendingPathComponent(WhisperModelLayout.vadModelName))])
    }

    @MainActor @Test func closingAfterAFailureAnswersFailedOrContinuesWithTheModelThatCameThrough() async {
        let first = Scripted(folder: Self.folder, steps: ["ggml-small-q5_1.bin": [.fail(.notEnoughSpace(needed: 2, available: 1))]]), outcomes = Outcomes()
        let model = Self.model(Self.needsModel(), first, outcomes)
        model.start()
        await model.waitForDownload()
        model.cancel()
        #expect(outcomes.list == [.failed(.notEnoughSpace(needed: 2, available: 1))])

        let second = Scripted(folder: Self.folder, steps: [WhisperModelLayout.vadModelName: [.fail(.network)]]), secondOutcomes = Outcomes()
        let other = Self.model(Self.needsModel(), second, secondOutcomes)
        other.start()
        await other.waitForDownload()
        other.cancel()
        #expect(secondOutcomes.list == [.ready(model: Self.folder.appendingPathComponent("ggml-small-q5_1.bin"), vad: nil)])
    }

    @MainActor @Test func cancellingARunningDownloadStopsItAndAnswersCancelled() async {
        let downloader = Scripted(folder: Self.folder, steps: ["ggml-small-q5_1.bin": [.hold]]), outcomes = Outcomes()
        let model = Self.model(Self.needsModel(), downloader, outcomes)
        let updates = AsyncStream.makeStream(of: WhisperDownloadProgress?.self)
        let subscription = model.$progress.sink { updates.continuation.yield($0) }
        defer { subscription.cancel(); updates.continuation.finish() }
        model.start()
        await downloader.waitForCall("ggml-small-q5_1.bin")
        for await progress in updates.stream where (progress?.receivedBytes ?? 0) > 0 { break }
        model.cancel()
        await model.waitForDownload()
        #expect(downloader.cancelCount >= 1)
        #expect(outcomes.list == [.cancelled])
        model.cancel()   // a second press changes nothing
        #expect(outcomes.list == [.cancelled])
    }

    @MainActor @Test func cancellingWhileTheVADModelLoadsContinuesWithoutIt() async {
        let downloader = Scripted(folder: Self.folder, steps: [WhisperModelLayout.vadModelName: [.hold]]), outcomes = Outcomes()
        let model = Self.model(Self.needsModel(), downloader, outcomes)
        model.start()
        await downloader.waitForCall(WhisperModelLayout.vadModelName)
        model.cancel()
        await model.waitForDownload()
        #expect(outcomes.list == [.ready(model: Self.folder.appendingPathComponent("ggml-small-q5_1.bin"), vad: nil)])
    }

    @MainActor @Test func theWindowClosingStopsTheDownloadAndAnswersNothingTwice() async {
        let downloader = Scripted(folder: Self.folder, steps: ["ggml-small-q5_1.bin": [.hold]]), outcomes = Outcomes()
        let model = Self.model(Self.needsModel(), downloader, outcomes)
        model.start()
        await downloader.waitForCall("ggml-small-q5_1.bin")
        model.abort()
        await model.waitForDownload()
        #expect(downloader.cancelCount >= 1)
        #expect(outcomes.list.isEmpty)
    }

    @MainActor @Test func theProgressLineShowsReceivedTotalSpeedAndTimeLeft() {
        FlayerL10n.$override.withValue(.en) {
            let line = WhisperModelDownloadModel.progressText(WhisperDownloadProgress(receivedBytes: 110_000_000, expectedBytes: 190_000_000, bytesPerSecond: 8_000_000))
            #expect(line == "110 MB / 190 MB · 8 MB/s · Less than 1 min left")
            let start = WhisperModelDownloadModel.progressText(WhisperDownloadProgress(receivedBytes: 0, expectedBytes: 190_000_000, bytesPerSecond: 0))
            #expect(start == "Zero KB / 190 MB" || start.hasSuffix("/ 190 MB"), "no speed and no time before the first bytes: \(start)")
        }
    }

    @MainActor private static func pageHeight(_ phase: WhisperModelDownloadModel.Phase) -> CGFloat {
        let model = Self.model(Self.needsModel(), Scripted(folder: Self.folder), Outcomes())
        model.showForSnapshot(phase: phase, progress: WhisperDownloadProgress(receivedBytes: 1, expectedBytes: 2, bytesPerSecond: 1), current: WhisperModelCatalog.recommended)
        return FlayerDialog.hostingView(width: FlayerMetrics.dialogWidth, content: WhisperModelDownloadView(model: model)).fittingSize.height
    }

    /// The dialog is as tall as the page it shows: only the consent page with the model list is tall, and the progress and failure
    /// pages (which lie over each other, so a failed run does not change the height) do not carry its blank space.
    @MainActor @Test func theDialogIsAsTallAsItsPageAndOnlyTheModelListPageIsTall() {
        for language in FlayerL10n.Language.allCases {
            FlayerL10n.$override.withValue(language) {
                let consent = Self.pageHeight(.consent)
                let progress = Self.pageHeight(.downloading)
                let checksum = Self.pageHeight(.failed(.checksumMismatch))
                let space = Self.pageHeight(.failed(.notEnoughSpace(needed: 1_624_555_275, available: 999)))
                #expect(progress == checksum && progress == space, "\(language.rawValue): progress and failure pages are one height (\(progress), \(checksum), \(space))")
                #expect(consent - progress >= 150, "\(language.rawValue): the list page is taller than the progress page by the list (\(consent) against \(progress))")
            }
        }
    }

    /// Between a page's last line and the buttons there is the same room on every page, and no margin twice.
    @MainActor @Test func theButtonsStandAsFarBelowTheProgressAsBelowTheList() async throws {
        func gap(_ phase: WhisperModelDownloadModel.Phase) async throws -> CGFloat {
            let model = Self.model(Self.needsModel(), Scripted(folder: Self.folder), Outcomes())
            model.showForSnapshot(phase: phase, progress: WhisperDownloadProgress(receivedBytes: 1, expectedBytes: 2, bytesPerSecond: 1), current: WhisperModelCatalog.recommended)
            let stage = await RoomPageStage(WhisperModelDownloadView(model: model).frame(width: FlayerMetrics.dialogWidth), size: CGSize(width: 800, height: 1000))
            defer { stage.close() }
            let buttons = try #require(stage.frames["dialog.buttons"]), page = try #require(stage.frames["whisper.page"])
            return buttons.minY - page.maxY
        }
        let consent = try await gap(.consent)
        #expect(consent > 0)
        #expect(try await gap(.downloading) == consent)
        #expect(try await gap(.failed(.checksumMismatch)) == consent)
    }

    /// The list opens with the selected row in view: the scroll target is the selected id, for the first, a middle and the last row.
    @MainActor @Test func theListOpensScrolledToTheSelectedRow() {
        let model = Self.model(Self.needsModel(), Scripted(folder: Self.folder), Outcomes())
        let ids = model.selectableIDs
        #expect(ids.count >= 3)
        for id in [ids[0], ids[ids.count / 2], ids[ids.count - 1]] {
            model.selectedID = id
            #expect(WhisperModelGroupedList.initialScrollTarget(model: model, scrolledToEnd: false) == id)
        }
        #expect(WhisperModelGroupedList.initialScrollTarget(model: model, scrolledToEnd: true) == nil, "the end-of-list snapshot keeps its own position")
    }

    // MARK: Settings list

    private static func files(_ names: [(String, Int64)]) -> [WhisperFolderFile] { names.map { WhisperFolderFile(name: $0.0, bytes: $0.1) } }

    @Test func theListUsesCatalogueNamesThenFileNamesThenTheVADModel() {
        let rows = WhisperModelListing.rows(folder: Self.folder, files: Self.files([
            (WhisperModelLayout.vadModelName, 885_098), ("zeta.bin", 5), ("ggml-large-v3-turbo-q5_0.bin", 574_041_195), ("alpha.bin", 7),
            ("ggml-small-q5_1.bin", 190_085_487), ("ggml-small-q5_1.bin.partial", 10), ("readme.txt", 1), ("silero-vad-16k.bin", 3_000_000)]))
        #expect(rows.map(\.fileName) == ["ggml-small-q5_1.bin", "ggml-large-v3-turbo-q5_0.bin", "alpha.bin", "zeta.bin", WhisperModelLayout.vadModelName, "silero-vad-16k.bin"])
        FlayerL10n.$override.withValue(.en) {
            #expect(rows.map(\.displayName) == ["small (quantized)", "large-v3-turbo (quantized q5_0)", "alpha.bin", "zeta.bin", "Voice detection model", "Voice detection model"])
        }
        #expect(rows[0].isRecommended && !rows[1].isRecommended && rows[0].isInCatalogue && !rows[2].isInCatalogue)
        #expect(rows[4].isVAD && rows[5].isVAD && !rows[2].isVAD)
        #expect(rows[0].sizeText == WhisperModelCatalog.sizeText(190_085_487))
    }

    @MainActor @Test func deleteIsRefusedWhileATranscriptionUsesTheModel() {
        let usage = WhisperModelUsage()
        var removed: [URL] = []
        let model = WhisperModelListModel(folder: Self.folder, usage: usage, listFiles: { _ in Self.files([("ggml-small-q5_1.bin", 1), ("ggml-base-q5_1.bin", 2)]) },
                                          removeFile: { removed.append($0) })
        #expect(model.rows.map(\.fileName) == ["ggml-small-q5_1.bin", "ggml-base-q5_1.bin"])
        let small = model.rows[0]
        let token = usage.begin([small.url])
        #expect(model.isInUse(small) && !model.isInUse(model.rows[1]))
        #expect(model.delete(small) == .inUse)
        #expect(removed.isEmpty)
        #expect(model.message != nil)
        usage.end(token)
        #expect(!model.isInUse(small))
        #expect(model.delete(small) == .deleted)
        #expect(removed == [small.url])
        #expect(model.message == nil)
    }

    @MainActor @Test func aFailedDeleteIsReportedAndTheListIsRefreshed() {
        struct Boom: Error {}
        let model = WhisperModelListModel(folder: Self.folder, usage: WhisperModelUsage(), listFiles: { _ in Self.files([("ggml-small-q5_1.bin", 1)]) }, removeFile: { _ in throw Boom() })
        #expect(model.delete(model.rows[0]) == .failed)
        #expect(model.message != nil)
    }

    @MainActor @Test func deletingARealFileRemovesItFromTheFolderAndTheList() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-ModelDelete-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(count: 10).write(to: folder.appendingPathComponent("ggml-tiny-q5_1.bin"))
        try Data(count: 10).write(to: folder.appendingPathComponent("mine.bin"))
        let model = WhisperModelListModel(folder: folder, usage: WhisperModelUsage())
        #expect(model.rows.map(\.fileName) == ["ggml-tiny-q5_1.bin", "mine.bin"])
        #expect(model.delete(model.rows[1]) == .deleted)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("mine.bin").path))
        #expect(model.rows.map(\.fileName) == ["ggml-tiny-q5_1.bin"])
        // A file added from outside shows up on refresh; an empty folder is an empty list.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("ggml-tiny-q5_1.bin"))
        model.refresh()
        #expect(model.rows.isEmpty)
    }

    @Test func theUsageRegistryCountsOverlappingRunsAndStandardisesPaths() {
        let usage = WhisperModelUsage()
        let url = URL(fileURLWithPath: "/tmp/models/../models/a.bin")
        let one = usage.begin([url]), two = usage.begin([url])
        #expect(usage.isInUse(URL(fileURLWithPath: "/tmp/models/a.bin")))
        usage.end(one)
        #expect(usage.isInUse(url))
        usage.end(two)
        #expect(!usage.isInUse(url))
    }

    // MARK: VAD arguments

    @Test func theArgumentsGetTheVADOptionsOnlyWithAModelFile() {
        let plain = WhisperCLITranscriber.arguments(modelPath: "/m/ggml-small-q5_1.bin", audioPath: "/t/a.wav", language: "en", outputBase: "/t/out", useGPU: true, vadModelPath: nil)
        #expect(plain == ["--model", "/m/ggml-small-q5_1.bin", "--file", "/t/a.wav", "--language", "en", "--output-srt", "--output-file", "/t/out", "--suppress-nst"])
        let withVAD = WhisperCLITranscriber.arguments(modelPath: "/m/ggml-small-q5_1.bin", audioPath: "/t/a.wav", language: "en", outputBase: "/t/out", useGPU: true, vadModelPath: "/m/ggml-silero-v5.1.2.bin")
        let tuning = ["--vad-speech-pad-ms", "200", "--vad-min-silence-duration-ms", "400",
                      "--vad-min-speech-duration-ms", "150", "--vad-threshold", "0.4", "--vad-max-speech-duration-s", "30"]
        #expect(withVAD == plain + ["--vad", "--vad-model", "/m/ggml-silero-v5.1.2.bin"] + tuning)
        let cpu = WhisperCLITranscriber.arguments(modelPath: "/m/x.bin", audioPath: "/t/a.wav", language: "auto", outputBase: "/t/out", useGPU: false, vadModelPath: "/m/v.bin")
        #expect(cpu.contains("--no-gpu") && Array(cpu.suffix(3 + tuning.count)) == ["--vad", "--vad-model", "/m/v.bin"] + tuning)
    }

    @Test func aRunIsRepeatedWithoutVADOnlyWhenWhisperRejectedTheOptions() {
        func rejected(_ status: Int32, _ text: String, output: Bool = false) -> Bool {
            WhisperCLITranscriber.vadWasRejected(status: status, standardError: Data(text.utf8), outputExists: output)
        }
        #expect(rejected(0, "error: unknown argument: --vad\nusage: whisper-cli [options] file0.wav"))
        #expect(rejected(1, "whisper-cli: unrecognized option '--vad-model'"))
        #expect(rejected(1, "error: failed to load VAD model from /m/silero-vad-16k.bin"))
        #expect(rejected(0, "usage: whisper-cli [options] file0.wav"))
        #expect(!rejected(0, "usage: whisper-cli ...", output: true))
        #expect(!rejected(0, "whisper_init_from_file: loading model", output: false))
        #expect(!rejected(1, "ggml_metal_init: out of memory"), "another failure is not retried")
        #expect(!rejected(0, ""))
    }

    @Test func aRejectedVADRunSaysWhetherTheOptionOrTheFileWasTheCause() {
        func why(_ status: Int32, _ text: String, output: Bool = false) -> WhisperCLITranscriber.VADRejection? {
            WhisperCLITranscriber.vadRejection(status: status, standardError: Data(text.utf8), outputExists: output)
        }
        #expect(why(0, "error: unknown argument: --vad\nusage: whisper-cli [options] file0.wav") == .optionUnknown)
        #expect(why(1, "whisper-cli: unrecognized option '--vad-model'") == .optionUnknown)
        #expect(why(0, "usage: whisper-cli [options] file0.wav") == .optionUnknown)
        // The option is known but the file cannot be used: the note must not blame the program.
        #expect(why(1, "error: failed to load VAD model from /m/ggml-silero-v5.1.2.bin") == .modelUnusable)
        #expect(why(1, "ggml_metal_init: out of memory") == nil)
        #expect(why(0, "") == nil)
        FlayerL10n.$override.withValue(.en) {
            #expect(FL("这台 Mac 上的 whisper-cli 不支持语音检测，这次转写没有使用语音检测。") != FL("语音检测模型无法使用，这次转写没有使用语音检测。请在“设置 › 扩展”中删除它，下次转写时会再次询问是否下载。"))
        }
    }

    // MARK: VAD in a run (fake whisper-cli and ffmpeg scripts)

    private struct Kit {
        let root: URL
        let model: URL
        let ffmpeg: URL
        let whisper: URL
        let log: URL
        let media: URL

        func writeVAD(name: String = WhisperModelLayout.vadModelName, in folder: URL? = nil) throws -> URL {
            let url = (folder ?? model.deletingLastPathComponent()).appendingPathComponent(name)
            try (Data("lmgg".utf8) + Data(count: 100_000)).write(to: url)
            return url
        }

        func transcriber(vad: WhisperVADSelection = .automatic, managedFolder: URL? = nil, ffmpeg: URL? = nil) -> WhisperCLITranscriber {
            let resolver = WhisperVADResolver(managedFolder: managedFolder, discoveredFolders: [], bundledFolder: nil)
            return WhisperCLITranscriber(modelURL: model, executableURL: whisper, ffmpegURL: ffmpeg ?? self.ffmpeg,
                                         vad: vad, vadResolver: resolver, scratchDirectory: root,
                                         ffprobeURL: root.appendingPathComponent("missing-ffprobe"))
        }
    }

    private static func kit(whisper body: String) throws -> Kit {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Flayer-FakeWhisper-" + UUID().uuidString, isDirectory: true)
        let models = root.appendingPathComponent("Models", isDirectory: true)
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        let model = models.appendingPathComponent("ggml-small-q5_1.bin")
        try Data(count: 16).write(to: model)
        let ffmpeg = root.appendingPathComponent("ffmpeg"), whisper = root.appendingPathComponent("whisper-cli"), log = root.appendingPathComponent("runs.log")
        try "#!/bin/sh\nwhile [ \"$1\" != -i ]; do shift; done\ninput=$2\nfor last; do :; done\n/bin/cp \"$input\" \"$last\"\n".write(to: ffmpeg, atomically: true, encoding: .utf8)
        // Advertise the older SRT output so the capability query is distinct from an actual recognition run.
        try "#!/bin/sh\nif [ \"$1\" = --help ]; then echo --output-srt >&2; exit 0; fi\necho \"$*\" >> '\(log.path)'\n\(body)\n"
            .write(to: whisper, atomically: true, encoding: .utf8)
        for script in [ffmpeg, whisper] { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path) }
        let media = root.appendingPathComponent("clip.wav")
        // One 16-bit sample in a mono, 16 kHz PCM WAV.
        try Data([
            0x52, 0x49, 0x46, 0x46, 38, 0, 0, 0, 0x57, 0x41, 0x56, 0x45,
            0x66, 0x6d, 0x74, 0x20, 16, 0, 0, 0, 1, 0, 1, 0,
            0x80, 0x3e, 0, 0, 0x00, 0x7d, 0, 0, 2, 0, 16, 0,
            0x64, 0x61, 0x74, 0x61, 2, 0, 0, 0, 0, 0
        ]).write(to: media)
        return Kit(root: root, model: model, ffmpeg: ffmpeg, whisper: whisper, log: log, media: media)
    }

    /// Writes `<output-file>.srt` with one cue, as whisper-cli does.
    private static let writesSRT = """
    out=""
    prev=""
    for a in "$@"; do
      if [ "$prev" = "--output-file" ]; then out="$a"; fi
      prev="$a"
    done
    printf '1\\n00:00:00,000 --> 00:00:01,500\\nHello world\\n' > "$out.srt"
    """

    private static func runs(_ kit: Kit) -> [String] {
        ((try? String(contentsOf: kit.log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    @Test func aPresentVADModelIsPassedToWhisper() async throws {
        let kit = try Self.kit(whisper: Self.writesSRT)
        defer { try? FileManager.default.removeItem(at: kit.root) }
        let vad = try kit.writeVAD()
        let transcriber = kit.transcriber()
        #expect(transcriber.resolvedVADModelURL == vad)
        let cues = try await transcriber.transcribe(mediaURL: kit.media, language: "en", progress: nil)
        #expect(cues.map(\.text) == ["Hello world"])
        let runs = Self.runs(kit)
        #expect(runs.count == 1 && runs[0].contains("--vad --vad-model \(vad.path)"))
        #expect(transcriber.lastNote == nil)
        #expect(transcriber.lastRunSummary?.vadRequested == true)
        #expect(transcriber.lastRunSummary?.vadRan == false)
    }

    @Test func preparedWAVGoesStraightToWhisper() async throws {
        let kit = try Self.kit(whisper: Self.writesSRT)
        defer { try? FileManager.default.removeItem(at: kit.root) }
        let missingFFmpeg = kit.root.appendingPathComponent("missing-ffmpeg")
        let transcriber: AITranscriber = kit.transcriber(ffmpeg: missingFFmpeg)
        let cues = try await transcriber.transcribe(audioURL: kit.media, language: "en", progress: nil)
        #expect(cues.map(\.text) == ["Hello world"])
        #expect(Self.runs(kit).count == 1)
        #expect(Self.runs(kit).first?.contains("--file \(kit.media.path)") == true)
    }

    @Test func theLegacyVADFileIsPassedToo() async throws {
        let kit = try Self.kit(whisper: Self.writesSRT)
        defer { try? FileManager.default.removeItem(at: kit.root) }
        let legacy = try kit.writeVAD(name: "silero-vad-16k.bin")
        let transcriber = kit.transcriber()
        _ = try await transcriber.transcribe(mediaURL: kit.media, language: "en", progress: nil)
        #expect(Self.runs(kit).first?.contains("--vad-model \(legacy.path)") == true)
    }

    @Test func automaticRunnerPassesAValidVADFromTheInjectedManagedFolder() async throws {
        let kit = try Self.kit(whisper: Self.writesSRT)
        defer { try? FileManager.default.removeItem(at: kit.root) }
        let managed = kit.root.appendingPathComponent("Managed Models", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        let vad = try kit.writeVAD(name: "ggml-silero-v6.2.0.bin", in: managed)
        let transcriber = kit.transcriber(managedFolder: managed)
        #expect(transcriber.resolvedVADModelURL == vad)
        _ = try await transcriber.transcribe(audioURL: kit.media, language: "en", progress: nil)
        #expect(Self.runs(kit).count == 1)
        #expect(Self.runs(kit).first?.contains("--vad-model \(vad.path)") == true)
    }

    @Test func withoutAVADFileOrWhenDisabledNoVADOptionIsPassed() async throws {
        let kit = try Self.kit(whisper: Self.writesSRT)
        defer { try? FileManager.default.removeItem(at: kit.root) }
        let none = kit.transcriber()
        #expect(none.resolvedVADModelURL == nil)
        _ = try await none.transcribe(mediaURL: kit.media, language: "en", progress: nil)
        _ = try kit.writeVAD()
        let disabled = kit.transcriber(vad: .disabled)
        _ = try await disabled.transcribe(mediaURL: kit.media, language: "en", progress: nil)
        let explicit = kit.transcriber(vad: .file(kit.root.appendingPathComponent("absent-vad.bin")))
        #expect(explicit.resolvedVADModelURL == nil)
        let runs = Self.runs(kit)
        #expect(runs.count == 2 && runs.allSatisfy { !$0.contains("--vad") })
    }

    @Test func aWhisperThatRejectsTheVADOptionsIsRunOnceMoreWithoutThemAndTheNoteSaysSo() async throws {
        // An older build: prints the usage text for an option it does not know and exits 0 without an output file.
        let body = """
        for a in "$@"; do
          if [ "$a" = "--vad" ]; then echo "error: unknown argument: --vad" >&2; echo "usage: whisper-cli [options] file0.wav" >&2; exit 0; fi
        done
        \(Self.writesSRT)
        """
        let kit = try Self.kit(whisper: body)
        defer { try? FileManager.default.removeItem(at: kit.root) }
        _ = try kit.writeVAD()
        let transcriber = kit.transcriber()
        let cues = try await FlayerL10n.$override.withValue(.zhHans) { try await transcriber.transcribe(mediaURL: kit.media, language: "en", progress: nil) }
        #expect(cues.count == 1)
        let runs = Self.runs(kit)
        #expect(runs.count == 2, "exactly one repeat")
        #expect(runs[0].contains("--vad") && !runs[1].contains("--vad"))
        #expect(transcriber.lastNote == "这台 Mac 上的 whisper-cli 不支持语音检测，这次转写没有使用语音检测。")
        #expect(transcriber.lastRunSummary?.vadRequested == true)
        #expect(transcriber.lastRunSummary?.vadRan == false)
        // The next run starts without a stale note.
        let clean = try Self.kit(whisper: Self.writesSRT)
        defer { try? FileManager.default.removeItem(at: clean.root) }
        let again = clean.transcriber()
        _ = try await again.transcribe(mediaURL: clean.media, language: "en", progress: nil)
        #expect(again.lastNote == nil)
    }

    @Test func aFailureThatIsNotAboutVADIsNotRepeated() async throws {
        let kit = try Self.kit(whisper: "echo 'ggml_metal_init: out of memory' >&2\nexit 3")
        defer { try? FileManager.default.removeItem(at: kit.root) }
        _ = try kit.writeVAD()
        let transcriber = kit.transcriber()
        await #expect(throws: AITranscriberError.self) { try await transcriber.transcribe(mediaURL: kit.media, language: "en", progress: nil) }
        #expect(Self.runs(kit).count == 1)
        #expect(transcriber.lastNote == nil)
    }

    @Test func theModelsOfARunAreInUseWhileItRunsAndFreeAfterwards() async throws {
        let kit = try Self.kit(whisper: Self.writesSRT)
        defer { try? FileManager.default.removeItem(at: kit.root) }
        let vad = try kit.writeVAD()
        let transcriber = kit.transcriber()
        await #expect(throws: CancellationError.self) {
            try await transcriber.transcribe(audioURL: kit.media, language: "en", progress: { fraction in
                guard fraction == 0 else { return }
                #expect(WhisperModelUsage.shared.isInUse(kit.model))
                #expect(WhisperModelUsage.shared.isInUse(vad))
                transcriber.cancel()
            })
        }
        #expect(!WhisperModelUsage.shared.isInUse(kit.model) && !WhisperModelUsage.shared.isInUse(vad))
    }
}
