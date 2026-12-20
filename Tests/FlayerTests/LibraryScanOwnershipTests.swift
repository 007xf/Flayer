import Foundation
import Testing
@testable import Flayer

@Suite("Library scan ownership index")
struct LibraryScanOwnershipTests {
    @Test func indexedResultsMatchTheOriginalPathRules() {
        typealias Root = LibraryScanOwnership.Root
        let roots: [Root] = [(2, "/", true), (4, "/disk", true), (6, "/disk/A", false),
                            (7, "/disk/AA", true), (8, "/disk/A/children", true),
                            (9, "/disk/é", false), (3, "/disk/e\u{301}", true),
                            (12, "/disk/👩🏽‍💻", true), (5, "/media", true)]
        let dirPaths = ["/", "/disk", "/disk/A", "/disk/AA", "/disk/AAA", "/disk/A/children",
                        "/disk/A/children/nested", "/disk/é", "/disk/e\u{301}", "/disk/é/sub",
                        "/disk/👩🏽‍💻/series", "/other", "/media", "/media/X"]
        for registered: Set<Int64> in [[], [2], [4, 6, 7, 8, 9, 12], Set(roots.map(\.id))] {
            var index = LibraryScanOwnership(Array(roots.reversed()), registered: registered, fallback: 99)
            let order = roots.sorted { $0.path.count != $1.path.count ? $0.path.count > $1.path.count : $0.id < $1.id }
            for pathParent in dirPaths {
                for directory in [pathParent, "/media", "/missing"] {
                    for file in ["a.mkv", "b.mp4", "\u{301}mark.mkv", "c.mkv"] {
                        let path = (pathParent == "/" ? "" : pathParent) + "/" + file
                        func matches(_ r: Root) -> Bool {
                            directory == r.path || (r.recursive && path.hasPrefix(r.path == "/" ? "/" : r.path + "/"))
                        }
                        let want = LibraryScanOwnership.Owners(
                            library: order.first(where: matches)?.id ?? 99,
                            catalog: order.first { registered.contains($0.id) && matches($0) }?.id ?? 99)
                        #expect(index.owners(path: path, directory: directory) == want)
                    }
                }
            }
        }
    }

    @Test func onlyTheCurrentRootNeedsNoParentLookup() {
        var index = LibraryScanOwnership([(17, "/detached", true)], registered: [17], fallback: 17)
        var calls = 0
        func parent() -> String { calls += 1; return "/detached" }
        let owners = index.owners(path: "/detached/film.mkv", directory: parent())
        #expect(owners == .init(library: 17, catalog: 17))
        #expect(calls == 0)
    }
}
