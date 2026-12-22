import Foundation
import Testing
@testable import Flayer

@Suite("Cinema add button, menu items and the removal question")
@MainActor struct CinemaAddButtonTests {
    private func makeSession(cinema: Bool, vod: Bool = true, creators: Bool = true) throws -> (FlayerSession, FlayerPreferencesStore, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-cinema-add-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                    library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: c)
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"))
        prefs.value.vodEnabled = vod
        prefs.value.cinemaEnabled = cinema
        prefs.value.setVodOptIn(.creatorSubscriptions, to: creators)
        prefs.attach(to: session)
        return (session, prefs, folder)
    }

    private var localFile: CinemaTarget { .localFile(URL(fileURLWithPath: "/tmp/synthetic-film.mkv")) }

    @Test func theTitleSaysWhatTheButtonDoes() {
        #expect(CinemaAddRules.title(isInCinema: false) == "添加到影院") // l10n-ignore
        #expect(CinemaAddRules.title(isInCinema: true) == "从影院移除…") // l10n-ignore
        #expect(CinemaMenuItems.title(isInCinema: true) == CinemaAddRules.title(isInCinema: true))
    }

    @Test func theRemovalQuestionForATitleNamesItAndStaysOnTheTitle() {
        let prompt = CinemaAddRules.removalPrompt(name: "时轨之门", isSource: false) // l10n-ignore
        #expect(prompt.title.contains("时轨之门")) // l10n-ignore
        #expect(prompt.title.hasPrefix("从影院移除")) // l10n-ignore
        #expect(prompt.symbol == "trash" && prompt.confirmTitle == "从影院移除") // l10n-ignore
    }

    @Test func theRemovalQuestionForASourceSaysItsFilesStay() {
        let prompt = CinemaAddRules.removalPrompt(name: "星环战记", isSource: true) // l10n-ignore
        #expect(prompt.title.hasPrefix("移除来源")) // l10n-ignore
        #expect(prompt.symbol == "exclamationmark.triangle" && prompt.confirmTitle == "移除来源") // l10n-ignore
        #expect(!prompt.message.isEmpty)
    }

    @Test func aFailureNamesTheAction() {
        let adding = CinemaAddRules.failureText(adding: true, error: CinemaError.sourceUnavailable)
        let removing = CinemaAddRules.failureText(adding: false, error: CinemaError.sourceUnavailable)
        #expect(adding != removing)
    }

    @Test func nothingIsOfferedWithTheCinemaOff() throws {
        let (_, prefs, folder) = try makeSession(cinema: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(!CinemaAddRules.isOffered(localFile, preferences: prefs.value))
        #expect(!CinemaAddRules.isButtonShown(preferences: prefs.value))
    }

    @Test func nothingIsOfferedWithTheMasterSwitchOff() throws {
        let (_, prefs, folder) = try makeSession(cinema: true, vod: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(!CinemaAddRules.isOffered(localFile, preferences: prefs.value))
    }

    @Test func aCreatorsItemNeedsTheCreatorSwitchToo() throws {
        let (_, on, folderOn) = try makeSession(cinema: true, creators: true)
        let (_, off, folderOff) = try makeSession(cinema: true, creators: false)
        defer { try? FileManager.default.removeItem(at: folderOn); try? FileManager.default.removeItem(at: folderOff) }
        let feed = CreatorFeedListing(id: UUID(), name: "Channel", itemCount: 1)
        let item = CreatorItemListing(id: "clip", title: "Short", date: nil, hasMedia: true, canOpenOriginal: true)
        #expect(CinemaAddRules.isOffered(.creator(feed, item), preferences: on.value))
        #expect(!CinemaAddRules.isOffered(.creator(feed, item), preferences: off.value))
        #expect(CinemaAddRules.isOffered(localFile, preferences: off.value))
    }

    @Test func askingWithTheCinemaOffBuildsNoServiceAndAnswersNo() async throws {
        let (session, _, folder) = try makeSession(cinema: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(!session.cinemaContains(localFile))
        await session.cinemaAdd(localFile)
        await session.cinemaRemove(localFile)
        await session.cinemaToggle(localFile)
        #expect(!session.hasCinemaLoaded)
    }

    @Test func aHiddenMenuItemIsNilAndAVisibleOneNeverBuildsTheService() throws {
        let (off, _, folderOff) = try makeSession(cinema: false)
        defer { try? FileManager.default.removeItem(at: folderOff) }
        #expect(CinemaMenuItems.menuItem(localFile, session: off) == nil)
        #expect(!off.hasCinemaLoaded)
    }

    @Test func removalAlwaysAsksAndACancelLeavesTheCinemaAlone() async throws {
        let (session, prefs, folder) = try makeSession(cinema: true)
        defer { withExtendedLifetime(prefs) { session.cinemaStorage?.stop(); try? FileManager.default.removeItem(at: folder) } }
        var asked: [CinemaRemovalPrompt] = []
        session.cinemaRemovalConfirmer.confirm = { prompt in asked.append(prompt); return false }
        let asked1 = await session.cinemaConfirmRemoval(named: "晴空物语", isSource: false) // l10n-ignore
        #expect(!asked1)
        #expect(asked.count == 1 && asked[0].title.contains("晴空物语")) // l10n-ignore
        // A removal of something that is not in the cinema still asks first, and does nothing after a no.
        await session.cinemaRemove(localFile)
        #expect(asked.count == 2)
    }

    // MARK: The switch table (task-split 1.7)

    /// Each switch the task depends on, turned off alone.
    enum Switch: String, CaseIterable, Sendable {
        case master, cinema, creator, organizer, history, posterMatching, enrichment

        func turnOff(_ preferences: inout FlayerPreferences) {
            switch self {
            case .master: preferences.vodEnabled = false
            case .cinema: preferences.cinemaEnabled = false
            case .creator: preferences.setVodOptIn(.creatorSubscriptions, to: false)
            case .organizer: preferences.setLocalFeature(.fileOrganizer, to: false)
            case .history: preferences.persistHistory = false
            case .posterMatching: preferences.onlinePosterMatching = false
            case .enrichment: preferences.cinema.onlineEnrichment = false
            }
        }

        /// The entries that must be absent (not disabled: absent) with this switch off and every other one on.
        var absent: Set<String> {
            switch self {
            case .master, .cinema:
                ["vod", "creator", "localFile", "localFolder", "remoteFile", "remoteFolder", "button", "route", "form", "organizerRow", "organizerNotice", "retryLookup"]
            case .creator: ["creator"]
            case .organizer: ["organizerRow", "organizerNotice"]
            case .history: ["markWatched", "retryLookup"]
            case .posterMatching, .enrichment: ["retryLookup"]
            }
        }
    }

    private func allOn() -> FlayerPreferences {
        var preferences = FlayerPreferences()
        preferences.vodEnabled = true
        preferences.cinemaEnabled = true
        preferences.setVodOptIn(.creatorSubscriptions, to: true)
        preferences.setLocalFeature(.fileOrganizer, to: true)
        preferences.persistHistory = true
        preferences.onlinePosterMatching = true
        preferences.cinema.onlineEnrichment = true
        return OnlinePosterConsentFixture.accepting(preferences)
    }

    /// Which entry points exist under these preferences, by the rules every one of them calls.
    private func presence(_ preferences: FlayerPreferences) -> [String: Bool] {
        let vodTitle = VodTitle(id: "v", titleKey: "k", title: "时轨之门", offers: []) // l10n-ignore
        let feed = CreatorFeedListing(id: UUID(), name: "Channel", itemCount: 1)
        let item = CreatorItemListing(id: "clip", title: "Short", date: nil, hasMedia: true, canOpenOriginal: true)
        let share = NetworkShareEntry(url: URL(string: "https://drive.invalid/a.mkv")!, name: "a.mkv", kind: .media, size: nil, modified: nil)
        let folder = CinemaSource(kind: .localFolder, name: "示例影片", path: "/tmp/x") // l10n-ignore
        let organizerOn = preferences.allowsLocal(.fileOrganizer)
        let notices = CinemaPageRules.notices(phase: .content, lastError: nil, organizerOn: organizerOn, organizerText: "o", sources: [], hasTitles: true, lastNotice: nil)
        let film = CinemaTitle(id: "t", title: "时轨之门", category: .movie, entries: [CinemaEntry(id: "e", sourceID: "s", title: "时轨之门")]) // l10n-ignore
        let markWatched = CinemaPageRules.tileMenu(for: film, historyOn: preferences.persistHistory).flatMap { $0 }
            .first { if case .markWatched = $0.action { true } else { false } }
        return [
            "vod": CinemaAddRules.isOffered(.vod(vodTitle, offer: nil), preferences: preferences),
            "creator": CinemaAddRules.isOffered(.creator(feed, item), preferences: preferences),
            "localFile": CinemaAddRules.isOffered(.localFile(URL(fileURLWithPath: "/tmp/a.mkv")), preferences: preferences),
            "localFolder": CinemaAddRules.isOffered(.localFolder(URL(fileURLWithPath: "/tmp")), preferences: preferences),
            "remoteFile": CinemaAddRules.isOffered(.remoteFile(driveID: "d", entry: share), preferences: preferences),
            "remoteFolder": CinemaAddRules.isOffered(.remoteFolder(driveID: "d", url: URL(string: "https://drive.invalid/")!, itemID: nil, name: nil), preferences: preferences),
            "button": CinemaAddRules.isButtonShown(preferences: preferences),
            "route": CinemaPageAccess.page(.cinema, cinemaEnabled: preferences.allowsLocal(.cinema)) == .cinema,
            "form": preferences.allowsLocal(.cinema),
            "organizerRow": CinemaSourcesRules.rowMenu(for: folder, isScanning: false, organizerOn: organizerOn).showsOrganize,
            "organizerNotice": notices.contains { if case .organizer = $0 { true } else { false } },
            "markWatched": markWatched?.isEnabled == true,
            "retryLookup": CinemaDetailRules.lookupAllowed(preferences)
        ]
    }

    @Test func withEverySwitchOnEveryEntryExists() {
        #expect(presence(allOn()).filter { !$0.value }.isEmpty)
    }

    @Test(arguments: Switch.allCases) func turnedOffAloneASwitchRemovesExactlyItsEntries(_ off: Switch) {
        var preferences = allOn()
        off.turnOff(&preferences)
        let missing = Set(presence(preferences).filter { !$0.value }.keys)
        #expect(missing == off.absent, "\(off.rawValue)")
    }

    @Test(arguments: [Switch.master, .cinema]) func withTheCinemaOrTheMasterSwitchOffNoFormAndNoServiceAreMade(_ off: Switch) throws {
        let (session, prefs, folder) = try makeSession(cinema: off != .cinema, vod: off != .master)
        defer { withExtendedLifetime(prefs) { try? FileManager.default.removeItem(at: folder) } }
        #expect(!session.cinemaOn)
        session.presentCinemaSources()
        #expect(session.cinemaPageStorage == nil, "the form does not even make the page's state")
        #expect(!session.hasCinemaLoaded)
        #expect(CinemaMenuItems.menuItem(.localFolder(folder), session: session) == nil)
    }

    // MARK: Removal against a temporary library (spec 4.9)

    /// A service on the session's own temporary library, with a local source for the files that the test writes.
    private func attachService(_ session: FlayerSession, prefs: FlayerPreferencesStore, root: URL) throws -> (CinemaService, CinemaStore, URL) {
        let library = session.controller.library
        let store = try CinemaStore(path: library.databaseURL.path, artworkDirectories: library.artworkDirectories)
        let posters = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true)
        let art = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { false }, isPassive: true,
                                       artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let service = CinemaService(library: library, store: store, artwork: art, preferencesProvider: { prefs },
                                    drivesProvider: { RemoteDriveRegistry() }, mountedSharesProvider: { [] })
        session.cinemaStorage = service
        let media = root.appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let local = CinemaSource(kind: .localFolder, name: "示例影片", path: media.resolvingSymlinksInPath().path) // l10n-ignore
        try store.upsertSource(local)
        return (service, store, media.resolvingSymlinksInPath())
    }

    @Test func removingAVodTitleLeavesTheLocalFileOfTheSameTitle() async throws {
        let (session, prefs, root) = try makeSession(cinema: true)
        let (service, _, media) = try attachService(session, prefs: prefs, root: root)
        defer { withExtendedLifetime(prefs) { service.stop(); try? FileManager.default.removeItem(at: root) } }
        let file = media.appendingPathComponent("时轨之门.2021.mkv") // l10n-ignore
        try Data("cinema fixture".utf8).write(to: file)
        await service.refresh().value
        let local = try await service.addLocalFile(file)
        let vod = VodTitle(id: "v", titleKey: "gate-2021", title: "时轨之门", year: 2021, offers: []) // l10n-ignore
        let added = try await service.addVodTitle(vod, preferredOffer: nil)
        #expect(service.isVodTitleInCinema(vod.titleKey))
        let target = CinemaTarget.vod(vod, offer: nil)
        #expect(session.cinemaContains(target))

        session.cinemaRemovalConfirmer.confirm = { _ in true }
        await session.cinemaRemove(target)

        let entries = service.snapshot.allTitles.flatMap(\.entries)
        #expect(!service.isVodTitleInCinema(vod.titleKey) && !entries.contains { $0.id == added.id })
        #expect(entries.contains { $0.id == local.id }, "the local file that the title merged with stays")
        #expect(entries.allSatisfy { $0.vod == nil })
    }

    @Test func aCancelledRemovalNeverReachesTheBackEnd() async throws {
        let (session, prefs, root) = try makeSession(cinema: true)
        let (service, _, _) = try attachService(session, prefs: prefs, root: root)
        defer { withExtendedLifetime(prefs) { service.stop(); try? FileManager.default.removeItem(at: root) } }
        let vod = VodTitle(id: "v", titleKey: "ring-2022", title: "星环战记", year: 2022, offers: []) // l10n-ignore
        _ = try await service.addVodTitle(vod, preferredOffer: nil)
        service.clearLastNotice()
        var asked = 0
        session.cinemaRemovalConfirmer.confirm = { _ in asked += 1; return false }
        await session.cinemaRemove(.vod(vod, offer: nil))
        #expect(asked == 1)
        #expect(service.isVodTitleInCinema(vod.titleKey), "the title is still there")
        #expect(service.lastNotice == nil && service.lastError == nil, "removeEntry reports a notice when it runs; it did not run")
        session.cinemaRemovalConfirmer.confirm = { _ in true }
        await session.cinemaRemove(.vod(vod, offer: nil))
        #expect(!service.isVodTitleInCinema(vod.titleKey))
        #expect(service.lastNotice == FL("已从影院移除"))
    }

    @Test func aRemoteTargetWhoseDriveKindCannotBeFoundSaysSo() async throws {
        let (session, prefs, root) = try makeSession(cinema: true)
        let (service, _, _) = try attachService(session, prefs: prefs, root: root)
        defer { withExtendedLifetime(prefs) { service.stop(); try? FileManager.default.removeItem(at: root) } }
        let share = NetworkShareEntry(url: URL(string: "https://drive.invalid/a.mkv")!, name: "a.mkv", kind: .media, size: nil, modified: nil)
        await session.cinemaAdd(.remoteFile(driveID: "missing", entry: share))
        #expect(session.ui.osd?.text == FlayerL10n.display(CinemaAddRules.failureText(adding: true, error: CinemaError.sourceUnavailable)))
        await session.cinemaAdd(.remoteFolder(driveID: "missing", url: URL(string: "https://drive.invalid/")!, itemID: nil, name: nil))
        #expect(session.ui.osd?.text == FlayerL10n.display(CinemaAddRules.failureText(adding: true, error: CinemaError.sourceUnavailable)))
        #expect(service.sources.filter(\.kind.isRemote).isEmpty)
    }

    @Test(arguments: [CinemaSourceKind.webDAV, .oneDrive, .quarkFS, .googleDrive, .mountedShare, .localFolder])
    func theAddedTargetsAreOfferedForEveryKindOfDriveWithTheSwitchesOn(_ kind: CinemaSourceKind) {
        // The rule layer offers a remote file or folder of any drive kind; the kind is looked up only when the item is used.
        let share = NetworkShareEntry(url: URL(string: "https://drive.invalid/a.mkv")!, name: "a.mkv", kind: .media, size: nil, modified: nil)
        #expect(CinemaAddRules.isOffered(.remoteFile(driveID: kind.rawValue, entry: share), preferences: allOn()))
        var off = allOn()
        off.cinemaEnabled = false
        #expect(!CinemaAddRules.isOffered(.remoteFile(driveID: kind.rawValue, entry: share), preferences: off))
    }
}
