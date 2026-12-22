import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

@MainActor @Suite(.serialized) struct CinemaPosterConsentTests {
    private actor Provider {
        let data: Data
        var requests = 0
        init(_ data: Data) { self.data = data }
        func fetch(_ url: URL) -> Data { requests += 1; return data }
    }

    private final class Receipt {
        var starts = 0
        var images = 0
        var deliveredBackdrop = false
    }

    enum Surface: String, CaseIterable, Sendable { case wall, hero, detail }

    private final class DetailState {
        let art = FlayerLocal(HomeArt())
        let sticky = FlayerLocal(false)
        let request = FlayerLocal<CinemaLookupRequest?>(nil)
        let failure = FlayerLocal<String?>(nil)
    }

    private struct Mounted: View {
        let surface: Surface
        let detail: DetailState
        let title: CinemaTitle
        let art: CinemaArtwork
        @FocusState private var focus: CinemaFocusID?
        var body: some View {
            switch surface {
            case .hero:
                CinemaHero(titles: [title], index: 0, stacked: false, artwork: art,
                           actions: CinemaPageActions(), focus: $focus)
            case .wall:
                CinemaTile(title: title, surface: .wall, artwork: art, actions: CinemaPageActions())
            case .detail:
                Color.clear.modifier(CinemaDetailUpdates(title: title, artwork: art, art: detail.art, sticky: detail.sticky,
                                                        request: detail.request, failure: detail.failure))
            }
        }
    }

    /// Both the mounted Home subscription and a Cinema subscription created in the same main-actor
    /// turn as the answer must survive until the resolver has its providers. Each gets the actual online image.
    @Test func immediateHomeAndCinemaSubscriptionsDoNotCacheAnUnsentQueryAsAMiss() async throws {
        let rig = try HomeLibraryRig(label: "resolver-order")
        defer { rig.finish() }
        try rig.insert("晴空物语 (2020).mkv", daysAgo: 1, position: 600) // l10n-ignore
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
        var catalog = FakeArtworkTransport.Router()
        catalog.tmdbMovies = [OnlineFixtures.tmdbMovie(id: 731, title: "晴空物语", date: "2020-06-05", poster: "/sky.jpg")] // l10n-ignore
        let transport = FakeArtworkTransport(catalog)
        let online = OnlineArtworkService.fake(transport: transport, clock: FakeArtworkClock(), keys: .fake(saved: OnlineFixtures.key))
        let home = FlayerHomeService(library: rig.library, preferences: prefs, online: online,
                                     builder: HomeModelBuilder(fileExists: { _ in true }), drives: RemoteDriveRegistry(), isPassive: false)
        defer { home.model.reader.close() }
        await home.settled()
        await home.model.refreshAndWait()
        let title = try #require(home.model.model.allTitles.first)
        let onHome = UpdateCollector(home.posters, title)
        try #require(await wait(2) { onHome.updates.contains { $0.source == .generated } })
        #expect(transport.count == 0)
        prefs.keepOnlinePosterMatching()
        home.applyPreferences()
        // The observer can register before the actor receives its configuration. It must not be
        // advertised as online yet, otherwise that first lookup can mark the key as already asked.
        #expect(!home.posters.onlineActive)
        let item = try #require(title.items.first)
        let entry = CinemaEntry(id: "sky-file", sourceID: "disk", title: title.displayTitle, isFilm: true,
                                identityKey: title.key, stableURL: item.url)
        let cinemaTitle = CinemaTitle(id: "sky-file", title: title.displayTitle, year: 2020, category: .movie, entries: [entry])
        let cinema = CinemaArtworkService(posters: home.posters, allowsOnlineEnrichment: { prefs.value.allowsOnlinePosterMatching },
                                          isPassive: false, artworkDirectories: rig.library.artworkDirectories, remoteFetcher: { _ in nil })
        let stream = cinema.updates(for: cinemaTitle, pixelWidth: FlayerMetrics.posterPixelWidth)
        let receipt = Receipt()
        let watch = Task { @MainActor in
            for await frame in stream where frame.image != nil && frame.source == .online { receipt.images += 1; return }
        }
        defer { watch.cancel() }
        try #require(await wait(2) { receipt.images == 1 && onHome.updates.contains { $0.source == .online } })
        #expect(transport.requests.filter { $0.url.path == "/3/search/movie" }.count == 1)
        await onHome.finish()
    }

    @Test(arguments: Surface.allCases)
    func alreadyMountedCinemaReceivesTheImageAfterSettingsAnswers(surface: Surface) async throws {
        try await mountAndAnswer(surface, retainingOpenDetailState: false)
    }

    @Test func answeringInSettingsKeepsTheOpenDetailRequestAndFailure() async throws {
        try await mountAndAnswer(.detail, retainingOpenDetailState: true)
    }

    private func mountAndAnswer(_ surface: Surface, retainingOpenDetailState: Bool) async throws {
        let rig = try HomeLibraryRig(label: "mounted")
        defer { rig.finish() }
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
        let url = try #require(URL(string: "https://example.org/poster.png"))
        let cg = try #require(GeneratedPosterRenderer.render(GeneratedPosterContent(title: "晴空物语"), width: 64))
        let provider = Provider(try #require(NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])))
        let posters = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true)
        let service = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { prefs.value.allowsOnlinePosterMatching },
                                           isPassive: false, artworkDirectories: rig.library.artworkDirectories,
                                           remoteFetcher: { await provider.fetch($0) })
        let vod = CinemaVODSnapshot(titleKey: "sky", title: "晴空物语", isFilm: true, posterURL: url)
        let title = CinemaTitle(id: "sky", title: vod.title, category: .movie, entries: [.vod(vod)], posterURL: url)
        let receipt = Receipt()
        var artwork = CinemaArtwork.live(service)
        let updates = artwork.updates
        artwork.updates = { title, backdrop in
            receipt.starts += 1
            let stream = updates(title, backdrop)
            return AsyncStream { continuation in
                let relay = Task { @MainActor in
                    for await frame in stream {
                        guard !Task.isCancelled else { break }
                        if frame.image != nil { receipt.images += 1; receipt.deliveredBackdrop = frame.backdrop != nil }
                        continuation.yield(frame)
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in relay.cancel() }
            }
        }
        _ = NSApplication.shared
        let detail = DetailState()
        let host = NSHostingView(rootView: Mounted(surface: surface, detail: detail, title: title, art: artwork))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 330), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        defer { window.contentView = nil; window.close() }
        try #require(await wait(2) { receipt.starts == 1 })
        #expect(await provider.requests == 0 && receipt.images == 0)
        let request = CinemaLookupRequest(failedAt: Date(timeIntervalSince1970: 100), requestedAt: Date(timeIntervalSince1970: 101))
        if retainingOpenDetailState {
            detail.sticky.value = true
            detail.request.value = request
            detail.failure.value = "retained"
        }
        prefs.keepOnlinePosterMatching()  // The Settings window's action, without recreating this window or awaiting a reload.
        try #require(await wait(2) { receipt.images == 1 })
        #expect(await provider.requests == 1)
        #expect(receipt.deliveredBackdrop == (surface != .wall))
        if retainingOpenDetailState {
            try #require(await wait(2) { detail.art.value.image != nil })
            #expect(detail.sticky.value && detail.request.value == request && detail.failure.value == "retained")
        }
        #expect(service.start(for: title).art.image != nil)
        prefs.turnOffOnlinePosterMatching()
        #expect(service.onlineLookupState(for: title.id) == .disabled)
        await service.waitForRemoteRetries()
        #expect(await provider.requests == 1)
    }
}
