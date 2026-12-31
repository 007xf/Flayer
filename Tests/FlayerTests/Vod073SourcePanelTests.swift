import AppKit
import SwiftUI
import Testing
@testable import Flayer

@MainActor
@Suite("VOD source panel: footer, Return, field errors and measured badges")
struct Vod073SourcePanelTests {
    @MainActor private final class Frames { var values: [String: CGRect] = [:] }

    private func layout(_ host: NSView) {
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            _ = RunLoop.main.run(mode: .default, before: .distantPast)
        }
    }

    private func hosted<V: View, R>(_ content: V, width: CGFloat, height: CGFloat, appearance: NSAppearance.Name? = nil,
                                    inspect: @MainActor (NSView, Frames) throws -> R) rethrows -> R {
        let frames = Frames()
        let root = content.frame(width: width, height: height)
            .coordinateSpace(name: "flayerLayoutProbe")
            .environment(\.flayerLayoutProbe) { key, rect in frames.values[key] = rect }
            .transaction { $0.disablesAnimations = true }
            .flayerTextScaleRoot().flayerHostedRoot()
        let host = NSHostingView(rootView: root)
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        if let appearance { window.appearance = NSAppearance(named: appearance) }
        window.contentView = host
        defer { window.contentView = nil }
        layout(host)
        return try inspect(host, frames)
    }

    @Test func oneReturnOwnerForTheShippedButtonsAndTheEditingField() throws {
        func returnKey(_ timestamp: TimeInterval) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: timestamp,
                                         windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                                         isARepeat: false, keyCode: 36))
        }

        let valid = VodSourceDraft(address: "https://example.invalid")
        let invalid = VodSourceDraft(address: "not an address", name: "alpha")
        let named = VodSourceDraft(name: "alpha")
        let blank = VodSourceDraft(address: " ")
        let cases: [(draft: VodSourceDraft, adds: Bool, allowsDone: Bool, composing: Bool, refused: Bool)] = [
            (valid, true, false, false, false), (valid, true, false, false, true),
            (invalid, false, false, false, false), (named, false, false, false, false), (blank, false, false, false, false),
            (.empty, false, true, false, false),
            (valid, true, false, true, false), (invalid, false, false, true, false), (.empty, false, true, true, false),
        ]
        for test in cases {
            for buttonFirst in [true, false] {
                let state = VodSourceManagerState()
                state.draft = test.draft
                let binding = Binding(get: { state.draft }, set: { state.draft = $0 })
                var event = try returnKey(10)
                let gate = VodSourceReturnGate(currentEvent: { event }, composing: { test.composing })
                var calls: [String] = []
                var actions = VodSourceManagerActions()
                actions.add = {
                    calls.append("add")
                    state.draft = test.refused ? test.draft : .empty
                }
                let sections = VodSourceManagerSections(rows: [], draft: binding, actions: actions, returnGate: gate)
                let footer = { VodSourceManagerSheet.doneButton(draft: { binding.wrappedValue }, returnGate: gate) { calls.append("done") } }

                #expect(footer().prominent)
                #expect(sections.addButton.isDefault == test.adds && footer().isDefault == test.allowsDone)
                let pressDefault = {
                    // Read the live controls again: a successful add might already have cleared the fields.
                    if sections.addButton.isDefault {
                        sections.addButton.action()
                    } else if footer().isDefault {
                        footer().action()
                    }
                }
                if buttonFirst {
                    pressDefault()
                    sections.submitAddFields(acceptsReturn: !test.composing)
                } else {
                    sections.submitAddFields(acceptsReturn: !test.composing)
                    pressDefault()
                }

                if test.composing {
                    #expect(calls.isEmpty && state.draft == test.draft)
                } else if test.adds {
                    #expect(calls == ["add"])
                    #expect(state.draft == (test.refused ? test.draft : .empty))
                    // The next distinct Return is not suppressed by the earlier event.
                    event = try returnKey(20)
                    pressDefault()
                    #expect(calls == ["add", test.refused ? "add" : "done"])
                } else if test.allowsDone {
                    #expect(calls == ["done"] && state.draft == .empty)
                } else {
                    #expect(calls.isEmpty && state.draft.addressVisited)
                    #expect(state.draft.address == test.draft.address && state.draft.name == test.draft.name)
                    if test.draft == invalid { #expect(VodSourceManagerRules.addressIsInvalid(state.draft)) }
                }
            }
        }
    }

    @Test func addressWarningsBelongToTheirOwnInputInAllThreeForms() throws {
        try FlayerL10n.$override.withValue(.zhHans) {
            @MainActor func check<V: View>(_ form: V, _ label: String, visible: Bool = true) throws {
                try hosted(form, width: 520, height: 680) { _, frames in
                    let field = try #require(frames.values["vod.source.field.\(label)"])
                    let warning = frames.values["vod.source.warning.\(label)"]
                    if visible {
                        let rect = try #require(warning)
                        #expect(abs(field.minX - rect.minX) <= 1)
                        #expect(abs(rect.minY - field.maxY - FlayerSpace.xs) <= 1)
                        #expect(rect.height > 0 && rect.maxX <= field.maxX + 1)
                    } else {
                        #expect(warning == nil)
                    }
                }
            }
            var source = VodSourceDraft(address: "not an address")
            source.addressVisited = true
            try check(Form { VodSourceManagerSections(rows: [], draft: .constant(source)) }.formStyle(.grouped), FL("接口地址"))
            let feed = VodFeedDraft(address: source.address, addressVisited: true)
            try check(VodSourceFeedForm(draft: .constant(feed)), FL("列表地址"))
            var imported = VodImportDraft(address: source.address, addressVisited: true)
            try check(VodSourceImportForm(draft: .constant(imported)), FL("配置地址"))
            imported.addressVisited = false
            try check(VodSourceImportForm(draft: .constant(imported)), FL("配置地址"), visible: false)
        }
    }

    @Test func theBusySubscriptionFormDimsTheRenderedAddressLabel() throws {
        try FlayerL10n.$override.withValue(.en) {
            @MainActor func ink(isBusy: Bool) throws -> CGFloat {
                let draft = VodFeedDraft(address: "https://example.invalid", isBusy: isBusy)
                // Tinted system glass empties the whole picture of `cacheDisplay`; the stand-in does not.
                let form = VodSourceFeedForm(draft: .constant(draft)).modifier(VodSourceSheetGround())
                    .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true))
                return try hosted(form, width: 520, height: 480, appearance: .aqua) { host, frames in
                    let label = try #require(frames.values["vod.source.field.label.\(FL("列表地址"))"])
                    let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: image)
                    let sx = CGFloat(image.pixelsWide) / host.bounds.width
                    let sy = CGFloat(image.pixelsHigh) / host.bounds.height
                    let xs = Int(ceil(label.minX * sx))..<Int(floor(label.maxX * sx))
                    let ys = Int(ceil(label.minY * sy))..<Int(floor(label.maxY * sy))
                    // The panel stands on the film's ground in both appearances: its ink is light.
                    var brightest: CGFloat = 0
                    for y in ys {
                        for x in xs {
                            if let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) {
                                brightest = max(brightest, (color.redComponent + color.greenComponent + color.blueComponent) / 3)
                            }
                        }
                    }
                    #expect(brightest > 0.25, "The label must still have visible ink")
                    return brightest
                }
            }

            let ready = try ink(isBusy: false)
            let busy = try ink(isBusy: true)
            #expect(busy < ready - 0.08, "busy address label is dimmer than enabled: \(busy) vs \(ready)")
        }
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews(in: $0) }
    }

    @Test func footerAppearsOnlyWithMoreContentBelowIt() throws {
        func page(_ count: Int) -> VodSourceImportResult {
            VodSourceImportResult(summary: .init(added: 1, existing: 0, hiddenAdult: 0,
                skipped: (0..<count).map { .init(ordinal: $0 + 1, name: nil, reason: .duplicate) }), done: {})
        }
        let key = "vod.source.footer.hairline"
        try hosted(page(0), width: 520, height: 420) { _, frames in
            let title = try #require(frames.values["utility.title"])
            #expect(abs(title.minX - RoomMetrics.toolInset) <= 1)
            #expect((frames.values[key]?.height ?? 0) == 0)
        }
        try hosted(page(24), width: 520, height: 320) { host, frames in
            let top = try #require(frames.values[key])
            #expect(abs(top.height - FlayerMetrics.hairlineWidth) < 0.1 && top.width > 0)
            let scroll = try #require(scrollViews(in: host).first {
                guard let document = $0.documentView else { return false }
                return document.bounds.height > $0.documentVisibleRect.height
            })
            let document = try #require(scroll.documentView)
            let bottom = document.isFlipped ? document.bounds.maxY - scroll.documentVisibleRect.height + scroll.contentInsets.bottom : document.bounds.minY
            scroll.contentView.scroll(to: CGPoint(x: 0, y: bottom))
            scroll.reflectScrolledClipView(scroll.contentView)
            layout(host)
            let end = try #require(frames.values[key])
            #expect(end.height == 0)
        }
    }

    @Test(arguments: [FlayerL10n.Language.de, .fr, .ru])
    func theRealRowKeepsItsNameAndMovesBothMarksToTheAddressFlow(_ language: FlayerL10n.Language) throws {
        try FlayerL10n.$override.withValue(language) {
            let health = VodSourceHealthModel(state: .record(percent: 86, consecutiveFailures: 0, lastFailure: nil, lastFailureAt: nil),
                                              playback: .openFailure)
            let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
            let row = VodSourceRow(id: UUID(), name: "雾港的回声", host: "catalogue.example.invalid", enabled: true, // l10n-ignore
                                   outcome: .failed(.timeout), canMoveUp: false, canMoveDown: false, health: health)
            #expect(row.spokenBadges(now: now) == [VodSourceHealthRules.spoken(health, now: now)])
            typealias Observation = (title: CGRect, address: CGRect, rate: CGRect, fault: CGRect, result: CGRect)
            // The panel over the window and the settings have badges of different widths: each is measured in its own look.
            @MainActor func readRow(_ width: CGFloat, inRoom: Bool = false) throws -> Observation {
                let sections = VodSourceManagerSections(rows: [row], draft: .constant(.empty), now: now)
                let form = Form { Section { sections.sourceRow(row, isFirst: false) } }
                let view = inRoom ? AnyView(form.formStyle(RoomFormStyle()).flayerFamilyRoot(.room)) : AnyView(form.formStyle(.grouped))
                return try hosted(view, width: width, height: 240) { _, frames in
                    let title = try #require(frames.values["vod.source.row.title"])
                    let address = try #require(frames.values["vod.source.row.address"])
                    let rate = try #require(frames.values["vod.source.row.rate"])
                    let fault = try #require(frames.values["vod.source.row.failure"])
                    let result = try #require(frames.values["vod.source.row.outcome"])
                    return (title, address, rate, fault, result)
                }
            }

            let wide = try readRow(820), wideInRoom = try readRow(820, inRoom: true)
            let shipped = try readRow(FlayerMetrics.vodSourceSheetWidth)
            #expect(wide.title.width > 0 && wide.rate.width > 0 && wide.fault.width > 0)
            #expect(abs(shipped.title.width - wide.title.width) <= 1, "The badges do not take space from the name")
            #expect(abs(shipped.rate.width - wide.rate.width) <= 1, "The rate uses its ideal width even at shipping width")
            #expect(shipped.result.width > 0 && shipped.result.height > 0, "The test result is part of the measurement")
            #expect(shipped.address.minY >= shipped.title.maxY - 1)
            #expect(shipped.fault.width > 0)
            for badge in [shipped.rate, shipped.fault] {
                #expect(badge.midY >= shipped.address.midY - 1 && badge.minY >= shipped.title.maxY - 1)
                #expect(badge.maxX <= FlayerMetrics.vodSourceSheetWidth + 1)
            }
            #expect(!shipped.address.intersects(shipped.rate) && !shipped.address.intersects(shipped.fault))
            #expect(!shipped.rate.intersects(shipped.fault))

            // Compare the same overlong name to its full-column rendering without health marks.
            // A hostname is a different font: truncated text advances need not be the column width.
            let f = try PlayerChromeFixture()
            let name = String(repeating: VodFollowSamples.first, count: 16)
            let label = String(repeating: "w", count: 48)
            let url = try #require(URL(string: "https://\(label).\(label).example.invalid"))
            let source = VodSource(name: name, baseURL: url, enabled: true)
            let fixture = VodSourceManagerFixture(sources: [source], states: [source.id: .finished(.timeout)],
                features: .init(vodEnabled: true, health: true), healthModels: [source.id: health], now: now)
            var reference = fixture
            reference.healthModels = [:]

            @MainActor func checkLongName<V: View>(width: CGFloat, height: CGFloat, rateWidth: CGFloat,
                                                  content: (VodSourceManagerFixture) -> V) throws {
                let column = try hosted(content(reference), width: width, height: height) { _, frames in
                    #expect(frames.values["vod.source.row.rate"] == nil && frames.values["vod.source.row.failure"] == nil)
                    let name = try #require(frames.values["vod.source.row.title"])
                    let result = try #require(frames.values["vod.source.row.outcome"])
                    #expect(name.width > 0 && result.width > 0 && result.height > 0)
                    return (name: name, result: result)
                }
                try hosted(content(fixture), width: width, height: height) { _, frames in
                    let title = try #require(frames.values["vod.source.row.title"])
                    let address = try #require(frames.values["vod.source.row.address"])
                    let result = try #require(frames.values["vod.source.row.outcome"])
                    let rate = try #require(frames.values["vod.source.row.rate"])
                    let failure = try #require(frames.values["vod.source.row.failure"])

                    // The control row has the same name, address, and test result in the same
                    // container. Only the health marks differ, so its name defines the full column.
                    #expect(address.width > 0 && result.width > 0 && result.height > 0)
                    #expect(abs(result.minX - column.result.minX) <= 1 && abs(result.width - column.result.width) <= 1)
                    #expect(abs(title.minX - column.name.minX) <= 1 && abs(title.width - column.name.width) <= 1,
                            "Name \(title), badge-free name \(column.name), result \(result) at \(width) pt")
                    #expect(abs(title.minX - address.minX) <= 1 && title.maxX <= result.minX + 1)
                    #expect(rate.width > 0 && abs(rate.width - rateWidth) <= 1)
                    #expect(failure.width > 0)
                    #expect(rate.midY >= address.midY - 1 && failure.midY >= address.midY - 1)
                    #expect(rate.minX >= address.minX - 1 && failure.minX >= address.minX - 1)
                    // The result occupies the name line, not the wrapped rows below the address.
                    #expect(!result.intersects(rate) && !result.intersects(failure))
                    #expect(rate.maxX <= width + 1 && failure.maxX <= width + 1)
                    #expect(!address.intersects(rate) && !address.intersects(failure) && !rate.intersects(failure))
                }
            }

            try PlayerChromeFixture.withIsolatedRender(root: f.folder) {
                try checkLongName(width: FlayerMetrics.vodSourceSheetWidth, height: 620, rateWidth: wideInRoom.rate.width) {
                    VodSourceManagerSheet(session: f.session, focusAddress: false, fixture: $0,
                                          heightOverride: 620, close: {})
                }
                // Use the real settings split view at the NSWindowController's minimum x size.
                // Extra height only keeps the source row inside the hidden host's viewport.
                try checkLongName(width: 720, height: 1900, rateWidth: wide.rate.width) {
                    let settings = FlayerSettingsState(session: f.session)
                    settings.selection = .vod
                    settings.vodFixture = $0
                    return FlayerSettingsRoot(state: settings)
                }
                #expect(!f.session.hasVodLoaded)
            }
        }
    }
}
