import AppKit
import Foundation
import Observation
import SwiftUI
import Testing
import os
@testable import Flayer

/// What the pages say after a scan that did not reach everything: the live views over a real service, whose drives answer as the test says.
@MainActor
@Suite("Cinema scan notices", .serialized, .timeLimit(.minutes(2)))
struct CinemaScanNoticeTests {
    private static let size = CGSize(width: 1180, height: 760)
    private static let rescan = "flayer.notice." + FL("重新扫描"), dismiss = "flayer.notice." + FL("知道了")

    /// Two drives, each a host of its own. The folder "Locked" of a drive refuses while the drive is `locked`; `held` drives do not answer.
    private final class Drives: CinemaRemoteListing, @unchecked Sendable {
        struct State { var locked: Set<String> = [], held: Set<String> = [], broken: Set<String> = [], away: Set<String> = [], asked: [String] = [] }
        let state = OSAllocatedUnfairLock(initialState: State())

        func root(for source: CinemaSource) throws -> RemoteDriveFolder { RemoteDriveFolder(url: URL(string: source.path)!) }
        func configuredRoot(for source: CinemaSource) throws -> RemoteDriveFolder { try root(for: source) }
        func listForScan(_ folder: RemoteDriveFolder, source: CinemaSource, options: RemoteDriveScanOptions) async throws -> RemoteDriveScanListing {
            let id = source.id
            state.withLock { $0.asked.append(id) }
            while state.withLock({ $0.held.contains(id) }) { try await Task.sleep(for: .milliseconds(5)) }
            let now = state.withLock { $0 }
            if now.broken.contains(id) { throw CinemaError.invalidRecord }
            if now.away.contains(id) { throw CinemaError.sourceUnavailable }
            if folder.url.lastPathComponent == "Locked" {
                if now.locked.contains(id) { throw RemoteDriveScanError(reason: .timedOut, httpStatus: nil) }
                return RemoteDriveScanListing(entries: [NetworkShareEntry(url: folder.url.appendingPathComponent("film.mkv"), name: "film.mkv", kind: .media,
                                                                         size: 9_000_000_000, modified: nil)])
            }
            return RemoteDriveScanListing(entries: [NetworkShareEntry(url: folder.url.appendingPathComponent("Locked", isDirectory: true), name: "Locked",
                                                                     kind: .folder, size: nil, modified: nil)])
        }
    }

    @MainActor private struct Rig {
        let session: FlayerSession, prefs: FlayerPreferencesStore, service: CinemaService, drives: Drives, a: CinemaSource, b: CinemaSource

        /// Scans a source while its folder refuses: a report with a missed folder.
        func miss(_ source: CinemaSource) async throws -> CinemaScanReport {
            drives.state.withLock { _ = $0.locked.insert(source.id) }
            await service.scanSource(id: source.id)
            let report = try #require(service.scanReports[source.id])
            #expect(report.outcome == .partial && report.missedFolders == 1 && report.reasons == [.timedOut: 1])
            return report
        }

        var live: CinemaPageLive {
            CinemaPageLive(session: session, layout: HomeLayout.frame(windowWidth: CinemaScanNoticeTests.size.width), scrolled: { _ in })
        }
        var data: CinemaPageData { CinemaPageData.make(live.input(service, page: session.cinemaPage)) }
        var asked: [String] { drives.state.withLock { $0.asked } }
    }

    private func withRig(_ run: (Rig) async throws -> Void) async throws {
        let folder = try ArtworkTestSupport.scratchFolder("cinema-scan-notice")
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())
        defer { library.close() }
        let session = FlayerSession(controller: PlaybackCoordinator(
            configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")), library: library))
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"), mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.vodEnabled = true
        prefs.value.cinemaEnabled = true
        prefs.value.persistHistory = false
        prefs.value.onlinePosterMatching = false
        prefs.value.cinema.autoRefreshOnOpen = false
        prefs.attach(to: session)
        let store = try CinemaStore(database: try #require(library.database), artworkDirectories: library.artworkDirectories)
        func source(_ id: String, _ name: String) throws -> CinemaSource {
            let base = URL(string: "https://\(id).invalid/dav/")!
            let source = try store.upsertSource(CinemaSource(id: id, kind: .webDAV, name: name, path: base.absoluteString, shareID: id))
            let film = CinemaEntry(id: "film-" + id, sourceID: id, relativePath: "Locked/film.mkv", title: "时轨之门 " + id, // l10n-ignore
                                   stableURL: base.appendingPathComponent("Locked/film.mkv"))
            try store.commit(CinemaScanResult(entries: [film], missedPaths: []), for: source)
            return source
        }
        let a = try source("drive-a", "示例网盘"), b = try source("drive-b", "示例云盘") // l10n-ignore
        let drives = Drives()
        let artwork = CinemaArtworkService(posters: FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true), allowsOnlineEnrichment: { false },
                                           isPassive: true, artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let service = CinemaService(library: library, store: store, scanner: CinemaScanner(remoteListing: drives),
                                    volumeMonitor: CinemaVolumeMonitor(notificationCenter: NotificationCenter()), artwork: artwork,
                                    preferencesProvider: { prefs }, drivesProvider: { RemoteDriveRegistry() }, mountedSharesProvider: { [] })
        session.cinemaStorage = service
        await service.refresh().value
        #expect(service.snapshot.allTitles.count == 2)
        try await run(Rig(session: session, prefs: prefs, service: service, drives: drives, a: a, b: b))
        service.stop()
        await session.controller.shutdown()
    }

    private func onPage(_ rig: Rig, _ run: (RoomPageStage) async throws -> Void) async throws {
        let frame = RoomLayout.frame(windowSize: Self.size)
        let stage = await RoomPageStage(rig.live.environment(\.roomFrame, frame), size: CGSize(width: frame.contentWidth, height: Self.size.height))
        defer { stage.close() }
        #expect(await stage.until { rig.session.cinemaPage.hasLoadedOnce && stage.frames["cinema.hero.play"] != nil })
        try await run(stage)
    }

    private func onDetail(_ rig: Rig, _ run: (RoomPageStage) async throws -> Void) async throws {
        let frame = RoomLayout.frame(windowSize: Self.size)
        let detail = CinemaDetailLive(session: rig.session, layout: HomeLayout.frame(windowWidth: Self.size.width), page: .cinema, selectPage: { _ in })
        let stage = await RoomPageStage(detail.environment(\.roomFrame, frame), size: CGSize(width: frame.contentWidth, height: Self.size.height))
        defer { stage.close() }
        #expect(await stage.until { stage.frames["cinema.detail.play"] != nil })
        try await run(stage)
    }

    @Test func thePageSaysTheWholeSentenceAndScansThatSourceAgain() async throws {
        try await withRig { rig in
            let report = try await rig.miss(rig.a)
            try await onPage(rig) { stage in
                #expect(rig.data.notices == [.scan(report)])
                #expect(rig.data.notices.map(CinemaPageRules.noticeText) == [report.message])
                #expect(stage.frames[Self.rescan] != nil && stage.frames[Self.dismiss] != nil)
                rig.drives.state.withLock { $0.locked = []; $0.asked = [] }
                try await stage.click(Self.rescan)
                #expect(await stage.until { rig.service.scanReports.isEmpty && rig.service.scanningSourceIDs.isEmpty })
                #expect(!rig.asked.isEmpty && Set(rig.asked) == [rig.a.id], "only this source is scanned")
                #expect(rig.data.notices.isEmpty)
            }
        }
    }

    @Test func severalReportsComeOneAtATimeAndAnAnswerTakesOnlyItsOwn() async throws {
        try await withRig { rig in
            let first = try await rig.miss(rig.a), second = try await rig.miss(rig.b)
            try await onPage(rig) { stage in
                #expect(rig.data.notices == [.scan(second)])
                try await stage.click(Self.dismiss)
                #expect(await stage.until { rig.data.notices == [.scan(first)] })
                #expect(rig.service.scanReports.count == 2, "the list of sources still tells both")
                try await stage.click(Self.dismiss)
                #expect(await stage.until { rig.data.notices.isEmpty })
            }
        }
    }

    @Test func aSourceThatIsBeingScannedKeepsItsOldSentenceToItself() async throws {
        try await withRig { rig in
            let other = try await rig.miss(rig.b), old = try await rig.miss(rig.a)
            rig.session.cinemaPage.hasLoadedOnce = true
            #expect(rig.data.notices == [.scan(old)])
            rig.drives.state.withLock { _ = $0.held.insert(rig.a.id) }
            let scan = Task { await rig.service.scanSource(id: rig.a.id) }
            #expect(await RoomPageStage.wait { rig.service.scanningSourceIDs == [rig.a.id] })
            #expect(rig.data.notices == [.scan(other)], "the next one shows meanwhile")

            // `lastError` stays the sentence of the scanning source: the page has to hear of the answer all the same.
            let told = OSAllocatedUnfairLock(initialState: false), before = rig.service.lastError
            withObservationTracking { _ = rig.data.notices } onChange: { told.withLock { $0 = true } }
            rig.live.actions(rig.service, page: rig.session.cinemaPage).noticeAction(.scan(other))
            #expect(rig.service.lastError == before && told.withLock { $0 })
            #expect(rig.data.notices.isEmpty)

            rig.drives.state.withLock { $0.held = [] }
            await scan.value
            let new = try #require(rig.service.scanReports[rig.a.id])
            #expect(new.finishedAt > old.finishedAt && rig.data.notices == [.scan(new)], "the new result is told")
        }
    }

    @Test func otherErrorsKeepTheirWordsAndTheirOneButton() async throws {
        try await withRig { rig in
            let title = try #require(rig.service.snapshot.allTitles.first)
            try await onPage(rig) { stage in
                #expect(await rig.service.markWatched(title, watched: true) == false)
                #expect(await stage.until { stage.frames[Self.dismiss] != nil })
                #expect(rig.data.notices == [.error(FL("记录播放历史已关闭"))] && stage.frames[Self.rescan] == nil)
                try await stage.click(Self.dismiss)
                #expect(await stage.until { rig.data.notices.isEmpty && rig.service.lastError == nil })
            }
            // A scan that failed without a report.
            rig.drives.state.withLock { _ = $0.broken.insert(rig.a.id) }
            await rig.service.scanSource(id: rig.a.id)
            let words = try #require(rig.service.lastError)
            #expect(rig.service.scanReports.isEmpty && rig.data.notices == [.error(words)])
            rig.live.actions(rig.service, page: rig.session.cinemaPage).noticeAction(.error(words))
            #expect(rig.data.notices.isEmpty)
        }
    }

    @Test func theAnswerToAnotherErrorLeavesTheReportBehindIt() async throws {
        try await withRig { rig in
            let report = try await rig.miss(rig.a), title = try #require(rig.service.snapshot.allTitles.first)
            try await onPage(rig) { stage in
                #expect(await stage.until { stage.frames[Self.rescan] != nil })
                stage.forget()
                #expect(await rig.service.markWatched(title, watched: true) == false)
                #expect(await stage.until { stage.frames[Self.dismiss] != nil })
                #expect(rig.data.notices == [.error(FL("记录播放历史已关闭"))] && stage.frames[Self.rescan] == nil)
                try await stage.click(Self.dismiss)
                #expect(rig.data.notices == [.scan(report)])
                #expect(await stage.until { stage.frames[Self.rescan] != nil })
            }
        }
    }

    /// Whether something else is seen at this place (from the top left corner, in points).
    private static func differ(_ one: NSBitmapImageRep, _ other: NSBitmapImageRep, in place: CGRect) -> Bool {
        let scale = CGFloat(one.pixelsWide) / one.size.width
        for y in Int(place.minY * scale)..<Int(place.maxY * scale) {
            for x in Int(place.minX * scale)..<Int(place.maxX * scale) {
                guard let a = one.colorAt(x: x, y: y), let b = other.colorAt(x: x, y: y) else { return true }
                if abs(a.greenComponent - b.greenComponent) + abs(a.alphaComponent - b.alphaComponent) > 0.1 { return true }
            }
        }
        return false
    }

    /// `lastError` is empty behind the first answer, so the second one changes only what the service remembers of the scan.
    @Test func aScanErrorBehindAnotherErrorLeavesThePageWithItsOwnAnswer() async throws {
        try await withRig { rig in
            let title = try #require(rig.service.snapshot.allTitles.first)
            try await onPage(rig) { stage in
                let empty = try stage.picture()
                rig.drives.state.withLock { _ = $0.broken.insert(rig.a.id) }
                await rig.service.scanSource(id: rig.a.id)
                let words = try #require(rig.service.lastError)
                #expect(await stage.until { stage.frames[Self.dismiss] != nil })
                let button = try #require(stage.frames[Self.dismiss]), told = try stage.picture()
                #expect(Self.differ(empty, told, in: button), "the button is seen where the page is empty otherwise")
                #expect(await rig.service.markWatched(title, watched: true) == false)
                #expect(rig.data.notices == [.error(FL("记录播放历史已关闭"))])
                try await stage.click(Self.dismiss)
                #expect(rig.data.notices == [.error(words)] && rig.service.lastError == nil)
                try await stage.click(Self.dismiss)
                #expect(rig.data.notices.isEmpty)
                #expect(await stage.until { (try? stage.picture()).map { !Self.differ(empty, $0, in: button) } ?? false }, "the page itself lets go of it")
            }
        }
    }

    @Test func aScanErrorInTheSameWordsTakesTheErrorOfAnActionAway() async throws {
        try await withRig { rig in
            let title = try #require(rig.service.snapshot.allTitles.first)
            let stray = CinemaEntry(id: "stray", sourceID: "gone", relativePath: "film.mkv", title: "时轨之门", stableURL: nil) // l10n-ignore
            #expect(await rig.service.playEntry(stray, in: title) == false)
            let words = try #require(rig.service.actionError)
            let told = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking { _ = rig.service.actionError } onChange: { told.withLock { $0 = true } }
            rig.drives.state.withLock { _ = $0.away.insert(rig.a.id) }
            await rig.service.scanSource(id: rig.a.id)
            #expect(rig.service.lastError == words && rig.service.actionError == nil)
            #expect(told.withLock { $0 }, "a title's detail, which tells only errors of actions, hears of it")
        }
    }

    @Test func aReportFromBeforeThePageWasOpenedIsNoFailedLibrary() async throws {
        try await withRig { rig in
            let report = try await rig.miss(rig.a)
            #expect(!rig.session.cinemaPage.hasLoadedOnce && rig.service.lastError == report.message)
            #expect(rig.data.phase == .loading, "the sentence of a scan is not 无法读取影院") // l10n-ignore
            let form = CinemaSourcesDialog(session: rig.session, finish: {})
            #expect(form.data(rig.service).isLoaded)
        }
    }

    @Test func theListOfSourcesSaysTheShortSentenceAsItIs() async throws {
        try await withRig { rig in
            let report = try await rig.miss(rig.a)
            rig.service.dismissScanReport(sourceID: rig.a.id)
            let rows = CinemaSourcesDialog(session: rig.session, finish: {}).data(rig.service).rows
            let row = try #require(rows.first { $0.id == rig.a.id }), clean = try #require(rows.first { $0.id == rig.b.id })
            #expect(row.hasError && row.subtitle.hasPrefix(report.shortMessage + " · "))
            #expect(row.accessibilityValue == report.shortMessage + " · " + FL("\(1) 部"))
            #expect(!clean.hasError)
            // An error without a report keeps its lead.
            rig.drives.state.withLock { _ = $0.broken.insert(rig.a.id) }
            await rig.service.scanSource(id: rig.a.id)
            let words = try #require(rig.service.lastError)
            let plain = try #require(CinemaSourcesDialog(session: rig.session, finish: {}).data(rig.service).rows.first { $0.id == rig.a.id })
            #expect(plain.subtitle.hasPrefix(FL("上次扫描出错：\(verbatim: words)")))
        }
    }

    @Test func theDetailSaysNothingOfAScanAndItsAnswerLeavesTheReport() async throws {
        try await withRig { rig in
            let report = try await rig.miss(rig.a)
            let title = try #require(rig.service.snapshot.allTitles.first)
            rig.service.openDetail(for: title)
            try await onDetail(rig) { stage in
                #expect(stage.frames[Self.dismiss] == nil, "no word of the scan")
                #expect(await rig.service.markWatched(title, watched: true) == false)
                #expect(await stage.until { stage.frames[Self.dismiss] != nil })
                try await stage.click(Self.dismiss)
                #expect(await stage.until { rig.service.actionError == nil })
                // Before any refresh: opening the page starts one, which would hide a notice that only follows `lastError`.
                #expect(rig.service.lastError == nil && rig.data.notices == [.scan(report)])
            }
            // The answer took the notice of the detail away: a new layer has none.
            try await onDetail(rig) { stage in #expect(stage.frames[Self.dismiss] == nil) }
            rig.service.closeDetail()
            try await onPage(rig) { stage in
                #expect(rig.data.notices == [.scan(report)])
                rig.drives.state.withLock { $0.locked = []; $0.asked = [] }
                try await stage.click(Self.rescan)
                #expect(await stage.until { rig.service.scanReports.isEmpty && rig.service.scanningSourceIDs.isEmpty })
                #expect(Set(rig.asked) == [rig.a.id])
            }
        }
    }

    /// 700 pt wide with the largest text: the sentence wraps and both buttons stay whole, on the page.
    @Test func theSentenceAndItsButtonsFitANarrowWindowInEveryLanguage() async throws {
        let scale = try #require(FlayerTextSize.allCases.map(\.scale).max()), size = CGSize(width: 700, height: 760)
        for language in FlayerL10n.Language.allCases {
            try await FlayerL10n.$override.withValue(language) {
                let report = CinemaScanReport(sourceID: "s", sourceName: "Beispielserver im Wohnzimmer", outcome: .partial, missedFolders: 128,
                                              reasons: [.unreadable: 100, .timedOut: 28], keptEntries: 9, finishedAt: Date())
                var input = CinemaPageInput(hasLoadedOnce: true, sources: [CinemaSource(id: "s", kind: .webDAV, name: "S", path: "/")])
                input.scanReport = report
                let data = CinemaPageData.make(input), frame = RoomLayout.frame(windowSize: size)
                let page = CinemaPageBody(data: data, layout: HomeLayout.frame(windowWidth: size.width), draft: .constant(""), searchExpanded: .constant(false),
                                          artwork: CinemaPageLive.artwork(of: CinemaPageFixture(data: data)), actions: CinemaPageActions())
                    .environment(\.roomFrame, frame)
                let stage = await RoomPageStage(page, size: CGSize(width: frame.contentWidth, height: size.height), textScale: scale)
                defer { stage.close() }
                let poster = try #require(RoomGroundMaker.posterFrame(RoomGeometry(size: size, contentX: frame.contentX)))
                let again = try #require(stage.frames["flayer.notice." + FL("重新扫描")]), answer = try #require(stage.frames["flayer.notice." + FL("知道了")])
                for (button, title) in [(again, FL("重新扫描")), (answer, FL("知道了"))] {
                    #expect(button.minX >= frame.leadInContent && button.maxX <= poster.minX, "\(language.rawValue): \(button)")
                    #expect(button.width >= FlayerFit.textWidth(title, font: FlayerFit.nsFont(.cardCaption, scale: scale, emphasized: true)), "\(language.rawValue): \(title)")
                }
                #expect(again.maxX <= answer.minX)
                // Beside the sentence or under it: all of its lines fit between the top of the page and the end of the notice.
                let width = min(RoomMetrics.dialogWidth, try #require(RoomGroundMaker.widthBesidePoster(frame))) - FlayerMetrics.noticePaddingHorizontal
                let font = NSFont.systemFont(ofSize: FlayerTextStyle.surfaceBody.baseSize * scale)
                let lines = (report.message as NSString).boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin],
                                                                      attributes: [.font: font]).height
                let isUnder = again.minY >= RoomMetrics.pageTop + lines
                #expect(isUnder || again.minX > frame.leadInContent + 300, "\(language.rawValue): \(again), \(lines)")
            }
        }
    }
}

private extension RoomPageStage {
    static func wait(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<400 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }
}
