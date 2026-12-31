import AppKit
import Combine
import Foundation
import os
import Testing
@testable import Flayer

/// Which films of the library a folder and a source of the drives show: the index, and the service that keeps it.
@Suite("Library pictures of the drives")
@MainActor struct DriveLibraryArtIndexTests {
    nonisolated private static let shelf = URL(fileURLWithPath: "/Volumes/Shelf")

    nonisolated private static func film(_ key: String, poster: Bool = true, title: String? = nil) -> DriveArtFilm {
        DriveArtFilm(key: key, sortTitle: title ?? key, poster: poster ? URL(fileURLWithPath: "/posters/\(key).jpg") : nil, still: StoredStillQuery(key: key, memberKeys: [key], isSeries: false))
    }
    nonisolated private static func films(_ list: DriveArtFilm...) -> [String: DriveArtFilm] { Dictionary(uniqueKeysWithValues: list.map { ($0.key, $0) }) }
    nonisolated private static func folder(_ url: URL, _ name: String? = nil, itemID: String? = nil) -> NetworkShareEntry {
        NetworkShareEntry(url: url, name: name ?? url.lastPathComponent, kind: .folder, size: nil, modified: nil, itemID: itemID)
    }
    private func keys(_ choice: DriveArtChoice?) -> [String] { choice?.films.map(\.key) ?? [] }

    // MARK: The index

    @Test func aFolderOfAVolumeShowsTheFilmsBelowIt() {
        let a = Self.shelf.appendingPathComponent("a"), ab = Self.shelf.appendingPathComponent("ab"), empty = Self.shelf.appendingPathComponent("c")
        let index = DriveLibraryArtIndex(films: Self.films(Self.film("one"), Self.film("two")), files: [
            DriveArtFile(url: ab.appendingPathComponent("deep/one.mkv"), filmKey: "one"), DriveArtFile(url: Self.shelf.appendingPathComponent("two.mkv"), filmKey: "two")
        ])
        let found = index.choices(below: Self.shelf, children: [Self.folder(a), Self.folder(ab), Self.folder(empty)])
        #expect(keys(found[ab]) == ["one"] && found[ab]?.isSingle == true)
        #expect(found[a] == nil, "a name that only begins the same is another folder")
        #expect(found.count == 1, "a film beside the folders is in none of them")
        #expect(keys(index.choices(at: [DriveArtPlace(id: "v", root: Self.shelf)])["v"]) == ["one", "two"], "the volume has both")
    }

    @Test func theNamesOfAWebAddressAreComparedDecodedAndWithoutTheUser() throws {
        let base = "https://drive.example:8443/dav/"
        let listed = try #require(URL(string: base + "%E6%98%9F%E7%8E%AF%20%E6%88%98%E8%AE%B0/")), played = try #require(URL(string: "HTTPS://someone@Drive.Example:8443/dav/%e6%98%9f%e7%8e%af%20%e6%88%98%e8%ae%b0/1.mkv"))
        let slash = try #require(URL(string: base + "a%2Fb/")), other = try #require(URL(string: "https://other.example:8443/dav/x/1.mkv"))
        let index = DriveLibraryArtIndex(films: Self.films(Self.film("one"), Self.film("two"), Self.film("three")), files: [
            DriveArtFile(url: played, filmKey: "one"), DriveArtFile(url: try #require(URL(string: base + "a/b/2.mkv")), filmKey: "two"), DriveArtFile(url: other, filmKey: "three")
        ])
        let found = index.choices(below: try #require(URL(string: base)), children: [Self.folder(listed), Self.folder(slash, "a/b"), Self.folder(try #require(URL(string: base + "x/")))])
        #expect(keys(found[listed]) == ["one"])
        #expect(found.count == 1, "an escaped slash is part of a name, and another server is another drive: \(found.keys)")
    }

    @Test func twoFilesOfOneFilmCountOnceAndTheOrderIsByName() {
        let a = Self.shelf.appendingPathComponent("a")
        let all = (0..<9).map { Self.film("k\($0)", poster: $0 != 1, title: "Film \(10 - $0)") }
        let index = DriveLibraryArtIndex(films: Dictionary(uniqueKeysWithValues: all.map { ($0.key, $0) }),
                                         files: all.flatMap { film in (0..<2).map { DriveArtFile(url: a.appendingPathComponent("\(film.key)-\($0).mkv"), filmKey: film.key) } })
        let choice = index.choices(below: Self.shelf, children: [Self.folder(a)])[a]
        #expect(keys(choice) == ["k8", "k7", "k6"], "Film 2, 3 and 4, as a person counts")
        #expect(choice?.isSingle == false)
        let single = DriveLibraryArtIndex(films: Self.films(all[0]), files: (0..<2).map { DriveArtFile(url: a.appendingPathComponent("\($0).mkv"), filmKey: "k0") })
        #expect(single.choices(below: Self.shelf, children: [Self.folder(a)])[a]?.isSingle == true, "two episodes of one title are one film")
    }

    @Test func theNinthFilmIsShownWhenItAloneHasAPosterAndNoneMeansOneFilm() {
        let a = Self.shelf.appendingPathComponent("a")
        func choice(_ withPoster: Int?) -> DriveArtChoice? {
            let all = (0..<9).map { (index: Int) in Self.film("k\(index)", poster: index == withPoster) }
            return DriveLibraryArtIndex(films: Dictionary(uniqueKeysWithValues: all.map { ($0.key, $0) }), files: all.map { DriveArtFile(url: a.appendingPathComponent($0.key + ".mkv"), filmKey: $0.key) })
                .choices(below: Self.shelf, children: [Self.folder(a)])[a]
        }
        #expect(keys(choice(8)) == ["k8"] && choice(8)?.isSingle == false, "\(String(describing: choice(8)))")
        #expect(keys(choice(nil)) == ["k0"] && choice(nil)?.films.first?.poster == nil)
    }

    @Test func addressesByIdentifierGiveNothingWithoutATrailAndTwoFoldersOfOneNameNeither() throws {
        let root = try #require(URL(string: "od://account/")), one = try #require(URL(string: "od://account/id1/Films")), two = try #require(URL(string: "od://account/id2/Films")), third = try #require(URL(string: "od://account/id3/Shows"))
        let file = try #require(URL(string: "od://account/id9/1.mkv")), level = [DriveArtLevel(url: root, name: "drive")]
        let children = [Self.folder(one, "Films"), Self.folder(two, "Films"), Self.folder(third, "Shows")]
        let bare = DriveLibraryArtIndex(films: Self.films(Self.film("k")), files: [DriveArtFile(url: file, filmKey: "k", driveID: "od")])
        #expect(bare.choices(below: root, children: children, levels: level).isEmpty)
        #expect(keys(bare.choices(at: [DriveArtPlace(id: "s", driveID: "od"), DriveArtPlace(id: "none")])["s"]) == ["k"], "the drive itself is known by its id")
        #expect(bare.choices(at: [DriveArtPlace(id: "none")]).isEmpty, "a source that nothing is known of has no films")
        func named(_ name: String) -> DriveLibraryArtIndex {
            DriveLibraryArtIndex(films: Self.films(Self.film("k")), files: [DriveArtFile(url: file, filmKey: "k", driveID: "od", trail: DriveArtTrail(root: DriveArtAddress(base: "od://account"), names: [name, "1.mkv"]))])
        }
        #expect(named("Films").choices(below: root, children: children, levels: level).isEmpty, "which of the two it is nobody can say")
        #expect(keys(named("Shows").choices(below: root, children: children, levels: level)[third]) == ["k"])
        #expect(named("Shows").choices(below: third, children: [Self.folder(one, "1.mkv")], levels: level + [DriveArtLevel(url: third, name: "Shows")]).isEmpty, "a file is no folder")
    }

    @Test func aScannedFolderIsKnownByItsIdWithinItsOwnDrive() throws {
        let root = try #require(URL(string: "od://account/")), films = try #require(URL(string: "od://account/id1/Films")), other = try #require(URL(string: "od://account/id2/Other"))
        let file = try #require(URL(string: "od://account/id9/1.mkv")), level = [DriveArtLevel(url: root, name: "drive")]
        func found(_ scanned: String) throws -> Set<URL> {
            let trail = DriveArtTrail(root: try #require(URL(string: scanned).flatMap(DriveArtAddress.init)), names: ["Deep", "1.mkv"])
            let index = DriveLibraryArtIndex(films: Self.films(Self.film("k")), files: [DriveArtFile(url: file, filmKey: "k", trail: trail)])
            return Set(index.choices(below: root, children: [Self.folder(films, "Films"), Self.folder(other, "Other")], levels: level).keys)
        }
        #expect(try found("od://account/id1/Films") == [films])
        #expect(try found("od://account/id1/Renamed") == [films], "the id is the folder, the name behind it may be an old one")
        #expect(try found("od://account/id7/Films").isEmpty)
        #expect(try found("od://elsewhere/id1/Films").isEmpty, "an id means nothing on another drive")
    }

    // MARK: What the scanner knows of OneDrive, and of a share

    private struct Tokens: CloudAccessTokenProviding {
        func accessToken() async throws -> String { "fixture" }
        func accessToken(replacing rejected: String) async throws -> String { "fixture" }
    }

    /// The real provider, the real scanner, the real addresses: the names a scan keeps are those the browser shows on the way down.
    @Test func aScanOfOneDriveLeadsToTheFoldersOneBrowses() async throws {
        let server = try await CloudStubServer.start { request, _ in
            if request.path.hasSuffix("/items/films/children") { return .json(#"{"value":[{"id":"series","name":"星环战记 第1季","folder":{}},{"id":"bare","name":"空","folder":{}}]}"#) } // l10n-ignore
            if request.path.hasSuffix("/items/series/children") { return .json(#"{"value":[{"id":"file","name":"星环战记.S01E01.mkv","file":{}}]}"#) } // l10n-ignore
            if request.path.hasSuffix("/root/children") { return .json(#"{"value":[{"id":"films","name":"影片 100% 收藏","folder":{}},{"id":"other","name":"别的","folder":{}}]}"#) } // l10n-ignore
            return .json(#"{"value":[]}"#)
        }
        defer { server.stop() }
        let provider = CloudOneDriveProvider(accountKey: CloudRandom.accountKey(), displayName: "OneDrive", client: CloudHTTPClient(service: .oneDrive, tokens: Tokens()),
                                             apiBase: try #require(URL(string: server.address + "/v1.0")), signInAgain: {}, needsSignIn: { false }, notice: { _ in }, downloadDirectory: { FileManager.default.temporaryDirectory })
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)
        let top = try await provider.list(provider.rootFolder), films = try #require(top.first { $0.itemID == "films" })
        let inner = try await provider.list(RemoteDriveFolder(url: films.url, itemID: films.itemID))
        let rootLevel = DriveArtLevel(url: provider.rootFolder.url, name: "OneDrive"), filmsLevel = DriveArtLevel(url: films.url, name: films.name)
        let scanner = CinemaScanner(volumeResolver: CinemaVolumeResolver(), remoteListing: CinemaLiveRemoteListing(registry: registry))
        // The whole drive, and only the folder.
        for (path, itemID) in [(provider.rootFolder.url, String?.none), (films.url, films.itemID)] {
            let source = CinemaSource(kind: .oneDrive, name: "OneDrive", path: path.absoluteString, shareID: provider.id, itemID: itemID)
            let entries = try await scanner.scan(source).entries
            let entry = try #require(entries.first)
            let title = CinemaTitle(id: "t", title: "星环战记", category: .series, entries: entries, addedAt: .distantPast) // l10n-ignore
            let material = DriveArtMaterial(titles: [], cinema: [title], sources: [source]) { registry.driveID(of: $0) }
            let index = DriveLibraryArtIndex(films: material.films, files: material.files)
            #expect(index.choices(at: [DriveArtPlace(id: "s", driveID: provider.id)])["s"] != nil)
            let atRoot = index.choices(below: provider.rootFolder.url, children: top, levels: [rootLevel])
            let below = index.choices(below: films.url, children: inner, levels: [rootLevel, filmsLevel])
            #expect(Set(below.keys) == Set(inner.filter { $0.itemID == "series" }.map { $0.url }), "\(entry.relativePath): \(below.keys)")
            // A scan of the folder does not know the folder's own name, but its id.
            #expect(Set(atRoot.keys) == [films.url], "\(entry.relativePath): \(atRoot.keys)")
        }
    }

    /// The cinema does not note which saved share a mounted folder belongs to: an unmounted share can only be known by where it was mounted.
    @Test func aMountedShareIsScannedWithoutTheIdentityOfItsShare() throws {
        let folder = try ArtworkTestSupport.scratchFolder("drive-art-share")
        defer { try? FileManager.default.removeItem(at: folder) }
        struct None: CinemaVolumeProbing { func mountedVolumes() -> [CinemaVolume] { [] } }
        let source = try CinemaVolumeResolver(probe: None(), mountedShares: { [folder] }).source(for: folder)
        #expect(source.kind == .mountedShare && source.shareID == nil)
    }

    // MARK: The service

    /// Says that every key has a poster (or a drawn card), and counts the questions.
    private final class Posters: DriveArtPosterReading, @unchecked Sendable {
        let file: URL
        private let lock = NSLock()
        private var questions: [[String]] = []
        private var has: @Sendable (String) -> ArtworkSource?
        private let gate = DispatchSemaphore(value: 0)
        private var heldKey: String?, holding = false, cancelled = false
        init(file: URL, has: @escaping @Sendable (String) -> ArtworkSource? = { _ in .online }) { self.file = file; self.has = has }
        var asked: [Int] { lock.withLock { questions.map(\.count) } }
        func set(_ new: @escaping @Sendable (String) -> ArtworkSource?) { lock.withLock { has = new } }
        /// The next question for this key has its answer, and does not give it before `letGo()`.
        func hold(_ key: String) { lock.withLock { heldKey = key } }
        func letGo() { gate.signal() }
        var isHolding: Bool { lock.withLock { holding } }
        /// The question that was held had been given up when it went on.
        var wasCancelled: Bool { lock.withLock { cancelled } }
        func records(forKeys keys: [String]) -> [String: ArtworkRecord] {
            defer {
                if lock.withLock({ () -> Bool in guard let key = heldKey, keys.contains(key) else { return false }; heldKey = nil; holding = true; return true }) {
                    if gate.wait(timeout: .now() + 5) == .timedOut { Issue.record("the question was not let go in time") }
                    lock.withLock { holding = false; cancelled = Task.isCancelled }
                }
            }
            return lock.withLock {
                questions.append(keys)
                return Dictionary(uniqueKeysWithValues: keys.compactMap { key in
                    has(key).map { source in (key, ArtworkRecord(titleKey: key, source: source, provider: "", providerID: "", fileName: "p.jpg", fileSize: 1, width: 2, height: 3, sourceStamp: source == .generated ? "1|t" : "on",
                                                                 fetchedAt: .distantPast, expiresAt: nil, attempts: 0, userLocked: false, lastUsedAt: .distantPast)) }
                })
            }
        }
        func fileURL(for record: ArtworkRecord) -> URL? { file }
    }

    /// As the cinema's service is: what it holds is observed.
    @MainActor @Observable final class Cinema {
        var titles: [CinemaTitle] = []
        var sources: [CinemaSource] = []
        var isLoading = false
    }
    @MainActor @Observable final class Switches {
        var allowsCinema = true
        var sort = 0
    }

    @MainActor private final class World {
        let folder: URL, posters: Posters, switches = Switches()
        var titles: [HomeTitle] = [], cinema: Cinema?
        var stills: [String: URL] = [:], mayShowStills = false, drives: UInt64 = 0, askedStills: [[String]] = []
        let drive = OSAllocatedUnfairLock<String?>(initialState: nil)
        var generation = 0, keepsHistory = true, forgotten = 0, clearedAt: Date?
        let changes = PassthroughSubject<Void, Never>(), published = PassthroughSubject<String, Never>()
        let mounted = OSAllocatedUnfairLock<Set<String>>(initialState: ["Shelf"])
        private(set) lazy var art = make()

        private let settling: Duration

        init(settling: Duration = .milliseconds(5), has: @escaping @Sendable (String) -> ArtworkSource? = { _ in .online }) throws {
            self.settling = settling
            folder = try ArtworkTestSupport.scratchFolder("drive-art")
            let file = folder.appendingPathComponent("p.jpg")
            try ArtworkTestSupport.jpeg().write(to: file)
            posters = Posters(file: file, has: has)
        }
        func make() -> DriveLibraryArt {
            DriveLibraryArt(.init(titles: { [unowned self] in titles }, titleChanges: changes.eraseToAnyPublisher(), cinema: { [unowned self] in cinema.map { ($0.titles, $0.sources) } },
                                  isCinemaReading: { [unowned self] in cinema.map { $0.titles.isEmpty && $0.isLoading } ?? false },
                                  allowsCinema: { [switches] in _ = switches.sort; return switches.allowsCinema }, posterChanges: published.eraseToAnyPublisher(),
                                  store: posters, driveID: { [drive] _ in drive.withLock { $0 } }, driveRevision: { [unowned self] in drives },
                                  stored: { [unowned self] in askedStills.append($0.map(\.key).sorted()); return stills }, mayShowStored: { [unowned self] in mayShowStills }, recordsHistory: { [unowned self] in keepsHistory }, generation: { [unowned self] in generation }, clearedAt: { [unowned self] in clearedAt },
                                  mounted: { [mounted] in mounted.withLock { $0 } }, forgetTiles: { [unowned self] in forgotten += 1 }), settling: settling, posterSettling: .milliseconds(5))
        }
        func finish() { try? FileManager.default.removeItem(at: folder) }
    }

    private func title(_ path: String, id: Int64 = 1, daysAgo: Double = 1) -> HomeTitle {
        let url = Self.shelf.appendingPathComponent(path)
        return HomeFixtures.model([HomeFixtures.row(id, url.lastPathComponent, daysAgo: daysAgo, folder: url.deletingLastPathComponent().path)]).allTitles[0]
    }

    @Test func aListingOfFiveHundredTakesOneQuestionForTheFilmsAndOneForTheNames() async throws {
        let world = try World()
        defer { world.finish() }
        world.titles = (0..<120).map { title("f\($0)/Film \($0).2020.mkv", id: Int64($0 + 1)) }
        let known = (0..<120).map { Self.folder(Self.shelf.appendingPathComponent("f\($0)")) }
        let named = (0..<380).map { Self.folder(Self.shelf.appendingPathComponent("Named \($0) (2021)")) }
        let found = await world.art.choices(below: Self.shelf, children: known + named, levels: [])
        #expect(found.count == 500)
        #expect(world.posters.asked == [120, 380], "\(world.posters.asked)")
        #expect(world.art.builds == 1 && world.art.revision == 0, "the first question is answered with the first index; nobody need ask again")
        _ = await world.art.choices(below: Self.shelf, children: known, levels: [])
        #expect(world.posters.asked == [120, 380], "the films are known, and no name is left to look up")
    }

    @Test func aDrawnCardIsNoPicture() async throws {
        let world = try World(has: { _ in .generated })
        defer { world.finish() }
        world.titles = (0..<3).map { title("a/Film \($0).2020.mkv", id: Int64($0 + 1)) }
        let a = Self.shelf.appendingPathComponent("a")
        let choice = await world.art.choices(below: Self.shelf, children: [Self.folder(a)], levels: [])[a]
        #expect(choice?.films.count == 1 && choice?.films.first?.poster == nil && choice?.isSingle == false)
    }

    @Test func theOrderStaysWhenAnotherFilmIsPlayed() async throws {
        let world = try World()
        defer { world.finish() }
        let a = Self.shelf.appendingPathComponent("a")
        func ask() async -> [String] { await keys(world.art.choices(below: Self.shelf, children: [Self.folder(a)], levels: [])[a]) }
        func film(_ index: Int, daysAgo: Int) -> HomeTitle { title("a/Film \(index).2020.mkv", id: Int64(index + 1), daysAgo: Double(daysAgo)) }
        world.titles = (0..<5).map { film($0, daysAgo: $0 + 1) }
        let before = await ask()
        world.titles = [film(4, daysAgo: 0)] + (0..<4).map { film($0, daysAgo: $0 + 1) }
        world.changes.send()
        #expect(await wait { world.art.builds == 2 })
        #expect(await ask() == before && before.count == 3)
    }

    @Test func aShareThatIsNotMountedAnyMoreKeepsItsPictureUntilTheApplicationEnds() async throws {
        let world = try World()
        defer { world.finish() }
        let place = DriveArtPlace(id: "share", root: Self.shelf)
        world.titles = [title("a/Film.2020.mkv")]
        #expect(await world.art.choices(at: [place])["share"] != nil)
        // Taken out of the library's lists with the volume.
        world.titles = []
        world.mounted.withLock { $0 = [] }
        world.changes.send()
        #expect(await wait { world.art.builds == 2 })
        #expect(await world.art.choices(at: [place])["share"] != nil)
        // Mounted again and the film gone: it is not kept.
        world.mounted.withLock { $0 = ["Shelf"] }
        world.changes.send()
        #expect(await wait { world.art.builds == 3 })
        #expect(await world.art.choices(at: [place]).isEmpty)
        // An application that never saw it mounted.
        world.mounted.withLock { $0 = [] }
        #expect(await world.make().choices(at: [place]).isEmpty)
    }

    @Test func aClearedHistoryLeavesNothing() async throws {
        let world = try World()
        defer { world.finish() }
        let place = DriveArtPlace(id: "share", root: Self.shelf)
        world.titles = [title("a/Film.2020.mkv")]
        #expect(await world.art.choices(at: [place]).count == 1)
        // Not mounted, so its films would be kept, and the clearing is not announced.
        world.titles = []; world.mounted.withLock { $0 = [] }; world.generation = 1
        #expect(await world.art.choices(at: [place]).isEmpty && world.forgotten == 1)
        world.titles = [title("a/Film.2020.mkv")]
        world.art.removeAll()
        #expect(await world.art.choices(at: [place]).count == 1)
        world.keepsHistory = false
        #expect(await world.art.choices(at: [place]).isEmpty, "without a history nothing is told")
    }

    @Test func aPosterThatComesIsReadAloneAndTold() async throws {
        let world = try World(has: { _ in nil })
        defer { world.finish() }
        world.titles = (0..<4).map { title("a/Film \($0).2020.mkv", id: Int64($0 + 1)) }
        let a = Self.shelf.appendingPathComponent("a"), key = world.titles[2].key
        #expect(await world.art.choices(below: Self.shelf, children: [Self.folder(a)], levels: [])[a]?.films.first?.poster == nil)
        let before = world.art.revision
        world.posters.set { $0 == key ? .online : nil }
        world.published.send(key)
        #expect(await wait { world.art.revision > before })
        #expect(await keys(world.art.choices(below: Self.shelf, children: [Self.folder(a)], levels: [])[a]) == [key])
        #expect(world.posters.asked == [4, 1] && world.art.builds == 1, "\(world.posters.asked)")
    }

    /// The same file in both: one film, under the key of the home page.
    @Test func aFilmTheHomePageAndTheCinemaBothKnowCountsOnce() {
        let home = title("a/Film.2020.mkv"), url = home.items[0].url
        let source = CinemaSource(kind: .localFolder, name: "Local", path: Self.shelf.path)
        func entry(_ id: String, _ url: URL) -> CinemaEntry {
            CinemaEntry(id: id, sourceID: source.id, relativePath: String(url.path.dropFirst(Self.shelf.path.count + 1)), title: "Other name", year: 2020, isFilm: true, addedAt: .distantPast, identityKey: "elsewhere", stableURL: url)
        }
        let film = CinemaTitle(id: "t", title: "Other name", year: 2020, category: .movie, entries: [entry("1", url), entry("2", Self.shelf.appendingPathComponent("b/Second.mkv"))], addedAt: .distantPast)
        let material = DriveArtMaterial(titles: [home], cinema: [film], sources: [source]) { _ in nil }
        #expect(material.files.count == 3 && material.files.allSatisfy { $0.filmKey == home.key }, "the second file is the same film: \(material.files.map(\.filmKey))")
        #expect(material.films.count == 1 && material.films[home.key]?.sortTitle == home.displayTitle)
        // The file that both know may come last.
        let turned = CinemaTitle(id: "t", title: "Other name", year: 2020, category: .movie, entries: film.entries.reversed(), addedAt: .distantPast)
        #expect(DriveArtMaterial(titles: [home], cinema: [turned], sources: [source]) { _ in nil }.films.count == 1)
        // A collection holds several films: one that the home page knows does not take the others with it.
        let other = Self.shelf.appendingPathComponent("b/Third.mkv")
        let loose = [entry("1", url), entry("3", other)].map { CinemaEntry(id: $0.id, sourceID: source.id, relativePath: $0.relativePath, title: $0.title, isFilm: true, addedAt: .distantPast, stableURL: $0.stableURL) }
        let member = CinemaTitle(id: "m", title: "Other name", year: 2020, category: .movie, entries: [loose[0]], addedAt: .distantPast)
        let collection = CinemaTitle(id: "c", title: "All of them", category: .collection, entries: loose, addedAt: .distantPast, memberFilms: [member])
        let several = DriveArtMaterial(titles: [home], cinema: [collection], sources: [source]) { _ in nil }
        #expect(several.films.count == 2, "\(several.films.keys)")
    }

    /// Copies of one film have what names they like; the cinema has put them together.
    @Test func theCopiesOfOneFilmInTheCinemaAreOneFilm() {
        let source = CinemaSource(kind: .localFolder, name: "Local", path: Self.shelf.path)
        func entry(_ id: String, episode: Int? = nil) -> CinemaEntry {
            CinemaEntry(id: id, sourceID: source.id, relativePath: "\(id)/x.mkv", title: id, episode: episode, isFilm: episode == nil, addedAt: .distantPast, identityKey: "key-\(id)", stableURL: Self.shelf.appendingPathComponent("\(id)/x.mkv"))
        }
        func material(_ titles: [HomeTitle] = [], _ cinema: CinemaTitle...) -> DriveArtMaterial { DriveArtMaterial(titles: titles, cinema: cinema, sources: [source]) { _ in nil } }
        let film = CinemaTitle(id: "t", title: "Film", category: .movie, entries: [entry("a"), entry("b"), entry("c")], primaryEntryID: "b", addedAt: .distantPast)
        #expect(material([], film).films.keys.sorted() == ["key-b"], "the key of the file the cinema plays")
        #expect(material([], film).films["key-b"]?.still.memberKeys == ["key-a", "key-b", "key-c"])
        let home = title("c/x.mkv")
        #expect(material([home], film).films.keys.sorted() == [home.key] && material([home], film).files.count == 4)
        let series = CinemaTitle(id: "s", title: "Series", category: .series, entries: [entry("d", episode: 1), entry("e", episode: 2)], addedAt: .distantPast)
        #expect(material([], series).films.count == 1)
        // A series may be two titles of the home page: what it knows stays as it is there.
        let first = title("d/One.2020.mkv", id: 1), second = title("e/Two.2020.mkv", id: 2)
        let split = CinemaTitle(id: "s", title: "Series", category: .series, entries: [first, second].map { known in
            CinemaEntry(id: known.key, sourceID: source.id, relativePath: "x", title: "x", episode: 1, isFilm: false, addedAt: .distantPast, identityKey: "x", stableURL: known.items[0].url)
        }, addedAt: .distantPast)
        #expect(Set(material([first, second], split).films.keys) == [first.key, second.key])
        // One file is known by its address, the other by a name that belongs to another title there.
        let named = CinemaTitle(id: "s", title: "Series", category: .series, entries: [("d/One.2020.mkv", first), ("f/Two.2020.mkv", second)].map { path, known in
            CinemaEntry(id: path, sourceID: source.id, relativePath: path, title: "x", episode: 1, isFilm: false, addedAt: .distantPast, identityKey: known.memberKeys.first ?? known.key, stableURL: Self.shelf.appendingPathComponent(path))
        }, addedAt: .distantPast)
        let both = material([first, second], named)
        #expect(both.files.last?.filmKey == second.key && Set(both.films.keys) == [first.key, second.key])
        let collection = CinemaTitle(id: "c", title: "All", category: .collection, entries: [entry("a"), entry("b")], addedAt: .distantPast)
        #expect(material([], collection).films.count == 2, "a collection holds several films")
    }

    // MARK: Cleared, switched off and given up

    @Test func whatIsOnItsWayWhenTheHistoryGoesDoesNotFillTheIndexAgain() async throws {
        let world = try World(settling: .milliseconds(100))
        defer { world.finish() }
        world.titles = [title("a/Film.2020.mkv")]
        let place = DriveArtPlace(id: "v", root: Self.shelf)
        #expect(await world.art.choices(at: [place]).count == 1 && world.art.builds == 1)
        // The home page has changed, and its change is still settling when everything is forgotten.
        world.changes.send()
        try await Task.sleep(for: .milliseconds(20))
        world.art.removeAll()
        // Longer than it would have settled: nothing may be read in that time.
        try await Task.sleep(for: .milliseconds(300))
        #expect(world.art.builds == 1, "nobody has asked since")
        #expect(await world.art.choices(at: [place]).count == 1 && world.art.builds == 2)
        world.keepsHistory = false
        world.art.removeAll()
        world.changes.send()
        world.switches.allowsCinema = false
        try await Task.sleep(for: .milliseconds(300))
        #expect(world.art.builds == 2, "without a history the library is not read")
        #expect(await world.art.choices(at: [place]).isEmpty && world.art.builds == 2)
        world.keepsHistory = true
        #expect(await world.art.choices(at: [place]).count == 1, "the first question with a history notices")
    }

    @Test func aQuestionThatAClearOvertakesSaysNothingForCertain() async throws {
        let world = try World()
        defer { world.finish() }
        let film = title("a/Film.2020.mkv"), place = DriveArtPlace(id: "v", root: Self.shelf), named = Self.folder(Self.shelf.appendingPathComponent("Named (2021)"))
        let query = try #require(DriveFolderLookupRule.query(forFolderName: named.name, parents: []))
        world.titles = [film]
        // While the films are read.
        world.posters.hold(film.key)
        let first = Task { await world.art.choices(at: [place]) }
        try #require(await wait { world.posters.isHolding })
        world.art.removeAll()
        world.posters.letGo()
        let overtaken = await first.value
        #expect(overtaken.isEmpty && !overtaken.isComplete)
        // While the question itself is answered.
        world.posters.hold(query.titleKey)
        let second = Task { await world.art.choices(below: Self.shelf, children: [named], levels: []) }
        try #require(await wait { world.posters.isHolding })
        world.art.removeAll()
        world.posters.letGo()
        let late = await second.value
        #expect(late.isEmpty && !late.isComplete)
    }

    /// The page is not told that there is nothing: it hears of the clear and asks once more.
    @Test func thePageAsksAgainAfterAQuestionThatWasOvertaken() async throws {
        let world = try World()
        defer { world.finish() }
        let film = title("a/Film.2020.mkv"), places = [DriveArtPlace(id: "v", root: Self.shelf)]
        world.titles = [film]
        var services = DriveBrowserServices.fakes()
        services.art = world.art
        let state = NASBrowserState(environment: NASBrowserEnvironment(
            mounter: FakeShareMounter(mountPoint: world.folder), playlist: PlaylistStore(fileURL: world.folder.appendingPathComponent("queue.json")), open: { _ in }, openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "fixture") }, probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }), services: services)
        let following = Task { await state.followLibraryArt() }
        defer { following.cancel() }
        world.posters.hold(film.key)
        let input = state.artInput(places: places), asked = Task { await state.readLibraryArt(input) }
        try #require(await wait { world.posters.isHolding })
        world.art.removeAll()
        world.posters.letGo()
        await asked.value
        #expect(state.sourcePictures.isEmpty, "nothing is said of it")
        #expect(await wait { state.artInput(places: places) != input }, "which is what makes the page ask")
        await state.readLibraryArt(state.artInput(places: places))
        #expect(state.sourcePictures["v"] == .films(.init(posters: [world.posters.file])))
    }

    /// The home page shows its old films for a moment after a clear, and the volume they are on may be gone by then.
    @Test func whatWasPlayedBeforeTheClearIsNeitherShownNorKept() async throws {
        let world = try World()
        defer { world.finish() }
        let place = DriveArtPlace(id: "v", root: Self.shelf)
        world.titles = [title("a/Film.2020.mkv", daysAgo: 3)]
        #expect(await world.art.choices(at: [place]).count == 1)
        world.generation = 1; world.clearedAt = HomeFixtures.epoch
        world.art.removeAll()
        let first = await world.art.choices(at: [place])
        #expect(first.isEmpty && first.isComplete, "the home page has not read the library again")
        #expect(await world.make().choices(at: [place]).isEmpty, "nor does one know it that is made only now")
        // A read that had begun before the clear is published, with a play the page had not shown yet.
        func change(_ titles: [HomeTitle]) async {
            let builds = world.art.builds
            world.titles = titles
            world.changes.send()
            #expect(await wait { world.art.builds > builds })
        }
        await change([title("b/Other.2020.mkv", id: 2, daysAgo: 1), title("a/Film.2020.mkv", daysAgo: 3)])
        #expect(await world.art.choices(at: [place]).isEmpty)
        world.mounted.withLock { $0 = [] }
        await change([])
        #expect(await world.art.choices(at: [place]).isEmpty)
        // What is played from now on is shown, and kept as before.
        world.mounted.withLock { $0 = ["Shelf"] }
        await change([title("c/New.2020.mkv", id: 3, daysAgo: -1), title("a/Film.2020.mkv", daysAgo: 3)])
        #expect(await keys(world.art.choices(at: [place])["v"]) == [world.titles[0].key])
        world.mounted.withLock { $0 = [] }
        await change([])
        #expect(await world.art.choices(at: [place]).count == 1)
    }

    @Test func aTitleCountsByItsOwnLastPlay() throws {
        func model(_ days: Double...) throws -> HomeTitle {
            try #require(HomeFixtures.model(days.enumerated().map { HomeFixtures.row(Int64($0 + 1), "Show.S01E0\($0 + 1).mkv", daysAgo: $1) }).allTitles.first)
        }
        func files(_ title: HomeTitle) -> Int { DriveArtMaterial(titles: [title], clearedAt: HomeFixtures.epoch, cinema: [], sources: []) { _ in nil }.files.count }
        let both = try model(-1, 2), old = try model(1, 2)
        try #require(both.items.count == 2)
        #expect(files(both) == 2 && files(old) == 0)
    }

    /// The same with the real home page. The disk of the system also lies under `/Volumes`, and is no volume that is mounted there.
    @Test(arguments: [true, false]) func aClearFollowedByALateRefreshOfTheHomePageLeavesNoFilm(isMadeBefore: Bool) async throws {
        let rig = try HomeLibraryRig(label: "drive-art-clear")
        defer { rig.finish() }
        let name = try #require(URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeNameKey]).volumeName)
        let folder = URL(fileURLWithPath: "/Volumes/\(name)").path + rig.root.resolvingSymlinksInPath().path.replacingOccurrences(of: "/private/var", with: "/var")
        let film = URL(fileURLWithPath: folder).appendingPathComponent("Film.2020.mkv")
        try Data("x".utf8).write(to: film)
        // The clear notes the real time, so the plays have it too and not that of the fixtures.
        func play(daysAgo: Double) throws { try rig.insert(film.lastPathComponent, daysAgo: HomeFixtures.epoch.timeIntervalSinceNow / 86_400 + daysAgo, folder: folder) }
        try play(daysAgo: 1)
        let session = FlayerSession(controller: PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: true), library: rig.library))
        let preferences = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("preferences.json"), mediaServerTokens: MemoryMediaServerTokenStore())
        session.attachedPreferences = preferences
        await session.home.model.refreshAndWait()
        try #require(session.home.model.model.allTitles.count == 1 && !DriveLibraryArt.mountedVolumes().contains(name))
        let place = DriveArtPlace(id: "v", root: URL(fileURLWithPath: folder))
        if isMadeBefore { #expect(await session.driveArt.choices(at: [place]).count == 1) }
        session.home.model.hold()
        #expect(session.home.clearPlayHistory().didCommit)
        // The page asks at once, while the home page still has the old film.
        #expect(session.home.model.model.allTitles.count == 1)
        let art = session.driveArt
        #expect(await art.choices(at: [place]).isEmpty)
        var builds = art.builds
        session.home.model.release()
        await session.home.model.refreshAndWait()
        #expect(session.home.model.model.allTitles.isEmpty)
        #expect(await wait { art.builds > builds })
        #expect(await art.choices(at: [place]).isEmpty)
        // It is played again.
        builds = art.builds
        try play(daysAgo: 0)
        await session.home.model.refreshAndWait()
        #expect(await wait { art.builds > builds })
        #expect(await art.choices(at: [place]).count == 1)
        await session.controller.shutdown()
    }

    @Test func whatOnlyTheCinemaKnewGoesWithItsSwitch() async throws {
        let world = try World()
        defer { world.finish() }
        let place = DriveArtPlace(id: "v", root: Self.shelf), cinema = Cinema(), played = title("b/Film.2020.mkv")
        cinema.titles = [cinemaTitle("a/One.mkv")]
        world.cinema = cinema; world.titles = [played]
        #expect(await world.art.choices(at: [place])["v"]?.films.count == 2)
        world.mounted.withLock { $0 = [] }
        cinema.titles = []; world.titles = []
        #expect(await wait { world.art.builds == 2 })
        #expect(await world.art.choices(at: [place])["v"]?.films.count == 2, "not mounted: both stay")
        world.switches.allowsCinema = false
        #expect(await wait { world.art.builds == 3 })
        #expect(await keys(world.art.choices(at: [place])["v"]) == [played.key])
    }

    /// The home page drops a file with its volume, the cinema later or not at all.
    @Test func whatTheHomePageKnewTooStaysWhenTheCinemaIsSwitchedOff() async throws {
        let world = try World()
        defer { world.finish() }
        let place = DriveArtPlace(id: "v", root: Self.shelf), cinema = Cinema()
        cinema.titles = [cinemaTitle("a/Both.2020.mkv"), cinemaTitle("b/Only.2020.mkv")]
        world.cinema = cinema; world.titles = [title("a/Both.2020.mkv")]
        #expect(await world.art.choices(at: [place])["v"]?.films.count == 2)
        world.mounted.withLock { $0 = [] }
        world.titles = []
        world.changes.send()
        #expect(await wait { world.art.builds == 2 })
        #expect(await world.art.choices(at: [place])["v"]?.films.count == 2)
        world.switches.allowsCinema = false
        #expect(await wait { world.art.builds == 3 })
        #expect(await keys(world.art.choices(at: [place])["v"]) == ["a/Both.2020.mkv"])
    }

    /// The home page knows one copy, and the poster or the match was stored for the other.
    @Test func whatIsStoredForOneCopyIsGoodForTheFilm() async throws {
        let world = try World(has: { $0 == "b" ? .online : nil })
        defer { world.finish() }
        let played = title("a/Film.2020.mkv"), place = DriveArtPlace(id: "v", root: Self.shelf), cinema = Cinema()
        func copy(_ path: String, _ key: String) -> CinemaEntry { CinemaEntry(id: path, title: path, isFilm: true, addedAt: .distantPast, identityKey: key, stableURL: Self.shelf.appendingPathComponent(path)) }
        func film(_ category: CinemaMediaCategory, _ entries: CinemaEntry...) -> CinemaTitle { CinemaTitle(id: "t", title: "T", category: category, entries: entries, addedAt: .distantPast) }
        let a = copy("a/Film.2020.mkv", played.key), b = copy("b/Other.mkv", "b")
        cinema.titles = [film(.movie, a, b)]
        world.cinema = cinema; world.titles = [played]
        let found = try #require(await world.art.choices(at: [place])["v"]?.films.first)
        #expect(found.key == played.key && found.poster != nil && found.still.memberKeys.contains("b") && !found.still.isSeries)
        // One that comes later.
        world.posters.set { _ in nil }
        world.published.send("b")
        #expect(await wait { world.art.revision == 1 })
        #expect(await world.art.choices(at: [place])["v"]?.films.first?.poster == nil)
        world.posters.set { $0 == "b" ? .online : nil }
        world.published.send("b")
        #expect(await wait { world.art.revision == 2 })
        #expect(await world.art.choices(at: [place])["v"]?.films.first?.poster != nil)
        // Its own goes first.
        let own = URL(fileURLWithPath: "/own.jpg"), other = URL(fileURLWithPath: "/other.jpg")
        #expect(found.with(posters: [played.key: own, "b": other]).poster == own && found.with(posters: ["b": other]).poster == other)
        // Not in a collection, and not what the home page knows as another title.
        func material(_ titles: [HomeTitle], _ cinema: CinemaTitle) -> DriveArtMaterial { DriveArtMaterial(titles: titles, cinema: [cinema], sources: []) { _ in nil } }
        #expect(material([played], film(.movie, a, b)).copyKeys == ["b"])
        #expect(material([played], film(.collection, a, b)).copyKeys.isEmpty)
        let second = title("c/Second.2020.mkv", id: 2)
        #expect(material([played, second], film(.movie, a, copy("b/Other.mkv", second.key))).copyKeys.isEmpty)
    }

    @Test func aPosterThatComesDuringAReadIsLookedAtAfterIt() async throws {
        let world = try World(has: { _ in nil })
        defer { world.finish() }
        let film = title("a/Film.2020.mkv"), place = DriveArtPlace(id: "v", root: Self.shelf), named = Self.folder(Self.shelf.appendingPathComponent("Named (2021)"))
        let query = try #require(DriveFolderLookupRule.query(forFolderName: named.name, parents: []))
        world.titles = [film]
        // The films are being read, and which there are is not known yet.
        world.posters.hold(film.key)
        let first = Task { await world.art.choices(at: [place]) }
        try #require(await wait { world.posters.isHolding })
        world.posters.set { $0 == film.key ? .online : nil }
        world.published.send(film.key)
        #expect(await wait { world.art.earlyPosters == [film.key] })
        world.posters.letGo()
        #expect(await first.value["v"]?.films.first?.poster == nil)
        #expect(await wait { world.art.revision == 1 }, "a poster came")
        #expect(await world.art.choices(at: [place])["v"]?.films.first?.poster != nil)
        // The names of a listing are.
        world.posters.hold(query.titleKey)
        let second = Task { await world.art.choices(below: Self.shelf, children: [named], levels: []) }
        try #require(await wait { world.posters.isHolding })
        world.posters.set { _ in .online }
        world.published.send(query.titleKey)
        #expect(await wait { world.art.earlyPosters == [query.titleKey] })
        world.posters.letGo()
        #expect(await second.value.isEmpty)
        #expect(await wait { world.art.revision == 2 })
        #expect(await keys(world.art.choices(below: Self.shelf, children: [named], levels: [])[named.url]) == [query.titleKey])
    }

    @Test func aQuestionThatIsGivenUpStopsReading() async throws {
        let world = try World()
        defer { world.finish() }
        let named = Self.folder(Self.shelf.appendingPathComponent("Named (2021)")), query = try #require(DriveFolderLookupRule.query(forFolderName: named.name, parents: []))
        world.posters.hold(query.titleKey)
        let question = Task { await world.art.choices(below: Self.shelf, children: [named], levels: []) }
        try #require(await wait { world.posters.isHolding })
        question.cancel()
        world.posters.letGo()
        #expect(await question.value.isEmpty)
        #expect(world.posters.wasCancelled)
    }

    // MARK: The cinema, the stills and the drives, as they come and go

    private func cinemaTitle(_ path: String) -> CinemaTitle {
        let url = Self.shelf.appendingPathComponent(path)
        return CinemaTitle(id: path, title: path, category: .movie, entries: [CinemaEntry(id: path, title: path, isFilm: true, addedAt: .distantPast, identityKey: path, stableURL: url)], addedAt: .distantPast)
    }

    @Test func theCinemaIsReadWhenItIsThereAndAgainWhenItChanges() async throws {
        let world = try World()
        defer { world.finish() }
        let place = DriveArtPlace(id: "v", root: Self.shelf), cinema = Cinema()
        #expect(await world.art.choices(at: [place]).isEmpty)
        // Built after the first question.
        cinema.titles = [cinemaTitle("a/One.mkv")]
        world.cinema = cinema
        #expect(await keys(world.art.choices(at: [place])["v"]) == ["a/One.mkv"])
        let before = world.art.revision
        cinema.titles.append(cinemaTitle("b/Two.mkv"))
        #expect(await wait { world.art.revision > before })
        #expect(await keys(world.art.choices(at: [place])["v"]) == ["a/One.mkv", "b/Two.mkv"])
        // Switched off, and on again.
        let shown = world.art.revision
        world.switches.allowsCinema = false
        #expect(await wait { world.art.revision > shown })
        #expect(await world.art.choices(at: [place]).isEmpty)
        world.switches.allowsCinema = true
        #expect(await wait { world.art.revision > shown + 1 })
        #expect(await world.art.choices(at: [place]).count == 1)
    }

    /// All preferences are one observed value.
    @Test func anotherPreferenceDoesNotReadTheLibraryAgain() async throws {
        let world = try World()
        defer { world.finish() }
        let cinema = Cinema(); cinema.titles = [cinemaTitle("a/One.mkv")]; world.cinema = cinema
        _ = await world.art.choices(at: [DriveArtPlace(id: "v", root: Self.shelf)])
        let builds = world.art.builds
        // Each time long enough for a read that must not be made.
        for _ in 0..<3 { world.switches.sort += 1; try await Task.sleep(for: .milliseconds(40)) }
        #expect(world.art.builds == builds)
    }

    /// The same with the real preferences and the real cinema.
    @Test func theOrderAndTheLayoutOfTheDrivesDoNotReadTheLibraryAgain() async throws {
        let rig = try HomeLibraryRig(label: "drive-art-preferences")
        defer { rig.finish() }
        let session = FlayerSession(controller: PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: true), library: rig.library))
        let store = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("preferences.json"), mediaServerTokens: MemoryMediaServerTokenStore())
        store.value.vodEnabled = true; store.value.cinemaEnabled = true
        session.attachedPreferences = store
        await session.cinema.refresh().value
        let art = session.driveArt
        _ = await art.choices(at: [DriveArtPlace(id: "v", root: Self.shelf)])
        // What the session still does at its start may change the films: until nothing has come for a while.
        var builds = 0, quiet = 0
        for _ in 0..<100 where quiet < 6 {
            try await Task.sleep(for: .milliseconds(100))
            quiet = art.builds == builds ? quiet + 1 : 0
            builds = art.builds
        }
        #expect(builds > 0 && quiet == 6)
        // Each time longer than a change settles: nothing may be read.
        store.value.driveBrowserSort = DriveBrowserSort(field: .name, ascending: false)
        try await Task.sleep(for: .milliseconds(400))
        store.value.driveBrowserLayout = .list
        try await Task.sleep(for: .milliseconds(400))
        #expect(art.builds == builds)
        store.value.cinemaEnabled = false
        #expect(await wait { art.builds > builds }, "the switch of the cinema does")
        await session.controller.shutdown()
    }

    @Test func whileTheCinemaIsReadForTheFirstTimeNothingIsSaidToBeUnknown() async throws {
        let world = try World()
        defer { world.finish() }
        let place = DriveArtPlace(id: "v", root: Self.shelf), folder = Self.folder(Self.shelf.appendingPathComponent("a")), cinema = Cinema()
        cinema.isLoading = true
        world.cinema = cinema
        #expect(await world.art.choices(at: [place]).isComplete == false)
        #expect(await world.art.choices(below: Self.shelf, children: [folder], levels: []).isComplete == false)
        let before = world.art.revision
        cinema.titles = [cinemaTitle("a/One.mkv")]; cinema.isLoading = false
        #expect(await wait { world.art.revision > before })
        let known = await world.art.choices(below: Self.shelf, children: [folder], levels: [])
        #expect(known.isComplete && keys(known[folder.url]) == ["a/One.mkv"])
        // It may also end with nothing: who waits is told that as well.
        let empty = try World(), silent = Cinema()
        defer { empty.finish() }
        silent.isLoading = true
        empty.cinema = silent
        #expect(await empty.art.choices(at: [place]).isComplete == false)
        silent.isLoading = false
        #expect(await wait { empty.art.revision > 0 })
        #expect(await empty.art.choices(at: [place]).isComplete)
    }

    @Test func aStillIsGivenOnlyWhileItMayBeShown() async throws {
        let world = try World()
        defer { world.finish() }
        let file = URL(fileURLWithPath: "/stills/a.jpg"), question = StoredStillQuery(key: "a", memberKeys: ["a"], isSeries: false)
        world.stills = ["a": file]
        #expect(await world.art.stills([question]).isEmpty)
        world.mayShowStills = true
        #expect(await world.art.stills([question]) == ["a": file])
        world.mayShowStills = false
        #expect(await world.art.stills([question]).isEmpty)
        world.mayShowStills = true; world.keepsHistory = false
        #expect(await world.art.stills([question]).isEmpty)
    }

    /// A folder that only its name knows, with a stored still and no poster: it need not go online.
    @Test func aFolderKnownByItsNameHasItsStillWithoutAPoster() async throws {
        let world = try World(has: { _ in nil })
        defer { world.finish() }
        let folders = ["Named (2021)", "Unknown (2021)", "Holiday"].map { Self.folder(Self.shelf.appendingPathComponent($0)) }
        let keys = try folders.prefix(2).map { try #require(DriveFolderLookupRule.query(forFolderName: $0.name, parents: [])).titleKey }, file = URL(fileURLWithPath: "/stills/a.jpg")
        world.stills = [keys[0]: file]
        #expect(await world.art.choices(below: Self.shelf, children: folders, levels: []).isEmpty && world.askedStills.isEmpty, "it may not be shown")
        world.mayShowStills = true
        let found = await world.art.choices(below: Self.shelf, children: folders, levels: [])
        #expect(Set(found.choices.keys) == [folders[0].url] && found[folders[0].url]?.isSingle == true, "without a file it stays as it was")
        #expect(world.askedStills == [keys.sorted()], "one question for all of them")
        let other = StoredStillQuery(key: "other", memberKeys: [], isSeries: false)
        #expect(await world.art.stills([try #require(found[folders[0].url]?.films.first?.still), other])[keys[0]] == file)
        #expect(world.askedStills == [keys.sorted(), ["other"]], "what is known is not asked for twice")
        // It is known to the next question alone, and not after another poster has come.
        let still = try #require(found[folders[0].url]?.films.first?.still)
        _ = await world.art.stills([still])
        #expect(world.askedStills.last == [keys[0]] && world.askedStills.count == 3)
        _ = await world.art.choices(below: Self.shelf, children: folders, levels: [])
        _ = await world.art.stills([other])
        _ = await world.art.stills([still])
        #expect(world.askedStills.count == 6 && world.askedStills.last == [keys[0]], "also where that one asked for something else")
        _ = await world.art.choices(below: Self.shelf, children: folders, levels: [])
        let revision = world.art.revision
        world.published.send(keys[0])
        #expect(await wait { world.art.revision > revision })
        _ = await world.art.stills([still])
        #expect(world.askedStills.count == 8 && world.askedStills.last == [keys[0]])
        _ = await world.art.choices(below: Self.shelf, children: folders, levels: [])
        world.art.removeAll()
        world.stills = [:]
        #expect(await world.art.stills([StoredStillQuery(key: keys[0], memberKeys: [keys[0]], isSeries: false)]).isEmpty, "and it is forgotten with the rest")
    }

    /// The answer for a still goes by the key alone.
    @Test func aFilmAndASeriesOfOneNameGetNoStill() async throws {
        let world = try World(has: { _ in nil })
        defer { world.finish() }
        let folders = ["Deep Sea (2023)", "Deep Sea (2023) 全12集"].map { Self.folder(Self.shelf.appendingPathComponent($0)) } // l10n-ignore
        let queries = try folders.map { try #require(DriveFolderLookupRule.query(forFolderName: $0.name, parents: [])) }, key = queries[0].titleKey
        try #require(queries[1].titleKey == key && queries[0].kind != queries[1].kind)
        world.mayShowStills = true
        world.stills = [key: URL(fileURLWithPath: "/stills/a.jpg")]
        for folder in folders { #expect(await world.art.choices(below: Self.shelf, children: [folder], levels: []).count == 1, "alone it is known") }
        #expect(await world.art.choices(below: Self.shelf, children: folders, levels: []).isEmpty)
        // With a poster both have that, and neither the still.
        world.posters.set { _ in .online }
        let found = await world.art.choices(below: Self.shelf, children: folders, levels: [])
        #expect(found.count == 2)
        #expect(await world.art.stills(found.choices.values.flatMap(\.films).map(\.still)).isEmpty)
    }

    @Test func aDriveThatIsAddedLaterHasItsFilms() async throws {
        let world = try World()
        defer { world.finish() }
        let url = try #require(URL(string: "https://dav.example/films/Film.2020.mkv"))
        world.titles = [HomeFixtures.model([HomeFixtures.row(1, "Film.2020.mkv", daysAgo: 1, folder: "/Volumes/Shelf")]).allTitles[0]]
        let cinema = Cinema()
        cinema.titles = [CinemaTitle(id: "w", title: "W", category: .movie, entries: [CinemaEntry(id: "w", title: "W", isFilm: true, addedAt: .distantPast, identityKey: "w", stableURL: url)], addedAt: .distantPast)]
        world.cinema = cinema
        let place = DriveArtPlace(id: "d", driveID: "webdav-1")
        #expect(await world.art.choices(at: [place]).isEmpty)
        world.drive.withLock { $0 = "webdav-1" }; world.drives = 1
        #expect(await keys(world.art.choices(at: [place])["d"]) == ["w"])
    }

    // MARK: Where a share lies

    private func share(_ address: String, guest: Bool = false) throws -> FlayerSMBShare { FlayerSMBShare(name: address, url: try NetworkShareURL.validate(address), guest: guest) }
    private func mount(_ point: String, _ source: String, type: String = "smbfs") -> NetworkShareBrowser.MountedVolumeInfo {
        .init(mountPoint: URL(fileURLWithPath: point, isDirectory: true), fileSystemType: type, mountSource: source)
    }

    @Test func aSavedShareIsKnownByItsLastFolderOrByWhatIsMounted() throws {
        let one = try share("smb://someone@one.local/Media/Films"), two = try share("smb://two.local/Media")
        let place = URL(fileURLWithPath: "/Volumes/Media", isDirectory: true), films = place.appendingPathComponent("Films", isDirectory: true)
        var known = DriveShareFolders()
        let system = mount("/", "/dev/disk3s1", type: "apfs")
        #expect(known.roots(of: [one, two], connected: [], mounts: [system]).isEmpty)
        // The Finder has the first: nobody opened it here.
        #expect(known.roots(of: [one, two], connected: [], mounts: [mount("/Volumes/Media", "//someone@ONE.local/media")])[one.id]?.path == films.path)
        known.opened(one, at: films, mount: place, among: [one, two])
        #expect(known.roots(of: [one, two], connected: [], mounts: [system]) == [one.id: films], "not mounted: as it was last")
        #expect(known.roots(of: [one, two], connected: [], mounts: [mount("/Volumes/Media", "//two.local/Media")])[one.id] == nil, "the other server's films are there now")
        #expect(known.roots(of: [one], connected: [], mounts: [mount("/Volumes/Media", "/dev/disk9s1", type: "apfs")]).isEmpty, "or a disk of that name")
        // The second is opened at the same place.
        known.opened(two, at: place, mount: place, among: [one, two])
        #expect(known.folders == [two.id: place])
        #expect(known.roots(of: [one, two], connected: [two.id], mounts: []) == [two.id: place])
        // A name that only begins the same is another place.
        known.opened(one, at: URL(fileURLWithPath: "/Volumes/Media-1/Films"), mount: URL(fileURLWithPath: "/Volumes/Media-1"), among: [one, two])
        #expect(known.folders.count == 2)
    }

    /// A server may show each account other files under one name.
    @Test func aMountOfAnotherAccountIsNotTheShare() throws {
        let named = try share("smb://anna@one.local/homes"), guest = try share("smb://one.local/homes", guest: true), silent = try share("smb://one.local/homes")
        let place = URL(fileURLWithPath: "/Volumes/homes", isDirectory: true), all = [named, guest, silent]
        func roots(_ user: String, known: [UUID: URL] = [:], connected: Set<UUID> = []) -> Set<UUID> {
            Set(DriveShareFolders(known).roots(of: all, connected: connected, mounts: [mount("/", "/dev/disk3s1", type: "apfs"), mount(place.path, "//\(user)one.local/homes")]).keys)
        }
        #expect(roots("anna@") == [named.id] && roots("ben@").isEmpty)
        #expect(roots("GUEST:@") == [guest.id])
        #expect(roots("ben@", known: [silent.id: place]) == [silent.id], "it was opened there itself, whoever that was")
        let elsewhere = URL(fileURLWithPath: "/Volumes/homes-1", isDirectory: true)
        #expect(DriveShareFolders([silent.id: elsewhere]).roots(of: all, connected: [], mounts: [mount(place.path, "//ben@one.local/homes")]) == [silent.id: elsewhere], "it keeps its own folder, and does not get that of ben")
        // Connected here, ejected elsewhere, and another's files mounted at the place.
        #expect(roots("anna@", known: [named.id: place], connected: [named.id]) == [named.id])
        #expect(roots("ben@", known: [named.id: place], connected: [named.id]) == [named.id], "another name was given when it was connected: it is this place that opens")
        #expect(DriveShareFolders([named.id: place]).roots(of: all, connected: [named.id], mounts: [mount(place.path, "//anna@two.local/homes")]).isEmpty)
        let disk = [mount(place.path, "/dev/disk9s1", type: "apfs")]
        #expect(DriveShareFolders([named.id: place]).roots(of: all, connected: [named.id], mounts: disk).isEmpty)
    }

    @Test func twoFoldersOfOneShareStandSideBySide() throws {
        let films = try share("smb://anna@one.local/Media/Films"), series = try share("smb://anna@ONE.local/media/Series"), other = try share("smb://ben@one.local/Media")
        let place = URL(fileURLWithPath: "/Volumes/Media", isDirectory: true), all = [films, series, other]
        var known = DriveShareFolders()
        known.opened(films, at: place.appendingPathComponent("Films"), mount: place, among: all)
        known.opened(series, at: place.appendingPathComponent("Series"), mount: place, among: all)
        #expect(Set(known.folders.keys) == [films.id, series.id])
        known.opened(other, at: place, mount: place, among: all)
        #expect(Set(known.folders.keys) == [other.id], "another account has other files there")
    }

    @Test func forgettingThePicturesOfTheSessionReachesTheDrives() async throws {
        let rig = try HomeLibraryRig(label: "drive-art-session")
        defer { rig.finish() }
        let session = FlayerSession(controller: PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false), library: rig.library))
        let art = session.driveArt
        #expect(art === session.driveArt)
        let before = art.revision
        session.forgetPictures()
        #expect(art.revision == before + 1)
        await session.controller.shutdown()
    }

    private func wait(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<300 { if condition() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }
}
