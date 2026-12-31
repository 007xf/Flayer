import Foundation

// Which films of the library lie below a folder or a source. Pure values: what is known is handed in once, and a question reads neither a
// disk nor a database nor a network.

/// A film as a tile needs it: its name for the order, its poster where a real one is on this Mac, and the question for its stored still.
struct DriveArtFilm: Equatable, Sendable {
    let key: String
    let sortTitle: String
    var poster: URL?
    var still: StoredStillQuery
    /// The keys of its copies under other names. What was stored for one of them is good for the film.
    var copies: [String] = []

    /// Its own poster, else that of a copy.
    func with(posters: [String: URL]) -> DriveArtFilm {
        var film = self
        film.poster = posters[key] ?? copies.lazy.compactMap { posters[$0] }.first
        return film
    }
}

/// An address taken apart once: the server (without user and password) and the names on the way, decoded. Two spellings of one name (an escaped one,
/// one from a disk that keeps accents apart) are equal, as Swift compares text.
struct DriveArtAddress: Hashable, Sendable {
    let base: String
    let parts: [String]

    init?(_ url: URL) {
        guard let whole = URLComponents(url: url, resolvingAgainstBaseURL: true), let scheme = whole.scheme?.lowercased() else { return nil }
        base = scheme + "://" + (whole.host ?? "").lowercased() + (whole.port.map { ":\($0)" } ?? "")
        // Split before the names are decoded: an escaped slash belongs to its name.
        parts = whole.percentEncodedPath.split(separator: "/").map { $0.removingPercentEncoding ?? String($0) }
    }

    init(base: String) { self.base = base; parts = [] }

    /// Strictly below: `ab` is not below `a`, and nothing is below itself.
    func isBelow(_ folder: DriveArtAddress) -> Bool {
        guard parts.count > folder.parts.count, base == folder.base else { return false }
        // The last name first: folders side by side differ there, and most files lie in another one.
        guard let last = folder.parts.last else { return true }
        return parts[folder.parts.count - 1] == last && parts.starts(with: folder.parts)
    }
}

/// Where a file lies on a drive whose addresses hold no path (OneDrive): the folder that was scanned, and the names from it down to the file.
struct DriveArtTrail: Equatable, Sendable {
    let root: DriveArtAddress
    let names: [String]

    /// Such a drive names a folder by its id; the name behind it may have changed since.
    func starts(at folder: DriveArtAddress) -> Bool { root.base == folder.base && root.parts.first == folder.parts.first }
}

struct DriveArtFile: Equatable, Sendable {
    let url: URL
    let filmKey: String
    /// The drive it is on (`RemoteDriveRegistry`).
    var driveID: String?
    var trail: DriveArtTrail?
    /// The cinema gave it, not the home page: it goes with the switch of the cinema.
    var isOfCinema = false
}

/// What a folder or a source shows. `isSingle`: no other film is below it.
struct DriveArtChoice: Equatable, Sendable {
    static let limit = 3
    /// Up to three; one that has no poster stands alone.
    let films: [DriveArtFilm]
    let isSingle: Bool
}

/// What one question was answered. What is missing has no film; or, where the answer is not complete, may still get one: the page asks again
/// after the next revision.
struct DriveArtAnswers<ID: Hashable & Sendable>: Sendable {
    var choices: [ID: DriveArtChoice] = [:]
    var isComplete = true

    init(_ choices: [ID: DriveArtChoice] = [:], isComplete: Bool = true) { self.choices = choices; self.isComplete = isComplete }

    subscript(id: ID) -> DriveArtChoice? { choices[id] }
    var count: Int { choices.count }
    var isEmpty: Bool { choices.isEmpty }
}

/// A source of the first page: a drive, or a folder of this Mac.
struct DriveArtPlace: Equatable, Sendable {
    let id: String
    var root: URL?
    var driveID: String?
}

/// One folder on the way from the source down to the listing.
struct DriveArtLevel: Equatable, Sendable {
    let url: URL
    let name: String
}

struct DriveLibraryArtIndex: Sendable {
    private struct Spot: Sendable {
        let address: DriveArtAddress?
        let film: String, driveID: String?, trail: DriveArtTrail?
    }

    let films: [String: DriveArtFilm]
    private let spots: [Spot]

    init(films: [String: DriveArtFilm] = [:], files: [DriveArtFile] = []) {
        self.init(films: films, spots: files.map { Spot(address: DriveArtAddress($0.url), film: $0.filmKey, driveID: $0.driveID, trail: $0.trail) })
    }

    private init(films: [String: DriveArtFilm], spots: [Spot]) { self.films = films; self.spots = spots }

    /// The same files with other pictures.
    func with(films: [String: DriveArtFilm]) -> DriveLibraryArtIndex { DriveLibraryArtIndex(films: films, spots: spots) }

    /// The films below each folder of one listing, in one walk over the files. `levels`: from the source down to `folder`. Two folders of one name
    /// cannot be told apart on a drive that goes by id, so neither gets a picture.
    func choices(below folder: URL, children: [NetworkShareEntry], levels: [DriveArtLevel] = []) -> [URL: DriveArtChoice] {
        guard !spots.isEmpty, let here = DriveArtAddress(folder) else { return [:] }
        var byPath: [String: URL?] = [:], byName: [String: URL?] = [:], byID: [String: URL] = [:]
        for child in children where child.kind == .folder {
            byName.updateValue(byName[child.name] == nil ? child.url : nil, forKey: child.name)
            guard let address = DriveArtAddress(child.url) else { continue }
            if address.base == here.base, let id = address.parts.first { byID[id] = child.url }
            guard address.parts.count == here.parts.count + 1, address.isBelow(here), let name = address.parts.last else { continue }
            byPath.updateValue(byPath[name] == nil ? child.url : nil, forKey: name)
        }
        guard !byName.isEmpty else { return [:] }
        let way = levels.compactMap { level in DriveArtAddress(level.url).map { (address: $0, name: level.name) } }
        var found: [URL: Set<String>] = [:]
        for spot in spots {
            if Task.isCancelled { return [:] }
            if let address = spot.address, address.parts.count > here.parts.count + 1, address.isBelow(here), let child = byPath[address.parts[here.parts.count]] ?? nil {
                found[child, default: []].insert(spot.film)
            } else if let trail = spot.trail, let start = way.lastIndex(where: { trail.starts(at: $0.address) }) {
                let between = way[(start + 1)...].map(\.name)
                if trail.names.count > between.count + 1, trail.names.starts(with: between), let child = byName[trail.names[between.count]] ?? nil {
                    found[child, default: []].insert(spot.film)
                }
            } else if let root = spot.trail?.root, root.base == here.base, let id = root.parts.first, let child = byID[id] {
                // The folder that was scanned is one of these. The scan does not know its name, but its id.
                found[child, default: []].insert(spot.film)
            }
        }
        return found.compactMapValues(choice)
    }

    func choices(at places: [DriveArtPlace]) -> [String: DriveArtChoice] {
        guard !spots.isEmpty else { return [:] }
        var found: [String: DriveArtChoice] = [:]
        for place in places {
            if Task.isCancelled { return [:] }
            let root = place.root.flatMap(DriveArtAddress.init)
            var below: Set<String> = []
            // Most files are of a film that is found already; to ask that is less work than to compare the names on the way.
            for spot in spots where !below.contains(spot.film) {
                if let id = place.driveID, spot.driveID == id {
                    below.insert(spot.film)
                } else if let root, let address = spot.address, address.isBelow(root) {
                    below.insert(spot.film)
                }
            }
            found[place.id] = choice(below)
        }
        return found
    }

    /// By name, never by what was played last: a picture that changes with every evening is no landmark. The films with a poster go first,
    /// and only then is counted.
    private func choice(_ keys: Set<String>) -> DriveArtChoice? {
        let all = keys.compactMap { films[$0] }, seen = all.filter { $0.poster != nil }
        guard !all.isEmpty else { return nil }
        return DriveArtChoice(films: seen.isEmpty ? Self.first(1, of: all) : Self.first(DriveArtChoice.limit, of: seen), isSingle: all.count == 1)
    }

    /// Not sorted as a whole: a source may hold thousands of films, and comparing two names as a person reads them is slow.
    private static func first(_ count: Int, of films: [DriveArtFilm]) -> [DriveArtFilm] {
        func isBefore(_ one: DriveArtFilm, _ other: DriveArtFilm) -> Bool {
            let order = one.sortTitle.localizedStandardCompare(other.sortTitle)
            return order == .orderedSame ? one.key < other.key : order == .orderedAscending
        }
        var first: [DriveArtFilm] = []
        for film in films {
            if first.count == count, let last = first.last, !isBefore(film, last) { continue }
            first.insert(film, at: first.firstIndex { isBefore(film, $0) } ?? first.count)
            if first.count > count { first.removeLast() }
        }
        return first
    }
}
