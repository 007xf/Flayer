import Foundation
import Testing
@testable import Flayer

@MainActor private final class SubtitleSuspension {
    private var resumeJob: CheckedContinuation<Void, Never>?
    private var signal: CheckedContinuation<Void, Never>?
    func pause() async {
        await withCheckedContinuation { resume in
            resumeJob = resume; signal?.resume(); signal = nil
        }
    }
    func started() async {
        if resumeJob == nil { await withCheckedContinuation { signal = $0 } }
    }
    func release() { resumeJob?.resume(); resumeJob = nil }
}

@MainActor private final class OnlineSubtitleFixture {
    typealias Target = OnlineSubtitleState.Target
    let state = OnlineSubtitleState()
    let a = URL(fileURLWithPath: "/fixture/first/Show.mkv")
    let b = URL(fileURLWithPath: "/fixture/second/Show.mkv")
    let hit = OnlineSubtitleHit(id: "42", language: "zh-cn", fileName: "fixture.srt", release: "fixture",
                                rating: 9, downloads: 1, format: "srt", downloadID: "42")
    var current: Target?
    var fetched = 0
    var written: [Target] = []
    var attached: [UInt64] = []
    var notices = 0

    init() { current = target(a, 1) }
    func target(_ url: URL, _ generation: UInt64, cache: UUID? = nil) -> Target {
        Target(url: url, generation: generation, cacheGeneration: cache)
    }
    func search(pause: SubtitleSuspension? = nil) -> Task<Void, Never> {
        state.search(for: current!, current: { self.current }, using: { _, _ in
            if let pause { await pause.pause() }
            return [self.hit]
        })
    }
    func start(pause: SubtitleSuspension? = nil, receipt: UInt64? = nil,
               duringAttach: (@MainActor () -> Void)? = nil) -> Task<Void, Never>? {
        state.download(hit, current: { self.current }, fetch: { _ in
            self.fetched += 1
            if let pause { await pause.pause() }
            return Data("synthetic subtitle".utf8)
        }, persist: { data, target in
            #expect(!data.isEmpty); self.written.append(target)
            return URL(fileURLWithPath: "/fixture/subtitle.srt")
        }, attach: { _, generation in
            self.attached.append(generation); duringAttach?()
            return receipt ?? generation
        }, didAttach: { self.notices += 1 })
    }
}

@Suite("Online subtitle media-generation ownership", .serialized)
@MainActor struct OnlineSubtitleLifecycleTests {
    @Test func searchCompletingAfterABAIsNotDisplayed() async {
        let f = OnlineSubtitleFixture(), pause = SubtitleSuspension()
        let task = f.search(pause: pause)
        await pause.started()
        f.current = f.target(f.b, 2); f.current = f.target(f.a, 3)
        pause.release(); await task.value
        #expect(f.state.hits.isEmpty && !f.state.searching && f.state.message == nil)
    }

    @Test func staleVisibleHitCannotSpendAnotherDownload() async {
        let f = OnlineSubtitleFixture()
        await f.search().value
        #expect(f.state.hits == [f.hit])
        f.current = f.target(f.a, 3)
        #expect(f.start() == nil)
        #expect(f.fetched == 0 && f.state.hits.isEmpty)
    }

    @Test(arguments: ["ABA", "closed", "cache-cleared"])
    func delayedDownloadCannotWriteOrAttachToAnotherTarget(_ change: String) async throws {
        let f = OnlineSubtitleFixture(), pause = SubtitleSuspension()
        await f.search().value
        let task = try #require(f.start(pause: pause))
        await pause.started()
        switch change {
        case "ABA": f.current = f.target(f.b, 2); f.current = f.target(f.a, 3)
        case "closed": f.current = nil
        default: f.current = f.target(f.a, 1, cache: UUID())
        }
        pause.release(); await task.value
        #expect(f.fetched == 1 && f.written.isEmpty && f.attached.isEmpty && f.notices == 0)
        #expect(f.state.downloading == nil && f.state.message == nil)
    }

    @Test func supersedingSearchInvalidatesAnAlreadyRequestedDownload() async throws {
        let f = OnlineSubtitleFixture(), pause = SubtitleSuspension()
        await f.search().value
        let task = try #require(f.start(pause: pause))
        await pause.started()
        await f.search().value
        pause.release(); await task.value
        #expect(f.written.isEmpty && f.attached.isEmpty && f.notices == 0)
        #expect(f.state.hits == [f.hit] && !f.state.searching && f.state.downloading == nil)
    }

    @Test func onlyThePlayersAttestedCarrierReopenMayReportSuccess() async throws {
        let f = OnlineSubtitleFixture()
        await f.search().value
        let task = try #require(f.start(receipt: 2) { f.current = f.target(f.a, 2) })
        await task.value
        #expect(f.written == [f.target(f.a, 1)] && f.attached == [1] && f.notices == 1)
        let later = OnlineSubtitleFixture()
        await later.search().value
        let second = try #require(later.start(receipt: 2) { later.current = later.target(later.a, 3) })
        await second.value
        #expect(later.notices == 0 && later.state.message == nil)
    }

    @Test func attestedCarrierReopenKeepsResultsForAnotherSubtitleWithoutSearchingAgain() async throws {
        let f = OnlineSubtitleFixture()
        await f.search().value
        let first = try #require(f.start(receipt: 2) { f.current = f.target(f.a, 2) })
        await first.value
        let next = try #require(f.start())
        await next.value
        #expect(f.attached == [1, 2] && f.notices == 2)
    }

    @Test func longLocalChineseNameKeepsPlayableSuffixWithinAFileComponent() {
        let f = OnlineSubtitleFixture()
        let media = URL(fileURLWithPath: "/fixture/" + String(repeating: "影", count: 80) + ".mkv")
        let name = OnlineSubtitleState.cacheFileName(f.target(media, 1), hit: f.hit)
        #expect(name.hasSuffix(".srt") && name.utf8.count <= 200 && !name.contains("/"))
    }

    @Test func playerRejectsExpiredAttachmentBeforeFileOrEngineWork() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let player = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                          playlist: PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json")), library: library)
        let missing = dir.appendingPathComponent("not-present.srt"), generation = player.generation
        await #expect(throws: CancellationError.self) {
            _ = try await player.addExternalTrack(missing, kind: .subtitle, expectedGeneration: generation &+ 1)
        }
        await #expect(throws: CancellationError.self) {
            try await player.open(.init(source: .url(dir.appendingPathComponent("fixture.mkv"))),
                                  attachingSubtitles: [missing], expectedGeneration: generation &+ 1)
        }
        #expect(player.generation == generation)
    }

    // MARK: Cancelling (local-tools 1.5)

    @Test func cancellingASearchDropsALateResultAndSaysSo() async {
        let f = OnlineSubtitleFixture(), pause = SubtitleSuspension()
        let task = f.search(pause: pause)
        await pause.started()
        #expect(f.state.searching)
        f.state.cancelSearch()
        #expect(!f.state.searching && f.state.hits.isEmpty && f.state.message == FL("已取消搜索"))
        pause.release(); await task.value
        #expect(!f.state.searching && f.state.hits.isEmpty && f.state.message == FL("已取消搜索"))
        // The results of that search are gone for good: the hit cannot be downloaded.
        #expect(f.start() == nil && f.fetched == 0)
    }

    @Test func cancellingASearchSilentlyWritesNoMessage() async {
        let f = OnlineSubtitleFixture(), pause = SubtitleSuspension()
        let task = f.search(pause: pause)
        await pause.started()
        f.state.cancelSearch(silently: true)
        pause.release(); await task.value
        #expect(f.state.message == nil && !f.state.searching && f.state.hits.isEmpty)
    }

    @Test func cancellingADownloadWritesNothingAttachesNothingAndKeepsTheResults() async throws {
        let f = OnlineSubtitleFixture(), pause = SubtitleSuspension()
        await f.search().value
        #expect(f.state.hits == [f.hit])
        let task = try #require(f.start(pause: pause))
        await pause.started()
        #expect(f.state.downloading == f.hit.id)
        f.state.cancelDownload()
        #expect(f.state.downloading == nil && f.state.message == FL("已取消下载") && f.state.hits == [f.hit])
        pause.release(); await task.value
        #expect(f.written.isEmpty && f.attached.isEmpty && f.notices == 0)
        #expect(f.state.downloading == nil && f.state.hits == [f.hit] && f.state.message == FL("已取消下载"))
    }

    @Test func cancellingADownloadSilentlyWritesNoMessage() async throws {
        let f = OnlineSubtitleFixture(), pause = SubtitleSuspension()
        await f.search().value
        let task = try #require(f.start(pause: pause))
        await pause.started()
        f.state.cancelDownload(silently: true)
        pause.release(); await task.value
        #expect(f.state.message == nil && f.written.isEmpty)
    }

    @Test func aSearchCanStartAtOnceAfterACancel() async {
        let f = OnlineSubtitleFixture(), pause = SubtitleSuspension()
        let first = f.search(pause: pause)
        await pause.started()
        f.state.cancelSearch()
        let second = f.search()
        await second.value
        pause.release(); await first.value
        #expect(f.state.hits == [f.hit] && !f.state.searching && f.state.message == nil)
    }

    @Test func aDownloadCanStartAtOnceAfterACancel() async throws {
        let f = OnlineSubtitleFixture(), pause = SubtitleSuspension()
        await f.search().value
        let first = try #require(f.start(pause: pause))
        await pause.started()
        f.state.cancelDownload()
        let second = try #require(f.start())
        await second.value
        pause.release(); await first.value
        #expect(f.attached == [1] && f.written.count == 1 && f.notices == 1)
    }
}
