import SwiftUI
import Testing
@testable import Flayer

@Suite("Settings sidebar and About")
@MainActor
struct FlayerSettingsSidebarTests {
    private let pages = FlayerSettingsPage.all

    @Test func arrowKeysMoveAndStopAtTheEnds() {
        let nav = FlayerSettingsSidebarNavigation.self
        #expect(nav.target(from: pages[3], in: pages, move: .next) == pages[4])
        #expect(nav.target(from: pages[3], in: pages, move: .previous) == pages[2])
        #expect(nav.target(from: pages.first, in: pages, move: .previous) == pages.first)
        #expect(nav.target(from: pages.last, in: pages, move: .next) == pages.last)
        #expect(nav.target(from: pages[5], in: pages, move: .first) == pages.first)
        #expect(nav.target(from: pages[5], in: pages, move: .last) == pages.last)
    }

    @Test func movesWorkOnTheSearchResultsAndHandleAHiddenSelection() {
        let nav = FlayerSettingsSidebarNavigation.self
        let shown = FlayerSettingsPage.matching("字幕")
        #expect(shown.count >= 2 && shown.count < pages.count)
        #expect(nav.target(from: .pane(.general), in: shown, move: .next) == shown.first)
        #expect(nav.target(from: .pane(.general), in: shown, move: .previous) == shown.last)
        #expect(nav.target(from: shown[0], in: shown, move: .next) == shown[1])
        #expect(nav.target(from: nil, in: [], move: .next) == nil)
    }

    @Test func keysMapToMoves() {
        let nav = FlayerSettingsSidebarNavigation.self
        #expect(nav.move(for: .upArrow) == .previous && nav.move(for: .downArrow) == .next)
        #expect(nav.move(for: .home) == .first && nav.move(for: .end) == .last)
        #expect(nav.move(for: .leftArrow) == nil)
    }

    @Test func buttonRolesMapToCapsuleStyles() {
        #expect(SettingsButton.style(role: .destructive, prominent: false) == .destructive)
        #expect(SettingsButton.style(role: nil, prominent: true) == .prominent)
        #expect(SettingsButton.style(role: nil, prominent: false) == .secondary)
    }

    @Test func aboutShowsEverythingTheGPLNoticeNeeds() {
        let texts = FlayerAboutView.requiredTexts().joined(separator: "\n")
        #expect(texts.contains("Copyright © 2026 Flayer contributors"))
        #expect(texts.contains("GNU General Public License, version 3 or later"))
        #expect(texts.contains(FlayerLegalDocuments.repositoryURL.absoluteString))
        FlayerL10n.$override.withValue(.en) {
            #expect(FlayerAboutView.requiredTexts().joined().contains("no warranty"))
        }
        #expect(FlayerAboutView.versionLine(info: ["CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "9"]).hasSuffix("1.2.3 (9)"))
        #expect(FlayerLegalDocuments.licenseURL.absoluteString == "https://github.com/007xf/Flayer/blob/main/LICENSE")
    }
}

@Suite("Settings sidebar scroll into view")
@MainActor
struct FlayerSettingsSidebarScrollTests {
    @Test func theSelectedRowIsTheScrollTargetWheneverTheListHasIt() {
        let all = FlayerSettingsPage.matching("")
        for page in all {
            #expect(FlayerSettingsSidebarNavigation.scrollTarget(selection: page, in: all) == page)
        }
        // show(pane:) on the last row, a search that still lists it, and a search that hides it.
        let last = all.last!
        #expect(FlayerSettingsSidebarNavigation.scrollTarget(selection: last, in: [last]) == last)
        #expect(FlayerSettingsSidebarNavigation.scrollTarget(selection: last, in: Array(all.dropLast())) == nil)
        #expect(FlayerSettingsSidebarNavigation.scrollTarget(selection: last, in: []) == nil)
    }

    @Test func extensionsIsListedAndHasARowToScrollTo() {
        let all = FlayerSettingsPage.matching("")
        #expect(all.contains(.pane(.extensions)))
        #expect(FlayerSettingsSidebarNavigation.scrollTarget(selection: .pane(.extensions), in: all) == .pane(.extensions))
    }
}
