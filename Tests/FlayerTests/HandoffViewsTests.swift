import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// What the hand-off's views stand on: the batch and "no application" parts of the coordinator, the texts the sheet, the home notice
/// and the OSD are made of, and the reminder switch of the arrival watcher. The sheet itself is photographed by the render samples.
@Suite("Hand-off views", .serialized)
@MainActor
struct HandoffViewsTests {
    typealias Fixture = HandoffCoordinatorTests.Fixture

    static func magnet(_ hash: String, name: String? = nil) -> HandoffItem {
        let dn = name.map { "&dn=" + ($0.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "") } ?? ""
        return .magnet(HandoffRecogniser.parseMagnet("magnet:?xt=urn:btih:\(hash)\(dn)")!)
    }

    static let hashA = "aa0102030405060708090a0b0c0d0e0f10111213"
    static let hashB = "bb0102030405060708090a0b0c0d0e0f10111213"
    static let hashC = "cc0102030405060708090a0b0c0d0e0f10111213"

    // MARK: Batch

    @Test func aPasteWithSeveralLinksIsOneBatchAndOneHandOffPerLink() async throws {
        let f = try Fixture(); defer { f.remove() }
        let items = [Self.magnet(Self.hashA), Self.magnet(Self.hashB), Self.magnet(Self.hashC)]
        f.coordinator.submit(items, origin: .inApp)
        #expect(f.coordinator.pendingBatch.map(\.item) == items)
        let target = try #require(f.coordinator.pending?.candidates.first { $0.displayName == "qBittorrent" })
        f.system.clearCalls()
        let outcome = await f.coordinator.confirmBatch(target: target, rememberChoice: false)
        guard case .handedOff? = outcome else { Issue.record("\(String(describing: outcome))"); return }
        let opened: [URL] = f.system.actions.compactMap { if case .open(let urls, _) = $0 { return urls.first } else { return nil } }
        #expect(opened.count == 3)
        #expect(opened.map(\.absoluteString) == items.compactMap { if case .magnet(let m) = $0 { return m.link } else { return nil } })
        #expect(f.coordinator.pending == nil && f.coordinator.queuedCount == 0)
    }

    @Test func copiedLinksOfABatchAreJoinedSoTheLastDoesNotReplaceTheOthers() async throws {
        let f = try Fixture(cloudInMagnetList: false); defer { f.remove() }
        let items = [Self.magnet(Self.hashA), Self.magnet(Self.hashB)]
        f.coordinator.submit(items, origin: .inApp)
        let cloud = try #require(f.coordinator.pending?.candidates.first { $0.kind == .cloudDrive })
        f.system.clearCalls()
        _ = await f.coordinator.confirmBatch(target: cloud, rememberChoice: false)
        let links = items.compactMap { item -> String? in if case .magnet(let m) = item { return m.link } else { return nil } }
        #expect(f.system.actions == [.copy(links.joined(separator: "\n")), .openApplication(HandoffCoordinatorTests.cloud.url)])
    }

    @Test func aBatchTakesOnlyTheRequestsOfTheSameKind() async throws {
        let f = try Fixture(); defer { f.remove() }
        let torrent = HandoffItem.torrentFile(f.torrentFile)
        f.coordinator.submit([Self.magnet(Self.hashA), torrent, Self.magnet(Self.hashB)], origin: .inApp)
        #expect(f.coordinator.pendingBatch.count == 2, "the two magnet links; the torrent file has its own sheet")
        let target = try #require(f.coordinator.pending?.candidates.first)
        _ = await f.coordinator.confirmBatch(target: target, rememberChoice: false)
        #expect(f.coordinator.pending?.item == torrent)
        #expect(f.coordinator.queuedCount == 0)
    }

    @Test func cancellingABatchDropsAllOfIt() throws {
        let f = try Fixture(); defer { f.remove() }
        f.coordinator.submit([Self.magnet(Self.hashA), Self.magnet(Self.hashB)], origin: .inApp)
        f.coordinator.cancelBatch()
        #expect(f.coordinator.pending == nil && f.coordinator.queuedCount == 0)
        #expect(f.system.actions.isEmpty)
    }

    @Test func rememberingThroughABatchStoresTheChoiceOnce() async throws {
        let f = try Fixture(); defer { f.remove() }
        f.coordinator.submit([Self.magnet(Self.hashA), Self.magnet(Self.hashB)], origin: .inApp)
        let target = try #require(f.coordinator.pending?.candidates.first { $0.displayName == "Transmission" })
        _ = await f.coordinator.confirmBatch(target: target, rememberChoice: true)
        #expect(f.store.value.handoffApplicationBundleID == "org.m0k.transmission")
        #expect(f.store.value.handoffSkipConfirmation)
    }

    // MARK: No application

    @Test func withNoApplicationTheRequestWaitsForTheSheetsOwnAction() throws {
        let f = try Fixture(); defer { f.remove() }
        f.system.handlers = [:]
        f.system.installed = [:]
        f.coordinator.submit([Self.magnet(Self.hashA), Self.magnet(Self.hashB)], origin: .inApp)
        #expect(f.coordinator.pending == nil)
        #expect(f.coordinator.unhandled.count == 2)
        #expect(f.coordinator.lastOutcome == .noApplicationFound(message: HandoffInstructions.nothingFound))
        let outcome = f.coordinator.resolveUnhandled()
        #expect(outcome == .noApplicationFound(message: HandoffInstructions.nothingFound))
        let links = [Self.magnet(Self.hashA), Self.magnet(Self.hashB)].compactMap { item -> String? in if case .magnet(let m) = item { return m.link } else { return nil } }
        #expect(f.system.actions == [.copy(links.joined(separator: "\n"))], "the links are copied and nothing is launched")
        #expect(f.coordinator.unhandled.isEmpty)
    }

    @Test func aTorrentFileWithNoApplicationIsShownInFinder() throws {
        let f = try Fixture(); defer { f.remove() }
        f.system.handlers = [:]
        f.system.installed = [:]
        f.coordinator.submit([.torrentFile(f.torrentFile)], origin: .inApp)
        f.coordinator.resolveUnhandled()
        #expect(f.system.actions == [.reveal([f.torrentFile])])
    }

    @Test func dismissingTheNoApplicationSheetDoesNothing() throws {
        let f = try Fixture(); defer { f.remove() }
        f.system.handlers = [:]
        f.system.installed = [:]
        f.coordinator.submit([Self.magnet(Self.hashA)], origin: .inApp)
        f.coordinator.dismissUnhandled()
        #expect(f.coordinator.unhandled.isEmpty && f.system.actions.isEmpty)
        #expect(f.coordinator.resolveUnhandled() == nil)
    }

    // MARK: Without asking

    @Test func theMessageHookRunsForAHandOffWithoutAskingAndNotForAConfirmedOne() async throws {
        let f = try Fixture(); defer { f.remove() }
        var heard: [String] = []
        f.coordinator.didHandOffWithoutAsking = { outcome, _, target in
            if case .handedOff(let name, _) = outcome { heard.append(name + "/" + target.bundleIdentifier) }
        }
        f.coordinator.submit([Self.magnet(Self.hashA)], origin: .inApp)
        let target = try #require(f.coordinator.pending?.candidates.first { $0.displayName == "qBittorrent" })
        _ = await f.coordinator.confirmBatch(target: target, rememberChoice: true)
        #expect(heard.isEmpty, "the sheet was the answer, nothing to announce")
        f.coordinator.submit([Self.magnet(Self.hashB)], origin: .inApp)
        await f.coordinator.waitUntilIdle()
        #expect(heard == ["qBittorrent/org.qbittorrent.qBittorrent"])
        f.coordinator.submit([Self.magnet(Self.hashC)], origin: .external)
        #expect(f.coordinator.pending != nil, "from outside the app it still asks")
        #expect(heard.count == 1)
    }

    @Test func theSettingsListsTheApplicationsThatTakeMagnetLinksWithoutFlayer() throws {
        let f = try Fixture(); defer { f.remove() }
        let names = f.coordinator.magnetApplications().map(\.displayName)
        #expect(Set(names) == ["qBittorrent", "Transmission", "Cloud Drive"])
        #expect(!names.contains("Flayer"))
        #expect(f.coordinator.cloudApplicationName == "Cloud Drive")
        f.switches.helperInstalled = false
        #expect(f.coordinator.cloudApplicationName == nil)
        #expect(!f.coordinator.magnetApplications().contains { $0.kind == .cloudDrive })
    }

    // MARK: Texts

    @Test func theCardNamesWhatWasRecognised() {
        #expect(HandoffConfirmSheet.firstLine(of: Self.magnet(Self.hashA, name: "雾港的回声 第3集.mkv")) == "雾港的回声 第3集.mkv")  // l10n-ignore
        #expect(HandoffConfirmSheet.firstLine(of: Self.magnet(Self.hashA)) == "未命名的磁力链接")
        #expect(HandoffConfirmSheet.secondLine(of: Self.magnet(Self.hashA), fileSize: { _ in nil }) == "btih aa0102…1213")
        let torrent = HandoffItem.torrentFile(URL(fileURLWithPath: "/Fixture/晴空物语.torrent"))  // l10n-ignore
        #expect(HandoffConfirmSheet.firstLine(of: torrent) == "晴空物语.torrent")  // l10n-ignore
        #expect(HandoffConfirmSheet.secondLine(of: torrent, fileSize: { _ in nil }).isEmpty, "an unreadable size leaves the line out")
        #expect(!HandoffConfirmSheet.secondLine(of: torrent, fileSize: { _ in 2_400_000 }).isEmpty)
        let share = HandoffShareLink(link: "https://pan.example.invalid/s/1a2b3c4d", shareID: "1a2b3c4d", extractionCode: "x7k2")
        #expect(HandoffConfirmSheet.firstLine(of: .shareLink(share)) == share.link)
        #expect(HandoffConfirmSheet.secondLine(of: .shareLink(share), fileSize: { _ in nil }) == "提取码 x7k2")
        let bare = HandoffShareLink(link: share.link, shareID: share.shareID, extractionCode: nil)
        #expect(HandoffConfirmSheet.secondLine(of: .shareLink(bare), fileSize: { _ in nil }) == "没有提取码")
    }

    @Test func theNoteFollowsTheKindOfApplicationNotOnlyTheMethod() {
        func target(_ id: String, _ name: String, _ kind: HandoffTarget.Kind, _ method: HandoffMethod) -> HandoffTarget {
            HandoffTarget(bundleIdentifier: id, displayName: name, applicationURL: URL(fileURLWithPath: "/Fixture/\(name).app"), kind: kind, method: method)
        }
        let cloud = target("com.quark.clouddrive.desktop", "示例网盘", .cloudDrive, .openDirectly)  // l10n-ignore
        let qbit = target(HandoffTargets.qBittorrentBundleIdentifier, "qBittorrent", .bitTorrentClient, .openDirectly)
        let other = target("org.m0k.transmission", "Transmission", .bitTorrentClient, .openDirectly)
        let cloudNote = HandoffConfirmSheet.note(for: .magnet, target: cloud)
        #expect(!cloudNote.contains("按顺序下载"), "a cloud drive has no sequential-download option")
        #expect(cloudNote.contains(HandoffConfirmSheet.unbreakable("示例网盘")) && cloudNote.contains("云下载"))  // l10n-ignore
        #expect(HandoffConfirmSheet.note(for: .torrentFile, target: cloud) == cloudNote)
        #expect(HandoffConfirmSheet.note(for: .magnet, target: qbit).contains("按顺序下载"))
        #expect(HandoffConfirmSheet.note(for: .magnet, target: other) == HandoffGuidance.playWhileDownloading(for: other),
                "another client: the guidance says to finish the download first")
        #expect(HandoffConfirmSheet.note(for: .magnet, target: other).contains("下载完成"))  // l10n-ignore
        #expect(HandoffConfirmSheet.note(for: .magnet, target: target("com.quark.clouddrive.desktop", "示例网盘", .cloudDrive, .copyAndOpen)).contains("复制好"))  // l10n-ignore
    }

    @Test func theDisabledReminderSwitchIsDrawnOffWhenNoFolderIsChosen() {
        #expect(!HandoffSettingsSection.shownReminds(stored: true, folderPath: nil), "stored on, no folder: shown off")
        #expect(!HandoffSettingsSection.shownReminds(stored: false, folderPath: nil))
        #expect(HandoffSettingsSection.shownReminds(stored: true, folderPath: "/Fixture/Downloads"))
        #expect(!HandoffSettingsSection.shownReminds(stored: false, folderPath: "/Fixture/Downloads"))
    }

    @Test func aTorrentFileFallbackGivesLocalInstructionsOnlyToTheLocalClient() {
        let item = HandoffItem.torrentFile(URL(fileURLWithPath: "/Fixture/晴空物语.torrent"))  // l10n-ignore
        for kind: HandoffTarget.Kind in [.bitTorrentClient, .cloudDrive] {
            let target = HandoffTarget(bundleIdentifier: "org.example.fixture", displayName: "Fixture",
                applicationURL: URL(fileURLWithPath: "/Fixture/Test.app"), kind: kind, method: .revealAndOpen)
            for text in [HandoffConfirmSheet.note(for: .torrentFile, target: target), HandoffInstructions.text(for: item, target: target)] {
                #expect(text.contains("云下载") == (kind == .cloudDrive))  // l10n-ignore
                #expect(text.contains("窗口") == (kind == .bitTorrentClient))  // l10n-ignore
            }
        }
        let renamed = HandoffTarget(bundleIdentifier: HandoffTargets.qBittorrentBundleIdentifier, displayName: "Fixture",
            applicationURL: URL(fileURLWithPath: "/Fixture/Test.app"), kind: .bitTorrentClient, method: .openDirectly)
        let nameMatch = HandoffTarget(bundleIdentifier: "org.example.fixture", displayName: "QBittorrent Test",
            applicationURL: URL(fileURLWithPath: "/Fixture/Test.app"), kind: .bitTorrentClient, method: .openDirectly)
        for target in [renamed, nameMatch] {
            #expect(HandoffConfirmSheet.note(for: .magnet, target: target) == HandoffGuidance.playWhileDownloading(for: target))
            #expect(HandoffConfirmSheet.note(for: .magnet, target: target).contains("按顺序下载"))  // l10n-ignore
        }
    }

    @Test func anAppNameWithoutWordBoundariesWrapsAsAUnitInTheNote() {
        let wj = "\u{2060}"
        #expect(HandoffConfirmSheet.unbreakable("示例网盘") == ["示", "例", "网", "盘"].joined(separator: wj))
        #expect(HandoffConfirmSheet.unbreakable("qBittorrent") == "qBittorrent", "Latin names are unchanged")
        #expect(HandoffConfirmSheet.unbreakable("Cloud 示例") == "Cloud 示" + wj + "例", "spaces keep their break")
        func target(_ name: String) -> HandoffTarget {
            HandoffTarget(bundleIdentifier: "org.example.cloud", displayName: name, applicationURL: URL(fileURLWithPath: "/Fixture/x.app"), kind: .cloudDrive, method: .revealAndOpen)
        }
        let note = HandoffConfirmSheet.note(for: .torrentFile, target: target("示例网盘"))  // l10n-ignore
        #expect(note.contains(HandoffConfirmSheet.unbreakable("示例网盘")) && !note.contains("示例网盘"))  // l10n-ignore
    }

    @Test func everyRenderSessionTalksToAStandInNeverToTheMachinesLaunchServices() throws {
        _ = NSApplication.shared
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-handoff-render-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let preferences = FlayerPreferencesStore(fileURL: work.appendingPathComponent("preferences.json"))
        try FlayerPreferencesStore.$scopedStore.withValue(preferences) {
            let fixture = try FlayerRenderFixture(work: work)
            defer { fixture.library.close() }
            #expect(fixture.session.handoff.systemForTesting is FakeHandoffSystem, "the drive browser reads cloudAvailable when it appears")
            #expect(!fixture.session.handoff.cloudAvailable)
            #expect(fixture.session.handoff.magnetApplications().isEmpty)
            let home = try FlayerRenderHomeFixture(work: work.appendingPathComponent("home", isDirectory: true))
            defer { home.library.close() }
            #expect(home.session.handoff.systemForTesting is FakeHandoffSystem)
        }
    }

    @Test func theNoApplicationTextsNameWhatIsMissingForEachKind() {
        let kinds: [HandoffItem.Kind] = [.magnet, .torrentFile, .shareLink]
        let warnings = kinds.map(HandoffConfirmSheet.noApplicationWarning(for:))
        let notes = kinds.map(HandoffConfirmSheet.noApplicationNote(for:))
        #expect(Set(warnings).count == 3, "each kind has its own warning")
        #expect(Set(notes).count == 3, "and its own note: a torrent file is not told about magnet links")
        #expect(!HandoffConfirmSheet.noApplicationNote(for: .torrentFile).contains("磁力"))
        #expect(!HandoffConfirmSheet.noApplicationNote(for: .shareLink).contains("磁力"))
        #expect(!HandoffConfirmSheet.noApplicationWarning(for: .shareLink).contains("磁力"))
    }

    @Test func theSheetOpensAtTheHeightItsContentNeedsNotAtAFixedMinimum() {
        let services = HandoffSheetServices(icon: { _ in .symbol("arrow.down.circle") }, fileSize: { _ in 2_400_000 })
        let local = HandoffTarget(bundleIdentifier: "example.invalid.downloader", displayName: "示例下载器", applicationURL: URL(fileURLWithPath: "/Fixture/Applications/Downloader.app"),
                                  kind: .bitTorrentClient, method: .openDirectly)
        func sheet(_ items: [HandoffItem]) -> HandoffConfirmSheet {
            HandoffConfirmSheet(items: items, candidates: [local], preselected: local, services: services, finish: { _ in })
        }
        let one = HandoffSheetPresenter.sheetHeight(of: sheet([Self.magnet(Self.hashA, name: "雾港的回声")]), designed: HandoffSheetPresenter.confirmHeight)
        let four = HandoffSheetPresenter.sheetHeight(of: sheet([Self.hashA, Self.hashB, Self.hashC, "dd0102030405060708090a0b0c0d0e0f10111213"].map { Self.magnet($0) }),
                                                    designed: HandoffSheetPresenter.confirmHeight)
        #expect(one < HandoffSheetPresenter.confirmHeight, "the designed height is not a floor: no dead band between the group and the buttons")
        #expect(four > one, "a batch of rows plus the count line needs more")
        #expect(HandoffSheetPresenter.sheetHeight(of: sheet([Self.magnet(Self.hashA, name: "雾港的回声")]), designed: 100) == one, "the same height whatever the designed one")
    }

    @Test func theSheetOpensAtTheLargestHeightOfEveryStateTheUserCanSwitchTo() {
        let services = HandoffSheetServices(icon: { _ in .symbol("arrow.down.circle") }, fileSize: { _ in 2_400_000 })
        let local = HandoffTarget(bundleIdentifier: "example.invalid.downloader", displayName: "示例下载器", applicationURL: URL(fileURLWithPath: "/Fixture/Applications/Downloader.app"),
                                  kind: .bitTorrentClient, method: .openDirectly)
        let cloud = HandoffTarget(bundleIdentifier: "example.invalid.drive", displayName: "示例网盘云下载助手专业版示例网盘云下载助手专业版", applicationURL: URL(fileURLWithPath: "/Fixture/Applications/Drive.app"),
                                  kind: .cloudDrive, method: .openDirectly)
        let items = [Self.magnet(Self.hashA, name: "雾港的回声")]
        func height(preselected: HandoffTarget) -> CGFloat {
            let sheet = HandoffConfirmSheet(items: items, candidates: [local, cloud], preselected: preselected, services: services, finish: { _ in })
            return HandoffSheetPresenter.sheetHeight(of: sheet, designed: HandoffSheetPresenter.confirmHeight)
        }
        let localHeight = height(preselected: local), cloudHeight = height(preselected: cloud)
        #expect(cloudHeight > localHeight, "the cloud note is longer: switching the method would need more room")
        for start in [local, cloud] {
            let opening = HandoffSheetPresenter.openingHeight(items: items, candidates: [local, cloud], preselected: start, services: services,
                                                              designed: HandoffSheetPresenter.confirmHeight)
            #expect(opening == cloudHeight, "opened with the \(start.kind) method, the sheet is as tall as the tallest state")
        }
    }

    @Test func theSheetNeverOpensTallerThanTheVisibleScreen() {
        let services = HandoffSheetServices(icon: { _ in .symbol("arrow.down.circle") }, fileSize: { _ in 2_400_000 })
        let local = HandoffTarget(bundleIdentifier: "example.invalid.downloader", displayName: "示例下载器", applicationURL: URL(fileURLWithPath: "/Fixture/Applications/Downloader.app"),
                                  kind: .bitTorrentClient, method: .openDirectly)
        let many = [Self.hashA, Self.hashB, Self.hashC, "dd0102030405060708090a0b0c0d0e0f10111213"].map { Self.magnet($0) }
        let sheet = HandoffConfirmSheet(items: many, candidates: [local], preselected: local, services: services, finish: { _ in })
        let free = HandoffSheetPresenter.sheetHeight(of: sheet, designed: 100)
        let capped = HandoffSheetPresenter.sheetHeight(of: sheet, designed: 100, screenHeight: 300)
        #expect(free > 300 - FlayerUtilityWindows.titleBarHeight)
        #expect(capped == 300 - FlayerUtilityWindows.titleBarHeight, "the window, title bar included, fits the screen's visible height")
        #expect(HandoffSheetPresenter.visibleScreenHeight(of: nil) > 0)
    }

    @Test func theMessageTellsWhereToGoNext() {
        func target(_ method: HandoffMethod) -> HandoffTarget {
            HandoffTarget(bundleIdentifier: "example.invalid.app", displayName: "示例应用", applicationURL: URL(fileURLWithPath: "/Fixture/App.app"),  // l10n-ignore
                          kind: .cloudDrive, method: method)
        }
        let done = HandoffOutcome.handedOff(application: "示例应用", instruction: "x")  // l10n-ignore
        #expect(HandoffSheetPresenter.message(for: done, kind: .magnet, target: target(.openDirectly)).text == "已交给示例应用")  // l10n-ignore
        #expect(HandoffSheetPresenter.message(for: done, kind: .magnet, target: target(.copyAndOpen)).text == "已复制，在示例应用里粘贴")  // l10n-ignore
        #expect(HandoffSheetPresenter.message(for: done, kind: .torrentFile, target: target(.revealAndOpen)).text == "已在访达中选中，拖进示例应用")  // l10n-ignore
        #expect(HandoffSheetPresenter.message(for: done, kind: .magnet, target: target(.openDirectly)).symbol == "arrow.up.forward.app")
    }

    @Test func appNameSpacingRemovesSpacesNextToHanAndKanaAndKeepsLatinSpaces() {
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(FlayerAppNameSpacing.format("复制并打开 夸克", appName: "夸克") == "复制并打开夸克") // l10n-ignore
            #expect(FlayerAppNameSpacing.format("在 夸克 里打开链接", appName: "夸克") == "在夸克里打开链接") // l10n-ignore
            #expect(FlayerAppNameSpacing.format("复制并打开 qBittorrent", appName: "qBittorrent") == "复制并打开 qBittorrent") // l10n-ignore
            #expect(FlayerAppNameSpacing.format("在 qBittorrent 里打开链接", appName: "qBittorrent") == "在 qBittorrent 里打开链接") // l10n-ignore
            #expect(FlayerAppNameSpacing.format("在 Chrome 浏览器 里打开", appName: "Chrome 浏览器") == "在 Chrome 浏览器里打开") // l10n-ignore
            #expect(FlayerAppNameSpacing.format("在 示例下载器 B 里打开", appName: "示例下载器 B") == "在示例下载器 B 里打开") // l10n-ignore
            let unbreakable = HandoffConfirmSheet.unbreakable("夸克") // l10n-ignore
            #expect(FlayerAppNameSpacing.format("在 \(unbreakable) 里打开链接", appName: unbreakable) == "在\(unbreakable)里打开链接") // l10n-ignore

            let quark = HandoffTarget(bundleIdentifier: "example.invalid.quark", displayName: "夸克", applicationURL: URL(fileURLWithPath: "/Fixture/Quark.app"), kind: .cloudDrive, method: .copyAndOpen) // l10n-ignore
            let qbit = HandoffTarget(bundleIdentifier: "example.invalid.qbit", displayName: "qBittorrent", applicationURL: URL(fileURLWithPath: "/Fixture/qBit.app"), kind: .bitTorrentClient, method: .openDirectly)
            #expect(HandoffConfirmSheet.primaryTitle(for: quark) == "复制并打开夸克") // l10n-ignore
            #expect(HandoffConfirmSheet.primaryTitle(for: qbit) == "交给 qBittorrent") // l10n-ignore
            let quarkNote = HandoffConfirmSheet.note(for: .shareLink, target: quark, hasExtractionCode: false)
            let visibleQuarkNote = quarkNote.replacingOccurrences(of: "\u{2060}", with: "")
            #expect(quarkNote.contains("\u{2060}") && visibleQuarkNote.contains("夸克") && !visibleQuarkNote.contains(" 夸克") && !visibleQuarkNote.contains("夸克 "))
            let doneQbit = HandoffOutcome.handedOff(application: "qBittorrent", instruction: "x")
            #expect(HandoffSheetPresenter.message(for: doneQbit, kind: .magnet, target: qbit).text == "已交给 qBittorrent") // l10n-ignore
        }
        FlayerL10n.$override.withValue(.zhHant) {
            #expect(FlayerAppNameSpacing.format("在 夸克 中開啟連結", appName: "夸克") == "在夸克中開啟連結") // l10n-ignore
            #expect(FlayerAppNameSpacing.format("在 Chrome 中開啟連結", appName: "Chrome") == "在 Chrome 中開啟連結") // l10n-ignore
        }
        FlayerL10n.$override.withValue(.ja) {
            #expect(FlayerAppNameSpacing.format("クオーク を開く", appName: "クオーク") == "クオークを開く") // l10n-ignore
            #expect(FlayerAppNameSpacing.format("リンクを クオーク で開く", appName: "クオーク") == "リンクをクオークで開く") // l10n-ignore
            #expect(FlayerAppNameSpacing.format("リンクを qBittorrent で開く", appName: "qBittorrent") == "リンクを qBittorrent で開く") // l10n-ignore
        }
        for language in [FlayerL10n.Language.en, .de, .ru, .ko] {
            FlayerL10n.$override.withValue(language) {
                #expect(FlayerAppNameSpacing.format("Open 夸克 now", appName: "夸克") == "Open 夸克 now") // l10n-ignore
            }
        }
    }

    @Test func confirmSheetTitleCardsAndFooterButtonsShareOneHorizontalEdge() throws {
        final class Frames: @unchecked Sendable { var values: [String: CGRect] = [:] }
        let frames = Frames()
        let services = HandoffSheetServices(icon: { _ in .symbol("arrow.down.circle") }, fileSize: { _ in 2_400_000 })
        let local = HandoffTarget(bundleIdentifier: "example.invalid.downloader", displayName: "qBittorrent",
                                  applicationURL: URL(fileURLWithPath: "/Fixture/Applications/qBittorrent.app"),
                                  kind: .bitTorrentClient, method: .openDirectly)
        let sheet = HandoffConfirmSheet(items: [Self.magnet(Self.hashA, name: "雾港的回声")],
                                        candidates: [local], preselected: local, services: services, finish: { _ in })
        let width = FlayerMetrics.handoffSheetWidth
        let height = HandoffSheetPresenter.sheetHeight(of: sheet, designed: HandoffSheetPresenter.confirmHeight)
        let rootView = sheet
            .frame(width: width, height: height)
            .coordinateSpace(name: "flayerLayoutProbe")
            .environment(\.flayerLayoutProbe) { id, rect in frames.values[id] = rect }
            .flayerTextScaleRoot()
            .flayerHostedRoot()
        let host = NSHostingView(rootView: rootView)
        host.frame = NSRect(origin: .zero, size: CGSize(width: width, height: height))
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            _ = RunLoop.main.run(mode: .default, before: .distantPast)
        }

        let titleFrame = try #require(frames.values["utility.title"])
        let primaryFrame = try #require(frames.values["handoff.primary"])
        let expectedInset = FlayerMetrics.settingsCardInset
        let trailingInset = width - primaryFrame.maxX
        #expect(abs(titleFrame.minX - expectedInset) <= 1.0, "title minX \(titleFrame.minX) should match card inset \(expectedInset)")
        #expect(abs(trailingInset - expectedInset) <= 1.0,
                "footer trailing inset \(trailingInset) should match card inset \(expectedInset)")
    }

    @Test func confirmSheetReadsTorrentFileSizeOnceInInitNotDuringBody() {
        var calls = 0
        let services = HandoffSheetServices(icon: { _ in .symbol("arrow.down.circle") }, fileSize: { _ in calls += 1; return 2_400_000 })
        let local = HandoffTarget(bundleIdentifier: "example.invalid.downloader", displayName: "qBittorrent",
                                  applicationURL: URL(fileURLWithPath: "/Fixture/Applications/qBittorrent.app"),
                                  kind: .bitTorrentClient, method: .openDirectly)
        let torrent = HandoffItem.torrentFile(URL(fileURLWithPath: "/Fixture/雾港的回声.torrent")) // l10n-ignore
        let sheet = HandoffConfirmSheet(items: [torrent], candidates: [local], preselected: local, services: services, finish: { _ in })
        #expect(calls == 1, "fileSize is precomputed once in init")
        let width = FlayerMetrics.handoffSheetWidth
        let host = NSHostingView(rootView: sheet.frame(width: width, height: 420).flayerTextScaleRoot().flayerHostedRoot())
        host.frame = NSRect(origin: .zero, size: CGSize(width: width, height: 420))
        host.layoutSubtreeIfNeeded()
        host.layoutSubtreeIfNeeded()
        #expect(calls == 1, "body evaluations must not re-stat the torrent file on MainActor")
    }

    @Test func theHomeNoticeNamesTheFirstFileFoundAndCutsLongNamesInTheMiddle() {
        func arrival(_ name: String) -> HandoffArrival {
            HandoffArrival(id: UUID(), name: name, place: .local, folderName: "Downloads", url: URL(fileURLWithPath: "/Fixture/" + name), size: nil, date: Date())
        }
        #expect(HandoffDownloadNotice.text(for: [arrival("雾港的回声 第3集.mkv")]) == "“雾港的回声 第3集.mkv”下载好了。")  // l10n-ignore
        // Newest first: the last of the list was found first.
        let three = [arrival("c.mkv"), arrival("b.mkv"), arrival("a.mkv")]
        #expect(HandoffDownloadNotice.text(for: three) == "3 个视频下载好了：a.mkv 等")
        let long = String(repeating: "x", count: 30) + String(repeating: "y", count: 30) + ".mkv"
        let cut = HandoffDownloadNotice.shortened(long)
        #expect(cut.count == 40 && cut.contains("…") && cut.hasPrefix("xxx") && cut.hasSuffix(".mkv"))
        #expect(HandoffDownloadNotice.shortened("短名.mkv") == "短名.mkv")  // l10n-ignore
    }

    // MARK: Reminders

    @Test func theReminderSwitchDefaultsOnRoundTripsAndLoadsFromAnOldFile() throws {
        #expect(FlayerPreferences().handoffRemindsWhenDownloaded)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-handoff-views-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("preferences.json")
        let writer = FlayerPreferencesStore(fileURL: file)
        writer.value.handoffRemindsWhenDownloaded = false
        #expect(FlayerPreferencesStore(fileURL: file).value.handoffRemindsWhenDownloaded == false)
        try Data(#"{"version":1}"#.utf8).write(to: file)
        #expect(FlayerPreferencesStore(fileURL: file).value.handoffRemindsWhenDownloaded, "an old file keeps the reminders on")
    }

    // MARK: Drive browser menu entry and the settings group's choices

    private static func options(_ watches: Bool?) -> [DriveMenuEntry] {
        DriveMenus.options(showsListingControls: true, sort: DriveBrowserSort(), showsSubtitles: true, frameReadingDrive: nil,
                           hasFailedPictures: false, historyOn: true, watchesDownloads: watches)
    }

    @Test func theCloudFolderEntryIsOfferedOnlyWhenTheViewSaysSoAndShowsWhetherThisFolderIsChosen() {
        #expect(!Self.options(nil).contains { $0.action == .watchForDownloads })
        let chosen = Self.options(true).first { $0.action == .watchForDownloads }
        #expect(chosen?.role == .checked(true))
        #expect(Self.options(false).first { $0.action == .watchForDownloads }?.role == .checked(false))
        // A level that lists no files has no such entry, whatever the answer.
        let refreshOnly = DriveMenus.options(showsListingControls: false, sort: DriveBrowserSort(), showsSubtitles: true, frameReadingDrive: nil,
                                             hasFailedPictures: false, historyOn: true, watchesDownloads: true)
        #expect(!refreshOnly.contains { $0.action == .watchForDownloads })
    }

    private static func target(_ id: String, _ name: String, kind: HandoffTarget.Kind = .bitTorrentClient) -> HandoffTarget {
        HandoffTarget(bundleIdentifier: id, displayName: name, applicationURL: URL(fileURLWithPath: "/Fixture/\(name).app"), kind: kind, method: .openDirectly)
    }

    @Test func theSettingsPickersShowWhatAutomaticAndTheSystemDefaultResolveTo() {
        let first = Self.target("org.example.first", "示例下载器 A"), second = Self.target("org.example.second", "示例下载器 B")
        let cloud = Self.target("org.example.cloud", "示例网盘", kind: .cloudDrive)
        var inputs = HandoffSettingsInputs(applications: [first, second, cloud], cloudApplicationName: "示例网盘", automaticPrefersCloud: true)
        #expect(inputs.localApplications == [first, second])
        #expect(inputs.shownMode(stored: .automatic) == .cloud)
        #expect(inputs.shownMode(stored: .local) == .local)
        inputs.automaticPrefersCloud = false
        #expect(inputs.shownMode(stored: .automatic) == .local)
        #expect(inputs.shownMode(stored: .cloud) == .cloud)
        // C2: under automatic a stored application wins where hand-offs go, so the picker shows its kind, not the language default.
        #expect(inputs.shownMode(stored: .automatic, storedBundleID: cloud.bundleIdentifier) == .cloud)
        inputs.automaticPrefersCloud = true
        #expect(inputs.shownMode(stored: .automatic, storedBundleID: second.bundleIdentifier) == .local)
        #expect(inputs.shownMode(stored: .automatic, storedBundleID: "org.example.gone") == .cloud, "a gone application falls back to the default")
        #expect(inputs.shownMode(stored: .cloud, storedBundleID: second.bundleIdentifier) == .cloud)
        inputs.automaticPrefersCloud = false
        // "System default" is the empty choice: for no stored application, for the first one, and for one that is gone.
        #expect(inputs.shownDownloader(storedBundleID: nil) == "")
        #expect(inputs.shownDownloader(storedBundleID: first.bundleIdentifier) == "")
        #expect(inputs.shownDownloader(storedBundleID: "org.example.gone") == "")
        #expect(inputs.shownDownloader(storedBundleID: second.bundleIdentifier) == second.bundleIdentifier)
        #expect(HandoffSettingsInputs.storedDownloader(forSelection: "") == nil)
        #expect(HandoffSettingsInputs.storedDownloader(forSelection: second.bundleIdentifier) == second.bundleIdentifier)
        #expect(HandoffSettingsInputs(applications: [cloud], cloudApplicationName: nil, automaticPrefersCloud: false).shownDownloader(storedBundleID: "x") == "")
    }
}
