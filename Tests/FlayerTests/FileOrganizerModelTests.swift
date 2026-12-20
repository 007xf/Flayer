import Foundation
import Testing
@testable import Flayer

private final class OrganizerClock: @unchecked Sendable {
    var now: TimeInterval = 1_000
}

@MainActor
private func makeForm(startOn: FileOrganizerDialog.StartPage = .plan, afterMove: (@Sendable (Int) throws -> Void)? = nil,
                      opens: @escaping @MainActor () -> Void = {}, rescans: @escaping @MainActor () -> Void = {},
                      finished: @escaping @MainActor () -> Void = {}) throws -> (model: FileOrganizerModel, files: OrganizerFixture, organizer: LocalFileOrganizer, clock: OrganizerClock) {
    let files = try OrganizerFixture()
    let clock = OrganizerClock()
    let organizer = try LocalFileOrganizer(root: files.root, stateParent: files.state, clock: { clock.now }, afterMove: afterMove)
    let root = files.root
    let services = FileOrganizerServices(open: {
        opens()
        return .init(organizer: organizer, root: root, recursive: true)
    }, rescan: { rescans() })
    let source = CinemaSource(kind: .localFolder, name: "n", path: root.path)
    let model = FileOrganizerModel(source: source, services: services, startOn: startOn, finish: { finished() })
    return (model, files, organizer, clock)
}

@MainActor
private final class Counter { var value = 0 }

/// Throws on the first move only, so that the recovery that follows can move the file back.
private final class OneShotFault: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func hook(_ count: Int) throws {
        lock.lock(); defer { lock.unlock() }
        guard count == 1, !fired else { return }
        fired = true
        throw LocalFileOrganizer.Failure.changed
    }
}

@Suite("File organizer model", .serialized)
@MainActor
struct FileOrganizerModelTests {
    private typealias Failure = LocalFileOrganizer.Failure

    private func renamed(_ model: FileOrganizerModel, to stem: String, into folder: String? = nil) throws {
        let row = try #require(model.rows.first)
        model.setChecked(row, true)
        model.setStem(stem, for: row)
        if let folder { model.setDestination(.folder(folder)) }
    }

    @Test func thePreviewAndTheRunUseTheOrganizerTheFormOpenedOnce() async throws {
        let opens = Counter(), scans = Counter()
        let form = try makeForm(opens: { opens.value += 1 }, rescans: { scans.value += 1 })
        try form.files.put("A.mkv", "A"); try form.files.put("A.zh.srt", "S")
        await form.model.start()
        #expect(form.model.page == .files)
        #expect(form.model.organizer === form.organizer)
        try renamed(form.model, to: "New 1", into: "Season")
        #expect(form.model.canPreview)
        await form.model.requestPreview()
        #expect(form.model.page == .preview)
        #expect(form.model.preview?.rows.map(\.to) == ["Season/New 1.mkv", "Season/New 1.zh.srt"])
        // A second organizer would have refused the confirmation: the pending preview lives in the instance only.
        await form.model.execute()
        #expect(form.model.page == .result)
        #expect(form.model.outcome?.kind == .success)
        #expect(try form.files.get("Season/New 1.zh.srt") == "S" && !form.files.exists("A.mkv"))
        #expect(opens.value == 1)
        #expect(scans.value == 1, "the cinema looks at the source once after the run")
    }

    @Test func backToEditGivesTheOrganizerItsPreviewBack() async throws {
        let form = try makeForm()
        try form.files.put("A.mkv")
        await form.model.start()
        try renamed(form.model, to: "B")
        await form.model.requestPreview()
        let id = try #require(form.model.preview?.id)
        await form.model.backToEdit()
        #expect(form.model.page == .files && form.model.preview == nil)
        #expect(form.model.checkedCount == 1, "the checks and the names stay")
        await #expect(throws: Failure.invalidConfirmation) { try await form.organizer.confirmMoves(id) }
        #expect(form.files.exists("A.mkv"))
    }

    @Test func aPreviewTheOrganizerRefusesAsExpiredLandsOnTheExpiredPageAndCanBeRenewed() async throws {
        let form = try makeForm()
        try form.files.put("A.mkv")
        await form.model.start()
        try renamed(form.model, to: "B")
        await form.model.requestPreview()
        form.clock.now += 301
        await form.model.execute()
        #expect(form.model.page == .preview)
        #expect(form.model.preview?.isExpired == true)
        #expect(form.files.exists("A.mkv") && !form.files.exists("B.mkv"))
        await form.model.requestPreview()
        #expect(form.model.preview?.isExpired == false)
        await form.model.execute()
        #expect(form.model.outcome?.kind == .success && form.files.exists("B.mkv"))
    }

    @Test func theFormMarksAPreviewExpiredWhenItsOwnTimeIsUp() async throws {
        let form = try makeForm()
        try form.files.put("A.mkv")
        await form.model.start()
        try renamed(form.model, to: "B")
        await form.model.requestPreview()
        let deadline = try #require(form.model.preview?.deadline)
        form.model.refreshExpiry(now: deadline.addingTimeInterval(-1))
        #expect(form.model.preview?.isExpired == false)
        form.model.refreshExpiry(now: deadline)
        #expect(form.model.preview?.isExpired == true)
        await form.model.execute()
        #expect(form.model.page == .preview, "an expired preview is not confirmed")
        #expect(form.files.exists("A.mkv"))
    }

    @Test func aRunThatStopsHalfwayOffersToContinueAndContinuingRestoresTheFiles() async throws {
        let form = try makeForm(afterMove: { [fault = OneShotFault()] in try fault.hook($0) })
        try form.files.put("A.mkv", "A"); try form.files.put("B.mkv", "B")
        await form.model.start()
        for row in form.model.rows { form.model.setChecked(row, true); form.model.setStem("N-" + row.stem, for: row) }
        await form.model.requestPreview()
        await form.model.execute()
        #expect(form.model.page == .result)
        #expect(form.model.outcome?.kind == .failure)
        let id = try #require(form.model.outcome?.recover)
        #expect(form.model.outcome?.canEdit == false)
        await form.model.recoverResult()
        #expect(form.model.page == .result && form.model.outcome?.kind == .success)
        #expect(form.model.outcome?.recover == nil)
        #expect(form.files.exists("A.mkv") && form.files.exists("B.mkv"))
        _ = id
    }

    @Test func aRefusalBeforeAnyMoveOffersToGoBackAndChangesNothing() async throws {
        let form = try makeForm()
        try form.files.put("A.mkv"); try form.files.put("B.mkv")
        await form.model.start()
        try renamed(form.model, to: "B")
        await form.model.requestPreview()
        #expect(form.model.page == .files, "the organizer refuses a target that exists")
        #expect(form.model.requestMessage != nil)
        #expect(form.files.exists("A.mkv") && form.files.exists("B.mkv"))
    }

    @Test func takingARunBackFromTheResultRestoresTheNamesAndScansAgain() async throws {
        let scans = Counter()
        let form = try makeForm(rescans: { scans.value += 1 })
        try form.files.put("A.mkv", "A")
        await form.model.start()
        try renamed(form.model, to: "B")
        await form.model.requestPreview()
        await form.model.execute()
        #expect(form.model.outcome?.undoable != nil)
        await form.model.undoResult()
        #expect(form.model.outcome?.kind == .success && form.model.outcome?.undoable == nil)
        #expect(try form.files.get("A.mkv") == "A" && !form.files.exists("B.mkv"))
        #expect(scans.value == 2)
    }

    @Test func theQuarantineHasItsOwnPreviewAndTheRecordsListIt() async throws {
        let form = try makeForm()
        try form.files.put("A.mkv", "A"); try form.files.put("A.srt", "S")
        await form.model.start()
        form.model.enterQuarantineMode()
        let row = try #require(form.model.rows.first)
        form.model.setChecked(row, true)
        await form.model.requestPreview()
        #expect(form.model.preview?.action == .trash)
        #expect(form.model.preview?.rows.count == 2 && form.model.preview?.rows.allSatisfy { $0.to == nil } == true)
        await form.model.execute()
        #expect(form.model.outcome?.canQuarantine == false && form.model.outcome?.undoable != nil)
        #expect(!form.files.exists("A.mkv") && !form.files.exists("A.srt"))
        await form.model.showTab(.history)
        guard case .loaded(let rows) = form.model.history else { Issue.record("history not loaded"); return }
        #expect(rows.count == 1 && rows[0].action == .trash && rows[0].inQuarantine && rows[0].canUndo)
    }

    @Test func startingOnTheRecordsFocusesTheFirstUnfinishedOne() async throws {
        let form = try makeForm(startOn: .history, afterMove: { [fault = OneShotFault()] in try fault.hook($0) })
        try form.files.put("A.mkv"); try form.files.put("B.mkv")
        // A first run stops halfway and leaves an unfinished record.
        let first = try makeFirstRunFailure(in: form)
        await first.start()
        for row in first.rows { first.setChecked(row, true); first.setStem("N-" + row.stem, for: row) }
        await first.requestPreview()
        await first.execute()
        #expect(first.outcome?.recover != nil)
        await form.model.start()
        #expect(form.model.tab == .history)
        guard case .loaded(let rows) = form.model.history else { Issue.record("history not loaded"); return }
        let unfinished = try #require(rows.first(where: { $0.isUnfinished }))
        #expect(form.model.focusReceipt == unfinished.id)
        #expect(form.model.expanded.contains(unfinished.id))
        await form.model.recoverRow(unfinished.id)
        guard case .loaded(let after) = form.model.history else { Issue.record("history not loaded"); return }
        #expect(after.allSatisfy { !$0.isUnfinished })
    }

    private func makeFirstRunFailure(in form: (model: FileOrganizerModel, files: OrganizerFixture, organizer: LocalFileOrganizer, clock: OrganizerClock)) throws -> FileOrganizerModel {
        let root = form.files.root
        let organizer = form.organizer
        let services = FileOrganizerServices(open: { .init(organizer: organizer, root: root, recursive: true) })
        return FileOrganizerModel(source: CinemaSource(kind: .localFolder, name: "n", path: root.path), services: services)
    }

    @Test func switchingTheFeatureOffEndsTheFormButNotInTheMiddleOfAWrite() async throws {
        let ended = Counter()
        let form = try makeForm(finished: { ended.value += 1 })
        await form.model.start()
        form.model.seed(page: .working(.undoing))
        await form.model.switchedOff()
        #expect(ended.value == 0, "a write that is running ends first")
        form.model.seed(page: .result)
        await form.model.switchedOff()
        #expect(ended.value == 1)
        await form.model.switchedOff()
        #expect(ended.value == 1, "ending twice does nothing")
    }

    @Test func switchingTheFeatureOffOnThePlanPageEndsTheFormAtOnce() async throws {
        let ended = Counter()
        let form = try makeForm(finished: { ended.value += 1 })
        try form.files.put("A.mkv")
        await form.model.start()
        try renamed(form.model, to: "B")
        await form.model.requestPreview()
        let id = try #require(form.model.preview?.id)
        await form.model.switchedOff()
        #expect(ended.value == 1)
        await #expect(throws: Failure.invalidConfirmation) { try await form.organizer.confirmMoves(id) }
    }

    @Test func aFolderThatCannotBeOrganizedShowsTheBlockedPage() async throws {
        let services = FileOrganizerServices(open: { throw Failure.unsupportedFilesystem })
        let model = FileOrganizerModel(source: CinemaSource(kind: .localFolder, name: "n", path: "/x"), services: services)
        await FlayerL10n.$override.withValue(.zhHans) {
            await model.start()
            guard case .blocked(let title, let message) = model.page else { Issue.record("not blocked: \(model.page)"); return }
            #expect(title == "这个文件夹不能整理")
            #expect(message == "只能整理本机 APFS 或 Mac OS 扩展格式磁盘上的文件夹。")
        }
        let catalog = FileOrganizerServices(open: { throw LibraryCatalogError.rootUnavailable })
        let other = FileOrganizerModel(source: CinemaSource(kind: .localFolder, name: "n", path: "/x"), services: catalog)
        await other.start()
        guard case .blocked(_, let message) = other.page else { Issue.record("not blocked"); return }
        #expect(message == LibraryCatalogError.rootUnavailable.errorDescription)
    }

    @Test func theCheckLimitStopsTheCheckboxesAtOneBatch() async throws {
        let form = try makeForm()
        for index in 0..<130 { try form.files.put(String(format: "f%03d.mkv", index)) }
        await form.model.start()
        form.model.checkAllShown()
        #expect(form.model.checkedCount == 128 && form.model.isAtLimit)
        let extra = try #require(form.model.rows.first { !form.model.isChecked($0) })
        #expect(!form.model.canCheck(extra))
        form.model.setChecked(extra, true)
        #expect(form.model.checkedCount == 128)
        for row in form.model.checkedRows { form.model.setStem("n-" + row.stem, for: row) }
        #expect(form.model.willChangeCount == 128 && form.model.problem == nil)
    }

    @Test func theHistoryDateUsesTheCurrentInterfaceLanguageForTheSameRow() throws {
        guard case .loaded(let rows) = FileOrganizerFixture.history().history else { Issue.record("Missing history"); return }
        let row = try #require(rows.first)
        var results = Set<String>()
        for language in [FlayerL10n.Language.zhHans, .de, .ru] {
            let text = FlayerL10n.$override.withValue(language) { row.dateText }
            let locale = FlayerL10n.locale(for: language, system: .current)
            #expect(text == row.date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale)))
            results.insert(text)
        }
        #expect(results.count == 3, "a stale date or the system format cannot serve all three languages")
    }

    @Test func newFolderCountsUseOneLabelForOneAndSeveral() {
        for language in FlayerL10n.Language.allCases {
            FlayerL10n.$override.withValue(language) {
                let one = FileOrganizerRules.newFoldersText(1)
                let two = FileOrganizerRules.newFoldersText(2)
                #expect(one.hasSuffix("1") && two.hasSuffix("2"))
                #expect(one.dropLast() == two.dropLast() && one.count > 1)
                if language == .de {
                    #expect(one == "Zu erstellende Ordner: 1")
                    #expect(two == "Zu erstellende Ordner: 2")
                }
            }
        }
    }

    @Test func theDefaultHistoryFitsThreeRowsAndOnlyRecoveryShowsTheUnfinishedOne() throws {
        let plain = FileOrganizerFixture.history(), recovery = FileOrganizerFixture.history(focusUnfinished: true)
        guard case .loaded(let rows) = plain.history, case .loaded(let all) = recovery.history else {
            Issue.record("Missing history")
            return
        }
        #expect(rows.count == 3 && rows.allSatisfy { !$0.isUnfinished })
        #expect(plain.expanded.isEmpty && all.count == 4)
        #expect(rows == Array(all.prefix(3)))
        let last = try #require(all.last)
        #expect(last.isUnfinished && recovery.focusReceipt == last.id && recovery.expanded == [last.id])
    }

    /// The fixtures are plain data: they take no session, so no back-end object can come out of them. The check that a laid-out picture builds
    /// no cinema, offline or 影视 object is `LibraryToolsGatingTests.everyFixtureLaysOutAndBuildsNoBackendObject`.
    @Test func theOrganizerFixturesAreDataOfTheStatesTheyAreNamedAfter() {
        let models = [FileOrganizerFixture.checking(), FileOrganizerFixture.ineligible(), FileOrganizerFixture.plan(), FileOrganizerFixture.planInvalid(), FileOrganizerFixture.planEmpty(), FileOrganizerFixture.preview(), FileOrganizerFixture.preview(newFolders: ["星环战记"]), // l10n-ignore
                      FileOrganizerFixture.preview(expired: true), FileOrganizerFixture.quarantinePreview(), FileOrganizerFixture.executing(), FileOrganizerFixture.result(), FileOrganizerFixture.result(undone: true), FileOrganizerFixture.failedUnchanged(), FileOrganizerFixture.recoveryNeeded(),
                      FileOrganizerFixture.history(), FileOrganizerFixture.historyEmpty()]
        #expect(models.count == 16)
        #expect(FileOrganizerFixture.plan().willChangeCount == 3)
        #expect(FileOrganizerFixture.planInvalid().problem == .emptyName)
        #expect(FileOrganizerFixture.preview(newFolders: ["星环战记"]).preview?.rows.contains { $0.isInNewFolder } == true) // l10n-ignore
        #expect(FileOrganizerFixture.history().focusReceipt == nil, "the list stands at its top")
        #expect(FileOrganizerFixture.history(focusUnfinished: true).focusReceipt != nil)
    }

    @Test func doubleExecuteIsIgnoredAndClosedModelCancelsPreview() async throws {
        let form = try makeForm()
        try form.files.put("A.mkv", "A")
        await form.model.start()
        try renamed(form.model, to: "New 1")
        await form.model.requestPreview()
        #expect(form.model.page == .preview && form.model.preview != nil)

        // Closing cancels the preview cleanly; calling execute after close or while not on preview must do nothing.
        await form.model.close()
        #expect(form.model.preview == nil)
        await form.model.execute()
        #expect(FileManager.default.fileExists(atPath: form.files.root.appendingPathComponent("A.mkv").path))

        // Calling execute while already working (e.g. rapid double-click / double-Return before preview clears) must do nothing.
        let form2 = try makeForm()
        try form2.files.put("B.mkv", "B")
        await form2.model.start()
        try renamed(form2.model, to: "New 2")
        await form2.model.requestPreview()
        let activePreview = try #require(form2.model.preview)
        form2.model.seed(page: .working(.executing(1)), preview: activePreview)
        await form2.model.execute()
        #expect(FileManager.default.fileExists(atPath: form2.files.root.appendingPathComponent("B.mkv").path),
                "execute must not run while page is already .working")
        form2.model.seed(page: .preview, preview: activePreview)
        await form2.model.execute()
        #expect(form2.model.page == .result)
        #expect(FileManager.default.fileExists(atPath: form2.files.root.appendingPathComponent("New 2.mkv").path))
    }
}

/// A session over temporary storage.
@MainActor
enum FormSessions {
    struct Made { let session: FlayerSession; let prefs: FlayerPreferencesStore; let folder: URL }

    static func make(vod: Bool = true, cinema: Bool = true, organizer: Bool = true) throws -> Made {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-organizer-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                             library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: controller)
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"))
        prefs.value.vodEnabled = vod
        prefs.value.cinemaEnabled = cinema
        prefs.value.fileOrganizerEnabled = organizer
        prefs.attach(to: session)
        return Made(session: session, prefs: prefs, folder: folder)
    }

    static func clean(_ made: Made) { try? FileManager.default.removeItem(at: made.folder) }
}
