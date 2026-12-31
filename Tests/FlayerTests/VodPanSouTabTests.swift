import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

private final class DetailSearchVault: VodPanSouTokenStoring, @unchecked Sendable {
    func read(for endpoint: VodPanSouEndpoint) throws -> VodPanSouToken? { nil }
    func set(_ token: VodPanSouToken?, for endpoint: VodPanSouEndpoint) throws {}
    func remove(_ rejected: VodPanSouToken, for endpoint: VodPanSouEndpoint) throws {}
}

/// Lets the new result arrive first, even when the first transport does not honour task cancellation.
private actor DetailSearchTransport: VodPanSouTransporting {
    let arrived: AsyncStream<Bool>.Continuation
    private var held: CheckedContinuation<VodPanSouReply, Never>?
    private(set) var paths: [String] = []

    init(arrived: AsyncStream<Bool>.Continuation) { self.arrived = arrived }

    func exchange(_ request: URLRequest, limit: Int) async throws -> VodPanSouReply {
        let name = request.url?.lastPathComponent ?? ""
        paths.append(name)
        switch name {
        case "health": return .init(status: 200, data: Data(#"{"status":"ok","auth_enabled":false}"#.utf8))
        case "search":
            if paths.filter({ $0 == "search" }).count == 1 {
                return await withCheckedContinuation { continuation in
                    held = continuation
                    arrived.yield(true)
                }
            }
            return .init(status: 200, data: Data(#"{"total":0}"#.utf8))
        default: throw VodPanSouError.invalidResponse
        }
    }

    func release() {
        held?.resume(returning: .init(status: 200, data: Data(#"{"total":0}"#.utf8)))
        held = nil
    }
}

@MainActor private final class DetailSearchOwner {
    var current = true
}

/// A key-capable hosting fixture that never orders a window onto the screen. Do not use global windows or event monitors in the test.
@MainActor private final class VodDetailFocusTestWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}

@MainActor private struct VodDetailSectionFocusHarness: View {
    @ObservedObject var request: FlayerLocal<Int>
    @ObservedObject var tab: FlayerLocal<VodDetailTab>

    var body: some View {
        VodDetailSectionControl(selection: $tab.value, items: [
            .init(value: .lines, title: FL("选集与线路")),
            .init(value: .panSou, title: FL("网盘资源"))
        ], compact: false, focusRequest: request.value)
    }
}

@MainActor struct VodPanSouTabTests {
    private typealias Rules = VodPanSouRules
    private let title = "时轨之门"  // l10n-ignore
    private let now = Date(timeIntervalSince1970: 10_000)
    private let code = "fake-pass"

    private func share() throws -> VodPanSouShare {
        try #require(VodPanSouShare("https://\(HandoffRecogniser.shareHost)/s/Detail_Sample", extractionCode: code))
    }

    private func result(_ title: String, sizeText: String? = nil) throws -> VodPanSouResult {
        try .init(share: share(), title: title, source: "private.invalid", sourceDate: now,
                  sizeBytes: nil, sizeText: sizeText, session: UUID())
    }

    @Test func keywordParsing() throws {
        #expect(try Rules.keywords("  HD   4K,HD，hd、sub \n 4k").get() == ["HD", "4K", "sub"])  // l10n-ignore
        #expect(try Rules.keywords(" , ").get().isEmpty)
        #expect(Rules.keywords((1...13).map(String.init).joined(separator: " ")) == .failure(.tooMany))
        let limit = String(repeating: "星", count: 32)  // l10n-ignore
        #expect(try Rules.keywords(limit).get() == [limit])
        #expect(Rules.keywords(limit + "星") == .failure(.tooLong))  // l10n-ignore
        #expect(Rules.keywords("a\u{0}b") == .failure(.invalid))
    }

    @Test func sourceDateAndByteCountUseTheInterfaceLanguage() throws {
        let stamp = try #require(Calendar(identifier: .gregorian).date(from: DateComponents(year: 2024, month: 12, day: 15, hour: 12)))
        let item = try VodPanSouResult(share: share(), title: title, source: "private.invalid", sourceDate: stamp,
                                       sizeBytes: 1_500_000, sizeText: nil, session: UUID())
        let english = FlayerL10n.$override.withValue(.en) { Rules.detail(item, now: stamp) }
        FlayerL10n.$override.withValue(.de) {
            let german = Rules.detail(item, now: stamp)
            let size = german.components(separatedBy: " · ").last ?? ""
            let date = german.components(separatedBy: " · ").dropFirst().first ?? ""
            let separator = FlayerL10n.locale.decimalSeparator ?? ","
            #expect(size.split(whereSeparator: \.isWhitespace).joined(separator: " ") == "1\(separator)5 MB")
            #expect(date.contains("15.") && date.contains("Dez") && date.contains("2024"), "\(date)")
            #expect(english.contains("Dec") && !english.contains("Dez") && english != german)
        }
    }

    @Test func badgeMapping() throws {
        let item = try result(title)
        let cases: [(VodPanSouValidity, String?)] = [(.ok, FL("有效")), (.bad, FL("已失效")), (.locked, FL("需要提取码")),
                                                      (.uncertain, FL("无法判断")), (.unsupported, nil)]
        for (state, text) in cases {
            let check = VodPanSouCheck(url: item.id, state: state, checkedAt: now, expiresAt: now.addingTimeInterval(1))
            let row = Rules.row(item, check: check, checking: false, phase: .idle, now: now)
            #expect(Rules.badge(state)?.text == text)
            #expect(row.status == (text ?? ""))
            #expect(row.canHandOff == (state != .bad))
            let expired = Rules.row(item, check: check, checking: false, phase: .idle, now: now.addingTimeInterval(1))
            #expect(expired.status == FL("无法判断"))
        }
        let other = VodPanSouCheck(url: URL(fileURLWithPath: "/fixture-other"), state: .bad, checkedAt: now, expiresAt: nil)
        #expect(Rules.row(item, check: other, checking: false, phase: .idle, now: now).validity == nil)
        #expect(!Rules.row(item, check: nil, checking: false, phase: .confirming, now: now).canHandOff)
    }

    @Test func everySearchErrorHasPresentation() {
        let triangle = "exclamationmark.triangle", unavailable = FL("无法搜索网盘资源")
        func verify(_ error: VodPanSouError, _ symbol: String, _ heading: String, _ actions: [VodPanSouErrorPresentation.Action]) {
            let p = Rules.presentation(error)
            #expect(p.symbol == symbol)
            #expect(p.title == heading)
            #expect(p.actions == actions)
            #expect(p.message.isEmpty == (error == .disabled))
            #expect(p.inline == (error == .invalidInput))
            #expect(p.focusInclude == (error == .invalidInput || error == .responseTooLarge))
            #expect(p.retrySilently == (error == .staleSession))
        }
        verify(.disabled, "", "", [])
        verify(.invalidInput, "", "", [])
        verify(.invalidEndpoint, "link", FL("还没有设置 PanSou 服务"), [.settings])
        verify(.unauthenticated, "lock", FL("需要登录 PanSou 服务"), [.settings])
        verify(.network, "wifi.exclamationmark", FL("当前无法连接网络"), [.retry])
        verify(.redirectRefused, triangle, unavailable, [.settings, .retry])
        verify(.credentialUnavailable, triangle, unavailable, [.settings])
        verify(.forbidden, triangle, unavailable, [.settings])
        let failures: [VodPanSouError] = [.invalidResponse, .responseTooLarge, .rateLimited, .timeout, .server(502),
            .staleSession, .invalidLink, .linkLocked, .noSpace, .unsupportedWrite, .confirmationRequired, .invalidDestination, .writeOutcomeUnknown]
        for error in failures { verify(error, triangle, unavailable, [.retry]) }
        #expect(!Rules.presentation(.staleSession, alreadyRetried: true).retrySilently)
    }

    @Test func handoffPhaseDerivation() {
        let record = VodPanSouHandoffRecord(requestID: UUID())
        let sent = HandoffOutcome.handedOff(application: "Drive", instruction: "External")
        func file(_ place: HandoffArrival.Place) -> HandoffArrival {
            .init(id: UUID(), name: title, place: place, folderName: "HD", url: URL(fileURLWithPath: "/fixture.mov"), size: nil, date: now)
        }
        let first = file(.cloud), second = file(.cloud), local = file(.local)
        func phase(_ outcome: HandoffOutcome?, pending: Bool = false, cancelled: Bool = false, arrivals: [HandoffArrival] = [],
                   ignored: Set<UUID> = [], confirmed: HandoffArrival? = nil, watching: Bool = true,
                   folder: Bool = true, reminders: Bool = true) -> VodPanSouHandoffPhase {
            Rules.handoffPhase(record, awaitingConfirmation: pending, outcome: outcome, cancelled: cancelled, candidates: arrivals,
                               ignored: ignored, confirmed: confirmed, watchingCloud: watching, hasCloudFolder: folder, remindsWhenDownloaded: reminders)
        }
        #expect(phase(nil) == .idle)
        #expect(phase(nil, pending: true) == .confirming)
        #expect(phase(nil, pending: true, cancelled: true) == .idle)
        #expect(phase(nil, arrivals: [first]) == .idle)
        #expect(phase(sent) == .watching)
        #expect(phase(sent, folder: false) == .notWatching)
        #expect(phase(sent, reminders: false) == .notWatching)
        #expect(phase(sent, watching: false) == .stopped)
        #expect(phase(sent, arrivals: [first, local], ignored: [first.id]) == .watching)
        #expect(phase(sent, arrivals: [first, second, local], ignored: [first.id]) ==
                .candidates([.init(id: second.id, name: title, detail: "HD")]))
        #expect(phase(sent, arrivals: [first, second], confirmed: second) == .confirmed(name: title))
        #expect(phase(.failed(.init(category: .internalError, message: "failed"))) == .failed("failed"))
        #expect(phase(.noApplicationFound(message: "missing")) == .failed("missing"))
        for status in [phase(sent), phase(sent, folder: false), phase(sent, watching: false)] {
            #expect(!status.message.contains("转存"))  // l10n-ignore
            #expect(!status.message.contains("已保存"))  // l10n-ignore
        }
    }

    @Test func anotherItemInTheQueueCannotSupplyTheCloudReceipt() async throws {
        let f = try HandoffCoordinatorTests.Fixture()
        defer { f.remove() }
        f.store.value.vodEnabled = true
        f.store.value.setVodOptIn(.panSou, to: true)
        let c = f.coordinator
        c.submit([f.magnet], origin: .inApp)
        await c.waitUntilIdle()
        let magnet = try #require(c.pending)
        let cloud = try c.submitPanSou(share())
        _ = await c.confirm(target: try #require(magnet.preselected), rememberChoice: false)
        await c.waitUntilIdle()
        #expect(c.outcome(for: magnet.id) != nil)
        #expect(c.pending?.id == cloud.id)
        #expect(c.outcome(for: cloud.id) == nil)
        func project(cancelled: Bool) -> VodPanSouHandoffPhase {
            Rules.handoffPhase(.init(requestID: cloud.id), awaitingConfirmation: c.pending?.id == cloud.id,
                               outcome: c.outcome(for: cloud.id), cancelled: cancelled, candidates: [], ignored: [],
                               confirmed: nil, watchingCloud: true, hasCloudFolder: true, remindsWhenDownloaded: true)
        }
        #expect(project(cancelled: false) == .confirming)
        c.cancel()
        #expect(c.outcome(for: cloud.id) == nil)
        #expect(project(cancelled: true) == .idle)
    }

    @Test func checkBatchesAtMost32() {
        let urls = (1...70).map { URL(fileURLWithPath: "/fixture/\($0)") }
        let batches = Rules.checkBatches(visible: urls, checked: [])
        #expect(batches.map(\.count) == [32, 32, 6])
        let rest = Rules.checkBatches(visible: urls + urls, checked: Set(urls.prefix(32)))
        #expect(rest.map(\.count) == [32, 6])
        #expect(rest.flatMap { $0 } == Array(urls.dropFirst(32)))
        #expect(Rules.checkBatches(visible: urls, checked: Set(urls)).isEmpty)
    }

    @Test func tabAbsentWhenPanSouOff() {
        var d = VodDetailData(title: .init(id: "fixture", titleKey: "key", title: title, year: 2024, offers: []))
        d.showsPanSouTab = true
        #expect(VodDetailTabRules.items(d)?.count == 2)
        #expect(VodDetailTabRules.effectiveTab(.panSou, d) == .panSou)
        d.showsPanSouTab = false
        #expect(VodDetailTabRules.items(d) == nil)
        #expect(VodDetailTabRules.effectiveTab(.panSou, d) == .lines)
    }

    @Test func noLinkOrCodeInDisplayedText() throws {
        let host = HandoffRecogniser.shareHost
        for unsafe in ["https://\(host)/s/detail", host.uppercased(), code.uppercased(), "http%3A%2F%2F\(host)", "x?pwd=\(code)"] {
            let item = try result(unsafe, sizeText: unsafe)
            let row = Rules.row(item, check: nil, checking: false, phase: .idle, now: now)
            let message = Rules.handoffPhase(.init(requestID: UUID()), awaitingConfirmation: false,
                outcome: .noApplicationFound(message: unsafe), cancelled: false, candidates: [], ignored: [], confirmed: nil,
                watchingCloud: false, hasCloudFolder: false, remindsWhenDownloaded: false, secrets: [code])
            let rendered = [row.title, row.detail, row.status, row.handoffTitle, row.phase.message, message.message, Rules.detail(item, now: now)]
            for text in rendered {
                for excluded in [host, code, "http", "private.invalid"] { #expect(!text.localizedCaseInsensitiveContains(excluded)) }
            }
            #expect(row.title == FL("网盘资源"))
            #expect(row.detail.contains(FL("含提取码")))
        }
        #expect(Rules.display(title, secrets: [code]) == title)
    }

    @Test func panSouPageStatesStartExactlyOneGapPastTheirVisiblePredecessor() {
        let phases: [VodPanSouPhase] = [.unconfigured, .signedOut, .offline, .failed(Rules.presentation(.timeout)),
                                           .empty(filtered: false, hiddenCount: nil), .empty(filtered: true, hiddenCount: 8)]
        for phase in phases {
            let data = VodPanSouTabData(query: title, phase: phase)
            let predecessor = data.showsKeywords ? FlayerSpace.md : FlayerSpace.lg
            #expect(predecessor + FlayerSpace.xl + Rules.fullPageStateTopAdjustment(data) == FlayerSpace.xxl)
        }
        let other: [VodPanSouPhase] = [.connecting, .results, .searching(slow: false), .failed(Rules.presentation(.invalidInput))]
        for phase in other {
            #expect(Rules.fullPageStateTopAdjustment(VodPanSouTabData(query: title, phase: phase)) == 0)
        }
    }

    @Test func confirmationKeepsTheHostedHandoffSlotWidthAcrossLanguages() throws {
        let item = try result(title)
        let idle = Rules.row(item, check: nil, checking: false, phase: .idle, now: now)
        let waiting = Rules.row(item, check: nil, checking: false, phase: .confirming, now: now)
        #expect(idle.canHandOff && !waiting.canHandOff)
        func check() {
            let idleWidth = NSHostingView(rootView: VodPanSouHandoffButton(row: idle, action: {})).fittingSize.width
            let waitingWidth = NSHostingView(rootView: VodPanSouHandoffButton(row: waiting, action: {})).fittingSize.width
            #expect(idleWidth > 0)
            #expect(abs(idleWidth - waitingWidth) < 0.5)
            #expect(idle.handoffTitle != waiting.handoffTitle)
        }
        FlayerL10n.$override.withValue(.zhHans) { check() }
        FlayerL10n.$override.withValue(.de) { check() }
        FlayerL10n.$override.withValue(.ru) { check() }
    }

    @Test func aRevokedSearchCannotPublishAfterTheNewSearch() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-revoked")
        defer { try? FileManager.default.removeItem(at: folder) }
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        prefs.value.vodEnabled = true
        try prefs.setVodFeature(.panSou, enabled: true)
        try prefs.setVodPanSouEndpoint("https://fixture.invalid")
        let (events, signal) = AsyncStream<Bool>.makeStream()
        let transport = DetailSearchTransport(arrived: signal)
        let client = VodPanSouConnection(preferences: { prefs }, vault: DetailSearchVault(), transport: transport)
        let owner = DetailSearchOwner()
        let old = Task { @MainActor in
            defer { signal.finish() } // A preflight failure must not leave the test waiting for the search.
            return try await VodPanSouLookup.search(client, query: title, filter: .init(), active: { owner.current }, searching: {})
        }
        var iterator = events.makeAsyncIterator()
        guard await iterator.next() == true else {
            _ = try await old.value
            Issue.record("First search did not reach the transport")
            return
        }
        owner.current = false // Do not cancel the task itself: check that the owner guard does the work.
        let current: VodPanSouPage
        do {
            current = try await VodPanSouLookup.search(client, query: "HD", filter: .init(), active: { true }, searching: {})
        } catch {
            await transport.release()
            _ = await old.result
            throw error
        }
        await transport.release()
        #expect(current.results.isEmpty)
        do {
            _ = try await old.value
            Issue.record("An obsolete search returned a page")
        } catch is CancellationError {}
        #expect(await transport.paths == ["health", "search", "search"])
    }

    private func hostedFocusWindow<Content: View>(_ view: Content, focus: FlayerKeyboardFocus, width: CGFloat = 440) -> (NSWindow, NSView) {
        let bounds = NSRect(x: 0, y: 0, width: width, height: 380)
        let window = VodDetailFocusTestWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view.flayerTextScaleRoot().flayerHostedRoot(focus: focus))
        host.sizingOptions = []
        host.frame = bounds
        let root = NSView(frame: bounds)
        root.addSubview(host)
        window.contentView = root
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    /// Drain the host's layout transaction and the queued focus update; no wall-clock delay or polling.
    private func settleHostedFocus(_ host: NSView) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                host.layoutSubtreeIfNeeded()
                DispatchQueue.main.async {
                    host.layoutSubtreeIfNeeded()
                    done.resume()
                }
            }
        }
    }

    @Test func emptyKeywordEscapeFocusesTheHostedSectionControl() async throws {
        let focus = FlayerKeyboardFocus(), request = FlayerLocal(0), tab = FlayerLocal(VodDetailTab.panSou)
        let (window, host) = hostedFocusWindow(VodDetailSectionFocusHarness(request: request, tab: tab), focus: focus)
        defer { window.close() }
        defer { #expect(!window.isVisible) }
        let editor = NSTextView(frame: NSRect(x: 2, y: 2, width: 80, height: 28))
        window.contentView?.addSubview(editor)
        #expect(window.makeFirstResponder(editor))
        await settleHostedFocus(host)
        #expect(!focus.isActive && window.firstResponder === editor)

        let escaped = Rules.escapeKeyword("", composing: false, clear: { Issue.record("Nothing to clear") },
                                           focusTabs: { request.value += 1 })
        if case .ignored = escaped { Issue.record("Escape was ignored") }
        await settleHostedFocus(host)
        #expect(focus.isActive, "The actual hosted section ring must receive focus; incrementing a request is not enough.")
        #expect(window.firstResponder !== editor, "The keyword editor must no longer own the keys")
        let left = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                 windowNumber: window.windowNumber, context: nil, characters: "\u{F702}",
                                                 charactersIgnoringModifiers: "\u{F702}", isARepeat: false, keyCode: 123))
        window.firstResponder?.keyDown(with: left)
        #expect(tab.value == .lines, "The responder moved the real section selection")
    }

    @Test(arguments: [true, false])
    func hostedFollowPreferencesInitiallyFocusTheFirstControl(showsChoices: Bool) async {
        let focus = FlayerKeyboardFocus()
        var observed: [VodFollowPreferencesForm.Focus] = []
        let model = VodFollowPreferencesModel(current: .init(), showsChoices: showsChoices, showsUpgrade: true,
                                              sources: [.init(id: UUID(), name: "Fixture A")], lineNames: nil, failure: nil)
        let form = VodFollowPreferencesForm(model: model, apply: { _ in Issue.record("Opening preferences changed data") },
                                            focusChanged: { if let target = $0 { observed.append(target) } })
        let (window, host) = hostedFocusWindow(form, focus: focus)
        defer { window.close() }
        defer { #expect(!window.isVisible) }
        window.initialFirstResponder = host
        _ = window.makeFirstResponder(host)
        window.becomeKey()
        await settleHostedFocus(host)
        #expect(observed.first == (showsChoices ? .source : .upgrade), "The hosted native control actually became first responder.")
        if showsChoices { #expect(window.firstResponder is NSPopUpButton) }
        else { #expect(window.firstResponder is NSSwitch) }
    }

    @Test(arguments: [FlayerL10n.Language.de, .ru])
    func hostedFollowPreferencesWrapAndAlignAllControls(language: FlayerL10n.Language) async throws {
        try await FlayerL10n.$override.withValue(language) {
            let title = FL("出现更清晰的线路时改用")
            let source = VodFollowPreferencesModel.Source(id: UUID(), name: "Fixture A")
            let model = VodFollowPreferencesModel(current: .init(preferredSourceID: UUID()), showsChoices: true, showsUpgrade: true,
                                                  sources: [source], lineNames: ["Fixture B"], failure: nil,
                                                  unavailableSourceName: String(repeating: FL("偏好源") + " ", count: 4))
            var frames: [VodFollowPreferencesForm.LayoutPart: CGRect] = [:]
            let form = VodFollowPreferencesForm(model: model, apply: { _ in Issue.record("Layout must not save preferences") },
                                                layoutChanged: { frames[$0] = $1 })
            let (window, host) = hostedFocusWindow(form, focus: FlayerKeyboardFocus())
            defer { window.close() }
            await settleHostedFocus(host)

            let trailing = FlayerMetrics.vodFollowPopoverWidth - FlayerSpace.lg
            for row: VodFollowPreferencesForm.Row in [.source, .line, .height, .upgrade] {
                let control = try #require(frames[.control(row)])
                let label = try #require(frames[.title(row)])
                #expect(control.width > 0 && label.width > 0)
                #expect(abs(control.maxX - trailing) < 0.75, "\(row) stayed in the common trailing column")
                #expect(!label.intersects(control), "\(row) did not overlap its label")
                #expect(control.minX >= FlayerSpace.lg - 0.75)
            }
            let titleFrame = try #require(frames[.title(.upgrade)])
            @MainActor func expectedHeight(lineLimit: Int?) -> CGFloat {
                let reference = Text(title).flayerFont(.body).lineLimit(lineLimit).fixedSize(horizontal: false, vertical: true)
                    .frame(width: ceil(titleFrame.width), alignment: .leading)
                    .flayerFamilyRoot(.surface).flayerTextScaleRoot().flayerHostedRoot()
                return NSHostingView(rootView: reference).fittingSize.height
            }
            let full = expectedHeight(lineLimit: nil)
            #expect(full > expectedHeight(lineLimit: 1) + 1, "this localized title really needs multiple lines")
            #expect(abs(titleFrame.height - full) < 1, "the rendered title kept every line of the unbounded text")
            #expect(!window.isVisible)
        }
    }

    @Test func cloudCandidateCardFillsTheNarrowResultColumnEvenWithShortContents() async throws {
        let column: CGFloat = 244
        let cardFrame = FlayerLocal(CGRect.zero), innerFrame = FlayerLocal(CGRect.zero)
        let card = VodPanSouCandidateCard {
            VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                Text("05.mkv").flayerFont(.rowLabel)
                FlayerPillButton(title: FL("播放"), style: .prominent, size: .compact) { Issue.record("Layout must not play a file") }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .local) } action: { innerFrame.value = $0 }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .local) } action: { cardFrame.value = $0 }
        .frame(width: column, alignment: .leading)
        let (window, host) = hostedFocusWindow(card, focus: FlayerKeyboardFocus())
        defer { window.close() }
        await settleHostedFocus(host)
        #expect(innerFrame.value.width > 0 && innerFrame.value.width < column - 2 * FlayerSpace.sm)
        #expect(abs(cardFrame.value.width - column) < 0.75, "before this fix the card was as narrow as its short contents")
        #expect(!window.isVisible)
    }

    @Test func allPicturesAreRegisteredExactlyOnce() {
        let names = VodDetailSample.allCases.map(\.rawValue)
        #expect(names.count == 69)
        #expect(names == FlayerRenderExpected.vodDetail070)
        #expect(names == FlayerRenderSurfaces.vodDetail070.map(\.name))
        #expect(Set(names).count == names.count)
    }

    @Test(arguments: VodDetailSample.allCases)
    func everyFixtureLaysOutWithoutABackend(_ sample: VodDetailSample) throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-detail-sample")
        defer { try? FileManager.default.removeItem(at: folder) }
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                              playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                              library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: controller)
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        prefs.value.vodEnabled = false
        prefs.attach(to: session)
        defer { _ = prefs }
        let view: AnyView
        switch sample.presentation() {
        case .detail(let fixture):
            session.snapshotVodDetail = fixture
            view = AnyView(VodDetailLayer(session: session, layout: HomeLayout.frame(windowWidth: sample.size.width), page: .vod, selectPage: { _ in }))
        case .panel(let panel), .window(_, let panel): view = panel
        }
        let context = FlayerSnapshotContext(standInGlass: true, legacyMaterials: false, expandedControls: false, launchProgress: nil)
        let root = view.environment(\.flayerSnapshot, context).frame(width: sample.size.width, height: sample.size.height)
            .flayerTextScaleRoot().flayerHostedRoot()
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: sample.size)
        host.layoutSubtreeIfNeeded()
        #expect(!session.hasVodLoaded)
        #expect(!session.hasCinemaLoaded)
        #expect(session.offlineIfLoaded == nil)
        FlayerRenderSurfaces.resetVodDetail070(session)
        #expect(session.snapshotVodDetail == nil)
    }
}
