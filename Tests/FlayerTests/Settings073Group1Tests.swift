import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// 0.8.0 ui-settings, group 1: action rows, input frames, explanations, the style preview, About, panel footers and keyboard rows.
@Suite("Settings073 group 1: settings pages and tool windows", .serialized)
@MainActor struct Settings073Group1Tests {
    private final class Frames { var all: [String: CGRect] = [:] }

    private func settle(_ host: NSView) {
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
    }

    /// An offscreen host that is never ordered on screen; `frames` holds the layout probes of the mounted view.
    private func hosted<V: View, R>(_ view: V, width: CGFloat, height: CGFloat, scheme: ColorScheme = .light,
                                    inspect: (NSView, Frames) throws -> R) rethrows -> R {
        _ = NSApplication.shared
        let frames = Frames()
        let root = view.frame(width: width, height: height, alignment: .top)
            .coordinateSpace(name: "flayerLayoutProbe")
            .environment(\.flayerLayoutProbe) { name, frame in frames.all[name] = frame }
            .environment(\.flayerTextScale, 1)
            .environment(\.flayerHoverOverride, false)
            .environment(\.colorScheme, scheme)
            // A tinted glass of the system leaves an off-screen picture empty.
            .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true))
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        settle(host)
        return try inspect(host, frames)
    }

    /// A pane with its own preferences file, library and playlist.
    private func withSession<R>(_ body: (FlayerSession) throws -> R) throws -> R {
        let folder = try ArtworkTestSupport.scratchFolder("settings073")
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                             library: library)
        let session = FlayerSession(controller: controller)
        let store = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"))
        store.attach(to: session)
        return try FlayerPreferencesStore.$scopedStore.withValue(store) { try body(session) }
    }

    private func bitmap(_ host: NSView) throws -> NSBitmapImageRep {
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
    }

    private func pixels(_ rep: NSBitmapImageRep, in area: CGRect) -> [(r: CGFloat, g: CGFloat, b: CGFloat)] {
        let sx = CGFloat(rep.pixelsWide) / rep.size.width, sy = CGFloat(rep.pixelsHigh) / rep.size.height
        var result: [(r: CGFloat, g: CGFloat, b: CGFloat)] = []
        for y in max(Int(area.minY * sy), 0)..<min(Int(area.maxY * sy), rep.pixelsHigh) {
            for x in max(Int(area.minX * sx), 0)..<min(Int(area.maxX * sx), rep.pixelsWide) {
                if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) { result.append((c.redComponent, c.greenComponent, c.blueComponent)) }
            }
        }
        return result
    }

    private func expectCentred(_ titles: [String], _ frames: Frames, _ note: String) throws {
        for title in titles {
            let row = try #require(frames.all["settings.actionRow." + title], "\(note): no shared row for \(title)")
            let control = try #require(frames.all["settings.actionRow.control." + title], "\(note): no control in \(title)")
            #expect(abs(control.midY - row.midY) <= 0.5, "\(note) \(title): control \(control) is not centred in \(row)")
            #expect(abs(control.maxX - row.maxX) <= 0.5, "\(note) \(title): control \(control) does not end at the row's edge \(row)")
        }
    }

    // MARK: S3 P10

    @Test func aLongExplanationWrapsBesideTheCentredButton() throws {
        let title = "Library storage", button = "Choose folder"
        let long = String(repeating: "The folder keeps downloaded files until you remove them. ", count: 3)
        let row = FlayerSettingsActionRow(title: title, subtitle: long, value: "256 MB") { SettingsButton(button) {} }
        try hosted(row, width: 560, height: 260) { _, frames in
            try expectCentred([title], frames, "long explanation")
            let whole = try #require(frames.all["settings.actionRow." + title])
            let control = try #require(frames.all["settings.actionRow.control." + title])
            #expect(whole.height > control.height + 10, "the explanation takes several lines: \(whole)")
            #expect(control.minY > whole.minY + 4, "not stacked under the text, not at its top: \(control) in \(whole)")
        }
    }

    @Test func aLongGermanTitleInANarrowRowStacksTheButtonUnderIt() throws {
        let title = "Wiedergabeverlauf und Vorschaubilder der Mediathek", button = "Ordner auswählen"
        let row = FlayerSettingsActionRow(title: title, subtitle: "Kurz.") { SettingsButton(button) {} }
        try hosted(row, width: 300, height: 260) { _, frames in
            let whole = try #require(frames.all["settings.actionRow." + title])
            let control = try #require(frames.all["settings.actionRow.control." + title])
            #expect(control.minY >= whole.midY, "stacked: the button is on its own line, \(control) in \(whole)")
            #expect(control.maxX <= whole.maxX + 0.5 && control.minX >= whole.minX - 0.5)
        }
    }

    @Test func theShippedPanesPutEveryLabelledButtonInTheSharedRow() throws {
        for width in SettingsPaneTestWidths.pages {
        try withSession { session in
            try hosted(LibrarySettingsPane(session: session).settingsPageForm(width: width), width: width, height: 1400) { _, frames in
                try expectCentred([FL("播放历史"), FL("缩略图缓存"), FL("手动归类")], frames, "library")
            }
            try hosted(AdvancedSettingsPane(session: session).settingsPageForm(width: width), width: width, height: 900) { _, frames in
                try expectCentred([FL("导出 / 导入"), FL("位置"), FL("恢复")], frames, "advanced")
            }
            try hosted(ExtensionsSettingsPane(session: session).settingsPageForm(width: width), width: width, height: 1400) { _, frames in
                try expectCentred([FL("搜索在线字幕"), FL("Whisper.cpp / Apple 语音识别"), FL("为本地动画匹配弹幕")], frames, "extensions")
            }
            try hosted(GeneralSettingsPane(session: session).settingsPageForm(width: width), width: width, height: 2000) { _, frames in
                try expectCentred([FL("常见视频与音频格式"), FlayerExternalOpenService.Labels.rememberedSources,
                                   FlayerUpdateChecker.Labels.check, FL("已下载的海报")], frames, "general")
            }
            let display = AccountsPaneDisplay(isEnabled: true, phase: .neverRead, browserSelection: "",
                                              defaultInfo: .init(appName: "Safari", browser: .safari), installed: [.safari],
                                              effectiveBrowser: .safari, rows: AccountsPaneDisplay.rows([:]), now: Date(timeIntervalSince1970: 0))
            try hosted(AccountsSettingsPane(session: session, fixture: display).settingsPageForm(width: width), width: width, height: 1600) { _, frames in
                try expectCentred([FL("读取登录状态"), FL("全部退出"), try #require(display.rows.first).name], frames, "accounts")
            }
        }
        }
    }

    // MARK: The two folder rows beside a shared row (rule D14: their path gives way first)

    @Test func theFolderRowsSitLikeTheSharedRows() throws {
        let path = "~/Movies/Archive/2026/ProjectRecordings/Subfolder/AudioCaptureOutput"
        for width in SettingsPaneTestWidths.pages {
            let rows = Form {
                Section {
                    FlayerSettingsActionRow(title: "A") { SettingsButton("One") {} }
                    FlayerSettingsActionRow(title: "B") { SettingsButton("Two") {} }
                }
                Section {
                    FlayerSettingsActionRow(title: "C") { SettingsButton("Three") {} }
                    CaptureLocationRow(path: path, choose: {}, open: {})
                    FlayerSettingsActionRow(title: "D") { SettingsButton("Four") {} }
                }
            }.settingsPageForm(width: width)
            try hosted(rows, width: width, height: 500) { _, frames in
                let a = try #require(frames.all["settings.actionRow.A"]), b = try #require(frames.all["settings.actionRow.B"])
                let c = try #require(frames.all["settings.actionRow.C"]), d = try #require(frames.all["settings.actionRow.D"])
                let label = try #require(frames.all["capture.label"]), shown = try #require(frames.all["capture.path"])
                let choose = try #require(frames.all["capture.choose"])
                #expect(abs(label.midY - choose.midY) <= 0.5 && abs(shown.midY - choose.midY) <= 0.5,
                        "\(width): label \(label.midY), path \(shown.midY), button \(choose.midY)")
                let shared = b.minY - a.maxY
                #expect(abs((choose.minY - c.maxY) - shared) <= 0.5 && abs((d.minY - choose.maxY) - shared) <= 0.5,
                        "\(width): above \(choose.minY - c.maxY), below \(d.minY - choose.maxY), between shared rows \(shared)")
            }
        }
    }

    @Test func theDownloadFolderRowSitsLikeTheSharedRows() throws {
        try withSession { session in
            for width in SettingsPaneTestWidths.pages {
                let form = Form {
                    Section {
                        FlayerSettingsActionRow(title: "A") { SettingsButton("One") {} }
                        FlayerSettingsActionRow(title: "B") { SettingsButton("Two") {} }
                    }
                    HandoffSettingsSection(session: session)
                }.settingsPageForm(width: width)
                    .environment(\.handoffSettingsInputs, HandoffSettingsInputs(applications: [], cloudApplicationName: nil, automaticPrefersCloud: false))
                    .background(Color.black)
                try hosted(form, width: width, height: 700) { host, frames in
                    let a = try #require(frames.all["settings.actionRow.A"]), b = try #require(frames.all["settings.actionRow.B"])
                    let label = try #require(frames.all["handoff.folder.label"]), shown = try #require(frames.all["handoff.folder.path"])
                    let choose = try #require(frames.all["handoff.folder.choose"])
                    #expect(abs(label.midY - choose.midY) <= 0.5 && abs(shown.midY - choose.midY) <= 0.5,
                            "\(width): label \(label.midY), path \(shown.midY), button \(choose.midY)")
                    // The space to the hairlines above and below, against the same space of the first shared row.
                    let lines = try hairlines(host, x: label.minX + 2)
                    let shared = (b.minY - a.maxY) / 2
                    let above = try #require(lines.last { $0 < choose.minY }), below = try #require(lines.first { $0 > choose.maxY })
                    #expect(abs((choose.minY - above) - shared) <= 1 && abs((below - choose.maxY) - shared) <= 1,
                            "\(width): above \(choose.minY - above), below \(below - choose.maxY), a shared row has \(shared); lines \(lines)")
                }
            }
        }
    }

    /// The heights of the thin horizontal rules crossing the column at `x`: pixels lighter than those a little above and below.
    private func hairlines(_ host: NSView, x: CGFloat) throws -> [CGFloat] {
        let rep = try bitmap(host)
        let scale = CGFloat(rep.pixelsHigh) / rep.size.height
        let column = pixels(rep, in: CGRect(x: x, y: 0, width: 1 / scale, height: rep.size.height)).map { ($0.r + $0.g + $0.b) / 3 }
        let reach = Int(2 * scale)
        var found: [CGFloat] = []
        for y in reach..<max(column.count - reach, reach) {
            let here = column[y]
            guard here - column[y - reach] > 0.02, here - column[y + reach] > 0.02 else { continue }
            let at = CGFloat(y) / scale
            if found.last.map({ at - $0 > 2 }) ?? true { found.append(at) }
        }
        return found
    }

    // MARK: S4

    @Test func singleLineInputsAreFramedAndLeadingInChineseToo() throws {
        func fields(_ view: NSView) -> [NSTextField] {
            ((view as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? []) + view.subviews.flatMap(fields)
        }
        func check(_ host: NSView, atLeast: Int, _ name: String) throws {
            let rep = try bitmap(host)
            let found = fields(host)
            #expect(found.count >= atLeast, "\(name): \(found.count) editable fields")
            for field in found {
                // The plate of the page, a little lighter than the ground: inside it left of the text, and above it.
                let box = field.convert(field.bounds, to: host)
                func light(_ x: CGFloat, _ y: CGFloat) -> CGFloat {
                    let found = pixels(rep, in: CGRect(x: x, y: y, width: 2, height: 2))
                    return found.reduce(0) { $0 + $1.r + $1.g + $1.b } / CGFloat(max(found.count, 1) * 3)
                }
                let plate = light(box.minX - 6, box.midY), ground = light(box.minX + 8, box.midY - RoomFormMetrics.fieldHeight / 2 - 4)
                #expect(plate - ground > 0.03, "\(name): a field without a plate, \(field.placeholderString ?? ""), \(plate) on \(ground)")
                #expect(field.alignment == .left || field.alignment == .natural, "\(name): alignment \(field.alignment.rawValue), \(field.placeholderString ?? "")")
            }
        }
        try FlayerL10n.$override.withValue(.zhHans) {
            try withSession { session in
                try hosted(SubtitleSettingsPane(session: session).settingsPageForm(width: 600).background(Color.black), width: 600, height: 2200) { host, _ in
                    try check(host, atLeast: 2, "subtitles")
                }
                try hosted(Form { OnlineSubtitleSettingsSection(snapshot: .init(hasKey: false), bundledSubtitleKey: false) }.settingsPageForm(width: 600).background(Color.black),
                       width: 600, height: 700) { host, _ in try check(host, atLeast: 3, "OpenSubtitles") }
                var source = "", target = ""
                let add = SettingsGlossaryAddRow(source: Binding(get: { source }, set: { source = $0 }),
                                                 target: Binding(get: { target }, set: { target = $0 }), add: {})
                try hosted(Form { add }.settingsPageForm(width: 600).background(Color.black), width: 600, height: 200) { host, _ in try check(host, atLeast: 2, "glossary") }
            }
        }
    }

    // MARK: S10

    @Test func explanationsStandUnderTheirControlAndGroupNotesUnderTheirCard() throws {
        try withSession { session in
            func inside(_ frames: Frames, _ id: String, _ width: CGFloat) throws {
                let frame = try #require(frames.all[id], "\(id) is not on the page")
                #expect(frame.width > 0 && frame.height > 0 && frame.maxX <= width, "\(id): \(frame)")
            }
            for width in SettingsPaneTestWidths.pages {
            try hosted(EngineSettingsPane(session: session).settingsPageForm(width: width), width: width, height: 1600) { _, frames in
                try inside(frames, "settings.explanation." + FL("默认内核"), width)
                try inside(frames, "settings.explanation.engine.hardware", width)
                try inside(frames, "settings.footer.engine.shaders", width)
            }
            try hosted(AudioSettingsPane(session: session).settingsPageForm(width: width), width: width, height: 2200) { _, frames in
                for id in ["explanation.audio.surround", "explanation.audio.spatial", "footer.audio.effects", "footer.audio.processing"] {
                    try inside(frames, "settings." + id, width)
                }
            }
            try hosted(SubtitleSettingsPane(session: session).settingsPageForm(width: width), width: width, height: 2600) { _, frames in
                try inside(frames, "settings.footer.subtitles.auto", width)
                try inside(frames, "settings.footer.subtitles.online", width)
            }
            try hosted(InputSettingsPane(session: session).settingsPageForm(width: width), width: width, height: 800) { _, frames in
                try inside(frames, "settings.explanation.input.hold", width)
                try inside(frames, "settings.footer.input.keys", width)
                try inside(frames, "settings.footer.input.mouse", width)
            }
            }
        }
    }

    @Test func anExplanationStartsUnderItsTitleAndAGroupNoteUnderTheLastRow() throws {
        try withSession { session in
            FlayerPreferencesStore.shared.value.audio.equalizerEnabled = true
            try hosted(AudioSettingsPane(session: session).settingsPageForm(width: 600), width: 600, height: 2200) { _, frames in
                let title = try #require(frames.all["settings.title.audio.surround"])
                let explanation = try #require(frames.all["settings.explanation.audio.surround"])
                #expect(explanation.minY >= title.maxY - 0.5 && abs(explanation.minX - title.minX) <= 0.5, "\(explanation) under \(title)")
                let row = try #require(frames.all["settings.actionRow." + FL("均衡器频段")])
                let note = try #require(frames.all["settings.footer.audio.effects"])
                #expect(note.minY >= row.maxY, "the group note \(note) is below the last row \(row) of its card")
            }
        }
    }

    /// The switches, the mouse and the list of commands scroll as one form: the list begins under the last footer.
    @Test func theListOfCommandsFollowsTheSwitchesInOneForm() throws {
        for language in [FlayerL10n.Language.zhHans, .de] {
            try FlayerL10n.$override.withValue(language) {
                try withSession { session in
                    try hosted(InputSettingsPane(session: session).formStyle(RoomFormStyle(width: 680)), width: 680, height: 1400) { _, frames in
                        let keys = try #require(frames.all["settings.footer.input.keys"]), mouse = try #require(frames.all["settings.footer.input.mouse"])
                        let first = try #require(frames.all.filter { $0.key.hasPrefix("input.rowMenu.") }.map(\.value.minY).min())
                        #expect(keys.maxY < mouse.minY && mouse.maxY < first, "\(language.rawValue): \(keys), \(mouse), first command \(first)")
                    }
                }
            }
        }
    }

    // MARK: VoiceOver

    /// The first value of a type inside a composed view, through its stored properties (an `AnyView` included).
    private func composed<T>(_ type: T.Type, in value: Any, depth: Int = 0) -> T? {
        if let found = value as? T { return found }
        let shape = Mirror(reflecting: value)
        // Views are values; of the classes only the box of an `AnyView` is entered, never a store or a model.
        guard depth < 24, shape.displayStyle != .class || String(describing: shape.subjectType).hasPrefix("AnyViewStorage") else { return nil }
        for child in shape.children {
            if let found = composed(type, in: child.value, depth: depth + 1) { return found }
        }
        return nil
    }

    /// A headless host vends no accessibility nodes, so this reads what the shipped section composes: its equalizer row asks the help
    /// label to leave the title unspoken (the row's container names it), and only the title's own text changes with that request.
    @Test func theEqualizerRowsHelpLabelLeavesTheTitleToTheRow() throws {
        try withSession { _ in
            let store = FlayerPreferencesStore.shared
            store.value.audio.equalizerEnabled = true
            let label = try #require(composed(SettingsHelpLabel.self, in: AudioEffectsSettingsSection(store: store).body),
                                     "no help label in the equalizer row")
            #expect(label.title == FL("均衡器频段"))
            let asks = Mirror(reflecting: label).children.first { $0.label == "hidesSpokenTitle" }?.value as? Bool
            #expect(asks == true, "the title is spoken by the row and again by its label")
            func written(_ value: Any) -> String {
                var text = ""
                dump(value, to: &text)
                return text.replacingOccurrences(of: "0x[0-9a-f]+", with: "", options: .regularExpression)
            }
            var spoken = label
            spoken.hidesSpokenTitle = false
            #expect(written(label.body) != written(spoken.body), "the request changes nothing in the label")
            #expect(composed(SettingsHelpButton.self, in: label.body) != nil)
        }
    }

    // MARK: S14

    @Test func theSubtitlePreviewIsClippedAndFramed() throws {
        let preview = SubtitleStylePreview(style: FlayerSubtitleStyle())
            .frame(width: 300, height: FlayerMetrics.subtitlePreviewHeight)
            .padding(10)
            .background(Color(red: 1, green: 0, blue: 0))
        try hosted(preview, width: 320, height: FlayerMetrics.subtitlePreviewHeight + 20) { host, _ in
            let rep = try bitmap(host)
            @MainActor func pixel(_ x: CGFloat, _ y: CGFloat) throws -> (r: CGFloat, g: CGFloat, b: CGFloat) {
                try #require(pixels(rep, in: CGRect(x: x, y: y, width: 1, height: 1)).first)
            }
            let around = try pixel(2, 2), corner = try pixel(10, 10)
            #expect(abs(corner.r - around.r) < 0.05 && abs(corner.g - around.g) < 0.08, "the corner is cut away: \(corner), around it \(around)")
            let edge = try pixel(160, 10), below = try pixel(160, 12)
            #expect(abs((edge.r + edge.g + edge.b) - (below.r + below.g + below.b)) > 0.03, "a hairline on the top edge: \(edge) against \(below)")
        }
    }

    // MARK: M5, G25

    @Test func theUpdateButtonOfTheAboutWindowIsAsHighAsTheOthers() {
        let row = FlayerUpdateAboutRow(model: FlayerUpdateStatusModel(runningVersion: "0.8.0"))
        let host = NSHostingView(rootView: row.environment(\.flayerTextScale, 1))
        #expect(host.fittingSize.height == 34, "\(host.fittingSize)")
    }

    @Test func theButtonForTheReleasePageIsThirtyFourHighToo() throws {
        let page = try #require(URL(string: "https://github.com/007xf/Flayer/releases/tag/v0.3.2"))
        let release = try #require(FlayerUpdateChecker.Release(version: "v0.3.2", pageURL: page, publishedAt: Date(timeIntervalSince1970: 0), notes: ""))
        let model = FlayerUpdateStatusModel(phase: .finished(.newerAvailable(release)), runningVersion: "0.3.1")
        let host = NSHostingView(rootView: FlayerUpdateAboutRow(model: model).environment(\.flayerTextScale, 1).fixedSize())
        // The check button, the gap, and the line of the result with the page's button beside it.
        #expect(host.fittingSize.height == 34 + FlayerSpace.sm + 34, "\(host.fittingSize)")
    }

    @Test func theAboutWindowDrawsItsLinkInTheSystemLinkColour() throws {
        // The About window is of the room: the link stands on its dark ground, in the dark variant of the system's link colour.
        // Its buttons are tinted system glass, which leaves an offscreen picture empty: the stand-in glass is drawn instead.
        let about = RoomToolWindow(stage: nil) { FlayerAboutView() }
            .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true))
        try hosted(about, width: FlayerMetrics.aboutWidth, height: 640, scheme: .dark) { host, _ in
            var link: NSColor?, accent: NSColor?
            try #require(NSAppearance(named: .darkAqua)).performAsCurrentDrawingAppearance {
                link = NSColor.linkColor.usingColorSpace(.sRGB)
                accent = NSColor.controlAccentColor.usingColorSpace(.sRGB)
            }
            let l = try #require(link), a = try #require(accent)
            let rep = try bitmap(host)
            let background = try #require(pixels(rep, in: CGRect(x: 2, y: 2, width: 1, height: 1)).first)
            try #require(pixels(rep, in: host.bounds).contains { $0.r > 0.8 }, "the picture of the About window is empty")
            // Anti-aliased ink is a mix of the glyph colour and the background: the ratios of the channel rises keep the colour.
            let blue = pixels(rep, in: host.bounds).filter { $0.b - $0.r > 0.35 && $0.b - background.b > 0.4 }
            try #require(blue.count > 3, "no blue ink in the About window")
            func median(_ values: [CGFloat]) -> CGFloat { values.sorted()[values.count / 2] }
            let green = median(blue.map { ($0.g - background.g) / ($0.b - background.b) })
            let redness = median(blue.map { ($0.r - background.r) / ($0.b - background.b) })
            func distance(_ c: NSColor) -> CGFloat {
                let db = c.blueComponent - background.b
                return abs((c.greenComponent - background.g) / db - green) + abs((c.redComponent - background.r) / db - redness)
            }
            #expect(distance(l) < distance(a), "ratios \(green), \(redness): link \(distance(l)), accent \(distance(a))")
        }
    }

    // MARK: Panel footers

    @Test func theRulesFooterHasTheHorizontalInsetOfTheTitle() throws {
        // The rules are a tool window of the room: the footer is measured against the title that stands above it on the same page.
        let page = UtilityPanelPage(title: "Rules", inRoom: true) { Text(verbatim: "One rule") } footer: {
            VodHLSRulesFooter { SettingsButton("Done") {} }
        }
        try hosted(page, width: 480, height: 420) { _, frames in
            let title = try #require(frames.all["utility.title"]), content = try #require(frames.all["utility.footer.content"])
            #expect(abs(content.minX - title.minX) <= 0.5, "title \(title), footer \(content)")
            #expect(abs(480 - content.maxX - title.minX) <= 0.5, "title \(title), footer \(content)")
            #expect(abs(title.minX - RoomMetrics.toolInset) <= 0.5, "\(title)")
        }
    }

    // MARK: Values in tool windows

    @Test func toolWindowValuesUseTheSecondaryInk() throws {
        // Tool windows write white on the room's dark ground: the most solid ink is the brightest.
        func brightest(_ host: NSView, _ area: CGRect) throws -> CGFloat {
            try #require(pixels(try bitmap(host), in: area).map { ($0.r + $0.g + $0.b) / 3 }.max())
        }
        let title = FL("剧名")
        func swatch(_ ink: FlayerToken) throws -> CGFloat {
            let words = RoomToolWindow(stage: nil) { Text(verbatim: "雾港的回声").foregroundStyle(ink).frame(width: 120, height: 30) }
            return try hosted(words, width: 120, height: 30) { host, _ in try brightest(host, host.bounds) }
        }
        let secondary = try swatch(FlayerPalette.textSecondary), primary = try swatch(FlayerPalette.textPrimary)
        try #require(primary - secondary > 0.04, "primary \(primary), secondary \(secondary)")
        let window = RoomToolWindow(stage: nil) { EpisodePatternsView(data: EpisodePatternsFixture.data()) }
            .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true))
        try hosted(window, width: 640, height: 900) { host, frames in
            let value = try #require(frames.all["utility.value." + title], "the series title is not a tool-window value row")
            let ink = try brightest(host, value)
            #expect(abs(ink - secondary) < 0.03, "value ink \(ink), secondary \(secondary)")
        }
    }

    // MARK: G24

    /// The pane is hosted under a strong tint: a borderless menu takes it over its label.
    @Test func theKeyboardRowsMenuIsThePlainEllipsisWithoutAColour() throws {
        for scheme in [ColorScheme.light, .dark] {
            try withSession { session in
                let pane = InputSettingsPane(session: session).formStyle(RoomFormStyle(width: 680)).tint(FlayerPalette.accent)
                    .background(Color(nsColor: .windowBackgroundColor))
                try hosted(pane, width: 680, height: 900, scheme: scheme) { host, frames in
                    let rep = try bitmap(host)
                    let menus = frames.all.filter { $0.key.hasPrefix("input.rowMenu.") && $0.value.minY > 0 && $0.value.maxY < 900 }
                    try #require(!menus.isEmpty)
                    let sx = CGFloat(rep.pixelsWide) / rep.size.width, sy = CGFloat(rep.pixelsHigh) / rep.size.height
                    for (key, frame) in menus.prefix(3) {
                        let background = try #require(pixels(rep, in: CGRect(x: frame.minX, y: frame.minY, width: 1 / sx, height: 1 / sy)).first)
                        func distance(_ a: (r: CGFloat, g: CGFloat, b: CGFloat), _ b: (r: CGFloat, g: CGFloat, b: CGFloat)) -> CGFloat {
                            max(abs(a.r - b.r), abs(a.g - b.g), abs(a.b - b.b))
                        }
                        var inked: [Int] = [], coloured = 0, ink = background
                        for y in max(Int(frame.minY * sy), 0)..<min(Int(frame.maxY * sy), rep.pixelsHigh) {
                            let line = pixels(rep, in: CGRect(x: frame.minX, y: CGFloat(y) / sy, width: frame.width, height: 1 / sy))
                            if line.contains(where: { distance($0, background) > 0.15 }) { inked.append(y) }
                            coloured += line.filter { max($0.r, $0.g, $0.b) - min($0.r, $0.g, $0.b) > 0.25 }.count
                            for pixel in line where distance(pixel, background) > distance(ink, background) { ink = pixel }
                        }
                        try #require(!inked.isEmpty, "\(key) \(scheme): no ink")
                        // Three dots are a few points high; a symbol with a circle around them is as high as the button.
                        let height = CGFloat(inked.last! - inked.first! + 1) / sy
                        #expect(height <= 6, "\(key) \(scheme): the symbol is \(height) high")
                        #expect(coloured == 0, "\(key) \(scheme): \(coloured) coloured pixels")
                        // The most solid ink of the dots against the secondary colour painted over the same background.
                        let card = Color(.sRGB, red: background.r, green: background.g, blue: background.b)
                        let swatch = Rectangle().fill(FlayerPalette.textSecondary).background(card)
                        let grey = try hosted(swatch, width: 20, height: 20, scheme: scheme) { host, _ in
                            try #require(pixels(try bitmap(host), in: CGRect(x: 10, y: 10, width: 1, height: 1)).first)
                        }
                        #expect(distance(ink, grey) < 0.1, "\(key) \(scheme): ink \(ink), secondary \(grey), background \(background)")
                    }
                }
            }
        }
    }

    @Test func openAIModelControlsAndNarrowSmartPlaylistMenuHaveNoAccentTint() throws {
        func checkNoSaturation(_ rep: NSBitmapImageRep, frame: CGRect, label: String, scheme: ColorScheme) throws {
            let sx = CGFloat(rep.pixelsWide) / rep.size.width, sy = CGFloat(rep.pixelsHigh) / rep.size.height
            let background = try #require(pixels(rep, in: CGRect(x: frame.minX, y: frame.minY, width: 1 / sx, height: 1 / sy)).first)
            func distance(_ a: (r: CGFloat, g: CGFloat, b: CGFloat), _ b: (r: CGFloat, g: CGFloat, b: CGFloat)) -> CGFloat {
                max(abs(a.r - b.r), abs(a.g - b.g), abs(a.b - b.b))
            }
            var hasInk = false, coloured = 0
            for y in max(Int(frame.minY * sy), 0)..<min(Int(frame.maxY * sy), rep.pixelsHigh) {
                let line = pixels(rep, in: CGRect(x: frame.minX, y: CGFloat(y) / sy, width: frame.width, height: 1 / sy))
                if line.contains(where: { distance($0, background) > 0.12 }) { hasInk = true }
                coloured += line.filter { max($0.r, $0.g, $0.b) - min($0.r, $0.g, $0.b) > 0.20 }.count
            }
            #expect(hasInk, "\(label) \(scheme): no ink in \(frame)")
            #expect(coloured == 0, "\(label) \(scheme): \(coloured) saturated pixels in \(frame)")
        }

        for scheme in [ColorScheme.light, .dark] {
            try withSession { session in
                let model = OpenAICompatibleSettingsModel(
                    persists: false,
                    baseURL: "https://models.example.invalid/v1",
                    model: "example-large",
                    preset: "custom",
                    keyStored: true,
                    modelList: .loaded(["example-large", "example-small"])
                )
                let form = Form {
                    OpenAICompatibleSettingsSection(session: session, model: model)
                }
                .settingsPageForm(width: 600)
                .tint(FlayerPalette.accent)
                // The page is dark in both appearances of the system.
                .background(Color.black)
                try hosted(form, width: 640, height: 560, scheme: scheme) { host, frames in
                    let rep = try bitmap(host)
                    for key in ["openai.modelMenu", "openai.refreshModels"] {
                        let frame = try #require(frames.all[key], "\(key) \(scheme) missing")
                        try checkNoSaturation(rep, frame: frame, label: key, scheme: scheme)
                    }
                }
            }

            // White text on the room's ground in both appearances, inside the tool window's own frame.
            let narrowView = RoomToolWindow(stage: nil) { SmartPlaylistWindowView(data: SmartPlaylistWindowFixture.results) }
                .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true))
            try hosted(narrowView, width: 500, height: 480, scheme: scheme) { host, frames in
                let rep = try bitmap(host)
                let frame = try #require(frames.all["smartPlaylist.narrowMenu"], "narrowMenu \(scheme) missing")
                try checkNoSaturation(rep, frame: frame, label: "smartPlaylist.narrowMenu", scheme: scheme)
            }
        }
    }

    // MARK: The fields of the source manager and of the subtitle page, in the settings window

    private func editableFields(_ view: NSView) -> [NSTextField] {
        ((view as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? []) + view.subviews.flatMap(editableFields)
    }

    private func field(_ prompt: String, in host: NSView) throws -> NSTextField {
        try #require(editableFields(host).first { ($0.placeholderString ?? $0.placeholderAttributedString?.string) == prompt },
                     "no field with the placeholder \(prompt)")
    }

    /// The page as wide as it gets without the sidebar beside it: the column takes its width for the language and the rows have the rest.
    @Test(arguments: FlayerL10n.Language.allCases)
    func thePlaceholdersOfTheTwoAddFieldsAreWholeInTheSettingsWindow(_ language: FlayerL10n.Language) throws {
        try FlayerL10n.$override.withValue(language) {
            try withSession { session in
                let state = FlayerSettingsState(session: session)
                state.selection = .vod
                state.vodFixture = VodSourceManagerFixture(sources: [], vodEnabled: true)
                try hosted(FlayerSettingsRoot(state: state), width: 860, height: 2400) { host, _ in
                    for (label, prompt) in VodSourceManagerSections.addFields {
                        let shown = try field(prompt, in: host)
                        let whole = NSTextField(string: prompt)
                        whole.font = shown.font
                        whole.isBezeled = true
                        whole.bezelStyle = shown.bezelStyle
                        let needed = try #require(whole.cell).cellSize.width
                        #expect(needed <= shown.frame.width, "\(language.rawValue) \(label): \(prompt) needs \(needed), the field is \(shown.frame.width)")
                    }
                }
            }
        }
    }

    @Test(arguments: [FlayerL10n.Language.de, .fr, .ru, .zhHans])
    func theTwoSubtitleLanguageFieldsStartAtOneXAndHaveOneWidth(_ language: FlayerL10n.Language) throws {
        try FlayerL10n.$override.withValue(language) {
            try withSession { session in
                for width in SettingsPaneTestWidths.pages {
                try hosted(SubtitleSettingsPane(session: session).settingsPageForm(width: width), width: width, height: 2200) { host, _ in
                    let frames = try ["zh, chi, en", FL("ja, jpn（留空保持文件默认）")].map { prompt in
                        let shown = try field(prompt, in: host)
                        return shown.convert(shown.bounds, to: host)
                    }
                    let subtitle = frames[0], audio = frames[1]
                    // At the least width of the page only the Chinese labels leave their fields room beside them, and the Russian ones never do.
                    if language == .zhHans || (language != .ru && width > 500) { #expect(subtitle.minX > 90 && audio.minX > 90, "\(language.rawValue) \(width): beside their labels, \(frames)") }
                    #expect(abs(subtitle.minX - audio.minX) <= 0.5 && abs(subtitle.width - audio.width) <= 0.5, "\(language.rawValue): \(frames)")
                }
                }
            }
        }
    }

    @Test func theClearingButtonsAreDestructive() throws {
        func redInk(_ host: NSView, _ area: CGRect) throws -> Int {
            pixels(try bitmap(host), in: area).filter { $0.r > 0.6 && $0.r - $0.g > 0.3 && $0.r - $0.b > 0.25 }.count
        }
        try withSession { session in
            try hosted(LibrarySettingsPane(session: session).settingsPageForm(width: 600), width: 600, height: 1400) { host, frames in
                for title in [FL("播放历史"), FL("手动归类")] {
                    let control = try #require(frames.all["settings.actionRow.control." + title])
                    #expect(try redInk(host, control) > 10, "\(title): the clearing button is drawn as destructive")
                }
                let cache = try #require(frames.all["settings.actionRow.control." + FL("缩略图缓存")])
                #expect(try redInk(host, cache) == 0, "the cache button stays neutral")
            }
        }
        let now = Date(timeIntervalSince1970: 0)
        for login in [true, false] {
            let states: [String: AccountsPaneDisplay.RowState] = login ? ["youtube": .signedIn] : [:]
            let display = AccountsPaneDisplay(isEnabled: true, phase: .neverRead, browserSelection: "",
                                              defaultInfo: .init(appName: "Safari", browser: .safari), installed: [.safari],
                                              effectiveBrowser: .safari, rows: AccountsPaneDisplay.rows(states), now: now)
            #expect(display.hasAnyLogin == login)
            try withSession { session in
                try hosted(AccountsSettingsPane(session: session, fixture: display).settingsPageForm(width: 600), width: 600, height: 1600) { host, frames in
                    let control = try #require(frames.all["settings.actionRow.control." + FL("全部退出")])
                    let red = try redInk(host, control)
                    #expect(login ? red > 10 : red == 0, "login \(login): red pixels \(red); disabled without a login")
                }
            }
        }
        let toolbar = InputPaneToolbar(query: .constant(""), onlyBound: .constant(false), customCount: 0, restoreKeysEnabled: true,
                                       onRestoreAll: {}, onRestoreKeys: {})
        try hosted(toolbar, width: 720, height: 60) { host, _ in
            let red = try redInk(host, host.bounds)
            #expect(red > 10, "重置键盘设置… is destructive")
        }
    }
}
