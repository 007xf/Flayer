import Foundation
import Testing
@testable import Flayer

@MainActor @Suite struct VodPanSouSavePlayerTests {
    private let app = PanPlaybackFake()
    private let videos = ["1.mkv", "2.mkv", "更多/3.mkv"].map { VodPanSouSavedVideo(relativePath: $0, sizeBytes: 1_000, path: "/新番/" + $0) }
    private let folder = "http://127.0.0.1:9001/quark/%E6%96%B0%E7%95%AA/"
    private let place = "%E6%96%B0%E7%95%AA/"
    private struct Down: Error {}

    private func play(_ index: Int = 0, unread: Bool = false) async -> VodPanSouSavePlayer.End {
        await VodPanSouSavePlayer(hooks: app.hooks).play(index, of: videos, mayBeUnread: unread)
    }
    private func refreshed(_ ok: Bool, running: Bool = true) -> Result<QuarkFSDirectoryRefresh, any Error> {
        .success(.init(dirCacheRefreshed: ok, webdavRunning: running))
    }

    @Test func rightAfterASaveTheFolderIsJustRead() async {
        app.listings = [[app.entry(place + "1.mkv"), app.entry(place + "2.mkv")]]
        #expect(await play() == .opened)
        #expect(app.steps == [.list(folder), .open([folder + "1.mkv", folder + "2.mkv", folder + "%E6%9B%B4%E5%A4%9A/3.mkv"], 0)])
    }

    @Test func laterTheServerReadsItsFoldersAgainFirst() async {
        app.listings = [[app.entry(place + "2.mkv")]]
        #expect(await play(1, unread: true) == .opened)
        #expect(Array(app.steps.prefix(2)) == [.refresh, .list(folder)] && app.opened?.index == 1 && app.opened?.urls.count == 3)
    }

    /// The server keeps an old listing as long as a file of the drive is open, so everything happens after the closing.
    @Test func anOpenDriveFileIsClosedBeforeTheServerIsAsked() async {
        app.hasDriveFileOpen = true
        app.listings = [[app.entry(place + "1.mkv")]]
        #expect(await play() == .opened)
        #expect(Array(app.steps.prefix(5)) == [.close, .released, .pause(.milliseconds(100)), .refresh, .list(folder)])
    }

    @Test func anythingElseStaysOpenUntilTheVideoIsThere() async {
        app.listings = [[]]
        _ = await play()
        #expect(!app.steps.contains(.close))
    }

    /// The listing decides the address: the same file from the drive browser then has the same place in the history.
    @Test func theAddressOfTheListingIsOpened() async {
        app.listings = [[app.entry("%e6%96%b0%e7%95%aa/1.mkv")]]
        #expect(await play() == .opened)
        #expect(app.opened?.urls.first == "http://127.0.0.1:9001/quark/%e6%96%b0%e7%95%aa/1.mkv")
    }

    @Test func aVideoThatStaysAwayIsLookedForFourTimes() async {
        app.listings = [[app.entry(place + "other.mkv")]]
        #expect(await play() == .missing(serverWasRefreshed: true))
        #expect(app.steps == [.list(folder), .pause(.milliseconds(300)), .refresh, .list(folder), .pause(.seconds(1)), .refresh, .list(folder),
                              .pause(.seconds(2)), .refresh, .list(folder)])
    }

    @Test func aVideoThatComesLateIsOpened() async {
        app.listings = [[], [app.entry(place + "1.mkv", size: 0)], [app.entry(place + "1.mkv")]]
        #expect(await play() == .opened)
        #expect(app.looks == 3)
    }

    @Test func aVideoOfTheWrongSizeIsNeverOpened() async {
        app.listings = [[app.entry(place + "1.mkv", size: 0)]]
        #expect(await play() == .notReady)
        #expect(app.looks == 4 && app.opened == nil)
    }

    /// Asking again helps only when the server really read its folders.
    @Test(arguments: [true, false]) func withoutARefreshThereIsNoOtherTry(isAnswered: Bool) async {
        app.refreshes = [refreshed(true), isAnswered ? refreshed(false) : .failure(Down())]
        app.listings = [[]]
        #expect(await play(unread: true) == .missing(serverWasRefreshed: false))
        #expect(app.looks == 1 && app.steps.filter { $0 == .refresh }.count == 2)
    }

    @Test func whenTheFirstRefreshFailsTheFolderIsStillReadOnce() async {
        app.refreshes = [.failure(Down())]
        app.listings = [[]]
        #expect(await play(unread: true) == .missing(serverWasRefreshed: false))
        #expect(app.steps == [.refresh, .list(folder)])
        app.steps = []; app.refreshes = [.failure(Down())]; app.listings = [[app.entry(place + "1.mkv")]]
        #expect(await play(unread: true) == .opened)
    }

    @Test func withoutTheConnectionNothingIsClosedOrOpened() async {
        app.hasDriveFileOpen = true
        app.isConnected = false
        #expect(await play() == .notConnected)
        app.isConnected = true; app.base = nil
        #expect(await play() == .notConnected)
        #expect(app.steps.isEmpty)
        app.base = URL(string: "http://127.0.0.1:9001/quark/"); app.hasDriveFileOpen = false // l10n-ignore
        app.refreshes = [refreshed(true, running: false)]
        #expect(await play(unread: true) == .notConnected)
        #expect(app.steps == [.refresh])
    }

    /// Nobody can tell yet what the folder holds. Another refresh would only make the server begin anew.
    @Test func aFolderThatCannotBeReadYetIsReadAgainWithoutARefresh() async {
        app.listings = [nil]
        #expect(await play() == .unread)
        // Each look may take as long as opening a folder takes, so there is only one more.
        #expect(app.steps == [.list(folder), .pause(.milliseconds(300)), .list(folder)])
        app.steps = []; app.listings = [nil, [app.entry(place + "1.mkv")]]
        #expect(await play() == .opened)
        #expect(!app.steps.contains(.refresh) && app.looks == 2)
    }
    @Test func aFolderThatCannotBeReadEndsWithTheConnection() async {
        app.listings = [nil]
        let checks = Counter(), fake = app
        var hooks = app.hooks
        hooks.isConnected = { checks.value += 1; return checks.value == 1 }
        fake.steps = []
        #expect(await VodPanSouSavePlayer(hooks: hooks).play(0, of: videos, mayBeUnread: false) == .notConnected)
        #expect(fake.looks == 1)
    }
    @MainActor private final class Counter { var value = 0 }

    /// Whoever opens something else while Flayer waits keeps it.
    @Test func somethingElseOpenedMeanwhileWins() async {
        app.listings = [[], [app.entry(place + "1.mkv")]]
        app.onPause = { [app] _ in app.generation += 1 }
        #expect(await play() == .abandoned)
        #expect(app.opened == nil && app.looks == 1)
        app.steps = []; app.hasDriveFileOpen = true
        #expect(await play() == .abandoned)
        #expect(app.steps == [.close, .released, .pause(.milliseconds(100))])
    }

    @Test func aCancelledTryOpensNothing() async {
        app.listings = [[app.entry(place + "1.mkv")]]
        let gate = PanSaveGate<Void>()
        var hooks = app.hooks
        let list = hooks.list
        hooks.list = { await gate.wait(); return await list($0) }
        let player = VodPanSouSavePlayer(hooks: hooks), videos = videos
        let task = Task { await player.play(0, of: videos, mayBeUnread: false) }
        await gate.reached()
        task.cancel()
        gate.open(())
        #expect(await task.value == .abandoned)
        #expect(app.opened == nil)
    }

    @Test func aWrongIndexDoesNothing() async {
        #expect(await play(3) == .notConnected)
        #expect(app.steps.isEmpty)
    }
}
