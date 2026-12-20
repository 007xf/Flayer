import Foundation
import Testing
@testable import Flayer

@Suite("Library tools gating", OfflineDiskIsolation())
@MainActor
struct LibraryToolsGatingTests {
    private func localSource() -> CinemaSource { CinemaSource(kind: .localFolder, name: "n", path: "/x") }

    // MARK: File organizer

    @Test func theOrganizerFormDoesNotOpenWhileAnySwitchIsOff() throws {
        for (vod, cinema, organizer) in [(false, true, true), (true, false, true), (true, true, false), (false, false, false)] {
            let made = try FormSessions.make(vod: vod, cinema: cinema, organizer: organizer)
            defer { FormSessions.clean(made) }
            FileOrganizerDialog.present(session: made.session, source: localSource(), window: nil, startOn: .plan)
            #expect(!FileOrganizerDialog.isOpen, "vod \(vod) cinema \(cinema) organizer \(organizer): the form did not open")
            #expect(!made.session.hasCinemaLoaded, "nothing built the cinema")
        }
    }

    @Test func theRecoveryNoticeOfTheLiveWatchFollowsEverySwitchItHangsUnder() async throws {
        let source = CinemaSource(id: "a", kind: .localFolder, name: "a", path: "/x/a", isOnline: true)
        for (vod, cinema, organizer) in [(true, true, true), (false, true, true), (true, false, true), (true, true, false)] {
            let made = try FormSessions.make(vod: vod, cinema: cinema, organizer: organizer)
            defer { FormSessions.clean(made) }
            let watch = OrganizerRecoveryWatch.live(session: made.session, inspect: { _ in [UUID()] })
            await watch.check(sources: [source])
            let shown = watch.noticeText != nil
            #expect(shown == (vod && cinema && organizer), "vod \(vod) cinema \(cinema) organizer \(organizer)")
            #expect(watch.unfinished.isEmpty == !(vod && cinema && organizer))
            if shown {
                made.prefs.setLocalFeature(.fileOrganizer, enabled: false)
                #expect(watch.noticeText == nil, "switching the organizer off silences a notice that was showing")
            }
            #expect(!made.session.hasCinemaLoaded)
        }
    }

    // MARK: Offline prefetch

    private let episode = URL(string: "https://dav.example.com/dav/Series/E01.mp4")!

    private func offlinePreferences(vod: Bool = true, offline: Bool = true) -> FlayerPreferences {
        var prefs = FlayerPreferences()
        prefs.vodEnabled = vod
        prefs.offlinePrefetchEnabled = offline
        prefs.webDAVServers = [FlayerWebDAVServer(name: "Home WebDAV", baseURL: URL(string: "https://dav.example.com/dav")!, userName: "fixture")]
        return prefs
    }

    @Test func aBuildThatShipsWithEverythingOffHasNoOfflineAndNoCinemaEntryPoint() {
        let shipped = FlayerPreferences()
        #expect(!shipped.allowsLocal(.offlinePrefetch) && !shipped.allowsLocal(.cinema))
        var withServer = shipped
        withServer.webDAVServers = offlinePreferences().webDAVServers
        #expect(!OfflinePrefetchPopoverRules.isOffered(preferences: withServer, kind: .series, episodeURL: episode))
        #expect(OfflineGrantRules.formState(offlineOn: shipped.allowsLocal(.offlinePrefetch), isPikPak: false, address: "https://dav.example.com/dav", userName: "") == .absent)
    }

    @Test func theOfflineEntryPointsAreAbsentWhileAnySwitchIsOff() throws {
        for (vod, offline) in [(false, true), (true, false), (false, false)] {
            let prefs = offlinePreferences(vod: vod, offline: offline)
            #expect(!OfflinePrefetchPopoverRules.isOffered(preferences: prefs, kind: .series, episodeURL: episode), "vod \(vod) offline \(offline)")
            let server = prefs.webDAVServers[0]
            #expect(OfflineGrantRules.rowState(offlineOn: prefs.allowsLocal(.offlinePrefetch), server: server, isGranted: true) == .absent)
            #expect(OfflineGrantRules.formState(offlineOn: prefs.allowsLocal(.offlinePrefetch), isPikPak: false, address: "https://dav.example.com/dav", userName: "") == .absent)
            let made = try FormSessions.make(vod: vod, cinema: true, organizer: false)
            defer { FormSessions.clean(made) }
            made.prefs.value.offlinePrefetchEnabled = offline
            #expect(!OfflineEpisodesSheet.mayPresent(session: made.session), "the management form may not open (vod \(vod) offline \(offline))")
            OfflineEpisodesSheet.present(session: made.session, window: nil)
            #expect(made.session.offlineIfLoaded == nil, "nothing built the offline controller")
        }
    }

    @Test func theOfflineEntryPointsExistWithTheMasterAndTheirOwnSwitch() {
        let prefs = offlinePreferences()
        #expect(OfflinePrefetchPopoverRules.isOffered(preferences: prefs, kind: .series, episodeURL: episode))
        #expect(OfflineGrantRules.rowState(offlineOn: prefs.allowsLocal(.offlinePrefetch), server: prefs.webDAVServers[0], isGranted: false) == .switchRow(isOn: false))
        #expect(OfflineGrantRules.formState(offlineOn: prefs.allowsLocal(.offlinePrefetch), isPikPak: false, address: "https://dav.example.com/dav", userName: "") == .available)
    }

    @Test func theOfflineServiceIsNotBuiltWhileTheSwitchIsOffAndIsBuiltOnlyOnFirstUse() throws {
        let made = try FormSessions.make(vod: true, cinema: true, organizer: false)
        defer { FormSessions.clean(made) }
        let parent = made.folder.appendingPathComponent("offline", isDirectory: true)
        let controller = OfflineEpisodesController(preferences: { made.prefs }, cacheParent: { parent })
        #expect(throws: OfflineEpisodeError.disabled) { try controller.service() }
        #expect(!controller.hasService && !FileManager.default.fileExists(atPath: parent.path), "no folder was made")
        controller.itemChanged(url: episode)
        #expect(controller.job == nil && !controller.hasService)
        made.prefs.setLocalFeature(.offlinePrefetch, enabled: true)
        _ = try controller.service()
        #expect(controller.hasService && FileManager.default.fileExists(atPath: parent.path))
        made.prefs.setLocalFeature(.offlinePrefetch, enabled: false)
        #expect(throws: OfflineEpisodeError.disabled) { try controller.service() }
    }

    @Test func aPlayingItemChangeDoesNothingWithoutARememberedSeriesOrAGrant() async throws {
        let made = try FormSessions.make(vod: true, cinema: true, organizer: false)
        defer { FormSessions.clean(made) }
        made.prefs.setLocalFeature(.offlinePrefetch, enabled: true)
        made.prefs.value.webDAVServers = offlinePreferences().webDAVServers
        let controller = OfflineEpisodesController(preferences: { made.prefs }, cacheParent: { made.folder.appendingPathComponent("offline", isDirectory: true) })
        controller.itemChanged(url: episode)
        controller.itemChanged(url: nil)
        #expect(controller.job == nil && !controller.hasService, "no series is remembered")
        let title = TitleDetailLocal(titleKey: "fixture-series", displayTitle: "星环战记", kind: .series, // l10n-ignore
                                     files: [TitleDetailFile(id: 1, url: episode, title: "E01", season: 1, episode: 1)])
        controller.remember(title)
        controller.itemChanged(url: episode)
        #expect(controller.job == nil && !controller.hasService, "the server has no grant, so nothing is fetched and no service is built")
    }

    private func detailPage(drive: Bool, address: URL, kind: TitleDetailKind = .series) -> TitleDetailLocal {
        // The second row has no persistent media ID. The real queue selects it but rejects it in local preflight,
        // before version lookup, network or credential access.
        let first = TitleDetailFile(id: 1, url: address, title: "E01", season: 1, episode: 1)
        let second = TitleDetailFile(id: -2, url: address.deletingLastPathComponent().appendingPathComponent("E02.mp4"),
                                     title: "E02", season: 1, episode: 2)
        return TitleDetailLocal(titleKey: "fixture-series", displayTitle: "星环战记", kind: kind, // l10n-ignore
                                files: [first, second], preferredFileID: first.id, isDrive: drive)
    }

    @Test(arguments: [false, true])
    func aLoadedDetailRestoresAutomaticPrefetchWithoutOpeningThePopover(drive: Bool) async throws {
        let made = try FormSessions.make()
        defer { FormSessions.clean(made) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: made.folder)
        try await FlayerUITestEnvironment.$renderRoot.withValue(root) {
            OfflinePlaybackCoordinatorTests.isolateEffects(made.session, preferences: made.prefs)
            OfflinePlaybackCoordinatorTests.expectLocalRejection(made.prefs)
            let title = detailPage(drive: drive, address: episode)
            made.prefs.setLocalFeature(.offlinePrefetch, enabled: true)
            let server = offlinePreferences().webDAVServers[0]
            made.prefs.value.webDAVServers = [server]
            try made.prefs.setOfflineExportPermission(.clearPersonalFileExport, for: server)
            do {
                let previous = OfflineEpisodesController(preferences: { made.prefs })
                try await previous.setPolicy(.init(nextCount: 1), for: title, playing: episode)
            }
            #expect(made.session.offlineIfLoaded == nil)
            made.session.rememberOfflineSeries(title)
            let current = try #require(made.session.offlineIfLoaded)
            #expect(current.remembered[title.titleKey] == title)
            #expect(!current.hasService && current.job == nil)
            current.itemChanged(url: episode)
            await current.waitForItemChange()
            let job = try #require(current.job)
            #expect(job.titleKey == title.titleKey && !job.isRunning && job.failure == nil)
            #expect(job.selected == 1 && job.done == 1 && job.skipped == [.unsupported])
        }
    }

    @Test(arguments: [false, true])
    func aDetailWithoutBothSwitchesAndAGrantedEpisodeDoesNotCreateAController(drive: Bool) throws {
        let made = try FormSessions.make()
        defer { FormSessions.clean(made) }
        let title = detailPage(drive: drive, address: episode)
        let server = offlinePreferences().webDAVServers[0]
        made.prefs.setLocalFeature(.offlinePrefetch, enabled: true)
        made.prefs.value.webDAVServers = [server]
        made.session.rememberOfflineSeries(title)
        #expect(made.session.offlineIfLoaded == nil, "no grant")
        try made.prefs.setOfflineExportPermission(.clearPersonalFileExport, for: server)
        made.session.rememberOfflineSeries(detailPage(drive: drive, address: episode, kind: .film))
        made.session.rememberOfflineSeries(detailPage(drive: drive, address: URL(string: "https://dav.example.com/other/E01.mp4")!))
        made.session.rememberOfflineSeries(detailPage(drive: drive, address: made.folder.appendingPathComponent("E01.mp4")))
        #expect(made.session.offlineIfLoaded == nil, "not a series, outside the grant, or local")
        made.prefs.setLocalFeature(.offlinePrefetch, enabled: false)
        made.session.rememberOfflineSeries(title)
        #expect(made.session.offlineIfLoaded == nil, "the feature is off")
        made.prefs.setLocalFeature(.offlinePrefetch, enabled: true)
        made.prefs.value.vodEnabled = false
        made.session.rememberOfflineSeries(title)
        #expect(made.session.offlineIfLoaded == nil, "the master is off")
    }

    // MARK: Every switch, one at a time

    /// The switches the entry depends on.
    enum Switch: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case master, cinema, organizer, offlinePrefetch, episodePatterns
        var testDescription: String { rawValue }

        func turnOff(_ prefs: inout FlayerPreferences) {
            switch self {
            case .master: prefs.vodEnabled = false
            case .cinema: prefs.cinemaEnabled = false
            case .organizer: prefs.fileOrganizerEnabled = false
            case .offlinePrefetch: prefs.offlinePrefetchEnabled = false
            case .episodePatterns: prefs.episodePatternsEnabled = false
            }
        }

        /// The entry points that must be absent with this switch off, and no others.
        var silences: Set<Entry> {
            switch self {
            case .master: return Set(Entry.allCases)
            case .cinema: return [.organizerRow, .cinemaMenu, .recoveryNotice]
            case .organizer: return [.organizerRow, .recoveryNotice]
            case .offlinePrefetch: return [.offlinePopover, .grantRow, .grantForm, .storedCopy, .toolsOffline]
            case .episodePatterns: return [.toolsPatterns]
            }
        }
    }

    enum Entry: String, CaseIterable, Sendable {
        case organizerRow, recoveryNotice, cinemaMenu, offlinePopover, grantRow, grantForm, storedCopy, toolsOffline, toolsPatterns
    }

    private func everythingOn() -> FlayerPreferences {
        var prefs = offlinePreferences()
        prefs.cinemaEnabled = true
        prefs.fileOrganizerEnabled = true
        prefs.episodePatternsEnabled = true
        return prefs
    }

    /// The entry points that exist under these preferences. The recovery notice is read from the live watch over a real session.
    private func present(under prefs: FlayerPreferences) async throws -> Set<Entry> {
        var found: Set<Entry> = []
        if FileOrganizerRules.isOffered(for: localSource(), preferences: prefs) { found.insert(.organizerRow) }
        let target = DriveCinemaTarget.localFile(URL(fileURLWithPath: "/fixture/Movies/a.mp4"))
        if DriveCinemaRules.menuState(preferences: prefs, target: target, actions: { Self.inertActions }) != nil { found.insert(.cinemaMenu) }
        if OfflinePrefetchPopoverRules.isOffered(preferences: prefs, kind: .series, episodeURL: episode) { found.insert(.offlinePopover) }
        let offlineOn = prefs.allowsLocal(.offlinePrefetch)
        if OfflineGrantRules.rowState(offlineOn: offlineOn, server: prefs.webDAVServers[0], isGranted: false) != .absent { found.insert(.grantRow) }
        if OfflineGrantRules.formState(offlineOn: offlineOn, isPikPak: false, address: "https://dav.example.com/dav", userName: "") != .absent { found.insert(.grantForm) }
        if TitleDetailOfflinePlay.mayHaveCopy(of: episode, preferences: prefs) { found.insert(.storedCopy) }
        let files = (1...3).map { TitleDetailFile(id: Int64($0), url: URL(fileURLWithPath: "/fixture/Shows/E\($0).mkv"), title: "E\($0)", season: 1, episode: $0,
                                                 technical: .init(container: "mkv", chapterCount: 0)) }
        let page = TitleDetailLocal(titleKey: "fixture-series", displayTitle: "星环战记", kind: .series, files: files, preferredFileID: 1) // l10n-ignore
        let items = TitleDetailToolsMenu.items(facts: TitleDetailToolsMenu.facts(preferences: prefs, local: page, selected: .numbered(1), isDrive: false, episodeURL: episode))
        if items.contains(.offlinePrefetch) { found.insert(.toolsOffline) }
        if items.contains(.episodePatterns) { found.insert(.toolsPatterns) }
        let made = try FormSessions.make()
        defer { FormSessions.clean(made) }
        made.prefs.value = prefs
        let watch = OrganizerRecoveryWatch.live(session: made.session, inspect: { _ in [UUID()] })
        await watch.check(sources: [CinemaSource(id: "a", kind: .localFolder, name: "a", path: "/x/a", isOnline: true)])
        if watch.noticeText != nil { found.insert(.recoveryNotice) }
        return found
    }

    @Test(arguments: Switch.allCases)
    func turningOneSwitchOffRemovesExactlyTheEntryPointsThatHangUnderIt(_ off: Switch) async throws {
        let all = try await present(under: everythingOn())
        #expect(all == Set(Entry.allCases), "with everything on every entry point exists")
        var prefs = everythingOn()
        off.turnOff(&prefs)
        let found = try await present(under: prefs)
        #expect(found.isDisjoint(with: off.silences), "\(off): still present \(found.intersection(off.silences).map(\.rawValue).sorted())")
        #expect(found == Set(Entry.allCases).subtracting(off.silences), "\(off): the others are untouched")
    }

    @Test func aBuildThatShipsWithEverythingOffHasNoEntryPointAtAll() async throws {
        var prefs = FlayerPreferences()
        prefs.webDAVServers = offlinePreferences().webDAVServers
        #expect(try await present(under: prefs).isEmpty)
    }


    // MARK: The cinema item of the drive browser

    @Test func theCinemaMenuItemNeverTouchesTheCinemaWhileItsSwitchIsOff() throws {
        let target = DriveCinemaTarget.localFile(URL(fileURLWithPath: "/fixture/Movies/a.mp4"))
        var built = 0
        for (vod, cinema) in [(false, true), (true, false), (false, false)] {
            var prefs = FlayerPreferences()
            prefs.vodEnabled = vod; prefs.cinemaEnabled = cinema
            let state = DriveCinemaRules.menuState(preferences: prefs, target: target, actions: { built += 1; return Self.inertActions })
            #expect(state == nil, "vod \(vod) cinema \(cinema)")
        }
        #expect(built == 0, "the actions (and so the cinema service) were never built")
        let made = try FormSessions.make(vod: false, cinema: true, organizer: false)
        defer { FormSessions.clean(made) }
        #expect(!made.session.hasCinemaLoaded)
    }

    @Test func theCinemaMenuItemIsReadWhenTheSwitchIsOnAndNothingElseIsOffered() {
        var prefs = FlayerPreferences()
        prefs.vodEnabled = true; prefs.cinemaEnabled = true
        let target = DriveCinemaTarget.localFile(URL(fileURLWithPath: "/fixture/Movies/a.mp4"))
        #expect(DriveCinemaRules.menuState(preferences: prefs, target: target, actions: { Self.inertActions }) == .canAdd)
        #expect(DriveCinemaRules.menuState(preferences: prefs, target: nil, actions: { Self.inertActions }) == nil, "a selection or a subtitle file has no target")
    }

    // MARK: The "…" menu of the title page

    @Test func theTitleMenuHasNoItemWhileItsSwitchOrTheMasterSwitchIsOff() throws {
        let files = (1...3).map { TitleDetailFile(id: Int64($0), url: URL(fileURLWithPath: "/fixture/Shows/E\($0).mkv"), title: "E\($0)", season: 1, episode: $0,
                                                 technical: .init(container: "mkv", chapterCount: 0)) }
        let page = TitleDetailLocal(titleKey: "fixture-series", displayTitle: "星环战记", kind: .series, files: files, preferredFileID: 1) // l10n-ignore
        func items(_ prefs: FlayerPreferences) -> [TitleDetailToolsMenu.Item] {
            TitleDetailToolsMenu.items(facts: TitleDetailToolsMenu.facts(preferences: prefs, local: page, selected: .numbered(1), isDrive: false, episodeURL: episode))
        }
        var on = offlinePreferences()
        on.episodePatternsEnabled = true
        #expect(items(on) == [.offlinePrefetch, .episodePatterns])
        var noPatterns = on; noPatterns.episodePatternsEnabled = false
        #expect(items(noPatterns) == [.offlinePrefetch])
        var noOffline = on; noOffline.offlinePrefetchEnabled = false
        #expect(items(noOffline) == [.episodePatterns])
        var noMaster = on; noMaster.vodEnabled = false
        #expect(items(noMaster).isEmpty)
        #expect(items(FlayerPreferences()).isEmpty, "a build ships with everything off: no button")
    }

    @Test func aStoredCopyIsNotAskedForWhileOfflinePrefetchIsOff() throws {
        let made = try FormSessions.make(vod: true, cinema: true, organizer: false)
        defer { FormSessions.clean(made) }
        for (vod, offline) in [(false, true), (true, false)] {
            let prefs = offlinePreferences(vod: vod, offline: offline)
            #expect(!TitleDetailOfflinePlay.mayHaveCopy(of: episode, preferences: prefs), "vod \(vod) offline \(offline)")
        }
        #expect(made.session.offlineIfLoaded == nil, "nothing built the offline controller")
    }

    @MainActor private static var inertActions: DriveCinemaActions {
        DriveCinemaActions(backend: DriveCinemaBackend(
            snapshot: { DriveCinemaSnapshot() }, localSource: { _ in nil }, stableURL: { _ in nil },
            addLocalFolder: { _ in "" }, addRemoteFolder: { _, _, _, _, _ in "" }, addLocalFile: { _ in }, addRemoteFile: { _, _, _ in },
            scan: { _ in }, removeSource: { _ in }, removeEntry: { _ in }, clearNotice: {}), show: { _, _ in })
    }
}
