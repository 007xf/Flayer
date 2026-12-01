import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import Flayer

private func makeImage() -> CGImage {
    let context = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    return context.makeImage()!
}

@Suite("Seek-bar preview picture state")
struct ScrubberPreviewStateTests {
    @Test func aPictureForTheHoveredSecondOfTheCurrentItemIsShown() {
        var state = ScrubberPreviewState(item: "A")
        let image = makeImage()
        let outcome1 = state.complete(requestedFor: "A", second: 40, image: image)
        #expect(outcome1)
        #expect(state.image(forHoveredSecond: 40) === image)
        #expect(!state.isPictureStale(forHoveredSecond: 41) && !state.isPictureStale(forHoveredSecond: 39))
    }

    @Test func aPictureOfTheSameItemStaysWhileTheNextIsFetched() {
        var state = ScrubberPreviewState(item: "A")
        let image = makeImage()
        state.complete(requestedFor: "A", second: 10, image: image)
        #expect(state.image(forHoveredSecond: 40) === image, "the card keeps its height while the pointer moves")
        #expect(state.isPictureStale(forHoveredSecond: 40))
        #expect(!state.isPictureStale(forHoveredSecond: 11))
        state.switchItem(to: "B")
        #expect(state.image(forHoveredSecond: 10) == nil && !state.isPictureStale(forHoveredSecond: 40))
    }

    @Test func switchingItemClearsThePictureAndTheLastSecond() {
        var state = ScrubberPreviewState(item: "A")
        let outcome2 = state.beginRequest(second: 10)
        #expect(outcome2)
        state.complete(requestedFor: "A", second: 10, image: makeImage())
        let outcome3 = state.switchItem(to: "B")
        #expect(outcome3)
        #expect(state.picture == nil && state.image(forHoveredSecond: 10) == nil)
        #expect(state.lastRequestedSecond == -1)
        let outcome4 = state.switchItem(to: "B")
        #expect(!outcome4, "the same item again changes nothing")
    }

    @Test func aLateResultForAPreviousItemIsDropped() {
        var state = ScrubberPreviewState(item: "A")
        let outcome5 = state.beginRequest(second: 10)
        #expect(outcome5)
        state.switchItem(to: "B")
        let outcome6 = state.complete(requestedFor: "A", second: 10, image: makeImage())
        #expect(!outcome6)
        #expect(state.picture == nil && state.image(forHoveredSecond: 10) == nil)
    }

    @Test func theSameSecondOnANewItemIsFetchedAgain() {
        var state = ScrubberPreviewState(item: "A")
        let outcome7 = state.beginRequest(second: 10)
        #expect(outcome7)
        let outcome8 = state.beginRequest(second: 10)
        #expect(!outcome8, "the same second on the same item is not asked twice")
        state.switchItem(to: "B")
        let outcome9 = state.beginRequest(second: 10)
        #expect(outcome9)
    }

    @Test func endingTheHoverClearsThePicture() {
        var state = ScrubberPreviewState(item: "A")
        _ = state.beginRequest(second: 10)
        state.complete(requestedFor: "A", second: 10, image: makeImage())
        state.clear()
        #expect(state.picture == nil && state.image(forHoveredSecond: 10) == nil)
        let outcome10 = state.beginRequest(second: 10)
        #expect(outcome10, "the next hover on the same second asks again")
    }

    @Test func aRequestThatMakesNoPictureLeavesNoOldOne() {
        var state = ScrubberPreviewState(item: "A")
        state.complete(requestedFor: "A", second: 10, image: makeImage())
        let outcome11 = state.complete(requestedFor: "A", second: 11, image: nil)
        #expect(!outcome11)
        #expect(state.picture == nil)
    }
}

@Suite("Seek-bar preview geometry")
struct ScrubberPreviewGeometryTests {
    @Test func theCardFollowsThePointerAndStaysOnTheBar() {
        let card = FlayerMetrics.scrubPreviewWidth
        #expect(ScrubberPreviewGeometry.originX(fraction: 0, width: 600, cardWidth: card) == 0)
        #expect(ScrubberPreviewGeometry.originX(fraction: 1, width: 600, cardWidth: card) == 600 - card)
        #expect(ScrubberPreviewGeometry.originX(fraction: 0.5, width: 600, cardWidth: card) == 300 - card / 2)
    }

    @Test func aBarNarrowerThanTheCardCentresIt() {
        #expect(ScrubberPreviewGeometry.originX(fraction: 0, width: 100, cardWidth: 180) == -40)
        #expect(ScrubberPreviewGeometry.originX(fraction: 1, width: 100, cardWidth: 180) == -40)
    }

    @Test func theCardClearsTheGlassByTheGap() {
        // single row: 8 bar padding + (44 - 22) / 2 above the scrubber; two rows: 10; mini: (40 - 22) / 2.
        let single = FlayerSpace.sm + (FlayerMetrics.transportRowHeight - FlayerMetrics.transportScrubberHeight) / 2
        #expect(ScrubberPreviewGeometry.clearance(barInset: single) == 27)
        #expect(ScrubberPreviewGeometry.clearance(barInset: FlayerSpace.control) == 18)
        #expect(ScrubberPreviewGeometry.clearance(barInset: (FlayerMetrics.miniControlRowHeight - FlayerMetrics.transportScrubberHeight) / 2) == 17)
    }
}

/// Hosts the real scrubber and reads the frame it reports in the host's (global) space.
@MainActor
@Suite("Seek-bar preview layout", .serialized)
struct ScrubberPreviewLayoutTests {
    private final class Box { var frame: CGRect? }
    private var windows: [NSWindow] = []

    private func trackFrame(preview: FlayerScrubberPreviewOverride?) throws -> CGRect {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-Scrub-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let coordinator = PlaybackCoordinator(
            configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: coordinator)
        session.model.duration = 3600
        let box = Box()
        let view = ScrubberView(session: session)
            .frame(width: 600, height: FlayerMetrics.transportScrubberHeight)
            .frame(width: 600, height: 240, alignment: .bottom)
            .environment(\.flayerScrubberPreview, preview)
            .onPreferenceChange(FlayerScrubberTrackFrameKey.self) { box.frame = $0 }
            .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true))
            .flayerTextScaleRoot()
            .flayerHostedRoot()
        let host = NSHostingView(rootView: AnyView(view))
        host.frame = NSRect(x: 0, y: 0, width: 600, height: 240)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        window.contentView = nil
        return try #require(box.frame)
    }

    @Test func theTrackStaysWhereItIsWithNoPreviewTheTimeOnlyOrAPicture() throws {
        let none = try trackFrame(preview: nil)
        let timeOnly = try trackFrame(preview: FlayerScrubberPreviewOverride(fraction: 0.35, image: nil))
        let picture = try trackFrame(preview: FlayerScrubberPreviewOverride(fraction: 0.35, image: makeImage()))
        // The 600x240 host bottom-aligns the 22 pt scrubber, so its top is at 240 - 22 in the host's space.
        #expect(none == CGRect(x: 0, y: 218, width: 600, height: FlayerMetrics.transportScrubberHeight))
        #expect(timeOnly == none, "time only: \(timeOnly)")
        #expect(picture == none, "picture: \(picture)")
    }
}
