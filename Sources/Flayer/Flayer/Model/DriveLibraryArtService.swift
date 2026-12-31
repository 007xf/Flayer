import Combine
import Foundation

/// What the folder pictures read of the artwork: stored rows and where their files are.
protocol DriveArtPosterReading: Sendable {
    func records(forKeys keys: [String]) -> [String: ArtworkRecord]
    func fileURL(for record: ArtworkRecord) -> URL?
}

extension ArtworkStore: DriveArtPosterReading {}

/// The films of the home page and of the cinema with the addresses of their files. Pure: from values to values.
struct DriveArtMaterial: Equatable, Sendable {
    /// Without a poster: whether there is one is read separately.
    var films: [String: DriveArtFilm] = [:]
    var files: [DriveArtFile] = []
    /// `copies` of all films.
    private(set) var copyKeys = Set<String>()

    init() {}

    /// `driveID`: which drive an address belongs to. A film that both know counts once, under the key of the home page: by the address of its file, or
    /// by a key that was folded into it. `clearedAt`: the home page may still show what was played before the history was cleared.
    init(titles: [HomeTitle], clearedAt: Date? = nil, cinema: [CinemaTitle], sources: [CinemaSource], driveID: (URL) -> String?) {
        var byAddress: [DriveArtAddress: String] = [:], byMember: [String: String] = [:]
        for title in titles.flatMap({ $0.isCollection ? $0.memberFilms.map(\.title) : [$0] + $0.memberFilms.map(\.title) }) where title.lastPlayed > clearedAt ?? .distantPast {
            if films[title.key] == nil { films[title.key] = DriveArtFilm(key: title.key, sortTitle: title.displayTitle, poster: nil, still: RecentsArt.question(title)) }
            for key in title.memberKeys where byMember[key] == nil { byMember[key] = title.key }
            for item in title.items {
                files.append(DriveArtFile(url: item.url, filmKey: title.key, driveID: item.url.isFileURL ? nil : driveID(item.url)))
                if let address = DriveArtAddress(item.url), byAddress[address] == nil { byAddress[address] = title.key }
            }
        }
        let places = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // The parts of a collection first: each is a film with a name of its own.
        for title in cinema.flatMap({ $0.memberFilms + [$0] }) {
            let entries = title.entries.compactMap { entry -> (entry: CinemaEntry, url: URL, address: DriveArtAddress, own: String)? in
                guard entry.vod == nil, entry.creator == nil, let url = entry.stableURL, let address = DriveArtAddress(url) else { return nil }
                return (entry, url, address, entry.identityKey.flatMap { $0.isEmpty ? nil : $0 } ?? MediaTitleParser.titleKey(title: title.title, year: title.year))
            }
            // The home page may know only one file of a film: its other files are the same film, also under another name, unless the home page knows that
            // name as another title. A collection says nothing of the kind, its films are several.
            var known: [String: String] = [:], one: String?
            if title.memberFilms.isEmpty { for (_, _, address, own) in entries where known[own] == nil { known[own] = byAddress[address] } }
            if title.memberFilms.isEmpty, title.category != .collection {
                // Unknown to the home page, it goes by the file the cinema plays, as its poster does (`asHomeTitle`).
                one = entries.lazy.compactMap { byAddress[$0.address] }.first ?? entries.lazy.compactMap { byMember[$0.own] }.first
                    ?? (entries.first { $0.entry.id == title.primaryEntryID } ?? entries.first)?.own
            }
            var keys = Set<String>()
            for (entry, url, address, own) in entries {
                let key = byAddress[address] ?? known[own] ?? byMember[own] ?? one ?? own
                byAddress[address] = key
                keys.insert(key)
                if films[key] == nil {
                    let members = Array(Set([key] + title.entries.compactMap(\.identityKey))).sorted()
                    films[key] = DriveArtFilm(key: key, sortTitle: title.title, poster: nil, still: StoredStillQuery(key: key, memberKeys: members, isSeries: Self.isSeries(title, entry)))
                }
                let source = entry.sourceID.flatMap { places[$0] }
                files.append(DriveArtFile(url: url, filmKey: key, driveID: url.isFileURL ? nil : source.flatMap { $0.kind.isRemote ? $0.shareID : nil } ?? driveID(url),
                                          trail: source.flatMap { Self.trail(of: entry, in: $0, at: address) }, isOfCinema: true))
            }
            // Where the home page has several titles of it, nobody can say whose copy one is.
            if one != nil, keys.count == 1, let key = keys.first { add(copies: Set(entries.map(\.own)).filter { films[$0] == nil && byMember[$0] == nil }, to: key) }
        }
    }

    private mutating func add(copies: Set<String>, to key: String) {
        guard !copies.isEmpty, var film = films[key] else { return }
        film.copies = Set(film.copies).union(copies).sorted()
        let members = film.still.memberKeys
        film.still = StoredStillQuery(key: key, memberKeys: members + film.copies.filter { !members.contains($0) }, isSeries: film.still.isSeries)
        films[key] = film
        copyKeys.formUnion(copies)
    }

    /// As the cinema itself has it (`asHomeTitle`).
    private static func isSeries(_ title: CinemaTitle, _ entry: CinemaEntry) -> Bool {
        title.category == .series || title.category != .collection && (entry.isFilm == false || entry.episode != nil || entry.season != nil)
    }

    /// Only OneDrive needs one: the others have the path in the address, and Google Drive shows no folders.
    private static func trail(of entry: CinemaEntry, in source: CinemaSource, at address: DriveArtAddress) -> DriveArtTrail? {
        guard source.kind == .oneDrive, let root = source.path.isEmpty ? DriveArtAddress(base: address.base) : URL(string: source.path).flatMap(DriveArtAddress.init) else { return nil }
        return DriveArtTrail(root: root, names: entry.relativePath.split(separator: "/").map(String.init))
    }

    /// What was known of a volume that is not mounted now stays known until the application ends: the cinema leaves such films out. Those only the
    /// cinema knew go with its switch.
    mutating func keep(from last: DriveArtMaterial, mounted: Set<String>, allowsCinema: Bool) {
        let known = Set(files.map(\.url)), ofHome = Set(files.filter { !$0.isOfCinema }.map(\.url))
        var wasOfHome = Set<URL>()
        for file in last.files where allowsCinema || !file.isOfCinema {
            guard let volume = Self.volume(of: file.url), !mounted.contains(volume) else { continue }
            if !file.isOfCinema, !ofHome.contains(file.url) { wasOfHome.insert(file.url) }
            guard !known.contains(file.url), let film = last.films[file.filmKey] else { continue }
            files.append(file)
            if films[file.filmKey] == nil { films[file.filmKey] = film; copyKeys.formUnion(film.copies) }
        }
        // Only the cinema names it now, but the home page did as long as the volume was there.
        for at in files.indices where files[at].isOfCinema && wasOfHome.contains(files[at].url) { files[at].isOfCinema = false }
    }

    static func volume(of url: URL) -> String? {
        guard url.isFileURL else { return nil }
        let parts = url.pathComponents
        return parts.count > 2 && parts[1] == "Volumes" ? parts[2] : nil
    }

    /// The posters that show their film and whose file is there. One question for all keys.
    static func posters(_ keys: [String], in store: (any DriveArtPosterReading)?) -> [String: URL] {
        guard let store, !keys.isEmpty else { return [:] }
        return store.records(forKeys: keys).compactMapValues { record in
            guard !Task.isCancelled, RoomTileArt.isPicture(record), let file = store.fileURL(for: record), FileManager.default.fileExists(atPath: file.path) else { return nil }
            return file
        }
    }

    func films(in store: (any DriveArtPosterReading)?) -> [String: DriveArtFilm] {
        let posters = Self.posters(Set(films.keys).union(copyKeys).sorted(), in: store)
        return films.mapValues { $0.with(posters: posters) }
    }
}

/// The library's pictures for the drive: one index of its films, built again when the home page, the cinema or a poster changes. It listens once to
/// each of the three, whatever is on screen, and starts with the first question.
@MainActor
final class DriveLibraryArt: DriveLibraryArtProviding {
    @MainActor struct Sources {
        var titles: () -> [HomeTitle] = { [] }
        var titleChanges: AnyPublisher<Void, Never> = Empty().eraseToAnyPublisher()
        /// The cinema as it is now; nil while nobody has opened it. What it reads is observed.
        var cinema: () -> (titles: [CinemaTitle], sources: [CinemaSource])? = { nil }
        /// The cinema has nothing to show yet, but may in a moment: its catalogue is being read for the first time. Observed.
        var isCinemaReading: () -> Bool = { false }
        /// The switch of the cinema. Observed by itself: every preference is a change of the same value.
        var allowsCinema: () -> Bool = { true }
        var posterChanges: AnyPublisher<String, Never> = Empty().eraseToAnyPublisher()
        var store: (any DriveArtPosterReading)?
        var driveID: @Sendable (URL) -> String? = { _ in nil }
        /// Another number when a drive was added or taken away: an address may belong to one now.
        var driveRevision: () -> UInt64 = { 0 }
        var stored: ([StoredStillQuery]) async -> [String: URL] = { _ in [:] }
        /// Whether what the online services gave may be shown now.
        var mayShowStored: () -> Bool = { false }
        var recordsHistory: () -> Bool = { true }
        /// Another number after the history was cleared.
        var generation: () -> Int = { 0 }
        /// When that was, for this session. What was played before is not shown, whatever the home page still has.
        var clearedAt: () -> Date? = { nil }
        /// The names under `/Volumes`.
        var mounted: @Sendable () -> Set<String> = { DriveLibraryArt.mountedVolumes() }
        var forgetTiles: () -> Void = { RoomTileArt.shared.removeAll() }
    }

    /// Changes that come together are answered together.
    static let settling: Duration = .milliseconds(200)
    static let posterSettling: Duration = .seconds(1)
    /// Far more than are matched while the library is read once.
    private static let earlyLimit = 1_000

    private let sources: Sources
    private let settling: Duration, posterSettling: Duration
    private var index = DriveLibraryArtIndex()
    private var material = DriveArtMaterial()
    private(set) var revision: UInt64 = 0
    /// Times the films were read from the library.
    private(set) var builds = 0
    private var isDirty = true, epoch = 0, keptIn: Int
    /// The index was made while the cinema was still being read: what it does not know is not known to be nothing.
    private var isOpen = false
    private var drivesThen: UInt64 = 0
    private var building: Task<Void, Never>?
    private var listening: Set<AnyCancellable> = []
    private var hasStarted = false
    private var cinemaWatch: Task<Void, Never>?, switchWatch: Task<Void, Never>?, homeWait: Task<Void, Never>?, posterWait: Task<Void, Never>?
    private var newPosters = Set<String>()
    /// The titles that names of folders were looked up under: a poster that comes for one of them changes an answer too.
    private var namedKeys = Set<String>()
    /// Posters that came while the films or the names they may belong to were still being read.
    private(set) var earlyPosters = Set<String>()
    private var asking = 0
    /// The stills that gave a folder known by its name its answer: the page asks for them next, and only that question has them from here.
    private var namedStills: [StoredStillQuery: URL] = [:]
    private var followers: [UUID: AsyncStream<UInt64>.Continuation] = [:]

    init(_ sources: Sources, settling: Duration = DriveLibraryArt.settling, posterSettling: Duration = DriveLibraryArt.posterSettling) {
        self.sources = sources
        self.settling = settling
        self.posterSettling = posterSettling
        keptIn = sources.generation()
    }

    deinit { building?.cancel(); cinemaWatch?.cancel(); switchWatch?.cancel(); homeWait?.cancel(); posterWait?.cancel(); for follower in followers.values { follower.finish() } }

    nonisolated static func mountedVolumes() -> Set<String> {
        Set((FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? []).compactMap { url in
            let parts = url.pathComponents
            return parts.count == 3 && parts[1] == "Volumes" ? parts[2] : nil
        })
    }

    // MARK: Answers

    func revisions() -> AsyncStream<UInt64> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { follower in
            followers[id] = follower
            follower.yield(revision)
            follower.onTermination = { _ in Task { @MainActor [weak self] in self?.followers[id] = nil } }
        }
    }

    func choices(below folder: URL, children: [NetworkShareEntry], levels: [DriveArtLevel]) async -> DriveArtAnswers<URL> {
        guard sources.recordsHistory() else { return .init() }
        guard let (index, asked) = await current() else { return .init(isComplete: false) }
        let isComplete = !isOpen, store = sources.store
        asking += 1
        defer { asking -= 1; takeEarlyPosters() }
        let answer = await Task.reading(priority: .userInitiated) { () -> (choices: [URL: DriveArtChoice], bare: [(url: URL, film: DriveArtFilm)], keys: Set<String>) in
            var choices = index.choices(below: folder, children: children, levels: levels)
            // A folder nobody has played from: its name may say a title whose poster is stored.
            let parents = levels.dropFirst().map(\.name)
            var named: [(URL, DriveLookupQuery)] = []
            for child in children where child.kind == .folder && choices[child.url] == nil {
                if Task.isCancelled { return ([:], [], []) }
                if let query = DriveFolderLookupRule.query(forFolderName: child.name, parents: parents) { named.append((child.url, query)) }
            }
            let keys = Set(named.map(\.1.titleKey)), posters = DriveArtMaterial.posters(keys.sorted(), in: store)
            var bare: [(url: URL, film: DriveArtFilm)] = []
            for (url, query) in named {
                let key = query.titleKey, still = StoredStillQuery(key: key, memberKeys: [key], isSeries: query.kind == .series)
                let film = DriveArtFilm(key: key, sortTitle: query.title, poster: posters[key], still: still)
                if film.poster == nil { bare.append((url, film)) } else { choices[url] = DriveArtChoice(films: [film], isSingle: true) }
            }
            // The answer for a still goes by the key alone. A film and a series of one name: which of the two it is nobody can say.
            let told = Self.tellable(choices.values.flatMap(\.films).map(\.still) + bare.map(\.film.still))
            return (choices, bare.filter { told.contains($0.film.still) }, keys)
        }
        guard asked == epoch, !Task.isCancelled else { return .init(isComplete: false) }
        namedKeys.formUnion(answer.keys)
        var choices = answer.choices, files: [StoredStillQuery: URL] = [:]
        // A still without a poster is a picture as well.
        if !answer.bare.isEmpty, sources.mayShowStored() {
            let found = await sources.stored(Array(Set(answer.bare.map(\.film.still))))
            guard asked == epoch, !Task.isCancelled else { return .init(isComplete: false) }
            if sources.mayShowStored() {
                for (url, film) in answer.bare {
                    guard let file = found[film.key] else { continue }
                    files[film.still] = file
                    choices[url] = DriveArtChoice(films: [film], isSingle: true)
                }
            }
        }
        namedStills = files
        return .init(choices, isComplete: isComplete)
    }

    func choices(at places: [DriveArtPlace]) async -> DriveArtAnswers<String> {
        guard sources.recordsHistory() else { return .init() }
        guard let (index, asked) = await current() else { return .init(isComplete: false) }
        let isComplete = !isOpen
        let answer = await Task.reading(priority: .userInitiated) { index.choices(at: places) }
        return asked == epoch && !Task.isCancelled ? .init(answer, isComplete: isComplete) : .init(isComplete: false)
    }

    func stills(_ queries: [StoredStillQuery]) async -> [String: URL] {
        guard !queries.isEmpty, sources.recordsHistory(), sources.mayShowStored() else { return [:] }
        let asked = epoch, known = namedStills, queries = Self.tellable(queries), rest = queries.filter { known[$0] == nil }
        namedStills = [:]
        let read = rest.isEmpty ? [:] : await sources.stored(rest)
        guard asked == epoch, sources.mayShowStored() else { return [:] }
        return queries.reduce(into: read) { answer, query in if let file = known[query] { answer[query.key] = file } }
    }

    /// Without those that ask for a film and a series under one key.
    private nonisolated static func tellable(_ queries: [StoredStillQuery]) -> [StoredStillQuery] {
        let films = Set(queries.filter { !$0.isSeries }.map(\.key)), both = films.intersection(queries.filter(\.isSeries).map(\.key))
        return both.isEmpty ? queries : queries.filter { !both.contains($0.key) }
    }

    /// The history was cleared or switched off: nothing that was known stays, and nothing that is on its way arrives.
    func removeAll() {
        epoch += 1
        keptIn = sources.generation()
        building?.cancel(); building = nil
        homeWait?.cancel(); homeWait = nil
        posterWait?.cancel(); posterWait = nil
        index = DriveLibraryArtIndex(); material = DriveArtMaterial()
        namedKeys = []; newPosters = []; earlyPosters = []; namedStills = [:]
        isDirty = true; isOpen = false
        sources.forgetTiles()
        tell()
    }

    // MARK: Keeping up

    /// The index, and the epoch it was asked in; nil when that ended while the library was read, or the question was given up.
    private func current() async -> (index: DriveLibraryArtIndex, asked: Int)? {
        start()
        if keptIn != sources.generation() { removeAll() }
        if drivesThen != sources.driveRevision() { isDirty = true }
        let asked = epoch
        while isDirty || building != nil {
            if building == nil { build(isAsked: true) }
            await building?.value
            guard asked == epoch, !Task.isCancelled, sources.recordsHistory() else { return nil }
        }
        return (index, asked)
    }

    private func start() {
        // The cinema may be built long after the first question.
        if cinemaWatch == nil, sources.cinema() != nil {
            if hasStarted { isDirty = true }
            cinemaWatch = Task { [weak self, settling] in
                while !Task.isCancelled, let read = self?.sources {
                    await FlayerObservation.nextChange { _ = read.cinema(); _ = read.isCinemaReading() }
                    try? await Task.sleep(for: settling)
                    guard !Task.isCancelled else { return }
                    if read.allowsCinema() { self?.changed() }
                }
            }
        }
        guard !hasStarted else { return }
        hasStarted = true
        switchWatch = Task { [weak self, allows = sources.allowsCinema, was = sources.allowsCinema()] in
            var last = was
            while !Task.isCancelled {
                let now = allows()
                if now != last { last = now; self?.changed() }
                await FlayerObservation.nextChange { _ = allows() }
            }
        }
        sources.titleChanges.sink { [weak self] in
            Task { @MainActor in self?.homeChanged() }
        }.store(in: &listening)
        sources.posterChanges.sink { [weak self] key in
            Task { @MainActor in self?.posterCame(key) }
        }.store(in: &listening)
    }

    private func homeChanged() {
        homeWait?.cancel()
        homeWait = Task { [weak self, settling] in
            try? await Task.sleep(for: settling)
            if !Task.isCancelled { self?.changed() }
        }
    }

    private func changed() {
        isDirty = true
        if building == nil { build() }
    }

    /// `isAsked`: for a question that waits for it, which is news to nobody else.
    private func build(isAsked: Bool = false) {
        // Still dirty: the first question with a history reads the library.
        guard sources.recordsHistory() else { return }
        isDirty = false
        builds += 1
        drivesThen = sources.driveRevision()
        let allows = sources.allowsCinema(), open = allows && sources.isCinemaReading()
        let titles = sources.titles(), clearedAt = sources.clearedAt(), cinema = allows ? sources.cinema() : nil, store = sources.store, driveID = sources.driveID, mounted = sources.mounted, asked = epoch
        // Neither changes while this read is on its way.
        let shown = (material: material, films: index.films)
        building = Task { [weak self] in
            let made = await Task.reading(priority: .userInitiated) { () -> (material: DriveArtMaterial, index: DriveLibraryArtIndex, isNew: Bool) in
                var next = DriveArtMaterial(titles: titles, clearedAt: clearedAt, cinema: cinema?.titles ?? [], sources: cinema?.sources ?? [], driveID: driveID)
                if shown.material.files.contains(where: { DriveArtMaterial.volume(of: $0.url) != nil }) { next.keep(from: shown.material, mounted: mounted(), allowsCinema: allows) }
                let films = next.films(in: store)
                return (next, DriveLibraryArtIndex(films: films, files: next.files), next != shown.material || films != shown.films)
            }
            guard let self, !Task.isCancelled, self.epoch == asked else { return }
            guard self.sources.recordsHistory() else { self.building = nil; self.isDirty = true; return }
            self.material = made.material
            self.index = made.index
            self.building = nil
            // Who was told to wait is told that the waiting is over, also where nothing came of it.
            let isSettled = self.isOpen && !open
            self.isOpen = open
            if made.isNew && !isAsked || isSettled { self.tell() }
            self.takeEarlyPosters()
            if self.isDirty { self.build() }
        }
    }

    private func posterCame(_ key: String) {
        // The title may have another match now, and another still.
        namedStills = namedStills.filter { $0.key.key != key }
        guard material.films[key] != nil || material.copyKeys.contains(key) || namedKeys.contains(key) else {
            if building != nil || asking > 0, earlyPosters.count < Self.earlyLimit { earlyPosters.insert(key) }
            return
        }
        newPosters.insert(key)
        guard posterWait == nil else { return }
        posterWait = Task { [weak self, posterSettling] in
            try? await Task.sleep(for: posterSettling)
            if !Task.isCancelled { await self?.readNewPosters() }
        }
    }

    /// A read is done: what came meanwhile may belong to it. The rest waits for the read that is still going on, or belongs to nothing here.
    private func takeEarlyPosters() {
        let come = earlyPosters
        earlyPosters = []
        for key in come { posterCame(key) }
    }

    private func readNewPosters() async {
        posterWait = nil
        let keys = newPosters, store = sources.store, asked = epoch
        newPosters = []
        guard !keys.isEmpty else { return }
        // One that is being read now may have read the older rows.
        guard building == nil else { return changed() }
        var films = index.films
        let read = builds
        let made = await Task.detached(priority: .utility) { [films] () -> [DriveArtFilm] in
            let old = films.values.filter { keys.contains($0.key) || !keys.isDisjoint(with: $0.copies) }
            let posters = DriveArtMaterial.posters(Set(old.flatMap { [$0.key] + $0.copies }).sorted(), in: store)
            return old.map { $0.with(posters: posters) }.filter { $0 != films[$0.key] }
        }.value
        guard asked == epoch else { return }
        guard building == nil, builds == read else { return changed() }
        guard !made.isEmpty || !keys.isDisjoint(with: namedKeys) else { return }
        for film in made { films[film.key] = film }
        index = index.with(films: films)
        tell()
    }

    private func tell() {
        revision += 1
        for follower in followers.values { follower.yield(revision) }
    }
}

extension FlayerSession {
    static let driveArtSlot = FlayerSessionSlotKey<DriveLibraryArt>("drive.art")

    /// The library's pictures of folders and sources. They outlive the page, as the films of a share do that is not mounted any more.
    var driveArt: DriveLibraryArt {
        if let known = slots.value(for: Self.driveArtSlot) { return known }
        let home = home, store = controller.library.artworkStore
        let made = DriveLibraryArt(.init(
            titles: { [weak home] in home?.model.model.allTitles ?? [] },
            titleChanges: home.model.$model.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            cinema: { [weak self] in
                guard let self, self.hasCinemaLoaded else { return nil }
                return (self.cinema.snapshot.allTitles, self.cinema.sources)
            },
            isCinemaReading: { [weak self] in
                guard let self, self.hasCinemaLoaded else { return false }
                // In this order: once there is something, whether it is read again is not even asked.
                return self.cinema.snapshot.allTitles.isEmpty && self.cinema.sources.isEmpty && self.cinema.isLoading
            },
            allowsCinema: { [weak self] in (self?.attachedPreferences ?? .shared).value.allowsLocal(.cinema) },
            posterChanges: home.posters.posterPublished.eraseToAnyPublisher(),
            store: store,
            driveID: { RemoteDriveRegistry.live.driveID(of: $0) },
            driveRevision: { RemoteDriveRegistry.live.resolutionCacheRevision },
            stored: { [weak self] in await self?.stills.storedStills(for: $0).files ?? [:] },
            mayShowStored: { [weak home] in home?.titleDetail.allowsStillLookup ?? false },
            // The poster store follows the preference a moment later, when the pictures have been forgotten already.
            recordsHistory: { [weak self, weak home] in home?.posters.recordsHistory == true && self?.attachedPreferences?.value.persistHistory != false },
            generation: { store?.currentGeneration ?? 0 },
            clearedAt: { [weak self] in self?.historyClearedAt }))
        slots.set(made, for: Self.driveArtSlot)
        return made
    }
}
