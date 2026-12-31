import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// Round 2, settings and browsers lane: R24 (no sidebar toggle), R25 (one action per account row), R26 (media-server posters),
/// R27 (no horizontal rows in the drive browser), R28 (the categories of the settings), R29 (large empty states).
@Suite("Settings and browsers, round 2")
@MainActor
struct FlayerSettingsLaneTests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/Flayer/Flayer")

    private static func source(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    // R25

    @Test func eachAccountStateOffersExactlyTheStatedActions() {
        #expect(AccountRowAction.actions(for: .signedOut) == [.signIn])
        #expect(AccountRowAction.actions(for: .signedIn) == [.signOut])
        #expect(AccountRowAction.actions(for: .hasLoginInfo) == [.signOut])
    }

    @Test func theAccountRowDrawsNoDisabledCapsule() throws {
        let text = try Self.source("Settings/FlayerAccountsPane.swift")
        let row = try #require(text.range(of: "private func accountRow"))
        let end = try #require(text.range(of: "private func openLogin"))
        #expect(!text[row.lowerBound..<end.lowerBound].contains(".disabled("))
    }

    // R24, R28: the settings are a page of the main window, with no split view, window or sidebar material of their own.

    @Test func theSettingsHaveNoWindowOfTheirOwn() throws {
        for file in ["Settings/FlayerSettingsWindow.swift", "Settings/FlayerSettingsPresentation.swift", "Settings/FlayerSettingsSidebar.swift"] {
            let text = try Self.source(file)
            for piece in ["NavigationSplitView", "NSWindow(", "FlayerSidebarBackground", "flayerHostedRoot"] {
                #expect(!text.contains(piece), "\(file): \(piece)")
            }
        }
    }

    // R26

    @Test func mediaServerPostersAreCachedUnderABoundAndDecodedOffTheMainActor() throws {
        let nas = try Self.source("Features/NASBrowserView.swift")
        #expect(nas.contains("let posterCache = PosterImageCache(byteLimit: NASBrowserState.posterByteLimit)"))
        let cache = PosterImageCache(byteLimit: NASBrowserState.posterByteLimit)
        // Over the limit the least recently used pictures go: the count is bounded, not growing with the library.
        let image = NSImage(size: NSSize(width: 1, height: 1))
        let cost = NASBrowserState.posterByteLimit / 4
        for index in 0..<10 { cache.insert(image, cost: cost, for: PosterImageKey(path: "p\(index)", pixelWidth: 264)) }
        #expect(cache.count <= 4 && cache.totalBytes <= NASBrowserState.posterByteLimit)

        #expect(!nas.contains("NSImage(data:"), "no lazy main-thread decode")
        #expect(nas.contains("Task.detached(priority: .utility) { PosterDecoder.decode(data: data"))
        #expect(!nas.contains("@Published private(set) var posters"), "no unbounded dictionary that republishes the grid")
        #expect(nas.contains("@StateObject private var poster = FlayerLocal<NSImage?>(nil)"), "one observable state per tile")
    }

    // R27

    @Test func theDriveBrowserHasNoHorizontalRowWithHiddenIndicators() throws {
        let nas = try Self.source("Features/NASBrowserView.swift")
        #expect(!nas.contains("showsIndicators: false"))
        #expect(nas.contains("ForEach(state.resume) { item in NASPosterCard(item: item, state: state, rest: rest, leave: leave) }"))
        let resume = try #require(nas.range(of: "FlayerSectionHeader(title: FL(\"继续观看\"), count: nil, titleStyle: .title)"))
        #expect(nas[resume.upperBound...].prefix(400).contains("LazyVGrid(columns: posterColumns"), "继续观看 wraps into the grid")
    }

    // R29

    @Test func theDriveBrowsersEmptyPaneAndTheLoadErrorUseTheAdaptiveLargeBlock() throws {
        let nas = try Self.source("Features/NASBrowserView.swift")
        let empty = try #require(nas.range(of: "private struct NASEmptyChoice"))
        #expect(nas[empty.lowerBound...].prefix(900).contains("scale: .adaptive"))
        #expect(try Self.source("Features/LiveBrowserWindow.swift").contains("scale: .adaptive, textMaxWidth"))
        #expect(FlayerEmptyState.isLarge(CGSize(width: 640, height: 508)))
    }
}
