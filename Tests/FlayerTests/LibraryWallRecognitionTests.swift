import Foundation
import Testing
@testable import Flayer

@Suite("Catalog poster recognition")
@MainActor struct LibraryWallRecognitionTests {
    let fm = FileManager.default
    func dir(_ root: URL, _ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    func video(_ root: URL, _ name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data([1]).write(to: url)
        return url
    }
    @Test func sharedFolderDoesNotBroadcastAnUnrelatedPosterOrNFO() async throws {
        let home = try ArtworkTestSupport.scratchFolder("shared-art")
        defer { try? fm.removeItem(at: home) }
        let root = try dir(home, "library")
        let a = try video(root, "Silent.Harbor.1984.mkv"), b = try video(root, "Silent.Harbor.2022.mkv")
        try ArtworkTestSupport.png(width: 65, height: 96).write(to: root.appendingPathComponent("poster.png"))
        try Data("<movie><title>Unrelated Film</title><year>1997</year></movie>".utf8).write(to: root.appendingPathComponent("movie.nfo"))
        for (id, url, year) in [(Int64(3), a, 1984), (4, b, 2022)] {
            let result = try await CatalogArtwork.resolve(id: id, url: url, root: root)
            #expect(result.poster == nil && !result.usedNFO && result.year == year)
        }
    }

    @Test func equalProviderEvidenceCannotSelectRowOrder() async throws {
        let home = try ArtworkTestSupport.scratchFolder("ambiguous-remote")
        defer { try? fm.removeItem(at: home) }
        let root = try dir(home, "library"), file = try video(root, "Silent.Harbor.2004.mkv")
        let library = MediaLibrary(databaseURL: home.appendingPathComponent("fixture.db"))
        defer { library.close() }
        let folder = try library.registerCatalogFolder(root, kind: .local)
        #expect(await library.scanFolder(folder) == .completed)
        let id = try #require(library.item(for: file)?.id)
        let a = OnlineFixtures.tmdbMovie(id: 71, title: "Silent Harbor", date: "2004-01-01")
        let b = OnlineFixtures.tmdbMovie(id: 72, title: "Silent Harbor", date: "2004-01-01")
        for rows in [[a,b],[b,a]] {
            var router = FakeArtworkTransport.Router(); router.tmdbMovies = rows
            let transport = FakeArtworkTransport(router)
            let service = OnlineArtworkService.fake(transport: transport, clock: FakeArtworkClock(), keys: .fake(saved: OnlineFixtures.key))
            let result = try await library.catalogDetail(id: id, allowTMDB: true, service: service)
            #expect(result.poster == nil && result.online == .noMatch && !transport.requests.contains(where: { $0.isImage }))
        }
    }

    @Test func labelledLocalEvidenceAndPlaceholders() async throws {
        let home = try ArtworkTestSupport.scratchFolder("poster-corpus")
        defer { try? fm.removeItem(at: home) }
        let lib = try dir(home, "fixture")
        let img = ArtworkTestSupport.png(width: 68, height: 102, seed: 2)
        let other = ArtworkTestSupport.png(width: 74, height: 111, seed: 3)
        var outcomes: [(label: String, url: URL, width: Int?, reason: LibraryWallPlaceholderReason?)] = []
        let remakes = try dir(lib, "mixed")
        let old = try video(remakes, "月影.1984.mkv"), new = try video(remakes, "月影.2022.mkv")
        try img.write(to: remakes.appendingPathComponent("poster.png"))
        try other.write(to: new.deletingPathExtension().appendingPathExtension("png"))
        outcomes += [("remakes shared generic",old,nil,.ambiguousOwnership),("named later remake",new,74,nil)]
        let close = try dir(lib, "near names")
        let closeA = try video(close,"Northern.Light.2012.mkv"), closeB = try video(close,"Northern.Lights.2012.mkv")
        try img.write(to: close.appendingPathComponent("Northern.Light.2012-poster.jpg")) // valid bytes, mislabeled extension
        try other.write(to: close.appendingPathComponent("cover.png"))
        outcomes += [("specific fake extension",closeA,68,nil),("similar name must not borrow",closeB,nil,.ambiguousOwnership)]
        let sharedShows = try dir(lib,"shows")
        let a = try video(sharedShows,"Red.River.S01E01.mkv"), b = try video(sharedShows,"Red.Rivers.S01E02.mkv")
        try img.write(to: sharedShows.appendingPathComponent("poster.png"))
        try other.write(to: sharedShows.appendingPathComponent("Red.Rivers.S01E02-poster.png"))
        outcomes += [("different series sharing root",a,nil,.ambiguousOwnership),("explicit episode in shared root",b,74,nil)]
        let show = try dir(lib,"星河"), season = try dir(show, "Season 01")
        let ep = try video(season, "星河.S01E01.mkv"); _ = try video(season, "星河.S01E02.mkv")
        try img.write(to: show.appendingPathComponent("poster.png"))
        try Data("<tvshow><title>星河</title><year>2011</year></tvshow>".utf8).write(to: show.appendingPathComponent("tvshow.nfo"))
        outcomes.append(("nested matching CJK series",ep,68,nil))
        let normalized = try dir(lib, "accent")
        let c = try video(normalized,"Caf\u{65}\u{301}.Lune.2018.mkv")
        try img.write(to: normalized.appendingPathComponent("Caf\u{e9}.Lune.2018-poster.png"))
        outcomes.append(("canonical Unicode file name",c,68,nil))
        let invalid = try dir(lib,"invalid")
        let broken = try video(invalid,"Fractured.Clock.2016.mkv")
        try Data(img.prefix(28)).write(to: invalid.appendingPathComponent("poster.jpg"))
        try Data("not an image".utf8).write(to: invalid.appendingPathComponent("poster.jpeg"))
        let oversized = invalid.appendingPathComponent("poster.png")
        try Data([1]).write(to: oversized)
        let handle = try FileHandle(forWritingTo: oversized)
        try handle.truncate(atOffset: UInt64(ArtworkImageNormalizer.maximumInputBytes + 1)); try handle.close()
        outcomes.append(("truncated/text/sparse oversize are not posters",broken,nil,.invalidLocalPoster))
        let link = try dir(lib,"links"), linked = try video(link,"Winter.Lake.2008.mkv")
        let outside = home.appendingPathComponent("out-of-selected-root.png"); try img.write(to: outside)
        try fm.createSymbolicLink(at:link.appendingPathComponent("poster.png"), withDestinationURL:outside)
        outcomes.append(("symlink does not escape",linked,nil,.invalidLocalPoster))
        let perm = try dir(lib,"perms"), unreadable = try video(perm,"Quiet.Lake.2009.mkv")
        let chmod = perm.appendingPathComponent("cover.jpg"); try img.write(to: chmod)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: chmod.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: chmod.path) }
        outcomes.append(("unreadable art",unreadable,nil,.invalidLocalPoster))
        let crowded = try dir(lib,"crowded"), crowdedMovie = try video(crowded, "Blue.Sky.2011.mkv")
        try img.write(to: crowded.appendingPathComponent("poster.png"))
        for i in 0..<260 { try Data().write(to: crowded.appendingPathComponent("note-\(i).txt")) }
        outcomes.append(("bounded verification abstains",crowdedMovie,nil,.unverifiedOwnership))
        let empty = try dir(lib,"empty"), alone = try video(empty,"Alone.2017.mkv")
        outcomes.append(("nothing installed",alone,nil,.noLocalPoster))
        let aux = try dir(lib,"aux"), besideCache = try video(aux,"Amber.Coast.2017.mkv")
        for name in ["thumbnails","Artwork-cache","Artwork-user","Artwork-cache-TitleDetails"] { _ = try dir(aux,name) }
        try img.write(to:aux.appendingPathComponent("folder.png"))
        outcomes.append(("known Flayer cache folders do not imply another work",besideCache,68,nil))
        let mixedRoot = try dir(lib,"unknown child"), besideWork = try video(mixedRoot,"Blue.Coast.2011.mkv")
        _ = try dir(mixedRoot,"A Different Feature (2003)")
        try img.write(to:mixedRoot.appendingPathComponent("folder.png"))
        outcomes.append(("unknown sibling work folder still cannot endorse generic art",besideWork,nil,.ambiguousOwnership))
        var correct=0, abstained=0, wrong=0
        for (index, row) in outcomes.enumerated() {
            let id = Int64(500+index)
            let result = try await CatalogArtwork.resolve(id: id, url: row.url, root: lib)
            if let expected = row.width {
                if result.poster?.width == expected && result.posterSource == .sidecar && result.placeholder == nil { correct += 1 }
                else { wrong += 1; Issue.record("missed/wrong local artwork: \(row.label)") }
            } else if let p = result.placeholder, p.mediaID == id, p.reason == row.reason,
                      !p.displayTitle.isEmpty, result.posterSource == .missing, result.poster == nil {
                abstained += 1
            } else { wrong += 1; Issue.record("wrong local selection/reason: \(row.label) \(String(describing: result.placeholder?.reason)); title=\(result.title)") }
        }
        print("wall-art local labelled=\(outcomes.count) correctPoster=\(correct) correctAbstention=\(abstained) wrong=\(wrong)")
        #expect(correct == 6 && abstained == 9 && wrong == 0)
        // A specific file still wins in an oversized/unverifiable folder: no generic scan is needed.
        try other.write(to: crowded.appendingPathComponent("Blue.Sky.2011-poster.png"))
        #expect(try await CatalogArtwork.resolve(id: 799, url: crowdedMovie, root: lib).poster?.width == 74)
        // Invalid higher priority files must not mask an intact lower priority candidate.
        try other.write(to: invalid.appendingPathComponent("cover.webp"))
        #expect(try await CatalogArtwork.resolve(id: 800, url: broken, root: lib).poster?.width == 74)
    }

    @Test func noArbitraryAncestorNFOAndNativeFallbackReasons() async throws {
        let home = try ArtworkTestSupport.scratchFolder("poster-state"); defer { try? fm.removeItem(at: home) }
        let root = try dir(home, "root"), middle = try dir(root, "unrelated")
        let leaf = try dir(middle,"group"), ep = try video(leaf,"Local.Series.S01E05.mkv")
        try Data("<tvshow><title>Wrong Ancestor</title><year>1989</year></tvshow>".utf8).write(to: root.appendingPathComponent("tvshow.nfo"))
        let initial = try await CatalogArtwork.resolve(id: 44, url: ep, root: root)
        #expect(!initial.usedNFO && initial.title != "Wrong Ancestor")
        let file = try video(root, "Winter.Harbor.2004.mkv")
        let lib = MediaLibrary(databaseURL: home.appendingPathComponent("lib.db")); defer { lib.close() }
        let folder = try lib.registerCatalogFolder(root, kind: .local)
        #expect(await lib.scanFolder(folder) == .completed)
        let id = try #require(lib.item(for: file)?.id)
        let off = try await lib.catalogDetail(id: id)
        #expect(off.placeholder?.reason == .noLocalPoster && off.online == .notRequested)
        #expect(try await lib.catalogDetail(id: id, allowTMDB: true).placeholder?.reason == .onlineUnavailable)
        var router = FakeArtworkTransport.Router(); router.statuses[.tmdb] = 503
        var fake = FakeArtworkTransport(router)
        var service = OnlineArtworkService.fake(transport: fake, clock: FakeArtworkClock(), keys: .fake(saved: OnlineFixtures.key))
        let failed = try await lib.catalogDetail(id: id, allowTMDB: true, service: service)
        #expect(failed.placeholder?.reason == .requestFailed && failed.placeholder?.mediaID == id)
        #expect(failed.placeholder?.displayTitle == off.placeholder?.displayTitle && !fake.requests.contains(where: { $0.isImage }))
        router.statuses = [:]; router.tmdbMovies = [OnlineFixtures.tmdbMovie(id: 81, title: "Winter Harbor", date: "2004-01-01")]
        router.imageStatus = 404
        fake = FakeArtworkTransport(router)
        service = OnlineArtworkService.fake(transport: fake, clock: FakeArtworkClock(), keys: .fake(saved: OnlineFixtures.key))
        let noImage = try await lib.catalogDetail(id: id, allowTMDB: true, service: service)
        #expect(noImage.placeholder?.reason == .noUsableImage && noImage.online == .matched && noImage.poster == nil)
    }

    @Test func oneThousandLabelledProviderDecisionsWithReorderedRows() {
        var expectedHits = 0, correct = 0, expectedStops = 0, stops = 0, wrong = 0
        let begin = DispatchTime.now().uptimeNanoseconds
        for i in 0..<1000 {
            let title = "月光 Port \(i+10000)", id = 5000+i*3, mode = i%10
            let year: Int? = [2,5].contains(mode) ? nil : 2004
            let ids = mode == 3 ? ["tmdb":String(id+1)] : mode == 9 ? ["tmdb":"999999"] : [:]
            let query = ArtworkQuery(title:title,year:year,kind:.film,providerIDs:ids)
            let normal = OnlineFixtures.tmdbMovie(id:id,title:title,date:"2004-02-01")
            let expected: String?
            var rows: [[String: Any]]
            switch mode {
            case 0: rows=[normal,OnlineFixtures.tmdbMovie(id:id+1,title:title,date:"2003-01-01")]; expected=String(id)
            case 1,2: rows=[normal,OnlineFixtures.tmdbMovie(id:id+1,title:title,date:"2004-08-01")]; expected=nil
            case 3: rows=[normal,OnlineFixtures.tmdbMovie(id:id+1,title:title,date:"2004-08-01")]; expected=String(id+1)
            case 4: rows=[normal,OnlineFixtures.tmdbMovie(id:id+1,title:title,date:"2004-01-01",poster:nil)]; expected=nil
            case 5: rows=[normal,OnlineFixtures.tmdbMovie(id:id+1,title:title,date:"1994-01-01")]; expected=nil
            case 6: rows=[OnlineFixtures.tmdbMovie(id:id,title:title+"s",date:"2004-02-01")]; expected=nil
            case 7: rows=[normal,normal]; expected=String(id)
            case 8: rows=[normal,OnlineFixtures.tmdbMovie(id:id+1,title:title,date:"1984-01-01")]; expected=String(id)
            default: rows=[normal]; expected=nil
            }
            if expected == nil { expectedStops += 1 } else { expectedHits += 1 }
            var p = TMDBClient.CatalogCandidates(query:query), q = TMDBClient.CatalogCandidates(query:query)
            p.add(rows, media:.movie); q.add(Array(rows.reversed()), media:.movie)
            let a = p.winner?.id, b = q.winner?.id
            if a != expected || b != expected { wrong += 1 }
            else if expected == nil { stops += 1 } else { correct += 1 }
        }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds-begin)/1_000_000
        print("wall-art synthetic-provider labelled=1000 orders=2 matched=\(correct) abstained=\(stops) wrong=\(wrong) elapsed-ms=\(elapsed)")
        #expect(expectedHits == 400 && expectedStops == 600 && correct == 400 && stops == 600 && wrong == 0)
    }
}

private final class WallSyntheticPages: ArtworkTransport, @unchecked Sendable {
    let underlying = FakeArtworkTransport()
    private let lock = NSLock()
    private var pageLog: [Int] = []
    var requestedPages: [Int] { lock.withLock { pageLog } }
    let replies: [Int: Data]
    init(replies: [Int: Data]) { self.replies = replies }
    func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
        guard request.url.path == "/3/search/movie" else { return try await underlying.send(request) }
        let items = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let page = items.first(where: { $0.name == "page" })?.value.flatMap(Int.init) ?? 1
        lock.withLock { pageLog.append(page) }
        return ArtworkHTTPResponse(status: replies[page] == nil ? 404 : 200, body: replies[page] ?? Data())
    }
}

extension LibraryWallRecognitionTests {
    @Test func boundedPagesMustIncludeTheContenderOnPageTwo() async throws {
        let home = try ArtworkTestSupport.scratchFolder("poster-pages")
        defer { try? fm.removeItem(at: home) }
        let root = try dir(home, "Wall"), url = try video(root, "Cold.Harbor.2010.mkv")
        let library = MediaLibrary(databaseURL: home.appendingPathComponent("fixture.db")); defer { library.close() }
        let folder = try library.registerCatalogFolder(root, kind: .local)
        #expect(await library.scanFolder(folder) == .completed)
        let id = try #require(library.item(for: url)?.id)
        let right = OnlineFixtures.tmdbMovie(id:101,title:"Cold Harbor",date:"2010-06-01")
        let same = OnlineFixtures.tmdbMovie(id:102,title:"Cold Harbor",date:"2010-09-01")
        let old = OnlineFixtures.tmdbMovie(id:103,title:"Cold Harbor",date:"1974-12-01")
        func json(_ page: Int, _ count: Int, _ rows: [[String: Any]]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["page":page,"total_pages":count,"results":rows])
        }
        let first = try json(1,2,[right])
        let cases: [(replies: [Int: Data], image: Bool, pages: [Int])] = [
            ([1:first,2:try json(2,2,[same])],false,[1,2]),
            ([1:try json(1,2,[old]),2:try json(2,2,[right])],true,[1,2]),
            ([1:try json(1,99,[right])],false,[1]),
            ([1:first,2:try json(1,2,[right])],false,[1,2])
        ]
        for row in cases {
            let transport = WallSyntheticPages(replies: row.replies)
            let service = OnlineArtworkService.fake(transport:transport, clock: FakeArtworkClock(),keys:.fake(saved: OnlineFixtures.key))
            let result = try await library.catalogDetail(id: id, allowTMDB:true, service:service)
            #expect((result.posterSource == .tmdb) == row.image)
            #expect((result.placeholder != nil) == !row.image)
            #expect(transport.requestedPages == row.pages)
            #expect(transport.underlying.requests.contains(where: { $0.isImage }) == row.image)
        }
    }

    @Test func mediaNamespacesAndUnusableAlternativeStillCount() {
        let movie = OnlineFixtures.tmdbMovie(id:100,title:"Solar Harbor",date:"2007-01-01")
        let tv: [String: Any] = ["id":100,"name":"Solar Harbor","first_air_date":"2007-01-02","poster_path":"/poster.jpg"]
        let q = ArtworkQuery(title:"Solar Harbor",year:2007,kind:.unknown)
        var a = TMDBClient.CatalogCandidates(query:q), b = TMDBClient.CatalogCandidates(query:q)
        a.add([movie],media:.movie); a.add([tv],media:.tv)
        b.add([tv],media:.tv); b.add([movie],media:.movie)
        #expect(a.winner == nil && b.winner == nil)
        var cap = TMDBClient.CatalogCandidates(query:q)
        cap.add(Array(repeating:movie,count:101),media:.movie)
        #expect(cap.winner == nil)
    }
}

extension LibraryWallRecognitionTests {
    @Test func lateRemoteCannotReplaceACorrectedLocalRecord() async throws {
        let home = try ArtworkTestSupport.scratchFolder("late-provider")
        defer { try? fm.removeItem(at: home) }
        let source = try dir(home,"root"), file = try video(source,"Before.Sunrise.2004.mkv")
        let local = ArtworkTestSupport.png(width:84,height:115,seed:3)
        let late = ArtworkTestSupport.png(width:66,height:99,seed:1)
        let nfo = file.deletingPathExtension().appendingPathExtension("nfo")
        let poster = source.appendingPathComponent("Before.Sunrise.2004-poster.png")
        for withPoster in [false,true] {
            if fm.fileExists(atPath:nfo.path) { try fm.removeItem(at:nfo) }
            let (entered, signal) = AsyncStream<Void>.makeStream()
            let (release, resume) = AsyncStream<Void>.makeStream()
            defer { signal.finish(); resume.finish() }
            let task = Task {
                try await CatalogArtwork.resolve(id:61,url:file,root:source) { _, _ in
                    signal.yield()
                    for await _ in release { break }
                    return .init(title:"Former Provider Title",year:2004,bytes:late)
                }
            }
            var cursor = entered.makeAsyncIterator(); _ = await cursor.next()
            try Data("<movie><title>Correct Local Title</title><year>2019</year></movie>".utf8).write(to:nfo)
            if withPoster { try local.write(to:poster) }
            resume.yield(); resume.finish()
            let result = try await task.value
            #expect(result.title == "Correct Local Title" && result.year == 2019 && result.usedNFO)
            if withPoster { #expect(result.poster?.width == 84 && result.posterSource == .sidecar && result.online == .completeLocally) }
            else { #expect(result.poster == nil && result.placeholder?.reason == .localIdentityChanged) }
        }
    }

    @Test func pickedGoogleFileDoesNotGrantSiblings() async throws {
        let home = try ArtworkTestSupport.scratchFolder("file-scope"); defer { try? fm.removeItem(at: home) }
        let lib = MediaLibrary(databaseURL:home.appendingPathComponent("lib.db")); defer { lib.close() }
        let selected = try #require(URL(string:"flayer-gdrive://selected-fixture/item-42"))
        #expect(throws: LibraryCatalogError.sidecarScopeUnavailable) { try lib.registerCatalogFolder(selected,kind:.otherMount) }
        await #expect(throws: LibraryCatalogError.sidecarScopeUnavailable) {
            try await lib.registerCatalogRoot(selected,kind:.otherMount)
        }
        await #expect(throws: LibraryCatalogError.sidecarScopeUnavailable) {
            try await CatalogArtwork.resolve(id:42,url:selected,root:home)
        }
    }

    @Test func classicPlayerUsesSameScopedLocalRules() async throws {
        let home = try ArtworkTestSupport.scratchFolder("classic-poster"); defer { try? fm.removeItem(at:home) }
        let root = try dir(home,"Mixed"), first = try video(root,"Marble.River.1988.mkv")
        let second = try video(root,"Marble.River.2018.mkv")
        let generic = root.appendingPathComponent("poster.png")
        try ArtworkTestSupport.png(width:73,height:97).write(to:generic)
        try Data("<movie><title>Decoy Movie</title><year>1999</year></movie>".utf8).write(to:root.appendingPathComponent("movie.nfo"))
        let info = try #require(await ArtworkIdentifier.prepare(items:[ArtworkItem(url:first)]))
        #expect(info.displayTitle != "Decoy Movie" && !info.items[0].usedNFO)
        let probe = LocalArtworkProbe()
        let none = await probe.confirmedPoster(for:first,parsed:info.items[0].parsed,keepStamp:nil)
        #expect(none?.image == nil)
        let stem = second.deletingPathExtension().lastPathComponent
        try Data("damaged first candidate".utf8).write(to:root.appendingPathComponent(stem+"-poster.jpg"))
        try ArtworkTestSupport.png(width:78,height:102).write(to:root.appendingPathComponent(stem+"-poster.png"))
        let later = try #require(await ArtworkIdentifier.prepare(items:[ArtworkItem(url:second)]))
        let producer = ArtworkProducer(probe:probe,tools:.init(ffprobe:nil,ffmpeg:nil),providers:[],onlineEnabled:false,sampleFrames:false)
        let result = await producer.produce(later,existing:nil)
        #expect(result.production?.source == .sidecar && result.production?.artwork.width == 78)
        let stamp = try #require(result.production?.stamp)
        let reuse = await probe.confirmedPoster(for:second,parsed:later.items[0].parsed,keepStamp:stamp)
        #expect(reuse?.reused == true && reuse?.image == nil)
    }
}
