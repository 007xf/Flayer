import Foundation
import Testing
@testable import Flayer

@MainActor @Suite struct VodPanSouFolderBrowserTests {
    private let service = PanSaveServiceFake()
    @MainActor private final class Box { var choices: [VodPanSouFolderChoice] = [] }
    private let box = Box()

    private func browser(remembered: String? = nil) throws -> VodPanSouFolderBrowser {
        let kept = try remembered.map { try VodPanSouDestination(accountID: "account-1", folderID: "r", folderPath: $0) }
        return VodPanSouFolderBrowser(root: try .root(accountID: "account-1"), remembered: kept, service: service, size: { "\($0) B" },
                                      finish: { [box] in box.choices.append($0) })
    }
    /// Lets the tasks of the browser run until `done`. Every answer of the fake is there at once, so a few turns are enough.
    private func settle(_ browser: VodPanSouFolderBrowser, _ done: (VodPanSouFolderListing) -> Bool = { $0.reading != .busy && !$0.isReadingMore && !$0.isCreating },
                        at line: SourceLocation = #_sourceLocation) async {
        for _ in 0..<10_000 where !done(browser.listing) { await Task.yield() }
        #expect(done(browser.listing), sourceLocation: line)
    }

    @Test func itListsTheRootAndWalksThroughFolders() async throws {
        service.onFolders = { parent, page in .panFixture(parent: parent, page: page, names: parent == "0" ? ["剧集", "电影"] : ["新番"]) }
        let browser = try browser(remembered: "/剧集")
        #expect(browser.listing.reading == .busy && !browser.listing.canChoose)
        browser.reload(); await settle(browser)
        #expect(browser.listing.folders.map(\.name) == ["剧集", "电影"] && browser.listing.location == "夸克网盘" && browser.listing.isRoot)
        #expect(browser.listing.remembered == "夸克网盘/剧集")
        browser.actions.open("id-剧集"); await settle(browser)
        #expect(browser.listing.location == "夸克网盘/剧集" && !browser.listing.isRoot && browser.listing.folders.map(\.name) == ["新番"])
        browser.actions.goUp(); await settle(browser)
        #expect(browser.listing.isRoot && service.calls == [.folders("0", 1), .folders("id-剧集", 1), .folders("0", 1)])
        browser.actions.goUp()
        #expect(browser.listing.isRoot && service.calls.count == 3)
        browser.actions.open("id-unknown")
        #expect(service.calls.count == 3)
        browser.actions.choose()
        #expect(box.choices == [.chosen(try .root(accountID: "account-1"))])
    }

    /// QuarkFS filters pages, so a page may be empty while the next one is not.
    @Test func emptyPagesAreReadOnByThemselvesUpToFive() async throws {
        service.onFolders = { parent, page in .panFixture(parent: parent, page: page, names: page == 4 ? ["d"] : [], more: true) }
        let browser = try browser()
        browser.reload(); await settle(browser)
        #expect(service.calls.count == 4 && browser.listing.folders.map(\.name) == ["d"] && browser.listing.hasMore)
        browser.actions.readMore()
        #expect(browser.listing.isReadingMore)
        await settle(browser)
        #expect(service.calls.count == 9 && browser.listing.hasMore && browser.listing.canChoose)
    }

    @Test func pagesAreAddedWithoutRepeatsAndCountWhatWasLeftOut() async throws {
        service.onFolders = { parent, page in
            page == 1 ? .panFixture(parent: parent, page: 1, names: ["a", "b"], skipped: 2, more: true) : .panFixture(parent: parent, page: 2, names: ["b", "c", "x/y"])
        }
        let browser = try browser()
        browser.reload(); await settle(browser)
        #expect(browser.listing.skippedNote == "有 2 个文件夹的名字无法识别，没有列出来。")
        browser.actions.readMore(); await settle(browser)
        #expect(browser.listing.folders.map(\.name) == ["a", "b", "c"] && !browser.listing.hasMore)
        #expect(browser.listing.skippedNote == "有 3 个文件夹的名字无法识别，没有列出来。")
        browser.actions.readMore()
        #expect(service.calls.count == 2)
    }

    @Test func itStopsAtTheLastPage() async throws {
        service.onFolders = { parent, page in .panFixture(parent: parent, page: page, names: ["p\(page)"], more: true) }
        let browser = try browser()
        browser.reload(); await settle(browser)
        for _ in 0..<120 where browser.listing.hasMore { browser.actions.readMore(); await settle(browser) }
        #expect(browser.listing.folders.count == 100 && !browser.listing.hasMore)
    }

    @Test func aLateAnswerOfAnotherFolderIsDropped() async throws {
        let gate = PanSaveGate<Void>()
        service.onFolders = { parent, page in
            if parent == "id-slow" { await gate.wait() }
            return .panFixture(parent: parent, page: page, names: parent == "0" ? ["slow"] : ["wrong"])
        }
        let browser = try browser()
        browser.reload(); await settle(browser)
        browser.actions.open("id-slow")
        await gate.reached()
        browser.actions.goUp(); await settle(browser)
        gate.open(())
        for _ in 0..<200 { await Task.yield() }
        #expect(browser.listing.isRoot && browser.listing.folders.map(\.name) == ["slow"])
    }

    @Test func anAnswerAboutAnotherFolderIsAFailure() async throws {
        service.onFolders = { _, page in .panFixture(parent: "other", page: page, names: ["x"]) }
        let browser = try browser()
        browser.reload(); await settle(browser)
        #expect(browser.listing.reading == .failed("没能读到文件夹，请再试一次。") && browser.listing.folders.isEmpty && !browser.listing.canChoose)
        service.onFolders = { parent, page in .panFixture(parent: parent, page: page, names: ["x"], account: "account-2") }
        browser.actions.reload(); await settle(browser)
        #expect(browser.listing.folders.isEmpty)
        service.onFolders = { parent, page in .panFixture(parent: parent, page: page, names: ["x"]) }
        browser.actions.reload(); await settle(browser)
        #expect(browser.listing.folders.count == 1 && browser.listing.canChoose)
    }

    @Test func aFailedNextPageKeepsWhatIsListed() async throws {
        service.onFolders = { parent, page in
            if page == 2 { throw QuarkFSSaveError.noAnswer }
            return .panFixture(parent: parent, page: page, names: ["a"], more: true)
        }
        let browser = try browser()
        browser.reload(); await settle(browser)
        browser.actions.readMore(); await settle(browser)
        #expect(browser.listing.folders.count == 1 && browser.listing.reading == .done && browser.listing.hasMore)
        let failure = VodPanSouFolderListing.FolderMessage(text: "没能读到文件夹，请再试一次。")
        #expect(browser.listing.shown == failure && browser.listing.nextPageFailures == 1)
        browser.actions.readMore()
        #expect(browser.listing.isReadingMore && browser.listing.shown == nil)
        await settle(browser)
        // The count tells the window to say the same sentence again.
        #expect(browser.listing.shown == failure && browser.listing.nextPageFailures == 2)
        #expect(service.calls == [.folders("0", 1), .folders("0", 2), .folders("0", 2)])
        service.onFolders = { parent, page in .panFixture(parent: parent, page: page, names: ["b"]) }
        browser.actions.readMore(); await settle(browser)
        #expect(browser.listing.folders.map(\.name) == ["a", "b"] && browser.listing.shown == nil && browser.listing.canChoose)
    }

    /// A new folder without an answer: neither a page that fails nor one that comes takes the sentence about it, or its button, away.
    @Test func theNextPageLeavesTheOtherMessagesAlone() async throws {
        var fails = true
        service.onFolders = { parent, page in
            if page == 2, fails { throw QuarkFSSaveError.noAnswer }
            return .panFixture(parent: parent, page: page, names: ["p\(page)"], more: page < 3)
        }
        service.onCreate = { _, _ in throw QuarkFSSaveError.outcomeUnknown }
        let browser = try browser(), unsure = VodPanSouFolderListing.FolderMessage(text: "无法确认是否已经新建。请重新载入，看看有没有这个文件夹。", offersReload: true)
        browser.reload(); await settle(browser)
        browser.actions.setName("新番"); browser.actions.create(); await settle(browser)
        #expect(browser.listing.shown == unsure)
        browser.actions.readMore()
        #expect(browser.listing.shown == unsure)
        await settle(browser)
        #expect(browser.listing.shown == .init(text: "没能读到文件夹，请再试一次。", offersReload: true) && browser.listing.message == unsure)
        fails = false
        browser.actions.readMore()
        #expect(browser.listing.shown == unsure)
        await settle(browser)
        #expect(browser.listing.folders.count == 2 && browser.listing.shown == unsure)
        // What is typed comes back as well, and typing or a new folder ends the sentence about the page.
        browser.actions.setName("新番 2")
        let hint = VodPanSouFolderListing.FolderMessage(text: "先点“新建”，或清空名字。", isWarning: false)
        service.onFolders = { _, _ in throw QuarkFSSaveError.noAnswer }
        browser.actions.readMore(); await settle(browser)
        #expect(browser.listing.shown?.isWarning == true && browser.listing.message == hint)
        browser.actions.setName("新番 3")
        #expect(browser.listing.shown == hint)
        browser.actions.readMore(); await settle(browser)
        #expect(browser.listing.shown?.isWarning == true)
        browser.actions.create()
        #expect(browser.listing.isCreating && browser.listing.shown == nil)
        await settle(browser)
        #expect(browser.listing.shown == unsure)
    }

    @Test func aFolderThatIsGoneLeadsBackToTheTop() async throws {
        service.onFolders = { parent, page in
            if parent != "0" { throw QuarkFSSaveError.refused(.destinationMissing(.notFound)) }
            return .panFixture(parent: parent, page: page, names: ["a"])
        }
        let browser = try browser()
        browser.reload(); await settle(browser)
        browser.actions.open("id-a"); await settle(browser) { $0.message != nil && $0.reading == .done }
        #expect(browser.listing.isRoot && browser.listing.message?.text == "这个文件夹不见了，已回到最上层。" && box.choices.isEmpty)
    }

    @Test func withoutQuarkFSTheWindowCloses() async throws {
        service.onFolders = { _, _ in throw QuarkFSSaveError.unavailable(.notRunning) }
        let browser = try browser()
        browser.reload()
        for _ in 0..<10_000 where box.choices.isEmpty { await Task.yield() }
        #expect(box.choices == [.stopped(.init(message: VodPanSouSaveText.text(QuarkFSSaveObstacle.notRunning), remedies: [.handOff]))])
    }

    @Test func aTypedNameHoldsBackTheOtherButton() async throws {
        let browser = try browser()
        browser.reload(); await settle(browser)
        #expect(browser.listing.canChoose && !browser.listing.canCreate)
        browser.actions.setName("新番")
        #expect(!browser.listing.canChoose && browser.listing.canCreate)
        #expect(browser.listing.message == .init(text: "先点“新建”，或清空名字。", isWarning: false))
        browser.actions.choose()
        #expect(box.choices.isEmpty)
        browser.actions.setName("a/b")
        #expect(browser.listing.message == .init(text: "名字里不能有斜线等特殊字符。"))
        browser.actions.create()
        #expect(!service.calls.contains(.create("a/b")) && !browser.listing.isCreating)
        // Spaces alone are no name: nothing may wait for a button that cannot be clicked.
        browser.actions.setName("   ")
        #expect(!browser.listing.canCreate && browser.listing.canChoose && browser.listing.message == nil)
        browser.actions.setName("")
        #expect(browser.listing.canChoose && browser.listing.message == nil)
    }

    @Test func aNewFolderIsEnteredAndEveryClickHasItsOwnNumber() async throws {
        let gate = PanSaveGate<Void>()
        service.onCreate = { name, parent in
            await gate.wait()
            return try .init(accountID: parent.accountID, folderID: "made", folderPath: parent.pathPrefix + name)
        }
        let browser = try browser()
        browser.reload(); await settle(browser)
        browser.actions.setName("  新番 ")
        browser.actions.create()
        #expect(browser.listing.isCreating)
        browser.actions.create(); browser.actions.setName("else"); browser.actions.goUp(); browser.actions.reload()
        await gate.reached()
        #expect(service.calls.filter { $0 == .create("新番") }.count == 1 && browser.listing.newName == "  新番 ")
        gate.open(()); await settle(browser)
        #expect(browser.listing.location == "夸克网盘/新番" && browser.listing.newName.isEmpty && browser.listing.message == nil)
        browser.actions.setName("b"); browser.actions.create()
        await gate.reached(); gate.open(()); await settle(browser)
        #expect(Set(service.createIDs).count == 2)
        browser.actions.choose()
        #expect(box.choices == [.chosen(try .init(accountID: "account-1", folderID: "made", folderPath: "/新番/b"))])
    }

    @Test func aNewFolderWithoutAnAnswerIsNotAskedForAgain() async throws {
        service.onCreate = { _, _ in throw QuarkFSSaveError.outcomeUnknown }
        let browser = try browser()
        browser.reload(); await settle(browser)
        browser.actions.setName("新番"); browser.actions.create()
        await settle(browser)
        #expect(browser.listing.message == .init(text: "无法确认是否已经新建。请重新载入，看看有没有这个文件夹。", offersReload: true))
        #expect(service.createIDs.count == 1)
        browser.actions.reload(); await settle(browser)
        #expect(service.createIDs.count == 1 && browser.listing.newName == "新番" && browser.listing.isRoot)
    }

    @Test func aNewFolderInAFolderThatIsGoneLeadsToTheTop() async throws {
        service.onFolders = { parent, page in .panFixture(parent: parent, page: page, names: parent == "0" ? ["a"] : []) }
        service.onCreate = { _, _ in throw QuarkFSSaveError.refused(.destinationMissing(.notFound)) }
        let browser = try browser()
        browser.reload(); await settle(browser)
        browser.actions.open("id-a"); await settle(browser)
        browser.actions.setName("b"); browser.actions.create()
        await settle(browser) { $0.message != nil && $0.reading == .done }
        #expect(browser.listing.isRoot && browser.listing.newName.isEmpty)
    }

    /// The window is closed while the folder is being made: the answer must not choose anything.
    @Test func afterTheWindowClosedNothingHappens() async throws {
        let gate = PanSaveGate<Void>()
        service.onCreate = { _, _ in await gate.wait(); throw QuarkFSSaveError.unavailable(.notRunning) }
        let browser = try browser()
        browser.reload(); await settle(browser)
        browser.actions.setName("a"); browser.actions.create()
        await gate.reached()
        browser.actions.cancel()
        gate.open(())
        for _ in 0..<200 { await Task.yield() }
        #expect(box.choices == [.cancelled])
    }
}
