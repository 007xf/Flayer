import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

@Suite("Cinema sources form: rules")
@MainActor struct CinemaSourcesTests {
    private let now = Date(timeIntervalSince1970: 100_000)

    private func source(_ kind: CinemaSourceKind = .localFolder, online: Bool = true) -> CinemaSource {
        CinemaSource(kind: kind, name: "盘A", path: "/a", isOnline: online) // l10n-ignore
    }

    @Test func theSubtitleSaysTypeCountAndWhenItWasScanned() {
        let value = source()
        let scanned = CinemaSourceScanSummary(entryCount: 7, lastScannedAt: now.addingTimeInterval(-3_600), lastError: nil)
        let text = CinemaSourcesRules.subtitle(value, summary: scanned, titleCount: 3, now: now)
        #expect(text.contains("7 部") && text.contains(" · ")) // l10n-ignore
        let before = CinemaSourcesRules.subtitle(value, summary: nil, titleCount: 3, now: now)
        #expect(before.contains("3 部")) // l10n-ignore
    }

    @Test func theSpokenValueIsCountAndLastScanAndAScanEndIsAnnouncedByName() {
        let value = source()
        let scanned = CinemaSourceScanSummary(entryCount: 7, lastScannedAt: now.addingTimeInterval(-3_600), lastError: nil)
        let spoken = CinemaSourcesRules.spokenValue(value, summary: scanned, titleCount: 3, now: now)
        #expect(spoken.hasPrefix("7 部，上次扫描 ")) // l10n-ignore
        #expect(CinemaSourcesRules.spokenValue(value, summary: nil, titleCount: 3, now: now) == "3 部") // l10n-ignore
        let a = CinemaSource(id: "s1", kind: .localFolder, name: "盘A", path: "/a"), b = CinemaSource(id: "s2", kind: .localFolder, name: "盘B", path: "/b") // l10n-ignore
        #expect(CinemaSourcesRules.finishedScans(old: ["s1", "s2"], new: ["s2"], sources: [a, b]) == ["盘A"]) // l10n-ignore
        #expect(CinemaSourcesRules.finishedScans(old: [], new: ["s1"], sources: [a, b]).isEmpty)
    }

    @Test func aFailedLastScanReplacesTheTimeWithTheError() {
        let broken = CinemaSourceScanSummary(entryCount: 2, lastScannedAt: now, lastError: "超时") // l10n-ignore
        let text = CinemaSourcesRules.subtitle(source(), summary: broken, titleCount: 0, now: now)
        #expect(text.hasPrefix("上次扫描出错：超时 · ")) // l10n-ignore
        #expect(text.hasSuffix(" · 2 部")) // l10n-ignore
        #expect(CinemaSourcesRules.hasScanError(broken))
        #expect(!CinemaSourcesRules.hasScanError(CinemaSourceScanSummary(entryCount: 1, lastScannedAt: nil, lastError: "")))
    }

    @Test func eachKindHasASymbolAndAnOfflineDiskHasItsOwn() {
        for kind in CinemaSourceKind.allCases { #expect(!CinemaSourcesRules.symbol(kind: kind, online: true).isEmpty) }
        #expect(CinemaSourcesRules.symbol(kind: .removableVolume, online: false) != CinemaSourcesRules.symbol(kind: .removableVolume, online: true))
    }

    @Test func titleCountsCountTitlesPerSourceOnce() {
        let a = CinemaTitle(id: "a", title: "a", category: .series, entries: [CinemaEntry(id: "1", sourceID: "s1", title: "a"), CinemaEntry(id: "2", sourceID: "s1", title: "a")])
        let b = CinemaTitle(id: "b", title: "b", category: .movie, entries: [CinemaEntry(id: "3", sourceID: "s1", title: "b"), CinemaEntry(id: "4", sourceID: "s2", title: "b")])
        let counts = CinemaSourcesRules.titleCounts([a, b])
        #expect(counts["s1"] == 2 && counts["s2"] == 1)
    }

    @Test func removedFilesGroupByIdentityOrNameAndYearNewestFirst() {
        let old = Date(timeIntervalSince1970: 10), recent = Date(timeIntervalSince1970: 90)
        let entries = [
            CinemaEntry(id: "e1", sourceID: "s1", title: "星环战记", year: 2022, season: 1, episode: 1, addedAt: old, identityKey: "id-1"), // l10n-ignore
            CinemaEntry(id: "e2", sourceID: "s1", title: "星环战记", year: 2022, season: 1, episode: 2, addedAt: recent, identityKey: "id-1"), // l10n-ignore
            CinemaEntry(id: "e3", sourceID: "s2", title: "晴空物语", year: 2020, addedAt: Date(timeIntervalSince1970: 50)), // l10n-ignore
            CinemaEntry(id: "e4", sourceID: "s2", title: "晴空物语", year: 2020, addedAt: Date(timeIntervalSince1970: 40)), // l10n-ignore
        ]
        let sources = [CinemaSource(id: "s1", kind: .localFolder, name: "盘A", path: "/a"), CinemaSource(id: "s2", kind: .localFolder, name: "盘B", path: "/b")] // l10n-ignore
        let groups = CinemaSourcesRules.groupExcluded(entries, sources: sources)
        #expect(groups.count == 2)
        #expect(groups[0].title == "星环战记" && groups[0].entryIDs == ["e1", "e2"]) // l10n-ignore
        #expect(groups[1].entryIDs == ["e3", "e4"] && groups[1].sourceName == "盘B") // l10n-ignore
        #expect(CinemaSourcesRules.removedTabTitle(groupCount: 0) == "已移除的影片") // l10n-ignore
        #expect(CinemaSourcesRules.removedTabTitle(groupCount: 2) == "已移除的影片 (2)") // l10n-ignore
    }

    @Test func theRowMenuOffersTheOrganizerOnlyForAnOnlineLocalFolderWithTheSwitchOn() {
        #expect(CinemaSourcesRules.rowMenu(for: source(), isScanning: false, organizerOn: true).showsOrganize)
        #expect(!CinemaSourcesRules.rowMenu(for: source(), isScanning: false, organizerOn: false).showsOrganize)
        #expect(!CinemaSourcesRules.rowMenu(for: source(online: false), isScanning: false, organizerOn: true).showsOrganize)
        #expect(!CinemaSourcesRules.rowMenu(for: source(.webDAV), isScanning: false, organizerOn: true).showsOrganize)
        #expect(!CinemaSourcesRules.rowMenu(for: source(.removableVolume), isScanning: false, organizerOn: true).showsOrganize)
        #expect(CinemaSourcesRules.rowMenu(for: source(), isScanning: true, organizerOn: false).scanTitle == "停止扫描") // l10n-ignore
        #expect(CinemaSourcesRules.rowMenu(for: source(), isScanning: false, organizerOn: false).scanTitle == "扫描") // l10n-ignore
        #expect(CinemaSourcesRules.rowMenu(for: source(), isScanning: false, organizerOn: false).removeTitle == "移除来源…") // l10n-ignore
    }

    @Test func aRemoteDriveAddsOneRootSourceAndAMountedShareAddsAFolder() {
        func drive(_ kind: CinemaSourceKind, added: Bool = false) -> CinemaConnectableDrive {
            CinemaConnectableDrive(id: "d", displayName: "Share", kind: kind, rootURL: URL(fileURLWithPath: "/"), isAlreadyAdded: added)
        }
        #expect(CinemaSourcesRules.driveAdd(drive(.webDAV)) == .remote)
        #expect(CinemaSourcesRules.driveAdd(drive(.oneDrive)) == .remote)
        #expect(CinemaSourcesRules.driveAdd(drive(.mountedShare)) == .mountedFolder)
        #expect(CinemaSourcesRules.driveTitle(drive(.webDAV, added: true)).hasSuffix("（已添加）")) // l10n-ignore
    }

    @Test func returnAndEscapeCloseTheListButSayNoOnTheQuestion() {
        #expect(CinemaSourcesRules.keyOutcome(.return, page: .list, hasFocusedRow: false) == .done)
        #expect(CinemaSourcesRules.keyOutcome(.escape, page: .list, hasFocusedRow: false) == .done)
        let confirm = CinemaSourcesPage.confirmRemove(source())
        #expect(CinemaSourcesRules.keyOutcome(.return, page: confirm, hasFocusedRow: false) == .cancelRemove)
        #expect(CinemaSourcesRules.keyOutcome(.escape, page: confirm, hasFocusedRow: false) == .cancelRemove)
        #expect(CinemaSourcesRules.keyOutcome(.delete, page: .list, hasFocusedRow: true) == .askRemove)
        #expect(CinemaSourcesRules.keyOutcome(.delete, page: .list, hasFocusedRow: false) == .nothing)
        #expect(CinemaSourcesRules.keyOutcome(.delete, page: confirm, hasFocusedRow: true) == .nothing)
    }

    // MARK: View level (stage 2)

    @Test func theListHeightGrowsWithTheRowsWithinItsBounds() {
        #expect(CinemaSourcesRules.listHeight(rowCount: 0) == FlayerMetrics.cinemaSourcesListMinHeight)
        #expect(CinemaSourcesRules.listHeight(rowCount: 100) == FlayerMetrics.cinemaSourcesListMaxHeight)
        #expect(CinemaSourcesRules.listHeight(rowCount: 4) >= CinemaSourcesRules.listHeight(rowCount: 2))
    }

    @Test func aRowModelCarriesTheSubtitleTheScanStateAndTheMenu() {
        let local = source()
        let remote = CinemaSource(kind: .webDAV, name: "盘B", path: "/b", isOnline: false) // l10n-ignore
        let summaries = [local.id: CinemaSourceScanSummary(entryCount: 4, lastScannedAt: now, lastError: "读取失败")] // l10n-ignore
        let data = CinemaSourcesData.make(sources: [local, remote], summaries: summaries, titles: [], scanning: [remote.id], excluded: [], drives: [],
                                          organizerOn: true, isLoaded: true, page: .list, tab: .sources, isAdding: false, error: nil, now: now)
        #expect(data.rows.count == 2)
        #expect(data.rows[0].hasError && !data.rows[0].isScanning && data.rows[0].menu.showsOrganize)
        #expect(data.rows[1].isScanning && !data.rows[1].menu.showsOrganize)
        #expect(data.isScanningAll)
        #expect(CinemaSourcesRules.rowValue(data.rows[1]) == FL("正在扫描…"))
        #expect(CinemaSourcesRules.scanAllTitle(isScanningAll: true) == FL("停止全部扫描"))
        #expect(CinemaSourcesRules.scanAllTitle(isScanningAll: false) == FL("全部扫描"))
    }

    @Test func theRemovedTabTitleCountsGroupsNotFiles() {
        let entries = [CinemaEntry(id: "a", sourceID: "s", title: "甲", category: .movie), CinemaEntry(id: "b", sourceID: "s", title: "甲", category: .movie)] // l10n-ignore
        let data = CinemaSourcesData.make(sources: [], summaries: [:], titles: [], scanning: [], excluded: entries, drives: [], organizerOn: false,
                                          isLoaded: true, page: .list, tab: .removed, isAdding: false, error: nil)
        #expect(data.excludedGroups.count == 1)
        #expect(data.removedTitle == CinemaSourcesRules.removedTabTitle(groupCount: 1))
    }

    @Test func aDriveAlreadyAddedIsNotAnEnabledMenuItem() {
        let added = CinemaConnectableDrive(id: "d", displayName: "网盘", kind: .webDAV, rootURL: URL(fileURLWithPath: "/"), isAlreadyAdded: true) // l10n-ignore
        let fresh = CinemaConnectableDrive(id: "e", displayName: "网盘", kind: .webDAV, rootURL: URL(fileURLWithPath: "/"), isAlreadyAdded: false) // l10n-ignore
        #expect(!CinemaSourcesRules.isDriveItemEnabled(added) && CinemaSourcesRules.isDriveItemEnabled(fresh))
    }

    @Test func theFolderPanelAsksForOneDirectoryOnly() {
        let panel = CinemaSourcesFlow.makePanel()
        #expect(panel.canChooseDirectories && !panel.canChooseFiles && !panel.allowsMultipleSelection)
        #expect(panel.prompt == FL("添加"))
    }

    @Test(arguments: [FlayerL10n.Language.de, .ru])
    func longSubtitlesLeaveTheTrailingControlsClear(language: FlayerL10n.Language) throws {
        try FlayerL10n.$override.withValue(language) {
            for scanning in [true, false] {
                let volume = source(.removableVolume, online: scanning)
                let reason = String(repeating: FL("连接超时") + " ", count: 8)
                let summary = CinemaSourceScanSummary(entryCount: 1024, lastScannedAt: now, lastError: reason)
                let data = CinemaSourcesData.make(sources: [volume], summaries: [volume.id: summary], titles: [],
                                                  scanning: scanning ? [volume.id] : [], excluded: [], drives: [], organizerOn: false,
                                                  isLoaded: true, page: .list, tab: .sources, isAdding: false, error: nil, now: now)
                let model = try #require(data.rows.first)
                let value = CinemaSourcesRules.rowValue(model)
                #expect(value.contains(reason))
                #expect(value.contains(scanning ? FL("正在扫描…") : FL("未连接")))
                var frames: [String: CGRect] = [:]
                let view = CinemaSourcesDialogBody(data: data, actions: CinemaSourcesActions(), rowMeasurement: { frames[$0] = $1 })
                    .frame(width: FlayerMetrics.cinemaSourcesDialogWidth)
                    .flayerTextScaleRoot().flayerHostedRoot()
                let host = NSHostingView(rootView: view)
                host.frame = CGRect(origin: .zero, size: host.fittingSize)
                let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                defer { window.contentView = nil; window.close() }
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                let row = try #require(frames["row"])
                let text = try #require(frames["text"])
                let actions = try #require(frames["actions"])
                #expect(row.width <= FlayerMetrics.cinemaSourcesDialogWidth - 2 * FlayerSpace.xl)
                #expect(text.width > 0 && text.minX >= row.minX)
                #expect(text.maxX < actions.minX && actions.maxX <= row.maxX)
                #expect(actions.width > FlayerMetrics.rowButton)
                #expect(abs(text.midY - actions.midY) <= 0.5)
            }
        }
    }

    @Test func theFormBodyHostsEveryPageAndTabFromData() {
        let local = source()
        for page in [CinemaSourcesPage.list, .confirmRemove(local)] {
            for tab in [CinemaSourcesTab.sources, .removed] {
                let data = CinemaSourcesData.make(sources: [local], summaries: [:], titles: [], scanning: [], excluded: [], drives: [], organizerOn: true,
                                                  isLoaded: true, page: page, tab: tab, isAdding: false, error: "x")
                let host = NSHostingView(rootView: CinemaSourcesDialogBody(data: data, actions: CinemaSourcesActions()).frame(width: FlayerMetrics.cinemaSourcesDialogWidth))
                host.layoutSubtreeIfNeeded()
                #expect(host.fittingSize.height > 0)
            }
        }
    }

    // MARK: Added in the repair round

    @Test func aSourceWithoutATimeWritesNoTimeAndNoDanglingSeparator() {
        let none = CinemaSourceScanSummary(entryCount: 5, lastScannedAt: nil, lastError: nil)
        let text = CinemaSourcesRules.subtitle(source(), summary: none, titleCount: 0, now: now)
        #expect(text.contains("5 部")) // l10n-ignore
        #expect(!text.contains("上次") && !text.hasSuffix(" · ")) // l10n-ignore
        let empty = CinemaSourcesRules.subtitle(source(), summary: CinemaSourceScanSummary(entryCount: 1, lastScannedAt: nil, lastError: ""), titleCount: 0, now: now)
        #expect(!empty.contains("上次")) // l10n-ignore
    }

    /// A service on a temporary library with no connected drive and no mounted share.
    private func makeService() throws -> (CinemaService, URL, FlayerPreferencesStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-cinema-sources-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let drives = RemoteDriveRegistry()
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"), drives: drives)
        let store = try CinemaStore(path: library.databaseURL.path, artworkDirectories: library.artworkDirectories)
        let prefs = FlayerPreferencesStore(fileURL: root.appendingPathComponent("preferences.json"), mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.onlinePosterMatching = false
        let posters = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true)
        let art = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { false }, isPassive: true,
                                       artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let service = CinemaService(library: library, store: store, artwork: art, preferencesProvider: { prefs },
                                    drivesProvider: { drives }, mountedSharesProvider: { [] })
        return (service, root, prefs)
    }

    @Test func aMountedShareIsAddedAsAFolderAndNeverAsARemoteDrive() async throws {
        let (service, root, prefs) = try makeService()
        defer { withExtendedLifetime(prefs) { service.stop(); try? FileManager.default.removeItem(at: root) } }
        let share = root.appendingPathComponent("share", isDirectory: true)
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
        let drive = CinemaConnectableDrive(id: "m1", displayName: "示例共享", kind: .mountedShare, rootURL: share, isAlreadyAdded: false) // l10n-ignore
        try await CinemaSourcesRules.add(drive, to: service)
        #expect(service.sources.count == 1)
        #expect(service.sources.allSatisfy { !$0.kind.isRemote && $0.shareID == nil }, "a mounted share never goes through addRemoteDriveSource")
        #expect(service.sources.first?.name == "示例共享") // l10n-ignore
    }

    @Test func aRemoteDriveGoesThroughTheRemotePathAndFailsCleanlyWithoutOne() async throws {
        let (service, root, prefs) = try makeService()
        defer { withExtendedLifetime(prefs) { service.stop(); try? FileManager.default.removeItem(at: root) } }
        let drive = CinemaConnectableDrive(id: "gone", displayName: "示例网盘", kind: .webDAV, rootURL: URL(string: "https://drive.invalid/")!, isAlreadyAdded: false) // l10n-ignore
        do {
            try await CinemaSourcesRules.add(drive, to: service)
            Issue.record("a drive that is not connected must not become a source")
        } catch {
            #expect(error as? CinemaError == .sourceUnavailable, "the remote path is the one that refuses an unknown drive")
            #expect(CinemaSourcesRules.failureText(.add, error: error).isEmpty == false)
        }
        #expect(service.sources.isEmpty)
    }

    /// Gated like the other render tests: it builds a fixture session and hosts real views.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_RENDER_UI_TEST"] == "1"))
    func everyCinemaSurfaceIsBuiltWithoutTheService() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-render-cinema-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: work)
        let inMemory = FlayerInMemoryDefaults()
        try FlayerUITestEnvironment.$renderRoot.withValue(root) {
            try FlayerUITestEnvironment.$renderDefaults.withValue(inMemory) {
                let preferences = FlayerPreferencesStore(fileURL: FlayerPreferencesStore.fileURL)
                try FlayerPreferencesStore.$scopedStore.withValue(preferences) {
                    let fixture = try FlayerRenderFixture(work: work)
                    defer { fixture.library.close() }
                    let surfaces = FlayerRenderSurfaces.all.filter { $0.name.hasPrefix("cinema-") || $0.name == "design-shelf" }
                    #expect(surfaces.count >= 38, "the cinema group and the shelf gallery")
                    for surface in surfaces {
                        let env = FlayerRenderEnv(fixture: fixture, options: FlayerRenderOptions(), appearance: .light, frame: nil, size: surface.size)
                        let built = try surface.build(env)
                        built.view.frame = NSRect(origin: .zero, size: built.size ?? surface.size)
                        built.view.layoutSubtreeIfNeeded()
                        let session = try fixture.homeFixture().session
                        #expect(!session.hasCinemaLoaded && !session.hasVodLoaded, "\(surface.name): no cinema service and no 影视 store")
                        #expect(!fixture.session.hasCinemaLoaded, "\(surface.name): the main session neither")
                    }
                }
            }
        }
    }
}
