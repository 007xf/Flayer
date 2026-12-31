import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// Configured only on this suite's private session. No global protocol registration or network fallback.
private final class VodCreatorArticleProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, url.host == "feed.invalid", url.path == "/feed.xml" else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let body = """
        <rss version="2.0"><channel>
        <item><guid isPermaLink="false">1</guid><link>/one</link>
        <enclosure url="https://feed.invalid/a.mp4" length="32" type="video/mp4"/></item>
        <item><guid isPermaLink="false">2</guid><title>\(VodFollowSamples.third)</title><link>/two</link></item>
        </channel></rss>
        """
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/rss+xml"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor @Suite("T5: creators, feeds and source settings")
struct CreatorFollowTests {
    private typealias Rules = CreatorFollowRules
    private typealias Editor = CreatorEditorRules
    private typealias Sample = VodFollowSamples

    private func makeStore(backing: CreatorTestBacking = CreatorTestBacking()) -> CreatorSubscriptionStore {
        let http = CreatorFeedHTTP(configuration: {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [VodCreatorArticleProtocol.self]
            return configuration
        })
        return CreatorSubscriptionStore(backing: backing, http: http, enabled: { 1 })
    }

    private static let columns = RoomRowColumns(title: 206, facts: [154], stacked: false)

    @Test func aFeedSaysItsNewestPostUnlessItsStateIsMoreImportant() {
        let normal = Sample.creators().feeds[0]
        let broken = Sample.creators(failed: true).feeds
        let paused = Sample.creators(paused: true).feeds[0]
        let cases: [(CreatorFeedRowModel, String?, Bool)] = [(normal, nil, false), (paused, "pause.circle", false),
                     (broken[0], "exclamationmark.triangle", true), (broken[1], "exclamationmark.triangle", true)]
        for (row, symbol, warning) in cases {
            let subtitle = Rules.feedSubtitle(row, now: Sample.date)
            let label = CreatorFeedLabel(row: row, subtitle: subtitle, problem: row.problem(at: Sample.date), columns: Self.columns) {}
            #expect(label.symbol == symbol)
            #expect(label.warns == warning)
            #expect(label.latest == (symbol == nil ? Sample.first : nil), "a problem takes the place of the newest post, not a column of its own")
        }
    }

    @Test(arguments: [FlayerL10n.Language.de, .ru])
    func feedDatesHaveTheSameTrailingEdgeForEveryAction(_ language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            @MainActor func width(_ view: some View) -> CGFloat {
                NSHostingView(rootView: view.fixedSize().flayerTextScaleRoot().flayerHostedRoot()).fittingSize.width
            }
            // The date immediately precedes this slot.
            let commands: [CreatorCommand?] = [.play, .original, nil]
            for command in commands { #expect(width(CreatorRowButtons(command: command) { _ in }) == RoomMetrics.rowButton) }
        }
    }

    @Test func compactHomepageGlyphUsesTheMenuForeground() {
        let home = CreatorRowButtons(command: .homepage) { _ in }.icon
        #expect(home.symbol == "safari")
        #expect(home.monochrome)
        #expect(home.tint == nil && home.isEnabled && !home.isOn)
        #expect(home.label == CreatorCommand.homepage.title)
    }

    @Test func russianFeedPlaceholderFitsAfterTheLabelAndFieldInsets() {
        FlayerL10n.$override.withValue(.ru) {
            let form = FlayerMetrics.dialogWidth - 2 * FlayerSpace.xl
            let label = FL("名称（可选）")
            let font = FlayerFit.nsFont(.callout)
            let column = FlayerFormLayout.labelColumn(widest: FlayerFit.textWidth(label, font: font),
                                                       floor: FlayerFit.widestUnbreakable(in: label, font: font),
                                                       total: form, minimum: FlayerMetrics.formLabelColumn,
                                                       share: FlayerDialogWidth.labelShare)
            let fieldWidth = form - column - FlayerSpace.md
            let available = fieldWidth - 2 * FlayerSpace.md
            let placeholder = CreatorEditorForm.feedNamePlaceholder
            #expect(placeholder == "По умолчанию — домен")
            #expect(FlayerFit.textWidth(placeholder, font: FlayerFit.nsFont(.body)) <= available)
        }
    }

    @Test func allErrorsHaveNonDiagnosticPresentation() throws {
        let reasons: [CreatorFeedError] = [
            .disabled, .invalidName, .invalidURL, .duplicate, .limit, .notFound, .noAction, .notPlayable, .invalidXML,
            .unsupportedFeed, .tooLarge, .busy, .stale, .network, .timeout, .redirect, .invalidResponse, .storage,
            .httpFailure, .cannotOpen, .privateDiagnostics, .sourceDisabled, .authorizationRequired, .offline,
            .tls, .missing, .accessDenied, .rateLimited, .robotsDenied, .cooldown, .reviewCandidate
        ]
        #expect(Set(reasons).count == 31)
        try FlayerL10n.$override.withValue(.zhHans) {
            for error in reasons {
                if error == .disabled || error == .reviewCandidate {
                    #expect(Rules.message(for: error) == nil)
                } else {
                    let text = try #require(Rules.message(for: error))
                    #expect(!text.isEmpty)
                    let sentence = ["https://", "http://", "RSS", "Atom", "Flayer"].reduce(text) {
                        $0.replacingOccurrences(of: $1, with: "")
                    }
                    #expect(sentence.range(of: "[a-zA-Z]", options: .regularExpression) == nil)
                }
            }
        }
    }

    @Test func summariesAndSubtitleStatePrecedence() {
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(Rules.summary(creators: 0, feeds: 0) == nil)
            #expect(Rules.summary(creators: 1, feeds: 0) == "1 位创作者") // l10n-ignore
            #expect(Rules.summary(creators: 0, feeds: 2) == "2 个订阅链接") // l10n-ignore
            #expect(Rules.summary(creators: 2, feeds: 1) == "2 位创作者 · 1 个订阅链接") // l10n-ignore
            #expect(Rules.summary(creators: 1, feeds: 2) == "1 位创作者 · 2 个订阅链接") // l10n-ignore
            var row = CreatorFeedRowModel(listing: Sample.feed)
            #expect(row.unread == nil)
            #expect(Rules.feedSubtitle(row, now: Sample.date) == "3 条") // l10n-ignore
            row = Sample.creators().feeds[0]
            #expect(row.unread == 1)
            #expect(Rules.feedSubtitle(row, now: Sample.date).hasPrefix("3 条 · 1 条未读 · ")) // l10n-ignore
            row.lastError = .timeout
            #expect(Rules.feedSubtitle(row, now: Sample.date) == "无法刷新：连接超时。") // l10n-ignore
            row.lastError = .reviewCandidate
            row.reviewUntil = Sample.date.addingTimeInterval(10)
            #expect(Rules.feedSubtitle(row, now: Sample.date) == "这个地址可能已经换了。") // l10n-ignore
            #expect(row.problem(at: Sample.date.addingTimeInterval(10)) == .failed("这个建议已过期，请重新刷新。")) // l10n-ignore
            row.enabled = false
            #expect(Rules.feedSubtitle(row, now: Sample.date) == "已暂停") // l10n-ignore
            #expect(row.problem(at: Sample.date) == nil)
        }
    }

    @Test func allMenuShapesAndActions() {
        #expect(Rules.creatorMenu == [[.homepage, .edit], [.remove]])
        for media in [false, true] {
            for original in [false, true] {
                for cinema in [false, true] {
                    var item = CreatorItemListing(id: "x", title: Sample.first, date: nil, hasMedia: media, canOpenOriginal: original)
                    let primary: CreatorCommand? = media ? .play : (original ? .original : nil)
                    #expect(Rules.itemPrimaryAction(item) == primary)
                    var expected = [CreatorCommand]()
                    if media { expected.append(.play) }
                    if original { expected.append(.original) }
                    expected.append(.read)
                    if cinema { expected.append(.cinema) }
                    #expect(Rules.itemMenu(item, cinema: cinema).flatMap { $0 } == expected)
                    item.isRead = true
                    #expect(Rules.itemMenu(item, cinema: cinema).flatMap { $0 }.contains(.unread))
                }
            }
        }
        var row = CreatorFeedRowModel(listing: Sample.feed)
        #expect(Rules.feedMenu(row) == [[.refresh, .pause, .settings, .markAll, .rename, .replace], [.remove]])
        row.recovery = true
        #expect(!Rules.enabled(.pause, row: row, now: Sample.date, hasHomepageReader: false))
        #expect(Rules.enabled(.pause, row: row, now: Sample.date))
        row.isRefreshing = true
        let refreshing = Rules.feedMenu(row, hasAddressReader: false).flatMap { $0 }
        #expect(refreshing.contains(.stop) && !refreshing.contains(.refresh))
        #expect(!refreshing.contains(.rename) && refreshing.contains(.replace))
        row.enabled = false
        row.isRefreshing = false
        #expect(Rules.feedMenu(row).flatMap { $0 }.contains(.resume))
        #expect(!Rules.enabled(.refresh, row: row, now: Sample.date))
        #expect(!Rules.enabled(.resume, row: row, now: Sample.date, hasHomepageReader: false))
    }

    @Test func statusLinesRespectRouteAndDeadlines() {
        let now = Sample.date
        var row = CreatorFeedRowModel(listing: Sample.feed)
        #expect(Rules.statusLines(row, now: now).isEmpty)
        row.lastSuccess = now.addingTimeInterval(-3600)
        for route in [CreatorPublicationRoute.directFeed, .advertisedFeed, .publicPageIndex] {
            row.lastRoute = route
            let status = Rules.statusLines(row, now: now)
            #expect(status.count == 1)
            #expect(status.first?.hasSuffix(" · " + Rules.route(route)) == true)
        }
        row.lastRoute = nil
        #expect(Rules.statusLines(row, now: now).first?.contains(" · ") == false)
        row.rateLimitedUntil = now.addingTimeInterval(30)
        row.nextRecovery = now.addingTimeInterval(90)
        #expect(!row.canRefresh(at: now))
        #expect(Rules.statusLines(row, now: now).count == 2)
        row.recovery = true
        #expect(Rules.statusLines(row, now: now).count == 3)
        #expect(row.canRefresh(at: now.addingTimeInterval(30)))
        #expect(Rules.statusLines(row, now: now.addingTimeInterval(30)).count == 2)
        #expect(Rules.statusLines(row, now: now.addingTimeInterval(90)).count == 1)
    }

    @Test(arguments: [FlayerL10n.Language.zhHans, .de, .ru])
    func relativeAndItemDatesUseTheAppLanguage(_ language: FlayerL10n.Language) throws {
        try FlayerL10n.$override.withValue(language) {
            let now = Sample.date
            let ago = now.addingTimeInterval(-3 * 3600)
            var row = CreatorFeedRowModel(listing: Sample.feed)
            row.lastSuccess = ago
            row.lastRoute = .directFeed
            row.rateLimitedUntil = now.addingTimeInterval(3_600)
            let relative = RelativeDateTimeFormatter()
            relative.locale = Locale(identifier: language.rawValue)
            let rendered = relative.localizedString(for: ago, relativeTo: now)
            #expect(Rules.feedSubtitle(row, now: now) == Rules.count(row.itemCount) + " · " + FL("\(rendered)更新"))
            let since = try #require(Rules.statusLines(row, now: now).first)
            #expect(since == FL("上次成功：\(rendered) · \(Rules.route(.directFeed))"))
            let delay = relative.localizedString(for: now.addingTimeInterval(3_600), relativeTo: now)
            #expect(Rules.statusLines(row, now: now).last == FL("这个网站要求放慢请求，\(verbatim: delay)可以再刷新。"))
            let monthDay = now.formatted(.dateTime.month().day().locale(Locale(identifier: language.rawValue)))
            #expect(Rules.itemDate(now) == monthDay)
        }
    }

    @Test func validateCreatorAddRenameAndFeedHostFallback() {
        let input = " \n" + Sample.source.absoluteString + "  "
        let prefix = String(repeating: "雾", count: 85) // l10n-ignore
        let valid = CreatorEditorDraft(name: "  " + prefix + "a ", address: input)
        let tooLong = CreatorEditorDraft(name: prefix + "aa", address: input)
        #expect(tooLong.name.utf8.count == 257)
        for kind in [CreatorEditor.creator(nil), .feed, .rename(Sample.feed)] {
            #expect(Editor.canSave(valid, for: kind))
            #expect(!Editor.canSave(tooLong, for: kind))
            #expect(Editor.validate(tooLong, for: kind)[.name] != nil)
        }
        for address in ["", "file:///tmp/item", "ftp://feed.invalid/", "https://", "//feed.invalid/"] {
            let invalid = CreatorEditorDraft(name: Sample.first, address: address)
            for kind in [CreatorEditor.creator(nil), .feed, .address(Sample.feed)] {
                #expect(Editor.validate(invalid, for: kind)[.address] != nil)
            }
        }
        #expect(!Editor.canSave(.init(name: "  ", address: input), for: .creator(nil)))
        #expect(Editor.canSave(.init(name: "  ", address: input), for: .feed))
        #expect(Editor.feedName(" ", address: input) == Sample.source.host)
        #expect(Editor.feedName(" " + Sample.first + "\t", address: input) == Sample.first)
        #expect(!Editor.canSave(.init(name: Sample.first, address: input, reading: true), for: .creator(nil)))
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(Editor.reviewSource(discovered: true) == "在原网站的页面里找到") // l10n-ignore
            #expect(Editor.reviewSource(discovered: false) == "原地址跳转到了这里") // l10n-ignore
        }
    }

    @Test func settingsNeedConsentAndSameHTTPSOrigin() {
        let kind = CreatorEditor.source(Sample.feed)
        var draft = CreatorEditorDraft(origin: Sample.candidate)
        #expect(Editor.canSave(draft, for: kind))
        draft.recovery = true
        #expect(!Editor.canSave(draft, for: kind))
        draft.address = Sample.source.absoluteString
        #expect(!Editor.canSave(draft, for: kind))
        draft.confirmed = true
        #expect(Editor.canSave(draft, for: kind))
        for bad in ["", "http://feed.invalid/", "https://other.invalid/", "https://feed.invalid:8443/"] {
            draft.address = bad
            #expect(!Editor.canSave(draft, for: kind))
        }
        draft.recovery = false
        #expect(Editor.canSave(draft, for: kind))
    }

    @Test func homepagePrefillCloseAndReentryEachReadOnce() async {
        let identifier = UUID()
        let cases: [(CreatorFeedError?, CreatorHomepageDecision)] = [
            (nil, .prefill(Sample.source)), (.notFound, .close(reload: true)), (.invalidURL, .reenter),
            (.disabled, .close(reload: false)), (.storage, .reenter)
        ]
        for (failure, expected) in cases {
            let started = FlayerLocal(false)
            var inputs: [UUID] = []
            var decisions: [CreatorHomepageDecision] = []
            for _ in 0..<2 where Editor.claimFirstRead(started) {
                decisions.append(await Editor.creatorHomepage(identifier) { id in
                    inputs.append(id)
                    if let failure { throw failure }
                    return Sample.source
                })
            }
            #expect(inputs == [identifier])
            #expect(decisions == [expected])
        }
    }

    @Test func initialReadFailureDoesNotPretendToBeSaving() async throws {
        let backing = CreatorTestBacking()
        try backing.save(Data("not a shelf".utf8))
        let model = CreatorFollowDriver(store: makeStore(backing: backing), authorized: { true })
        await model.load()
        #expect(model.data.loadFailed)
        #expect(model.data.notice == Rules.listReadNotice)
        #expect(model.data.notice != Rules.message(for: .storage))
        #expect(model.data.order.isEmpty)
        #expect(backing.io == [1, 1])
    }

    @Test func unreadableSourceStartsUncheckedAndCannotClearSavedPolicy() {
        let kind = CreatorEditor.source(Sample.feed)
        let prior = CreatorEditorDraft(address: Sample.source.absoluteString, origin: Sample.candidate,
                                       recovery: true, confirmed: true, index: true)
        #expect(Editor.canSave(prior, for: kind))
        let failed = Editor.sourceReadFailed(prior)
        #expect(!failed.recovery && !failed.confirmed && !failed.index)
        #expect(failed.address.isEmpty)
        #expect(Editor.reenterNotice(failed, kind: kind) == FL("请重新填写主页地址。"))
        #expect(!Editor.canSave(failed, for: kind))
        var restored = failed
        restored.recovery = true
        restored.address = Sample.source.absoluteString
        #expect(!Editor.canSave(restored, for: kind))
        restored.confirmed = true
        #expect(Editor.canSave(restored, for: kind))
        #expect(Editor.reenterNotice(restored, kind: kind) == nil)
        #expect(Rules.sourceToggleMessage(for: .authorizationRequired) == FL("需要先在“来源设置…”里重新填写主页"))
        #expect(Rules.sourceToggleMessage(for: .authorizationRequired) != Rules.message(for: .authorizationRequired))
        #expect(Rules.sourceToggleMessage(for: .storage) == Rules.message(for: .storage))
    }

    @Test func deletesMoveFocusEvenIfNoRowHadFocus() async throws {
        let store = makeStore()
        let first = try await store.saveCreator(name: "A " + Sample.first, homepage: Sample.source.absoluteString)
        let second = try await store.saveCreator(name: "B " + Sample.second, homepage: "https://ring.invalid/")
        let feed = try await store.subscribe(Sample.candidate.absoluteString)
        let model = CreatorFollowDriver(store: store, authorized: { true })
        await model.load()
        await model.refresh(feed)
        await model.toggle(feed)
        let order = model.data.order
        #expect(order.count == 5)
        #expect(Rules.focusAfterRemoving(.feed(feed), from: order)?.selection == .creator(second))
        #expect(model.focusRequest == nil)
        await model.remove(.creator(first))
        #expect(model.focusRequest?.selection == .creator(second))
        await model.remove(.feed(feed))
        #expect(model.focusRequest?.selection == .creator(second))
        #expect(model.data.order == [.creator(second)])
        await model.remove(.creator(second))
        #expect(model.data.order.isEmpty)
        #expect(model.focusRequest != nil)
        #expect(model.focusRequest?.selection == nil)
    }

    @Test func noFilmCatalogNeededAndCreatorHomeNeverLeaksIntoTheList() async throws {
        let store = makeStore()
        var counts = [[Int]]()
        let model = CreatorFollowDriver(store: store, authorized: { true }, summary: { counts.append([$0, $1]) })
        await model.load()
        #expect(model.data == CreatorFollowData())
        let draft = CreatorEditorDraft(name: Sample.first, address: "  " + Sample.source.absoluteString + "\n")
        let outcome = try await Editor.save(draft, kind: .creator(nil), store: store, current: { true })
        guard case .creator(let id, let host) = outcome else { Issue.record("Expected a creator"); return }
        #expect(host == Sample.source.host)
        await model.load()
        let creator = try #require(model.data.creators.first)
        #expect(creator.id == id)
        #expect(creator.name == Sample.first)
        #expect(creator.host == nil)
        let edit = CreatorEditorDraft(name: Sample.second, address: draft.address)
        _ = try await Editor.save(edit, kind: .creator(creator), store: store, current: { true })
        await model.load()
        #expect(model.data.creators.map(\.name) == [Sample.second])
        #expect(model.data.creators.map(\.id) == [id])
        await model.remove(.creator(id))
        #expect(model.data.creators.isEmpty)
        #expect(counts == [[0, 0], [1, 0], [0, 0]])
    }

    @Test func feedRoundTripPreservesPolicyItemsAndReadMarks() async throws {
        let backing = CreatorTestBacking()
        let store = makeStore(backing: backing)
        var announcements = [String]()
        let model = CreatorFollowDriver(store: store, authorized: { true }, announce: { announcements.append($0) })
        let draft = CreatorEditorDraft(address: Sample.candidate.absoluteString)
        let outcome = try await Editor.save(draft, kind: .feed, store: store, current: { true })
        guard case .newFeed(let id) = outcome else { Issue.record("Expected a subscription"); return }
        await model.load()
        #expect(model.row(id)?.name == Sample.candidate.host)
        #expect(model.row(id)?.itemCount == 0)
        await model.refresh(id)
        let collapsed = try #require(model.row(id))
        #expect(collapsed.itemCount == 2)
        #expect(collapsed.unread == nil)
        #expect(collapsed.lastError == nil)
        #expect(announcements.count == 1)
        await model.toggle(id)
        let row = try #require(model.row(id))
        #expect(row.isExpanded)
        #expect(row.unread == 2)
        let item = try #require(row.items.visible.first { $0.hasMedia })
        #expect(item.title == FL("无标题"))
        #expect(item.canOpenOriginal)
        #expect(row.items.visible.contains { !$0.hasMedia && $0.canOpenOriginal })
        #expect(model.data.order.count == 3)
        await model.setRead(true, feed: id, item: item.id)
        #expect(model.row(id)?.unread == 1)
        await model.setRead(true, feed: id)
        #expect(model.row(id)?.unread == 0)
        await model.setRead(false, feed: id, item: item.id)
        #expect(model.row(id)?.unread == 1)
        let settings = CreatorEditorDraft(address: Sample.source.absoluteString, origin: Sample.candidate,
                                          recovery: true, confirmed: true, index: true)
        _ = try await Editor.save(settings, kind: .source(row.listing), store: store, current: { true })
        await model.read(id, items: false)
        #expect(model.row(id)?.recovery == true)
        for enabled in [false, true] {
            await model.setEnabled(enabled, feed: id)
            let status = try await store.sourceStatus(id)
            let home = try await store.authorizedRecoveryHomepage(for: id)
            #expect(status.enabled == enabled)
            #expect(status.recoveryEnabled && status.pageIndexEnabled)
            #expect(home == Sample.source)
            #expect(model.row(id)?.enabled == enabled)
            #expect(model.row(id)?.items.visible.count == 2)
            #expect(model.row(id)?.unread == 1)
            if !enabled {
                let io = backing.io
                await model.refresh(id)
                #expect(backing.io == io)
            }
        }
        _ = try await Editor.save(.init(name: Sample.second), kind: .rename(row.listing), store: store, current: { true })
        await model.load()
        #expect(model.row(id)?.name == Sample.second)
        let before = try await store.items(for: id)
        let kind = CreatorEditor.address(row.listing)
        var change = try await Editor.readAddress(id, into: .init(), store: store)
        #expect(change.origin == Sample.candidate && change.address == Sample.candidate.absoluteString)
        #expect(!Editor.canSave(change, for: kind), "unchanged prefill is not a write")
        change.address = "https://feed.invalid/another.xml"
        #expect(Editor.canSave(change, for: kind))
        let result = try await Editor.save(change, kind: kind, store: store, current: { true })
        guard case .changedAddress(let changedID, let needsHomepage) = result else {
            Issue.record("The address editor did not change the subscription")
            return
        }
        #expect(changedID == id && !needsHomepage)
        let after = try await store.items(for: id)
        #expect(after == before)
        #expect(after.filter(\.isRead).count == 1)
        let edited = try await store.feedAddress(for: id)
        #expect(edited.absoluteString == change.address)
        let stillEnabled = try await store.sourceStatus(id)
        #expect(stillEnabled.recoveryEnabled && stillEnabled.pageIndexEnabled)
        await model.remove(.feed(id))
        #expect(model.data.order.isEmpty)
        #expect(model.data.feeds.isEmpty)
        let afterRemoval = try await store.subscriptions()
        #expect(afterRemoval.isEmpty)
    }

    enum AddressMove: CaseIterable {
        case sameSiteWithHomepage, differentSiteWithHomepage, differentSiteWithoutHomepage, paused
    }

    @Test(arguments: AddressMove.allCases)
    func addressChangeRefreshesOnceUnlessPausedAndOnlyWarnsForLostAuthorization(_ move: AddressMove) async throws {
        let current = Sample.candidate
        let replacement = try #require(URL(string: move == .sameSiteWithHomepage
            ? "https://feed.invalid/updated.xml" : "https://other.invalid/updated.xml"))
        let bytes = Data(CreatorExamples.rss.utf8)
        let http = CreatorMockHTTP([
            .init(status: 200, data: bytes, finalURL: current),
            .init(status: 200, data: bytes, finalURL: replacement),
        ])
        let store = CreatorSubscriptionStore(backing: CreatorTestBacking(), http: http, enabled: { 1 })
        let id = try await store.subscribe(current.absoluteString, name: Sample.first)
        _ = try await store.subscribe("https://more.invalid/feed.xml", name: Sample.second)
        _ = try await store.refresh(id)
        let savedItems = try await store.items(for: id)
        let readID = try #require(savedItems.first?.id)
        try await store.setItemRead(true, feed: id, item: readID)
        let before = try await store.subscriptions()
        let hadHomepage = move != .differentSiteWithoutHomepage
        if hadHomepage {
            try await store.configureSource(id, enabled: move != .paused, authorizedPublicHomepage: Sample.source.absoluteString,
                                            confirmPublicPublisher: true, usePageIndex: true)
        }
        let driver = CreatorFollowDriver(store: store, authorized: { true })
        await driver.load()
        let feed = try #require(driver.row(id)?.listing)
        var draft = try await Editor.readAddress(id, into: .init(), store: store)
        draft.address = replacement.absoluteString
        let result = try await Editor.save(draft, kind: .address(feed), store: store, current: { true })
        #expect(try await store.subscriptions() == before, "no remove-and-reinsert, rename or lost item")
        let kept = try await store.items(for: id)
        #expect(kept.map(\.id) == savedItems.map(\.id))
        #expect(kept.first(where: { $0.id == readID })?.isRead == true)
        let expectedLoss = hadHomepage && move != .sameSiteWithHomepage
        let updated = try await store.sourceStatus(id)
        #expect(updated.recoveryEnabled == (hadHomepage && !expectedLoss))
        #expect(updated.pageIndexEnabled == (hadHomepage && !expectedLoss))
        #expect(updated.enabled == (move != .paused))
        let beforeRefresh = await http.requests.map(\.url)
        #expect(beforeRefresh == [current], "saving is not the network action")
        await driver.applyEditorResult(result)
        let requested = await http.requests.map(\.url)
        #expect(requested == (move == .paused ? [current] : [current, replacement]))
        #expect(driver.row(id)?.enabled == (move != .paused))
        #expect(driver.data.notice == (expectedLoss ? Rules.sourceToggleMessage(for: .authorizationRequired) : nil))
    }

    @Test func staleAddressIsRereadWithoutSavingAndUsesTheNewCompareValue() async throws {
        let backing = CreatorTestBacking()
        let http = CreatorMockHTTP()
        let store = CreatorSubscriptionStore(backing: backing, http: http, enabled: { 1 })
        let id = try await store.subscribe(Sample.candidate.absoluteString, name: Sample.first)
        let duplicate = "https://dup.invalid/feed.xml"
        _ = try await store.subscribe(duplicate, name: Sample.second)
        let listings = try await store.subscriptions()
        let feed = try #require(listings.first)
        let kind = CreatorEditor.address(feed)
        var draft = try await Editor.readAddress(id, into: .init(), store: store)
        for unchanged in ["", "https://FEED.invalid:443/feed.xml#unused"] {
            draft.address = unchanged
            #expect(!Editor.canSave(draft, for: kind))
        }
        draft.address = "https://["
        #expect(Editor.validate(draft, for: kind)[.address] == Rules.message(for: .invalidURL))
        draft.address = duplicate
        await #expect(throws: CreatorFeedError.duplicate) { _ = try await Editor.save(draft, kind: kind, store: store, current: { true }) }
        draft.address = "https://feed.invalid/requested.xml"
        let elsewhere = "https://feed.invalid/newer.xml"
        try await store.changeAddress(of: id, to: elsewhere, expecting: Sample.candidate)
        let saved = backing.io
        await #expect(throws: CreatorFeedError.stale) { _ = try await Editor.save(draft, kind: kind, store: store, current: { true }) }
        draft = try await Editor.readAddress(id, into: draft, store: store)
        #expect(draft.address == elsewhere && draft.origin?.absoluteString == elsewhere)
        #expect(!Editor.canSave(draft, for: kind))
        let requests = await http.requests
        #expect(backing.io == saved && requests.isEmpty, "the stale re-read must not retry the edit or fetch")
        draft.address = "https://feed.invalid/requested.xml"
        await #expect(throws: CreatorFeedError.disabled) { _ = try await Editor.save(draft, kind: kind, store: store, current: { false }) }
        #expect(backing.io == saved)
        backing.refuse()
        await #expect(throws: CreatorFeedError.storage) { _ = try await Editor.save(draft, kind: kind, store: store, current: { true }) }
        #expect(try await store.feedAddress(for: id).absoluteString == elsewhere)
    }

    @Test(arguments: ["hidden", "revoked", "routeFailed"])
    func successfulOpeningPersistsAReadMarkEvenWhenTheListDisappears(_ outcome: String) async throws {
        let store = makeStore()
        var authorized = true
        let model = CreatorFollowDriver(store: store, authorized: { authorized })
        let id = try await store.subscribe(Sample.candidate.absoluteString)
        await model.load()
        await model.refresh(id)
        await model.toggle(id)
        let entry = try #require(model.row(id)?.items.visible.first { $0.hasMedia })
        #expect(!entry.isRead)
        var routeEntered = false
        do {
            try await model.activate(feed: id, item: entry.id) {
                routeEntered = true
                model.stop()
                // A successful route does not imply a formerly valid grant is still active.
                if outcome == "revoked" { authorized = false }
                if outcome == "routeFailed" { throw CreatorFeedError.cannotOpen }
                return .playing
            }
            #expect(outcome != "routeFailed")
        } catch {
            #expect(outcome == "routeFailed")
            #expect((error as? CreatorFeedError) == .cannotOpen)
        }
        #expect(routeEntered)
        let readBack = try await store.items(for: id).first { $0.id == entry.id }
        #expect(readBack?.isRead == (outcome == "hidden"))
        #expect(model.row(id) == nil)
    }

    @Test func itemsPageInTwentiesAndKeepAllUnreadTotals() async throws {
        let content = (0..<43).map { i in
            "<item><guid isPermaLink=\"false\">\(i)</guid><title>\(Sample.first)</title><link>/entry/\(i)</link></item>"
        }.joined()
        let xml = "<rss version=\"2.0\"><channel>" + content + "</channel></rss>"
        let store = CreatorSubscriptionStore(backing: CreatorTestBacking(), http: CreatorMockHTTP([CreatorExamples.resp(xml)]), enabled: { 1 })
        let id = try await store.subscribe(CreatorExamples.feed.absoluteString, name: Sample.third)
        let model = CreatorFollowDriver(store: store, authorized: { true })
        await model.load()
        await model.refresh(id)
        await model.toggle(id)
        #expect(model.row(id)?.unread == 43)
        #expect(model.row(id)?.items.visible.count == 20)
        model.more(id)
        #expect(model.row(id)?.items.visible.count == 40)
        model.more(id)
        #expect(model.row(id)?.items.visible.count == 43)
        model.more(id)
        #expect(model.data.order.count == 44)
        await model.toggle(id)
        #expect(model.data.order == [.feed(id)])
    }

    @Test func cancelledRefreshDoesNotPopulateASubsequentLoad() async throws {
        let paused = CreatorPauseHTTP()
        let store = CreatorSubscriptionStore(backing: CreatorTestBacking(), http: paused, enabled: { 1 })
        let id = try await store.subscribe(CreatorExamples.feed.absoluteString, name: Sample.second)
        var announcements = [String]()
        let model = CreatorFollowDriver(store: store, authorized: { true }, announce: { announcements.append($0) })
        await model.load()
        try #require(model.row(id)?.canRefresh(at: Date()) == true)
        let original = Task { @MainActor in await model.refresh(id) }
        await paused.waitStarted()
        #expect(model.row(id)?.isRefreshing == true)
        await model.cancel(id)
        #expect(model.row(id)?.isRefreshing == false)
        model.stop()
        await model.load()
        await paused.finish(CreatorExamples.resp())
        await original.value
        #expect(model.row(id)?.itemCount == 0)
        #expect(model.row(id)?.lastError == nil)
        #expect(announcements.isEmpty)
        #expect(model.data.notice == nil)
        let contents = try await store.items(for: id)
        #expect(contents.isEmpty)
    }

    @Test func revokedGateStopsListingSubmittingAndChangingPolicy() async throws {
        let backing = CreatorTestBacking()
        let store = makeStore(backing: backing)
        let gate = CreatorTestGate()
        let model = CreatorFollowDriver(store: store, authorized: { gate.epoch == 1 })
        let id = try await store.subscribe(Sample.candidate.absoluteString, name: Sample.first)
        await model.load()
        #expect(model.data.feeds.count == 1)
        gate.epoch = nil
        model.stop()
        let before = backing.io
        await model.load()
        await model.setEnabled(false, feed: id)
        await model.refresh(id)
        await model.remove(.feed(id))
        await #expect(throws: CreatorFeedError.disabled) {
            _ = try await Editor.save(.init(address: Sample.candidate.absoluteString), kind: .feed, store: store, current: { false })
        }
        #expect(backing.io == before)
        #expect(model.data.feeds.isEmpty)
        #expect(model.data.order.isEmpty)
        #expect(model.data.notice == nil)
    }

    @Test func sourceSettingsRecoveryBlockAlignsWithCheckboxText() throws {
        let inset = FlayerCheckboxMetrics.labelLeadingInset
        #expect(inset > 0 && inset < FlayerSpace.xl, "checkbox title inset (\(inset)) comes from the native checkbox, not the wider 24 pt constant")

        final class Frames: @unchecked Sendable { var values: [String: CGRect] = [:] }
        let frames = Frames()
        let form = CreatorEditorForm(kind: .source(Sample.feed),
                                     initial: CreatorEditorDraft(origin: Sample.candidate, recovery: true))
            .frame(width: FlayerMetrics.dialogWidth)
            .coordinateSpace(name: "flayerLayoutProbe")
            .environment(\.flayerLayoutProbe) { id, rect in frames.values[id] = rect }
            .flayerTextScaleRoot()
            .flayerHostedRoot()
        let host = NSHostingView(rootView: form)
        let size = host.fittingSize
        host.frame = NSRect(origin: .zero, size: CGSize(width: FlayerMetrics.dialogWidth, height: max(size.height, 420)))
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            _ = RunLoop.main.run(mode: .default, before: .distantPast)
        }

        let textFrame = try #require(frames.values["creator.recovery.text"])
        let blockFrame = try #require(frames.values["creator.recovery.block"])
        #expect(textFrame.width > 0 && blockFrame.width > 0)
        #expect(abs(blockFrame.minX - textFrame.minX) <= 1.0,
                "nested block minX \(blockFrame.minX) should align with checkbox text minX \(textFrame.minX) (checkbox metric inset \(inset))")
    }

    // MARK: The list on screen

    private func list(_ data: CreatorFollowData, width: CGFloat = 1116, focus: CreatorFocusRequest? = nil,
                      monitor: FlayerWindowController? = nil, invoked: @escaping (CreatorSelection, CreatorCommand) -> Void = { _, _ in }) async -> RoomPageStage {
        await RoomPageStage(CreatorFollowBody(data: data, actions: CreatorFollowActions(invoke: { selection, command, _ in invoked(selection, command) }),
                                              referenceDate: Sample.date, requestedFocus: focus)
            .padding(.horizontal, RoomMetrics.margin), size: CGSize(width: width + 2 * RoomMetrics.margin, height: 720), monitor: monitor)
    }

    /// Whether anything is drawn in a place of the page.
    private func isDrawn(_ rect: CGRect, in picture: NSBitmapImageRep, of stage: RoomPageStage) -> Bool {
        let scale = CGFloat(picture.pixelsWide) / stage.host.bounds.width
        for x in Int(rect.minX * scale)..<Int(rect.maxX * scale) {
            for y in Int(rect.minY * scale)..<Int(rect.maxY * scale) where (picture.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 { return true }
        }
        return false
    }

    private func naturalWidth(_ text: String) -> CGFloat { FlayerFit.textWidth(text, font: FlayerFit.nsFont(.roomCaption, scale: 1)) }

    /// In columns and one under the other: the name, the newest post and the state are drawn, and the state is never the one that is cut.
    @Test(arguments: [CGFloat(1116), 480]) func aRowShowsItsNameItsNewestPostAndItsWholeState(width: CGFloat) async throws {
        var data = Sample.creators()
        let newest = Array(repeating: Sample.later, count: 12).joined(separator: " ")
        data.feeds[0].isExpanded = false
        if case .loaded(var items, let shown) = data.feeds[0].items {
            items[0] = .init(id: "1", title: newest, date: Sample.date, hasMedia: true, canOpenOriginal: true)
            data.feeds[0].items = .loaded(items, shown: shown)
        }
        let feed = data.feeds[0], state = Rules.feedSubtitle(feed, now: Sample.date), host = try #require(data.creators[0].host)
        #expect(state.contains(FL("1 条未读")))
        let stage = await list(data, width: width); defer { stage.close() }
        let picture = try stage.picture()
        for text in [data.creators[0].name, host, feed.name, newest, state] {
            let place = try #require(stage.frames["creator.text." + text], "\(text)")
            #expect(isDrawn(place, in: picture, of: stage), "\(text)")
        }
        let title = try #require(stage.frames["creator.text." + newest]), said = try #require(stage.frames["creator.text." + state])
        #expect(title.width < naturalWidth(newest) && said.width >= naturalWidth(state) - 2, "\(title) \(said)")
        if width > 1000 { #expect(abs(title.midY - said.midY) < 1 && said.minX >= title.maxX) } else { #expect(said.minY >= title.maxY && said.minX == title.minX) }
    }

    /// However long the longest name is, what went wrong stands under the feed's name and has the row to itself.
    @Test(arguments: [CGFloat(1116), 480]) func whatWentWrongStandsUnderTheNameAndIsNotCut(width: CGFloat) async throws {
        var data = Sample.creators(failed: true)
        data.creators[0] = CreatorRowModel(id: data.creators[0].id, name: Array(repeating: Sample.later, count: 6).joined(separator: " "), host: "clock.invalid")
        data.feeds[1].lastError = .authorizationRequired
        let feed = data.feeds[1], state = Rules.feedSubtitle(feed, now: Sample.date)
        let stage = await list(data, width: width); defer { stage.close() }
        let name = try #require(stage.frames["creator.text." + feed.name]), said = try #require(stage.frames["creator.text." + state])
        #expect(said.minY >= name.maxY && said.minX - name.minX < 30 && said.width >= naturalWidth(state) - 2, "\(name) \(said)")
        #expect(isDrawn(said, in: try stage.picture(), of: stage))
    }

    @MainActor private final class ListModel: ObservableObject {
        @Published var data: CreatorFollowData
        init(_ data: CreatorFollowData) { self.data = data }
    }

    private struct ListPage: View {
        @ObservedObject var model: ListModel
        var body: some View { CreatorFollowBody(data: model.data, referenceDate: Sample.date).padding(.horizontal, RoomMetrics.margin) }
    }

    @Test func aNoticeIsInSightHoweverFarTheListWasScrolled() async throws {
        var data = Sample.creators()
        data.creators = (0..<40).map { CreatorRowModel(id: UUID(), name: "Name \($0)", host: "clock.invalid") }
        let model = ListModel(data)
        let stage = await RoomPageStage(ListPage(model: model), size: CGSize(width: 900, height: 600))
        defer { stage.close() }
        func scroller(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, (scroll.documentView?.frame.height ?? 0) > scroll.contentSize.height + 100 { return scroll }
            return view.subviews.lazy.compactMap(scroller).first
        }
        let scroll = try #require(scroller(stage.host))
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 900))
        scroll.reflectScrolledClipView(scroll.contentView)
        await stage.settle()
        model.data.notice = try #require(Rules.message(for: .network))
        #expect(await stage.until { stage.frames["creator.notice"] != nil })
        let notice = try #require(stage.frames["creator.notice"])
        #expect(notice.minY >= 0 && notice.maxY < 200, "\(notice)")
        #expect(scroll.contentView.bounds.minY > 600, "the list stays where the person was")
        #expect(isDrawn(notice, in: try stage.picture(), of: stage))
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 300))
        scroll.reflectScrolledClipView(scroll.contentView)
        await stage.settle()
        #expect(stage.frames["creator.notice"] == notice)
    }

    @Test func aNoticeIsSpokenEveryTime() async throws {
        var said: [String] = []
        let model = CreatorFollowDriver(store: makeStore(), authorized: { true }, announce: { said.append($0) })
        await model.load()
        #expect(said.isEmpty)
        let message = try #require(Rules.message(for: .network))
        model.failure(CreatorFeedError.network)
        #expect(model.data.notice == message && said == [message])
        model.failure(CreatorFeedError.network)
        #expect(said == [message, message], "the same thing went wrong again")
    }

    /// `NSMenu` waits for a choice; here it only says what it would offer.
    private func collectingMenus(_ run: (@escaping () -> [[String]]) async throws -> Void) async throws {
        var menus: [[String]] = []
        let method = try #require(class_getInstanceMethod(NSMenu.self, #selector(NSMenu.popUp(positioning:at:in:))))
        let answer: @convention(block) (NSMenu, NSMenuItem?, NSPoint, NSView?) -> Bool = { menu, _, _, _ in menus.append(menu.items.map(\.title)); return true }
        let original = method_setImplementation(method, imp_implementationWithBlock(answer))
        defer { imp_removeBlock(method_setImplementation(method, original)) }
        try await run { menus }
    }

    /// With the system's keyboard navigation off, as it is by default, SwiftUI gives no button the keyboard: the rows take it themselves. The
    /// window hears every key first, and leaves them to a row only because that says that it has the keyboard.
    @Test func theRowsAreUsedWithTheKeyboardAlone() async throws {
        let data = Sample.creators(), order = data.order, feed = data.feeds[0].id
        var seen: [(CreatorSelection, CreatorCommand)] = []
        let f = try PlayerChromeFixture(), keys = RoomPageStage.monitor(for: f.session, page: .vod), focus = f.session.ui.keyboardFocus
        try #require(f.session.controller.commandRuntime?.mediaService?.preferences.controlsSystemVolume != true, "the keys must not reach the volume of this Mac")
        var fullscreen = 0
        keys.fullscreenToggler = { _ in fullscreen += 1 }
        let stage = await list(data, monitor: keys) { seen.append(($0, $1)) }; defer { stage.close() }
        await stage.settle(20)
        #expect(!focus.holdsKeys, "nobody has it yet")
        let volume = f.session.model.volume
        for _ in 0..<4 where !focus.holdsKeys { try await stage.tab() }
        // Without this the keys below would be the player's.
        try #require(focus.holdsKeys, "Tab leads to a row, and the window knows it")
        try await collectingMenus { menus in
            // Down through every row, and Return on each: what a click on the row does.
            for (index, row) in order.enumerated() {
                if index > 0 { try await stage.press("\u{F701}", code: 125, modifiers: [.numericPad, .function]) }
                seen = []
                try await stage.press("\r", code: 36)
                let expected: CreatorCommand = switch row {
                case .creator: .homepage
                case .feed: .toggle
                case .item(_, let id): id == "2" ? .original : .play
                }
                #expect(seen.count == 1 && seen.first?.0 == row && seen.first?.1 == expected, "\(row): \(seen)")
                let before = menus().count
                try await stage.press(" ", code: 49)
                #expect(menus().count == before + 1, "\(row): the space bar opens its menu")
                #expect(seen.count == 1, "\(row): and runs nothing")
            }
        }
        // Back up to the feed, whose left arrow closes it and whose ⌘⌫ ends it.
        while let last = seen.last?.0, last != .feed(feed), seen.count < 20 {
            try await stage.press("\u{F700}", code: 126, modifiers: [.numericPad, .function])
            try await stage.press("\r", code: 36)
        }
        seen = []
        try await stage.press("\u{F702}", code: 123, modifiers: [.numericPad, .function])
        try await stage.press("\u{7F}", code: 51, modifiers: .command)
        #expect(seen.map(\.1) == [.toggle, .remove] && seen.allSatisfy { $0.0 == .feed(feed) }, "\(seen)")
        #expect(stage.takenByWindow.isEmpty && fullscreen == 0 && f.session.model.volume == volume, "\(stage.takenByWindow)")
    }

    @Test func aKeyThatIsHeldDownRunsARowOnceAndTheArrowsGoOn() async throws {
        let data = Sample.creators(), order = data.order, down = NSEvent.ModifierFlags([.numericPad, .function])
        var seen: [(CreatorSelection, CreatorCommand)] = []
        let stage = await list(data, focus: .init(selection: order[0])) { seen.append(($0, $1)) }; defer { stage.close() }
        await stage.settle(20)
        try await collectingMenus { menus in
            for held in [false, true, true] {
                try await stage.press("\r", code: 36, isRepeat: held)
                try await stage.press(" ", code: 49, isRepeat: held)
            }
            #expect(seen.count == 1 && menus().count == 1, "\(seen) \(menus().count)")
        }
        for held in [false, true, true] { try await stage.press("\u{F701}", code: 125, modifiers: down, isRepeat: held) }
        try await stage.press("\r", code: 36)
        #expect(seen.count == 2 && seen.last?.0 == order[3], "\(seen)")
    }

    @MainActor private final class Shown: ObservableObject {
        @Published var data: CreatorFollowData
        init(_ data: CreatorFollowData) { self.data = data }
    }

    private struct ShownList: View {
        @ObservedObject var shown: Shown
        var focus: CreatorFocusRequest
        var invoked: (CreatorSelection, CreatorCommand) -> Void
        var body: some View {
            CreatorFollowBody(data: shown.data, actions: CreatorFollowActions(invoke: { selection, command, _ in invoked(selection, command) }),
                              referenceDate: Sample.date, requestedFocus: focus)
        }
    }

    /// The posts go while one of them has the keyboard: it stays with their creator, and does not go on to the next one.
    @Test func theKeyboardStaysWithTheCreatorWhosePostsAreFoldedAway() async throws {
        let data = Sample.creators(), feed = data.feeds[0]
        for item in feed.items.visible {
            var seen: [(CreatorSelection, CreatorCommand)] = []
            let shown = Shown(data)
            let stage = await RoomPageStage(ShownList(shown: shown, focus: .init(selection: .item(feed.id, item.id))) { seen.append(($0, $1)) },
                                            size: CGSize(width: 1100, height: 720))
            await stage.settle(20)
            shown.data.feeds[0].isExpanded = false
            await stage.settle(20)
            try await stage.press("\r", code: 36)
            #expect(seen.count == 1 && seen.first?.0 == .feed(feed.id) && seen.first?.1 == .toggle, "\(item.id): \(seen)")
            stage.close()
        }
    }

    @Test func everyButtonOfARowDoesWhatItSays() async throws {
        let data = Sample.creators(), failed = Sample.creators(failed: true)
        let creator = data.creators[0].id, feed = data.feeds[0].id
        var seen: [(CreatorSelection, CreatorCommand)] = []
        let stage = await list(data) { seen.append(($0, $1)) }; defer { stage.close() }
        let presses: [(String, CreatorSelection, CreatorCommand)] = [
            ("creator.\(creator).homepage", .creator(creator), .homepage), ("feed.\(feed).refresh", .feed(feed), .refresh), ("feed.\(feed).toggle", .feed(feed), .toggle),
            ("feed.\(feed).1.action", .item(feed, "1"), .play), ("feed.\(feed).2.action", .item(feed, "2"), .original)]
        for (place, selection, command) in presses {
            seen = []
            try await stage.click(place)
            #expect(await stage.until { !seen.isEmpty }, "\(place)")
            #expect(seen.count == 1 && seen.first?.0 == selection && seen.first?.1 == command, "\(place): \(seen)")
        }
        seen = []
        try await collectingMenus { menus in
            try await stage.click("creator.\(creator).menu")
            #expect(await stage.until { menus().count == 1 })
            try await stage.click("feed.\(feed).menu")
            #expect(await stage.until { menus().count == 2 })
            #expect(menus().first?.contains(CreatorCommand.edit.title) == true && menus().last?.contains(CreatorCommand.settings.title) == true, "\(menus())")
        }
        #expect(seen.isEmpty, "a menu that offers its commands runs none")

        let broken = await list(failed) { seen.append(($0, $1)) }; defer { broken.close() }
        try await broken.click("feed.\(failed.feeds[1].id).review")
        #expect(await broken.until { !seen.isEmpty })
        #expect(seen.first?.0 == .feed(failed.feeds[1].id) && seen.first?.1 == .review)
    }

    /// 创作者 in its page: the big words stand still above it, the list scrolls by itself, and what went wrong is said outside of what scrolls.
    @Test func theWordsStandStillAndTheListScrollsUnderThem() async throws {
        var data = Sample.creators()
        data.creators = (0..<40).map { CreatorRowModel(id: UUID(), name: "Name \($0)", host: "clock.invalid") }
        data.notice = try #require(Rules.message(for: .network))
        var page = VodPageData(enabledSourceCount: 1, mode: .creators)
        page.availability.creators = true
        let shown = data, size = CGSize(width: 1100, height: 760)
        let stage = await RoomPageStage(VodPageBody(data: page, draft: .constant(""), actions: VodPageActions(), modes: [.search, .creators],
                                                    sections: { _ in AnyView(CreatorFollowBody(data: shown, referenceDate: Sample.date)) }), size: size)
        defer { stage.close() }
        let word = "roomWords.\(VodPageRules.modeTitle(.creators))", row = "creator.\(data.creators[0].id)"
        let words = try #require(stage.frames[word]), notice = try #require(stage.frames["creator.notice"]), first = try #require(stage.frames[row])
        #expect(notice.minY >= words.maxY && first.minY >= notice.maxY, "\(words) \(notice) \(first)")
        let line = try #require(stage.frames["roomWords.\(VodPageRules.modeTitle(.search))"])
        #expect(abs(first.minX - line.minX) <= 1, "the names stand under the first word: \(line) \(first)")
        #expect(first.height == RoomMetrics.folderHeight)
        func lists(_ view: NSView) -> [NSScrollView] { ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(lists) }
        let running = lists(stage.host).filter { ($0.documentView?.frame.height ?? 0) > $0.contentSize.height + 100 }
        #expect(running.count == 1, "only the list scrolls")
        let own = try #require(running.first), place = own.convert(own.bounds, to: stage.host)
        #expect(place.height > size.height / 2, "it has what is left of the window: \(place)")
        try await stage.scroll(to: 600)
        #expect(stage.frames[word] == words && stage.frames["creator.notice"] == notice, "they did not move")
        #expect(notice.maxY < size.height / 2)
    }

    @Test(arguments: [CGFloat(1116), 636]) func everyRowOfTheListIsThereAndAPressOpensAFeed(width: CGFloat) async throws {
        let data = Sample.creators()
        var seen: [CreatorSelection] = []
        let stage = await list(data, width: width) { if $1 == .toggle { seen.append($0) } }; defer { stage.close() }
        let feed = "feed.\(data.feeds[0].id)"
        for person in data.creators { #expect(stage.frames["creator.\(person.id)"] != nil) }
        for post in ["1", "2", "3"] { #expect(stage.frames["\(feed).\(post)"]?.height == RoomMetrics.creatorPostHeight) }
        let place = try #require(stage.frames[feed])
        #expect(place.maxX <= RoomMetrics.margin + min(width, RoomMetrics.creatorListWidth))
        try await stage.click(at: CGPoint(x: place.minX + 60, y: place.midY))
        #expect(await stage.until { !seen.isEmpty })
        #expect(seen == [.feed(data.feeds[0].id)])
    }

    @Test func aFeedKnowsItsNewestPostBeforeItIsOpened() async throws {
        let store = makeStore()
        let id = try await store.subscribe(Sample.candidate.absoluteString, name: Sample.first)
        let model = CreatorFollowDriver(store: store, authorized: { true })
        await model.load()
        #expect(model.row(id)?.latest == nil)
        await model.refresh(id)
        let newest = try #require(try await store.items(for: id).first?.title)
        #expect(model.row(id)?.latest == newest && model.row(id)?.items == .unloaded)
        let again = CreatorFollowDriver(store: store, authorized: { true })
        await again.load()
        #expect(again.row(id)?.latest == newest && again.row(id)?.items == .unloaded)
    }

    @Test func focusRequestTargetsEitherRowOrMoreButton() {
        let selection = CreatorSelection.feed(Sample.feed.id)
        let rowReq = CreatorFocusRequest(selection: selection)
        let moreReq = CreatorFocusRequest(selection: selection, isMore: true)
        #expect(!rowReq.isMore && moreReq.isMore && moreReq.selection == selection)
    }

    @Test func cancelledDialogFromNonMoreCommandLeavesFocusAlone() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("creator-dialog-focus")
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                             library: library)
        let session = FlayerSession(controller: controller)
        let backing = CreatorTestBacking()
        let store = makeStore(backing: backing)
        let id = try await store.subscribe(Sample.candidate.absoluteString, name: Sample.first)
        let driver = CreatorFollowDriver(store: store, authorized: { true })
        await driver.load()
        #expect(driver.focusRequest == nil)

        // Open the real deletion dialog and cancel it by closing its panel (same cancellation path as Esc).
        func runAndCancel(_ work: @escaping @MainActor () async -> Void) async throws {
            let task = Task { @MainActor in await work() }
            for _ in 0..<20 where FlayerDialog.frontDialogWindow == nil {
                await Task.yield()
                _ = RunLoop.main.run(mode: .default, before: .distantPast)
            }
            let panel = try #require(FlayerDialog.frontDialogWindow, "dialog panel should open")
            panel.close()
            await task.value
        }

        // Invoking .remove from ⌘⌫ / context menu (fromMore == false) must not jump focus to "…".
        try await runAndCancel { await driver.invoke(.feed(id), .remove, fromMore: false, session: session) }
        #expect(driver.focusRequest == nil, "cancelled deletion from row shortcut / context menu must not jump focus to …")

        // Invoking .remove from the "…" button's menu (fromMore == true) returns focus to "…".
        try await runAndCancel { await driver.invoke(.feed(id), .remove, fromMore: true, session: session) }
        #expect(driver.focusRequest?.selection == .feed(id) && driver.focusRequest?.isMore == true,
                "cancelled deletion from … button menu must return focus to …")

        // Set up an active replacement candidate to exercise .review (inline 查看… vs … menu).
        actor StubPublicHTTP: CreatorPublicFetching {
            let responses: [String: CreatorFeedHTTPReply]
            init(_ responses: [String: CreatorFeedHTTPReply]) { self.responses = responses }
            func get(_ url: URL, cap: Int) throws -> CreatorFeedHTTPReply {
                guard let reply = responses[url.path] else { throw CreatorFeedError.notFound }
                return reply
            }
        }
        let host = URL(string: "https://publisher.invalid")!
        let primaryURL = host.appendingPathComponent("old")
        let homeURL = host.appendingPathComponent("publication")
        let nextURL = host.appendingPathComponent("feed.json")
        let html = "<html><head><link rel='alternate' type='application/feed+json' href='/feed.json'></head><body></body></html>"
        let jsonFeed = #"{"version":"https://jsonfeed.org/version/1.1","title":"Journal","items":[{"id":"ep-1","title":"Episode","url":"https://publisher.invalid/ep-1"}]}"#
        let publicHTTP = StubPublicHTTP([
            "/robots.txt": CreatorFeedHTTPReply(status: 200, data: Data("User-agent: *\nAllow: /\n".utf8), finalURL: host.appendingPathComponent("robots.txt"), mime: "text/plain"),
            "/publication": CreatorFeedHTTPReply(status: 200, data: Data(html.utf8), finalURL: homeURL, mime: "text/html"),
            "/feed.json": CreatorFeedHTTPReply(status: 200, data: Data(jsonFeed.utf8), finalURL: nextURL, mime: "application/feed+json"),
        ])
        let reviewHTTP = CreatorMockHTTP([CreatorFeedHTTPReply(status: 410, data: Data(), finalURL: primaryURL, mime: "application/rss+xml")])
        let reviewStore = CreatorSubscriptionStore(backing: CreatorTestBacking(), http: reviewHTTP, publicHTTP: publicHTTP, enabled: { 1 })
        let reviewID = try await reviewStore.subscribe(primaryURL.absoluteString, name: Sample.second)
        try await reviewStore.configureSource(reviewID, enabled: true, authorizedPublicHomepage: homeURL.absoluteString,
                                              confirmPublicPublisher: true, usePageIndex: false)
        let reviewDriver = CreatorFollowDriver(store: reviewStore, authorized: { true })
        await reviewDriver.load()
        await reviewDriver.refresh(reviewID)
        #expect(reviewDriver.row(reviewID)?.reviewUntil != nil, "feed should have an active replacement suggestion")

        // Inline 查看… button (fromMore == false): cancelling review dialog keeps focus where it was.
        try await runAndCancel { await reviewDriver.invoke(.feed(reviewID), .review, fromMore: false, session: session) }
        #expect(reviewDriver.focusRequest == nil, "cancelled review from inline 查看… button must not jump focus to …")

        // "…" button menu (fromMore == true): cancelling review dialog returns focus to "…".
        try await runAndCancel { await reviewDriver.invoke(.feed(reviewID), .review, fromMore: true, session: session) }
        #expect(reviewDriver.focusRequest?.selection == .feed(reviewID) && reviewDriver.focusRequest?.isMore == true,
                "cancelled review from … button menu must return focus to …")
    }
}
