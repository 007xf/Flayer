import Foundation

/// Scan-local ownership snapshot. A legacy child can own a media row even when a different,
/// enclosing registered root owns its poster-wall membership. Never consult the filesystem here.
struct LibraryScanOwnership {
    typealias Root = (id: Int64, path: String, recursive: Bool)
    struct Owners: Equatable {
        let library: Int64
        let catalog: Int64
    }
    private struct Ranks {
        var library: Int
        var catalog: Int
        mutating func merge(_ other: Self) {
            library = min(library, other.library)
            catalog = min(catalog, other.catalog)
        }
    }

    private let ids: [Int64]
    private let missing: Ranks
    private let soleOwner: Owners?
    private var exact: [String: Ranks] = [:]
    private var descendants: [Substring: Ranks] = [:]
    // One entry, not one per visited folder. Include the actual path prefix as well as the
    // standardized parent: the former is what recursive roots match; the latter grants exact hits.
    private var previous: (parent: String, prefix: Substring, result: Owners)?

    init(_ roots: [Root], registered: Set<Int64> = [], fallback: Int64) {
        let ranked = roots.map { (root: $0, length: $0.path.count) }.sorted {
            $0.length != $1.length ? $0.length > $1.length : $0.root.id < $1.root.id
        }
        ids = ranked.map { $0.root.id } + [fallback]
        missing = Ranks(library: roots.count, catalog: roots.count)
        soleOwner = roots.allSatisfy { $0.id == fallback } ? Owners(library: fallback, catalog: fallback) : nil
        for (rank, candidate) in ranked.enumerated() {
            let r = candidate.root
            let hit = Ranks(library: rank, catalog: registered.contains(r.id) ? rank : roots.count)
            exact[r.path, default: missing].merge(hit)
            if r.recursive {
                let prefix = r.path == "/" ? "/" : r.path + "/"
                descendants[prefix[...], default: missing].merge(hit)
            }
        }
    }

    mutating func owners(path: String, directory: @autoclosure () -> String) -> Owners {
        if let soleOwner { return soleOwner }
        let parent = directory()
        // A recursive root's key must end in a slash. Enumerating these exact prefixes preserves
        // String.hasPrefix semantics (including Unicode grapheme boundaries), without touching
        // unrelated roots. Direct nonrecursive ownership uses only the explicitly supplied parent.
        let prefix = path.lastIndex(of: "/").map { path[...$0] } ?? path[..<path.startIndex]
        if let previous, previous.parent == parent, previous.prefix == prefix { return previous.result }
        var best = exact[parent] ?? missing
        var remaining = prefix
        while let slash = remaining.lastIndex(of: "/") {
            if let hit = descendants[remaining[...slash]] { best.merge(hit) }
            remaining = remaining[..<slash]
        }
        let result = Owners(library: ids[best.library], catalog: ids[best.catalog])
        previous = (parent, prefix, result)
        return result
    }
}
