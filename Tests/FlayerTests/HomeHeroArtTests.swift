import AppKit
import Testing
@testable import Flayer

@Suite("Home hero art follows the hero title")
@MainActor
struct HomeHeroArtTests {
    private func picture(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 20, height: 30), flipped: false) { rect in color.setFill(); rect.fill(); return true }
    }

    @Test func changingTheHeroClearsThePreviousArtBeforeTheNewOneIsSet() async {
        let first = HomeFixtures.title("Night Shift S02E05.mkv", position: 1500)
        let second = HomeFixtures.title("Harbor Lights (2021).mkv", position: 900)
        let art = FlayerLocal(HomeArt(image: picture(.red), backdrop: picture(.red), exposure: 0.5, source: .online))
        var published: [HomeArt] = []
        var wasEmptyWhenTheStreamStarted = false
        let (stream, continuation) = AsyncStream<PosterUpdate>.makeStream()
        let task = Task { @MainActor in
            await HomeHeroArtFollower.follow(hero: second, updates: { _ in
                wasEmptyWhenTheStreamStarted = art.value.image == nil && art.value.backdrop == nil && art.value.source == nil
                return stream
            }, art: art, prepare: { _ in nil }, publish: { next in published.append(next); art.value = next })
        }
        for _ in 0..<50 where !wasEmptyWhenTheStreamStarted { await Task.yield() }
        #expect(wasEmptyWhenTheStreamStarted, "the previous title's picture, backdrop and source are gone before the new title's updates are read")
        #expect(art.value.image == nil && published.isEmpty, "nothing of the old art shows while the new picture is not there")
        let new = picture(.blue)
        continuation.yield(PosterUpdate(image: new, source: .generated, revision: 1))
        for _ in 0..<200 where published.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(published.count == 1 && published[0].image === new && published[0].source == .generated)
        continuation.finish()
        await task.value
        _ = first
    }

    @Test func noHeroLeavesNoArt() async {
        let art = FlayerLocal(HomeArt(image: picture(.red)))
        await HomeHeroArtFollower.follow(hero: nil, updates: { _ in AsyncStream { $0.finish() } }, art: art, prepare: { _ in nil }, publish: { _ in })
        #expect(art.value.image == nil)
    }
}
