import Foundation
import Testing
@testable import Flayer

/// The rules and the controller of the 语音对齐字幕 window (no file is read, no media is analysed, no player is touched).
@Suite("Local subtitle sync window", .serialized)
@MainActor struct LocalSubtitleSyncPanelTests {
    typealias Rules = LocalSubtitleSyncRules

    // MARK: Offset and time text

    @Test func offsetTextNamesTheDirectionAndTheSizeToATenth() {
        #expect(Rules.offsetText(1.4) == FL("推后 \("1.4") 秒"))
        #expect(Rules.offsetText(-0.8) == FL("提前 \("0.8") 秒"))
        #expect(Rules.offsetText(12) == FL("推后 \("12.0") 秒"))
    }

    @Test func anOffsetUnderFiftyMillisecondsNeedsNoAdjustment() {
        #expect(Rules.offsetText(0.04) == FL("不需要调整"))
        #expect(Rules.offsetText(-0.04) == FL("不需要调整"))
        #expect(Rules.offsetText(0) == FL("不需要调整"))
        #expect(Rules.PreviewSummary(offsetSeconds: 0.04, correlation: 0.6, supportingRegions: 3, examples: []).isAligned)
        #expect(!Rules.PreviewSummary(offsetSeconds: 0.05, correlation: 0.6, supportingRegions: 3, examples: []).isAligned)
    }

    @Test func timecodeIsFixedWidthWithATenth() {
        #expect(Rules.timecode(0) == "00:00:00.0")
        #expect(Rules.timecode(61.25) == "00:01:01.2")
        #expect(Rules.timecode(3725.9) == "01:02:05.9")
        #expect(Rules.timecode(-1) == "--:--:--.-")
        #expect(Rules.timecode(.nan) == "--:--:--.-")
    }

    @Test func theCorrelationShowsTwoDecimals() {
        #expect(Rules.correlationText(0.62) == "0.62")
        #expect(Rules.correlationText(0.5) == "0.50")
    }

    // MARK: Subtitle files

    @Test func subtitleChoicesPutTheFilesOfTheVideosNameFirst() {
        let video = URL(fileURLWithPath: "/fixture/雾港的回声 第 3 集.mkv")  // l10n-ignore
        let names = ["晴空物语.srt", "雾港的回声 第 3 集.zh-Hans.srt", "readme.txt", "雾港的回声 第 3 集.srt", "星环战记.SRT", ".hidden.srt", "雾港的回声 第 3 集.ass"]  // l10n-ignore
        let ordered = Rules.subtitleChoices(near: video, in: names)
        #expect(ordered == ["雾港的回声 第 3 集.srt", "雾港的回声 第 3 集.zh-Hans.srt", "晴空物语.srt", "星环战记.SRT"])  // l10n-ignore
    }

    @Test func subtitleChoicesTakeTheExtensionInAnyCaseAndStopAtTwenty() {
        let video = URL(fileURLWithPath: "/fixture/时轨之门.mkv")  // l10n-ignore
        let names = (1...30).map { "a\($0).srt" } + ["B.Srt", "c.SRT"]
        let ordered = Rules.subtitleChoices(near: video, in: names)
        #expect(ordered.count == Rules.maximumChoices)
        #expect(ordered.first == "a1.srt")
        #expect(Rules.subtitleChoices(near: video, in: ["x.SRT", "y.Srt"]) == ["x.SRT", "y.Srt"])
    }

    @Test func onlyAFileOfTheVideosNameIsChosenByItself() {
        let video = URL(fileURLWithPath: "/fixture/星环战记 第 12 集.mkv")  // l10n-ignore
        #expect(Rules.preselected(["星环战记 第 12 集.srt", "别的.srt"], video: video) == "星环战记 第 12 集.srt")  // l10n-ignore
        #expect(Rules.preselected(["别的.srt"], video: video) == nil)
        #expect(Rules.preselected([], video: video) == nil)
    }

    @Test func theDefaultSaveNameAddsTheAlignedMarkAndKeepsTheExtension() {
        let name = Rules.defaultSaveName(for: URL(fileURLWithPath: "/fixture/雾港的回声 第 3 集.srt"))  // l10n-ignore
        #expect(name.hasSuffix(".srt"))
        #expect(name.contains("雾港的回声 第 3 集"))  // l10n-ignore
        #expect(name == FL("\("雾港的回声 第 3 集")（已对齐）") + ".srt")  // l10n-ignore
    }

    // MARK: Starting

    @Test func startNeedsAVideoAndASubtitleAndNoRunningAnalysis() {
        #expect(Rules.canStart(LocalSubtitleSyncFixture.noMedia) == (false, nil))
        let none = Rules.canStart(LocalSubtitleSyncFixture.noSubtitle)
        #expect(none.enabled == false)
        #expect(none.reason == FL("请先选择一份 .srt 字幕。"))
        #expect(Rules.canStart(LocalSubtitleSyncFixture.data(phase: .analyzing(long: false))) == (false, nil))
        #expect(Rules.canStart(LocalSubtitleSyncFixture.data()) == (true, nil))
    }

    @Test func onlyAPlayingLocalFileIsEligible() {
        #expect(!Rules.isEligible(nil))
        #expect(Rules.isEligible(LocalMediaTarget(url: URL(fileURLWithPath: "/fixture/a.mkv"), generation: 1)))
    }

    @Test func audioChoicesCountTheContainersTracksAndLeaveExternalFilesOut() {
        let tracks = [
            FlayerTrack(id: .init(kind: .audio, raw: "1"), title: "日语 · AAC 2.0"),  // l10n-ignore
            FlayerTrack(id: .init(kind: .subtitle, raw: "2"), title: "字幕"),  // l10n-ignore
            FlayerTrack(id: .init(kind: .audio, raw: "3"), title: "外部配音", isExternal: true),  // l10n-ignore
            FlayerTrack(id: .init(kind: .audio, raw: "4"), title: "  "),
        ]
        let choices = Rules.audioChoices(tracks)
        #expect(choices.map(\.id) == [0, 1])
        #expect(choices[0].title == "日语 · AAC 2.0")  // l10n-ignore
        #expect(choices[1].title == FL("音轨 \(2)"))
    }

    // MARK: Footer

    @Test func theFooterSaysWhatToDoOrWhatHappened() {
        #expect(Rules.footer(LocalSubtitleSyncFixture.data()).text == FL("分析需要几十秒到几分钟。"))
        #expect(Rules.footer(LocalSubtitleSyncFixture.noSubtitle).text == FL("请先选择一份 .srt 字幕。"))
        #expect(Rules.footer(LocalSubtitleSyncFixture.data(cancelled: true)).text == FL("已取消分析，字幕没有修改。"))
        #expect(Rules.footer(LocalSubtitleSyncFixture.data(phase: .analyzing(long: false))).text == FL("正在分析音频…"))
        #expect(Rules.footer(LocalSubtitleSyncFixture.data(phase: .analyzing(long: true))).text == FL("正在分析音频…（较长的视频需要几分钟）"))
        #expect(Rules.footer(LocalSubtitleSyncFixture.data(phase: .result(LocalSubtitleSyncFixture.summary))).text == FL("原字幕不会被修改。"))
        #expect(Rules.footer(LocalSubtitleSyncFixture.data(phase: .result(LocalSubtitleSyncFixture.alignedSummary))).text == FL("字幕时间已经对齐，不需要另存。"))
        func saved(_ outcome: Rules.SavedSummary.Outcome) -> String {
            Rules.footer(LocalSubtitleSyncFixture.data(phase: .saved(.init(fileName: "a.srt", outcome: outcome)))).text
        }
        #expect(saved(.loaded) == FL("已保存并载入。"))
        #expect(saved(.savedOnly) == FL("已保存。"))
        #expect(saved(.loadFailed("x")) == FL("已保存。"))
        #expect(saved(.notLoaded) == FL("已保存。正在播放的视频已更换，没有载入。"))
    }

    @Test func theAnnouncementNamesTheDirection() {
        #expect(Rules.announcement(LocalSubtitleSyncFixture.summary) == FL("分析完成：字幕整体推后 \("1.4") 秒"))
        #expect(Rules.announcement(.init(offsetSeconds: -2, correlation: 0.6, supportingRegions: 3, examples: [])) == FL("分析完成：字幕整体提前 \("2.0") 秒"))
        #expect(Rules.announcement(LocalSubtitleSyncFixture.alignedSummary) == FL("分析完成：字幕时间已经对齐"))
    }

    // MARK: Errors

    private nonisolated static let signalCases: [LocalSignalError] = [
        .localFileRequired, .sourceChanged, .decoderUnavailable, .unsupportedMedia, .invalidSubtitle,
        .insufficientSpeech, .ambiguousAlignment, .confirmNewSRT, .invalidEpisodeGroup,
    ]

    @Test(arguments: LocalSubtitleSyncPanelTests.signalCases)
    func everyKernelErrorHasATitleAndASentenceInBothStages(_ error: LocalSignalError) {
        for stage in [Rules.Stage.preview, .save] {
            let copy = Rules.errorCopy(error, stage: stage)
            #expect(!copy.title.isEmpty)
            #expect(!copy.message.isEmpty)
            let text = copy.title + copy.message
            #expect(!text.contains("/"), "no path in \(error) \(stage)")
            #expect(!text.contains("localFileRequired") && !text.contains("sourceChanged") && !text.contains("LocalSignalError"))
        }
    }

    @Test func theSameErrorReadsDifferentlyBeforeAndAfterTheSave() {
        #expect(Rules.errorCopy(LocalSignalError.sourceChanged, stage: .preview) != Rules.errorCopy(LocalSignalError.sourceChanged, stage: .save))
        #expect(Rules.errorCopy(LocalSignalError.localFileRequired, stage: .preview) != Rules.errorCopy(LocalSignalError.localFileRequired, stage: .save))
    }

    @Test func eachPreviewErrorHasItsOwnTitle() {
        let titles = [LocalSignalError.localFileRequired, .sourceChanged, .decoderUnavailable, .unsupportedMedia, .invalidSubtitle, .insufficientSpeech, .ambiguousAlignment]
            .map { Rules.errorCopy($0, stage: .preview).title }
        #expect(Set(titles).count == titles.count)
        #expect(Rules.errorCopy(LocalSignalError.ambiguousAlignment, stage: .preview).message == LocalSignalError.ambiguousAlignment.localizedDescription)
    }

    @Test func theKernelsEpisodeGroupErrorBelongsToAnotherWindowAndReadsAsAGenericFailure() {
        let copy = Rules.errorCopy(LocalSignalError.invalidEpisodeGroup, stage: .preview)
        #expect(copy.title == FL("无法分析"))
        #expect(copy.message == LocalSignalError.invalidEpisodeGroup.localizedDescription)
    }

    @Test func aFileThatExistsAlreadyIsSaidPlainly() {
        for error in [CocoaError(.fileWriteFileExists) as Error, POSIXError(.EEXIST)] {
            #expect(Rules.errorCopy(error, stage: .save).title == FL("同名文件已存在"))
        }
        let other = Rules.errorCopy(CocoaError(.fileWriteNoPermission), stage: .save)
        #expect(other.title == FL("没有保存"))
        #expect(other.message.contains(CocoaError(.fileWriteNoPermission).localizedDescription))
    }

    @Test func aLoadFailureNamesTheReason() {
        let copy = Rules.errorCopy(CocoaError(.fileNoSuchFile), stage: .load)
        #expect(copy.title.contains(CocoaError(.fileNoSuchFile).localizedDescription))
    }

    // MARK: Controller

    private let video = URL(fileURLWithPath: "/fixture/雾港的回声/雾港的回声 第 3 集.mkv")  // l10n-ignore

    /// A stand-in for the kernel that answers when the test lets it.
    private actor Gate {
        private var waiting: CheckedContinuation<Void, Never>?
        private var opened = false
        func wait() async {
            if opened { return }
            await withCheckedContinuation { waiting = $0 }
        }
        func open() { opened = true; waiting?.resume(); waiting = nil }
    }

    private final class Recorder: @unchecked Sendable {
        var played: [Double] = []
        var confirmed: [URL] = []
        var added: [(URL, UInt64)] = []
        var osd: [String] = []
        var asked: [(String, URL?)] = []
        var target: LocalMediaTarget?
        var saveTo: URL?
        var confirmError: Error?
        var addError: Error?
    }

    private func controller(_ recorder: Recorder, gate: Gate? = nil, summary: Rules.PreviewSummary = LocalSubtitleSyncFixture.summary) -> LocalSubtitleSyncController {
        let controller = LocalSubtitleSyncController(session: nil)
        controller.currentTarget = { recorder.target }
        controller.audioTracks = { [FlayerTrack(id: .init(kind: .audio, raw: "1"), title: "日语"), FlayerTrack(id: .init(kind: .audio, raw: "2"), title: "国语")] }  // l10n-ignore
        controller.listFolder = { _ in ["雾港的回声 第 3 集.srt", "别的.srt", "说明.txt"] }  // l10n-ignore
        controller.analyze = { _, _, _ in
            if let gate { await gate.wait() }
            try Task.checkCancellation()
            return LocalSubtitleSyncAnalysis(summary: summary, confirm: { url in
                if let error = recorder.confirmError { throw error }
                recorder.confirmed.append(url)
            })
        }
        controller.playAt = { recorder.played.append($0) }
        controller.showOSD = { recorder.osd.append($0) }
        controller.addTrack = { url, generation in
            if let error = recorder.addError { throw error }
            recorder.added.append((url, generation))
        }
        controller.askSaveLocation = { name, folder, done in recorder.asked.append((name, folder)); done(recorder.saveTo) }
        return controller
    }

    private func ready(_ recorder: Recorder, gate: Gate? = nil, summary: Rules.PreviewSummary = LocalSubtitleSyncFixture.summary) async -> LocalSubtitleSyncController {
        recorder.target = LocalMediaTarget(url: video, generation: 7)
        let controller = controller(recorder, gate: gate, summary: summary)
        controller.refreshTarget()
        await controller.loaded()
        return controller
    }

    @Test func aPlayingLocalVideoFillsTheFirstScreen() async {
        let recorder = Recorder()
        let controller = await ready(recorder)
        #expect(controller.data.video == "雾港的回声 第 3 集.mkv")  // l10n-ignore
        #expect(controller.data.subtitles.map(\.name) == ["雾港的回声 第 3 集.srt", "别的.srt"])  // l10n-ignore
        #expect(controller.data.selectedSubtitle == "/fixture/雾港的回声/雾港的回声 第 3 集.srt")  // l10n-ignore
        #expect(controller.data.audioTracks.count == 2 && controller.data.selectedAudio == 0)
        #expect(!controller.data.loadingSubtitles)
        #expect(Rules.canStart(controller.data).enabled)
    }

    @Test func noPlayingLocalVideoShowsTheEmptyScreen() {
        let controller = controller(Recorder())
        controller.refreshTarget()
        #expect(controller.data.video == nil)
        #expect(controller.data.subtitles.isEmpty)
        #expect(!Rules.canStart(controller.data).enabled)
    }

    @Test func aFolderWithoutAMatchingFileLeavesNothingChosen() async {
        let recorder = Recorder()
        recorder.target = LocalMediaTarget(url: video, generation: 1)
        let controller = controller(recorder)
        controller.listFolder = { _ in ["别的.srt"] }  // l10n-ignore
        controller.refreshTarget()
        await controller.loaded()
        #expect(controller.data.selectedSubtitle == nil)
        #expect(Rules.canStart(controller.data).reason == FL("请先选择一份 .srt 字幕。"))
    }

    @Test func anAnalysisShowsTheResultAndKeepsTheKernelValueOutOfTheData() async {
        let recorder = Recorder()
        let controller = await ready(recorder)
        controller.start()
        #expect(controller.data.isAnalyzing)
        await controller.finished()
        #expect(controller.data.phase == .result(LocalSubtitleSyncFixture.summary))
        #expect(controller.data.canAudition)
    }

    @Test func aKernelErrorShowsTheCopyOfTheWindowAndDismissGoesBack() async {
        let recorder = Recorder()
        let controller = await ready(recorder)
        controller.analyze = { _, _, _ in throw LocalSignalError.ambiguousAlignment }
        controller.start()
        await controller.finished()
        #expect(controller.data.phase == .failed(Rules.errorCopy(LocalSignalError.ambiguousAlignment, stage: .preview)))
        controller.dismissNotice()
        #expect(controller.data.phase == .idle)
    }

    @Test func cancellingStopsTheAnalysisAndALateAnswerChangesNothing() async {
        let recorder = Recorder()
        let gate = Gate()
        let controller = await ready(recorder, gate: gate)
        controller.start()
        controller.cancel()
        #expect(controller.data.phase == .idle)
        #expect(controller.data.cancelled)
        #expect(Rules.footer(controller.data).text == FL("已取消分析，字幕没有修改。"))
        await gate.open()
        await controller.finished()
        #expect(controller.data.phase == .idle)
        #expect(recorder.confirmed.isEmpty)
    }

    @Test func theLongWordingComesAfterThirtySecondsAndOnlyWhileAnalysing() async {
        let recorder = Recorder()
        let gate = Gate()
        let controller = await ready(recorder, gate: gate)
        controller.markLong()
        #expect(controller.data.phase == .idle)
        controller.start()
        controller.markLong()
        #expect(controller.data.phase == .analyzing(long: true))
        controller.cancel()
        await gate.open()
        await controller.finished()
    }

    @Test func anAuditionStartsASecondBeforeTheLineAndNeverBeforeZero() async {
        let recorder = Recorder()
        let early = Rules.PreviewSummary(offsetSeconds: 0.5, correlation: 0.6, supportingRegions: 3,
                                         examples: [.init(text: "你听见雾笛了吗", oldStart: 0.2, newStart: 0.7), .init(text: "灯塔", oldStart: 100, newStart: 101.4)])  // l10n-ignore
        let controller = await ready(recorder, summary: early)
        controller.start()
        await controller.finished()
        controller.audition(1)
        controller.audition(0)
        #expect(recorder.played.count == 2)
        #expect(abs(recorder.played[0] - 100.4) < 0.0001)
        #expect(recorder.played[1] == 0)
        controller.audition(5)
        #expect(recorder.played.count == 2)
    }

    @Test func anotherVideoDisablesTheAuditionAndClearsTheResultWithANotice() async {
        let recorder = Recorder()
        let controller = await ready(recorder)
        controller.start()
        await controller.finished()
        recorder.target = LocalMediaTarget(url: video, generation: 8)
        controller.refreshTarget()
        await controller.loaded()
        #expect(controller.data.phase == .idle)
        #expect(controller.data.notice == FL("正在播放的视频已更换，上次的分析结果已清除。"))
        #expect(!controller.data.canAudition)
        controller.audition(0)
        #expect(recorder.played.isEmpty)
    }

    @Test func aVideoThatChangesWhileAnalysingCancelsTheRun() async {
        let recorder = Recorder()
        let gate = Gate()
        let controller = await ready(recorder, gate: gate)
        controller.start()
        recorder.target = LocalMediaTarget(url: URL(fileURLWithPath: "/fixture/晴空物语.mkv"), generation: 9)  // l10n-ignore
        controller.refreshTarget()
        await gate.open()
        await controller.finished()
        #expect(controller.data.phase == .idle)
        #expect(controller.data.video == "晴空物语.mkv")  // l10n-ignore
        #expect(controller.data.notice != nil)
    }

    @Test func theVideoChangingToNothingShowsTheEmptyScreenWithoutANotice() async {
        let recorder = Recorder()
        let controller = await ready(recorder)
        recorder.target = nil
        controller.refreshTarget()
        #expect(controller.data.video == nil)
        #expect(controller.data.notice == nil)
    }

    @Test func savingAndLoadingWritesTheFileAndLoadsItForThePlayingVideo() async {
        let recorder = Recorder()
        let controller = await ready(recorder)
        controller.start()
        await controller.finished()
        let out = URL(fileURLWithPath: "/fixture/雾港的回声/雾港的回声 第 3 集（已对齐）.srt")  // l10n-ignore
        recorder.saveTo = out
        controller.saveAndLoad()
        await controller.loadFinished()
        #expect(recorder.confirmed == [out])
        #expect(recorder.added.count == 1 && recorder.added[0].0 == out && recorder.added[0].1 == 7)
        #expect(recorder.osd == [FL("已载入对齐后的字幕")])
        #expect(controller.data.phase == .saved(.init(fileName: out.lastPathComponent, outcome: .loaded)))
        #expect(controller.data.savedFrom == LocalSubtitleSyncFixture.summary)
        #expect(recorder.asked.first?.0 == Rules.defaultSaveName(for: URL(fileURLWithPath: controller.data.subtitles[0].id)))
        #expect(recorder.asked.first?.1 == out.deletingLastPathComponent())
    }

    @Test func savingOnlyDoesNotLoad() async {
        let recorder = Recorder()
        let controller = await ready(recorder)
        controller.start()
        await controller.finished()
        recorder.saveTo = URL(fileURLWithPath: "/fixture/x.srt")
        controller.saveAs()
        #expect(recorder.confirmed.count == 1)
        #expect(recorder.added.isEmpty)
        #expect(controller.data.phase == .saved(.init(fileName: "x.srt", outcome: .savedOnly)))
    }

    @Test func aCancelledSavePanelChangesNothing() async {
        let recorder = Recorder()
        let controller = await ready(recorder)
        controller.start()
        await controller.finished()
        recorder.saveTo = nil
        controller.saveAs()
        #expect(recorder.confirmed.isEmpty)
        #expect(controller.data.phase == .result(LocalSubtitleSyncFixture.summary))
    }

    @Test func aNameThatExistsKeepsTheResultAndSaysSo() async {
        let recorder = Recorder()
        let controller = await ready(recorder)
        controller.start()
        await controller.finished()
        recorder.saveTo = URL(fileURLWithPath: "/fixture/x.srt")
        recorder.confirmError = POSIXError(.EEXIST)
        controller.saveAs()
        #expect(controller.data.phase == .result(LocalSubtitleSyncFixture.summary))
        #expect(controller.data.notice?.hasPrefix(FL("同名文件已存在")) == true)
        #expect(!controller.data.isSaving)
        recorder.confirmError = nil
        controller.saveAs()
        #expect(recorder.confirmed.count == 1)
    }

    @Test func aVideoChangedBeforeTheSaveIsSavedButNotLoaded() async {
        let recorder = Recorder()
        let controller = await ready(recorder)
        controller.start()
        await controller.finished()
        // The player moved on, but the window has not looked yet.
        recorder.target = LocalMediaTarget(url: video, generation: 8)
        recorder.saveTo = URL(fileURLWithPath: "/fixture/x.srt")
        controller.saveAndLoad()
        #expect(recorder.confirmed.count == 1)
        #expect(recorder.added.isEmpty)
        #expect(controller.data.phase == .saved(.init(fileName: "x.srt", outcome: .notLoaded)))
    }

    @Test func aLoadFailureKeepsTheSavedFileAndSaysWhy() async {
        let recorder = Recorder()
        let controller = await ready(recorder)
        controller.start()
        await controller.finished()
        recorder.saveTo = URL(fileURLWithPath: "/fixture/x.srt")
        recorder.addError = CocoaError(.fileNoSuchFile)
        controller.saveAndLoad()
        await controller.loadFinished()
        #expect(controller.data.phase == .saved(.init(fileName: "x.srt", outcome: .loadFailed(CocoaError(.fileNoSuchFile).localizedDescription))))
        #expect(recorder.osd.isEmpty)
    }

    @Test func anOffsetUnderTheThresholdCannotBeSaved() async {
        let recorder = Recorder()
        let controller = await ready(recorder, summary: LocalSubtitleSyncFixture.alignedSummary)
        controller.start()
        await controller.finished()
        recorder.saveTo = URL(fileURLWithPath: "/fixture/x.srt")
        controller.saveAs(); controller.saveAndLoad()
        #expect(recorder.asked.isEmpty && recorder.confirmed.isEmpty)
    }

    @Test func resettingGoesBackToTheFirstScreenAndKeepsTheChosenFiles() async {
        let recorder = Recorder()
        let controller = await ready(recorder)
        controller.chooseAudio(1)
        controller.start()
        await controller.finished()
        controller.reset()
        #expect(controller.data.phase == .idle)
        #expect(controller.data.selectedAudio == 1)
        #expect(controller.data.selectedSubtitle != nil)
        #expect(controller.data.savedFrom == nil)
    }

    @Test func anotherFileChosenWithThePanelJoinsTheListAndIsSelected() async {
        let recorder = Recorder()
        let controller = await ready(recorder)
        let other = URL(fileURLWithPath: "/elsewhere/星环战记.srt")  // l10n-ignore
        controller.askSubtitleFile = { _, done in done(other) }
        controller.chooseOtherFile()
        #expect(controller.data.subtitles.first?.name == "星环战记.srt")  // l10n-ignore
        #expect(controller.data.selectedSubtitle == other.standardizedFileURL.path)
        controller.askSubtitleFile = { _, done in done(nil) }
        controller.chooseOtherFile()
        #expect(controller.data.selectedSubtitle == other.standardizedFileURL.path)
    }

    @Test func theControlsAreLockedWhileAnalysing() async {
        let recorder = Recorder()
        let gate = Gate()
        let controller = await ready(recorder, gate: gate)
        let before = controller.data.selectedSubtitle
        controller.start()
        controller.chooseSubtitle(controller.data.subtitles[1].id)
        controller.chooseAudio(1)
        #expect(controller.data.selectedSubtitle == before)
        #expect(controller.data.selectedAudio == 0)
        controller.cancel()
        await gate.open()
        await controller.finished()
    }

    // MARK: Fixtures and presenting

    @Test func theFixturesAreValuesThatReadNothing() {
        #expect(LocalSubtitleSyncFixture.noMedia.video == nil)
        #expect(LocalSubtitleSyncFixture.data().subtitles.count == 2)
        #expect(LocalSubtitleSyncFixture.summary.examples.count == 3)
        #expect(!LocalSubtitleSyncFixture.summary.isAligned)
        #expect(LocalSubtitleSyncFixture.alignedSummary.isAligned)
    }

    @Test func cancellingOrChangingVideoWhileLoadingTrackDropsStaleCompletion() async {
        let recorder = Recorder()
        let loadGate = Gate()
        let controller = await ready(recorder)
        controller.addTrack = { url, generation in
            await loadGate.wait()
            recorder.added.append((url, generation))
        }
        controller.start()
        await controller.finished()
        let out = URL(fileURLWithPath: "/fixture/雾港的回声/雾港的回声 第 3 集（已对齐）.srt") // l10n-ignore
        recorder.saveTo = out
        controller.saveAndLoad()
        #expect(controller.data.isSaving)

        // Switching to a different video while addTrack is awaiting must cancel loadTask and drop its stale completion.
        recorder.target = LocalMediaTarget(url: URL(fileURLWithPath: "/fixture/晴空物语.mkv"), generation: 9) // l10n-ignore
        controller.refreshTarget()
        await loadGate.open()
        await controller.loadFinished()

        #expect(controller.data.phase == .idle, "stale addTrack completion must not overwrite the new video's idle screen with .saved")
        #expect(!controller.data.isSaving)
        #expect(recorder.osd.isEmpty, "stale addTrack completion must not post OSD for the old video")
    }

    @Test func sameFileReopenDuringSaveAndLoadKeepsSavedResultAndRealChangeStillCancels() async {
        // Part 1: AVFoundation → mpv reopens the same file (generation changes) while addTrack is running and refreshTarget() fires mid-load.
        let recorder = Recorder()
        let controller = await ready(recorder)
        let out = URL(fileURLWithPath: "/fixture/雾港的回声/雾港的回声 第 3 集（已对齐）.srt") // l10n-ignore
        controller.addTrack = { [weak controller] url, generation in
            recorder.added.append((url, generation))
            recorder.target = LocalMediaTarget(url: self.video, generation: generation + 1)
            controller?.refreshTarget()
        }
        controller.start()
        await controller.finished()
        recorder.saveTo = out
        controller.saveAndLoad()
        await controller.loadFinished()

        #expect(controller.data.phase == .saved(.init(fileName: out.lastPathComponent, outcome: .loaded)),
                "reopening the same file with a new generation during addTrack must keep the saved confirmation")
        #expect(!controller.data.isSaving)
        #expect(controller.data.notice == nil, "same-file reopen must not show video-changed notice")
        #expect(recorder.osd == [FL("已载入对齐后的字幕")])
        // A later refreshTarget tick after load finishes must also keep the saved result.
        controller.refreshTarget()
        #expect(controller.data.phase == .saved(.init(fileName: out.lastPathComponent, outcome: .loaded)))
        #expect(controller.data.notice == nil)

        // Part 2: addTrack bumps generation right before returning, and refreshTarget() only fires afterward.
        let recorder2 = Recorder()
        let controller2 = await ready(recorder2)
        controller2.addTrack = { url, generation in
            recorder2.added.append((url, generation))
            recorder2.target = LocalMediaTarget(url: self.video, generation: generation + 1)
        }
        controller2.start()
        await controller2.finished()
        recorder2.saveTo = out
        controller2.saveAndLoad()
        await controller2.loadFinished()
        controller2.refreshTarget()
        #expect(controller2.data.phase == .saved(.init(fileName: out.lastPathComponent, outcome: .loaded)))
        #expect(controller2.data.notice == nil)

        // Part 3: Switching to a different video URL while addTrack is running must still cancel and show the video-changed notice.
        let recorder3 = Recorder()
        let gate = Gate()
        let controller3 = await ready(recorder3)
        let otherVideo = URL(fileURLWithPath: "/fixture/晴空物语.mkv") // l10n-ignore
        controller3.addTrack = { url, generation in
            await gate.wait()
            recorder3.added.append((url, generation))
        }
        controller3.start()
        await controller3.finished()
        recorder3.saveTo = out
        controller3.saveAndLoad()
        recorder3.target = LocalMediaTarget(url: otherVideo, generation: 9)
        controller3.refreshTarget()
        await gate.open()
        await controller3.loadFinished()
        #expect(controller3.data.phase == .idle)
        #expect(controller3.data.video == otherVideo.lastPathComponent)
        #expect(controller3.data.notice == FL("正在播放的视频已更换，上次的分析结果已清除。"))
        #expect(recorder3.osd.isEmpty)
    }
}
