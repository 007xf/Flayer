import Darwin
import Foundation
import Testing
import os
@testable import Flayer

/// Verifies Z4: `CinemaScanReport`, `CinemaService.scanReports`, `loadError`, `lastError`,
/// `scanSummaries`, message formatting across all 10 languages, report lifetime & dismissal,
/// and removal of the unused old `扫描未完成，已保留原有条目` key.
@MainActor
@Suite("Cinema scan reports (Z4)", .serialized, .timeLimit(.minutes(2)))
struct CinemaScanReportTests {
    private let fm = FileManager.default
    private let marker = Data("cinema report fixture".utf8)

    private func scratch(_ label: String) throws -> URL {
        let dir = fm.temporaryDirectory.appendingPathComponent("flayer-z4-\(label)-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.resolvingSymlinksInPath()
    }

    private final class EmptyVolumes: CinemaVolumeProbing, @unchecked Sendable {
        func mountedVolumes() -> [CinemaVolume] { [] }
    }

    private final class ScriptedRemote: CinemaRemoteListing, @unchecked Sendable {
        let base: URL
        let handler: @Sendable (RemoteDriveFolder, CinemaSource, RemoteDriveScanOptions) async throws -> RemoteDriveScanListing
        init(base: URL, handler: @escaping @Sendable (RemoteDriveFolder, CinemaSource, RemoteDriveScanOptions) async throws -> RemoteDriveScanListing) {
            self.base = base
            self.handler = handler
        }
        func root(for source: CinemaSource) throws -> RemoteDriveFolder { RemoteDriveFolder(url: base) }
        func configuredRoot(for source: CinemaSource) throws -> RemoteDriveFolder { RemoteDriveFolder(url: base) }
        func listForScan(_ folder: RemoteDriveFolder, source: CinemaSource, options: RemoteDriveScanOptions) async throws -> RemoteDriveScanListing {
            try await handler(folder, source, options)
        }
    }

    @Test func reportMessagesAndAllTenReasonLabelsMatchSpecificationAcrossAllLanguages() throws {
        let expectedChinese: [CinemaScanReason: String] = [
            .unreachable: "连不上",
            .timedOut: "等待超时",
            .signInNeeded: "需要重新登录",
            .forbidden: "没有访问权限",
            .unreadable: "返回的内容无法识别",
            .tooLarge: "文件夹里的东西太多",
            .vanished: "扫描途中文件夹不见了",
            .serverBusy: "服务器忙",
            .notRunning: "QuarkFS 没有打开",
            .other: "原因不明"
        ]
        FlayerL10n.$override.withValue(.zhHans) {
            for reason in CinemaScanReason.allCases {
                #expect(reason.localizedLabel == expectedChinese[reason], "Chinese label for \(reason.rawValue)")
            }
            let partialKept = CinemaScanReport(
                sourceID: "s1", sourceName: "时轨之门", outcome: .partial,
                missedFolders: 2, reasons: [.timedOut: 2], keptEntries: 5, finishedAt: Date(timeIntervalSince1970: 100)
            )
            #expect(partialKept.message == "“时轨之门”有 2 个文件夹没扫到：等待超时。里面原有的影片都保留着。")
            #expect(partialKept.shortMessage == "2 个文件夹没扫到：等待超时")

            let partialNone = CinemaScanReport(
                sourceID: "s1", sourceName: "时轨之门", outcome: .partial,
                missedFolders: 1, reasons: [.forbidden: 1], keptEntries: 0, finishedAt: Date(timeIntervalSince1970: 100)
            )
            #expect(partialNone.message == "“时轨之门”有 1 个文件夹没扫到：没有访问权限。")
            #expect(partialNone.shortMessage == "1 个文件夹没扫到：没有访问权限")

            let partialMixed = CinemaScanReport(
                sourceID: "s1", sourceName: "星环战记", outcome: .partial,
                missedFolders: 4, reasons: [.forbidden: 1, .serverBusy: 3], keptEntries: 2, finishedAt: Date(timeIntervalSince1970: 100)
            )
            #expect(partialMixed.message == "“星环战记”有 4 个文件夹没扫到：服务器忙等。里面原有的影片都保留着。")
            #expect(partialMixed.shortMessage == "4 个文件夹没扫到：服务器忙等")

            let failedKept = CinemaScanReport(
                sourceID: "s2", sourceName: "晴空物语", outcome: .failed,
                missedFolders: 0, reasons: [.signInNeeded: 1], keptEntries: 3, finishedAt: Date(timeIntervalSince1970: 200)
            )
            #expect(failedKept.message == "“晴空物语”没有扫描成功：需要重新登录。原有的影片都保留着。")
            #expect(failedKept.shortMessage == "没有扫描成功：需要重新登录")

            let failedNone = CinemaScanReport(
                sourceID: "s2", sourceName: "雾港的回声", outcome: .failed,
                missedFolders: 0, reasons: [.notRunning: 1], keptEntries: 0, finishedAt: Date(timeIntervalSince1970: 200)
            )
            #expect(failedNone.message == "“雾港的回声”没有扫描成功：QuarkFS 没有打开。")
            #expect(failedNone.shortMessage == "没有扫描成功：QuarkFS 没有打开")
        }

        // Every non-source language translates every reason and all 6 templates cleanly.
        for language in FlayerL10n.Language.allCases where language != .zhHans {
            FlayerL10n.$override.withValue(language) {
                for reason in CinemaScanReason.allCases {
                    let translated = reason.localizedLabel
                    #expect(!translated.isEmpty, "\(language.rawValue) \(reason.rawValue)")
                    if language != .zhHant {
                        #expect(translated != expectedChinese[reason], "\(language.rawValue) left \(reason.rawValue) in zh-Hans")
                    }
                }
                let sample = CinemaScanReport(
                    sourceID: "s1", sourceName: "时轨之门", outcome: .partial,
                    missedFolders: 3, reasons: [.timedOut: 2, .forbidden: 1], keptEntries: 4, finishedAt: Date(timeIntervalSince1970: 100)
                )
                #expect(sample.message.contains("时轨之门"), "\(language.rawValue) preserves sourceName verbatim")
                #expect(sample.message.contains("3"), "\(language.rawValue) includes folder count")
                #expect(!sample.shortMessage.contains("时轨之门"), "\(language.rawValue) shortMessage omits sourceName")
                if language != .zhHant {
                    #expect(!sample.shortMessage.contains("个文件夹没扫到"), "\(language.rawValue) shortMessage translated")
                }
                let failedSample = CinemaScanReport(
                    sourceID: "s2", sourceName: "晴空物语", outcome: .failed,
                    missedFolders: 0, reasons: [.unreachable: 1], keptEntries: 0, finishedAt: Date(timeIntervalSince1970: 100)
                )
                #expect(failedSample.message.contains("晴空物语"))
                if language != .zhHant {
                    #expect(!failedSample.shortMessage.contains("没有扫描成功"), "\(language.rawValue) failed shortMessage translated")
                }
            }
        }

        // Old unused key "扫描未完成，已保留原有条目" is removed from all 9 localization tables.
        for language in FlayerL10n.Language.allCases where language != .zhHans {
            let url = FlayerLocalizationTests.root
                .appendingPathComponent("Sources/Flayer/Resources/Localization/\(language.rawValue).json")
            let data = try Data(contentsOf: url)
            let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let strings = try #require(root["strings"] as? [String: String])
            #expect(strings["扫描未完成，已保留原有条目"] == nil, "\(language.rawValue).json still contains removed old key")
        }
    }

    @Test func scanReportsLifecycleDismissalTwoSourcesAndLoadErrorSeparation() async throws {
        let root = try scratch("lifecycle")
        let srcADir = root.appendingPathComponent("SourceA", isDirectory: true)
        let aGood = srcADir.appendingPathComponent("Good", isDirectory: true)
        let aLocked = srcADir.appendingPathComponent("Locked", isDirectory: true)
        let srcBDir = root.appendingPathComponent("SourceB", isDirectory: true)
        let bGood = srcBDir.appendingPathComponent("Good", isDirectory: true)
        let bLocked = srcBDir.appendingPathComponent("Locked", isDirectory: true)
        for dir in [aGood, aLocked, bGood, bLocked] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        try marker.write(to: aGood.appendingPathComponent("时轨之门.mkv"))
        try marker.write(to: aLocked.appendingPathComponent("星环战记.mkv"))
        try marker.write(to: bGood.appendingPathComponent("晴空物语.mkv"))
        try marker.write(to: bLocked.appendingPathComponent("雾港的回声.mkv"))
        defer {
            _ = aLocked.path.withCString { Darwin.chmod($0, 0o700) }
            _ = bLocked.path.withCString { Darwin.chmod($0, 0o700) }
            try? fm.removeItem(at: root)
        }

        let library = MediaLibrary(databaseURL: root.appendingPathComponent("lib.sqlite"), drives: RemoteDriveRegistry())
        defer { library.close() }
        let db = try #require(library.database)
        let resolver = CinemaVolumeResolver(probe: EmptyVolumes())
        let store = try CinemaStore(database: db, volumeResolver: resolver, artworkDirectories: library.artworkDirectories)
        let prefs = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.onlinePosterMatching = false
        let posters = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true)
        let artwork = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { false }, isPassive: true,
                                           artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let service = CinemaService(
            library: library, store: store, scanner: CinemaScanner(volumeResolver: resolver),
            volumeResolver: resolver, volumeMonitor: CinemaVolumeMonitor(notificationCenter: NotificationCenter()),
            artwork: artwork, preferencesProvider: { prefs }, drivesProvider: { RemoteDriveRegistry() },
            mountedSharesProvider: { [] }
        )
        defer { service.stop() }

        // Add both sources and do initial clean scans
        let srcA = try await service.addLocalOrUSBFolder(srcADir, customName: "时轨之门", scanImmediately: true)
        let srcB = try await service.addLocalOrUSBFolder(srcBDir, customName: "晴空物语", scanImmediately: true)
        #expect(service.scanReports.isEmpty && service.lastError == nil && service.loadError == nil)

        // Make A/Locked unreadable -> partial scan BEFORE page was opened: loadError stays nil, lastError gets message!
        #expect(aLocked.path.withCString { Darwin.chmod($0, 0o000) } == 0)
        await service.scanSource(id: srcA.id)
        let reportA = try #require(service.scanReports[srcA.id])
        #expect(reportA.outcome == .partial && reportA.missedFolders == 1)
        #expect(reportA.reasons == [.forbidden: 1] && reportA.keptEntries == 1)
        #expect(service.lastError == reportA.message)
        #expect(service.scanSummaries[srcA.id]?.lastError == reportA.shortMessage)
        #expect(service.loadError == nil)

        // Scanning B cleanly must NEVER wipe A's report or banner!
        await service.scanSource(id: srcB.id)
        #expect(service.scanReports[srcA.id] == reportA)
        #expect(service.scanReports[srcB.id] == nil)
        #expect(service.lastError == reportA.message)

        // Dismissing clears lastError while keeping scanReports[A] and scanSummaries[A].lastError,
        // and scanning B again does NOT bring A's dismissed banner back!
        service.clearLastError()
        #expect(service.lastError == nil)
        #expect(service.scanReports[srcA.id] == reportA)
        #expect(service.scanSummaries[srcA.id]?.lastError == reportA.shortMessage)
        await service.scanSource(id: srcB.id)
        #expect(service.lastError == nil)
        #expect(service.scanReports[srcA.id] == reportA)

        // Now B also has a partial scan -> newest undismissed report is B; A's report stays intact
        #expect(bLocked.path.withCString { Darwin.chmod($0, 0o000) } == 0)
        await service.scanSource(id: srcB.id)
        let reportB = try #require(service.scanReports[srcB.id])
        #expect(reportB.outcome == .partial && reportB.keptEntries == 1)
        #expect(service.scanReports[srcA.id] == reportA)
        #expect(service.lastError == reportB.message)
        #expect(service.scanSummaries[srcB.id]?.lastError == reportB.shortMessage)

        // Scanning A again while still partial re-arms A's report (newer than B!)
        await service.scanSource(id: srcA.id)
        let reportA2 = try #require(service.scanReports[srcA.id])
        #expect(reportA2.finishedAt >= reportB.finishedAt)
        #expect(service.lastError == reportA2.message)

        // Dismissing A specifically falls back to undismissed B!
        service.dismissScanReport(sourceID: srcA.id)
        #expect(service.lastError == reportB.message)

        // Complete scan of B removes B's report and clears lastError (A is dismissed)
        #expect(bLocked.path.withCString { Darwin.chmod($0, 0o700) } == 0)
        await service.scanSource(id: srcB.id)
        #expect(service.scanReports[srcB.id] == nil)
        #expect(service.scanSummaries[srcB.id]?.lastError == nil)
        #expect(service.lastError == nil)

        // Removing source A removes A's report; registering it anew does not revive A's report
        try await service.removeSource(id: srcA.id)
        #expect(service.scanReports[srcA.id] == nil)
        let readdedA = try await service.addLocalOrUSBFolder(srcADir, customName: "时轨之门", scanImmediately: false)
        #expect(readdedA.id == srcA.id)
        #expect(service.scanReports[readdedA.id] == nil && service.lastError == nil)
    }

    @Test func cancelledScanLeavesExistingReportAndFailedRootScanCreatesFailedReport() async throws {
        let root = try scratch("cancel-fail")
        defer { try? fm.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("lib.sqlite"), drives: RemoteDriveRegistry())
        defer { library.close() }
        let db = try #require(library.database)
        let resolver = CinemaVolumeResolver(probe: EmptyVolumes())
        let store = try CinemaStore(database: db, volumeResolver: resolver, artworkDirectories: library.artworkDirectories)
        let base = URL(string: "https://dav.example.com/dav/")!
        let source = try store.upsertSource(CinemaSource(id: "dav-r", kind: .webDAV, name: "星环战记", path: base.absoluteString, shareID: "dav"))
        let seeded = CinemaEntry(id: "e1", sourceID: source.id, relativePath: "时轨之门.mkv", title: "时轨之门",
                                 stableURL: base.appendingPathComponent("时轨之门.mkv"))
        try store.commit(CinemaScanResult(entries: [seeded], missedPaths: []), for: source)

        let mode = OSAllocatedUnfairLock(initialState: "failRoot")
        let listing = ScriptedRemote(base: base) { _, _, _ in
            let current = mode.withLock { $0 }
            if current == "cancel" { throw CancellationError() }
            throw RemoteDriveScanError(reason: .signInNeeded, httpStatus: 401)
        }
        let prefs = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.onlinePosterMatching = false
        let posters = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true)
        let artwork = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { false }, isPassive: true,
                                           artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let service = CinemaService(
            library: library, store: store, scanner: CinemaScanner(volumeResolver: resolver, remoteListing: listing),
            volumeResolver: resolver, volumeMonitor: CinemaVolumeMonitor(notificationCenter: NotificationCenter()),
            artwork: artwork, preferencesProvider: { prefs }, drivesProvider: { RemoteDriveRegistry() },
            mountedSharesProvider: { [] }
        )
        defer { service.stop() }
        await service.refresh().value

        // Root failure -> failed report with keptEntries == 1, source marked offline
        await service.scanSource(id: source.id)
        let failedReport = try #require(service.scanReports[source.id])
        #expect(failedReport.outcome == .failed && failedReport.missedFolders == 0)
        #expect(failedReport.reasons == [.signInNeeded: 1] && failedReport.keptEntries == 1)
        #expect(service.lastError == failedReport.message)
        #expect(service.scanSummaries[source.id]?.lastError == failedReport.shortMessage)
        #expect(service.loadError == nil)
        #expect(try store.sources().first?.isOnline == false)

        // Cancelled scan leaves the existing report intact!
        mode.withLock { $0 = "cancel" }
        await service.scanSource(id: source.id)
        #expect(service.scanReports[source.id] == failedReport)
        #expect(service.lastError == failedReport.message)
    }

    /// A provider can complete its already-started listing with a normal error, even after its Task was cancelled.
    private actor LateFailureGate {
        private var releaseWaiter: CheckedContinuation<Void, Never>?
        private var entryWaiter: CheckedContinuation<Void, Never>?
        func hold() async {
            await withCheckedContinuation { continuation in
                releaseWaiter = continuation
                entryWaiter?.resume()
                entryWaiter = nil
            }
        }
        func waitUntilHeld() async {
            guard releaseWaiter == nil else { return }
            await withCheckedContinuation { entryWaiter = $0 }
        }
        func release() {
            releaseWaiter?.resume()
            releaseWaiter = nil
        }
    }

    @Test func cancelledProviderReturningLateSignInErrorDoesNotMarkSourceOffline() async throws {
        let root = try scratch("late-cancelled-offline")
        defer { try? fm.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("lib.sqlite"), drives: RemoteDriveRegistry())
        defer { library.close() }
        let resolver = CinemaVolumeResolver(probe: EmptyVolumes())
        let db = try #require(library.database)
        let store = try CinemaStore(database: db, volumeResolver: resolver, artworkDirectories: library.artworkDirectories)
        let base = URL(string: "https://dav.example.com/dav/")!
        let source = try store.upsertSource(CinemaSource(id: "late-cancel", kind: .webDAV, name: "星环战记",
                                                       path: base.absoluteString, shareID: "dav", isOnline: true))
        let seeded = CinemaEntry(id: "e1", sourceID: source.id, relativePath: "时轨之门.mkv", title: "时轨之门",
                                 stableURL: base.appendingPathComponent("时轨之门.mkv"))
        try store.commit(CinemaScanResult(entries: [seeded], missedPaths: []), for: source)
        let generation = try #require(try store.sources().first?.lastScannedAt)
        let gate = LateFailureGate()
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let cancelledAtReturn = OSAllocatedUnfairLock(initialState: false)
        let listing = ScriptedRemote(base: base) { _, _, _ in
            let call = calls.withLock { $0 += 1; return $0 }
            if call == 1 { throw RemoteDriveScanError(reason: .forbidden, httpStatus: 403) }
            await gate.hold()
            cancelledAtReturn.withLock { $0 = Task.isCancelled }
            throw RemoteDriveScanError(reason: .signInNeeded, httpStatus: 401)
        }
        let prefs = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.onlinePosterMatching = false
        let artwork = CinemaArtworkService(posters: FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true),
                                           allowsOnlineEnrichment: { false }, isPassive: true,
                                           artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let service = CinemaService(library: library, store: store,
                                    scanner: CinemaScanner(volumeResolver: resolver, remoteListing: listing),
                                    volumeResolver: resolver, volumeMonitor: CinemaVolumeMonitor(notificationCenter: NotificationCenter()),
                                    artwork: artwork, preferencesProvider: { prefs }, drivesProvider: { RemoteDriveRegistry() },
                                    mountedSharesProvider: { [] })
        defer { service.stop() }
        await service.scanSource(id: source.id)
        let prior = try #require(service.scanReports[source.id])
        #expect(prior.reasons == [.forbidden: 1])
        #expect(try store.sources().first?.isOnline == true)
        let scan = Task { await service.scanSource(id: source.id) }
        await gate.waitUntilHeld()
        service.cancelScan(sourceID: source.id)
        await gate.release()
        await scan.value
        #expect(cancelledAtReturn.withLock { $0 }, "the detached worker was cancelled before returning its late error")
        #expect(try store.sources().first?.isOnline == true)
        #expect(try store.sources().first?.lastScannedAt == generation)
        #expect(try store.loadCatalog(persistHistory: false).entries.map(\.id) == [seeded.id])
        #expect(service.scanReports[source.id] == prior && service.lastError == prior.message)
        #expect(!service.scanningSourceIDs.contains(source.id) && service.scanProgress[source.id] == nil)
    }

    /// Uses a real temporary catalogue and scanner; only the absent volumes and remote listing are scripted.
    private func withOrdinaryErrorFixture(
        remoteList: @escaping @Sendable () async throws -> RemoteDriveScanListing = {
            throw RemoteDriveScanError(reason: .forbidden, httpStatus: 403)
        },
        _ run: @MainActor (CinemaService, CinemaStore, MediaLibrary, CinemaSource) async throws -> Void
    ) async throws {
        let root = try scratch("ordinary-dismissal")
        defer { try? fm.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("lib.sqlite"), drives: RemoteDriveRegistry())
        defer { library.close() }
        let db = try #require(library.database)
        let resolver = CinemaVolumeResolver(probe: EmptyVolumes())
        let store = try CinemaStore(database: db, volumeResolver: resolver, artworkDirectories: library.artworkDirectories)
        let base = URL(string: "https://dav.example.com/dav/")!
        let source = try store.upsertSource(CinemaSource(id: "report", kind: .webDAV, name: "时轨之门",
                                                        path: base.absoluteString, shareID: "dav"))
        let listing = ScriptedRemote(base: base) { _, _, _ in try await remoteList() }
        let prefs = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.onlinePosterMatching = false
        let artwork = CinemaArtworkService(posters: FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true),
                                           allowsOnlineEnrichment: { false }, isPassive: true,
                                           artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let service = CinemaService(library: library, store: store,
                                    scanner: CinemaScanner(volumeResolver: resolver, remoteListing: listing),
                                    volumeResolver: resolver, volumeMonitor: CinemaVolumeMonitor(notificationCenter: NotificationCenter()),
                                    artwork: artwork, preferencesProvider: { prefs }, drivesProvider: { RemoteDriveRegistry() },
                                    mountedSharesProvider: { [] })
        defer { service.stop() }
        await service.refresh().value
        try await run(service, store, library, source)
    }

    @Test(arguments: [false, true])
    func dismissOrdinaryScanErrorKeepsOtherSourcesReportsAndActions(sameMessage: Bool) async throws {
        try await withOrdinaryErrorFixture { service, store, _, reportSource in
            let a = try store.upsertSource(CinemaSource(id: "a", kind: .removableVolume, name: "星环战记", path: "Films",
                                                       volumeUUID: UUID().uuidString))
            let b = try store.upsertSource(CinemaSource(id: "b", kind: .removableVolume,
                                                       name: sameMessage ? a.name : "晴空物语", path: "Films",
                                                       volumeUUID: UUID().uuidString))
            let aText = CinemaError.offlineVolume(volumeName: a.name).localizedDescription
            let bText = CinemaError.offlineVolume(volumeName: b.name).localizedDescription
            await service.scanSource(id: a.id)
            #expect(service.currentError == .other(aText))
            await service.scanSource(id: reportSource.id)
            let report = try #require(service.scanReports[reportSource.id])
            #expect(service.currentError == .scan(report))
            await service.scanSource(id: b.id)
            #expect(service.currentError == .other(bText))
            let empty = CinemaTitle(id: "empty", title: "雾港的回声", category: .movie, entries: [])
            _ = await service.play(empty)
            let action = FL("无法打开所选影片")
            #expect(service.currentError == .action(action))
            service.dismissCurrentOrdinaryError()
            #expect(service.currentError == .action(action) && service.lastError == action)
            service.dismissPageError()
            #expect(service.currentError == .other(bText) && service.pageError == bText)

            // The two disks may have exactly the same display text; only B was ahead of the report.
            service.dismissPageError()
            #expect(service.currentError == .scan(report) && service.lastError == report.message)
            service.dismissPageError()
            #expect(service.currentError == .scan(report) && service.scanReports[reportSource.id] == report)
            service.dismissScanReport(sourceID: reportSource.id)
            #expect(service.currentError == .other(aText) && service.lastError == aText)

            await service.scanSource(id: b.id)
            #expect(service.currentError == .other(bText))
            service.dismissPageError()
            #expect(service.currentError == .other(aText) && service.lastError == aText)
            service.dismissPageError()
            #expect(service.currentError == nil && service.lastError == nil)
            service.dismissPageError()
            #expect(service.currentError == nil && service.lastError == nil)
            #expect(service.scanSummaries[a.id]?.lastError == aText && service.scanSummaries[b.id]?.lastError == bText)
        }
    }

    @Test(arguments: [false, true])
    func dismissOrdinaryLoadErrorStaysDismissedUntilAnotherFailedLoad(withReport: Bool) async throws {
        try await withOrdinaryErrorFixture { service, store, library, reportSource in
            let db = try #require(library.database)
            let olderText: String?
            if withReport {
                let older = try store.upsertSource(CinemaSource(id: "older", kind: .removableVolume, name: "晴空物语",
                                                               path: "Films", volumeUUID: UUID().uuidString))
                let text = CinemaError.offlineVolume(volumeName: older.name).localizedDescription
                await service.scanSource(id: older.id)
                #expect(service.currentError == .other(text))
                olderText = text
                await service.scanSource(id: reportSource.id)
            } else {
                olderText = nil
            }
            try db.withLock { try db.execute("ALTER TABLE cinema_source RENAME TO cinema_source_hidden") }
            await service.refresh().value
            let message = CinemaError.invalidRecord.localizedDescription
            #expect(service.loadError == message && service.pageError == message)
            if withReport {
                let report = try #require(service.scanReports[reportSource.id])
                #expect(service.currentError == .scan(report))
                // Action dismissal also leaves lastError empty. While so, the load banner is not
                // shown, even though the actual failed read and the report still stand.
                let empty = CinemaTitle(id: "empty", title: "雾港的回声", category: .movie, entries: [])
                _ = await service.play(empty)
                service.dismissCurrentOrdinaryError()
                #expect(service.currentError == .action(FL("无法打开所选影片")))
                service.dismissPageError()
                #expect(service.currentError == .scan(report) && service.pageError == nil)
                service.dismissPageError()
                #expect(service.undismissedLoadError == message)
                service.dismissScanReport(sourceID: "absent")
                #expect(service.currentError == .scan(report) && service.pageError == message)
                // A report can stand while the separate load error is displayed.
                service.dismissPageError()
                #expect(service.currentError == .scan(report) && service.pageError == nil)
                #expect(service.pageScanReport == report && service.scanReports[reportSource.id] == report)
                // A repeat click on the now-hidden ordinary banner must not dismiss the report or older error.
                service.dismissPageError()
                #expect(service.currentError == .scan(report) && service.pageError == nil)
                // The older ordinary error was never on screen when the load error was acknowledged.
                service.dismissScanReport(sourceID: reportSource.id)
                let text = try #require(olderText)
                #expect(service.currentError == .other(text) && service.lastError == text && service.pageError == text)
                service.dismissPageError()
            } else {
                #expect(service.currentError == .other(message) && service.lastError == message)
                service.dismissPageError()
            }
            #expect(service.loadError == message) // The catalogue is still unavailable.
            #expect(service.currentError == nil && service.lastError == nil && service.pageError == nil)
            // Triggers a fresh ranking, without reading the catalogue again.
            service.dismissScanReport(sourceID: reportSource.id)
            #expect(service.currentError == nil && service.lastError == nil && service.pageError == nil)
            await service.refresh().value
            #expect(service.currentError == .other(message) && service.lastError == message && service.pageError == message)
            try db.withLock { try db.execute("ALTER TABLE cinema_source_hidden RENAME TO cinema_source") }
            await service.refresh().value
            #expect(service.currentError == nil && service.loadError == nil && service.pageError == nil)
        }
    }

    @Test func dismissedLoadDoesNotResurfaceWhileOldReportIsHiddenByRescan() async throws {
        let gate = LateFailureGate()
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        try await withOrdinaryErrorFixture(remoteList: {
            let count = attempts.withLock { $0 += 1; return $0 }
            if count == 1 { throw RemoteDriveScanError(reason: .forbidden, httpStatus: 403) }
            await gate.hold()
            throw CancellationError()
        }) { service, _, library, source in
            let db = try #require(library.database)
            await service.scanSource(id: source.id)
            let oldReport = try #require(service.scanReports[source.id])
            let rescan = Task { await service.scanSource(id: source.id) }
            await gate.waitUntilHeld()
            do {
                try db.withLock { try db.execute("ALTER TABLE cinema_source RENAME TO cinema_source_hidden") }
            } catch {
                rescan.cancel()
                await gate.release()
                await rescan.value
                throw error
            }
            await service.refresh().value
            let message = CinemaError.invalidRecord.localizedDescription
            #expect(service.currentError == .other(message) && service.undismissedLoadError == message)
            service.dismissPageError()
            // The report is still in history but is not shown until its rescan leaves.
            #expect(service.currentError == nil && service.lastError == oldReport.message)
            #expect(service.loadError == message && service.undismissedLoadError == nil)
            await gate.release()
            await rescan.value
            #expect(service.currentError == .scan(oldReport) && service.undismissedLoadError == nil)
            await service.refresh().value
            #expect(service.currentError == .scan(oldReport) && service.undismissedLoadError == message)
            try db.withLock { try db.execute("ALTER TABLE cinema_source_hidden RENAME TO cinema_source") }
            await service.refresh().value
            #expect(service.loadError == nil && service.undismissedLoadError == nil)
        }
    }

    @Test func loadErrorIsSetOnlyWhenCatalogueLoadFailsAndClearsOnRecovery() async throws {
        let root = try scratch("load-error")
        defer { try? fm.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("lib.sqlite"), drives: RemoteDriveRegistry())
        defer { library.close() }
        let db = try #require(library.database)
        let resolver = CinemaVolumeResolver(probe: EmptyVolumes())
        let store = try CinemaStore(database: db, volumeResolver: resolver, artworkDirectories: library.artworkDirectories)
        let prefs = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.onlinePosterMatching = false
        let posters = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true)
        let artwork = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { false }, isPassive: true,
                                           artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let service = CinemaService(
            library: library, store: store, scanner: CinemaScanner(volumeResolver: resolver),
            volumeResolver: resolver, volumeMonitor: CinemaVolumeMonitor(notificationCenter: NotificationCenter()),
            artwork: artwork, preferencesProvider: { prefs }, drivesProvider: { RemoteDriveRegistry() },
            mountedSharesProvider: { [] }
        )
        defer { service.stop() }
        await service.refresh().value
        #expect(service.loadError == nil && service.lastError == nil)

        try db.withLock { try db.execute("ALTER TABLE cinema_source RENAME TO cinema_source_hidden") }
        await service.refresh().value
        #expect(service.loadError == CinemaError.invalidRecord.localizedDescription)
        #expect(service.lastError == service.loadError)

        try db.withLock { try db.execute("ALTER TABLE cinema_source_hidden RENAME TO cinema_source") }
        await service.refresh().value
        #expect(service.loadError == nil && service.lastError == nil)
    }
}
