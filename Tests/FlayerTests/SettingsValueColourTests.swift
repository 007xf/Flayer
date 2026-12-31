import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// The value of a pop-up is a word, so it is white like the others; the film's colour is for switches and sliders.
@Suite("The colour of a setting's value", .serialized)
@MainActor struct SettingsValueColourTests {
    private struct Rows: View {
        let isOn: Bool
        private let items = [(0, "HHHHHHHH"), (1, "NNNNNNNN"), (2, "MMMMMMMM"), (3, "EEEEEEEE")]
        var body: some View {
            Form {
                SettingsPickerRow(title: "A", selection: .constant(0), items: items)
                // Too narrow for its words, so it is a pop-up too.
                SettingsChoiceRow(label: "B", selection: .constant(0), items: items) { Text(verbatim: "B") }
            }
            .formStyle(RoomFormStyle(width: 260, top: 0, fadeEnd: 0))
            .disabled(!isOn)
        }
    }

    /// One outside a form, as in the popovers and the tool windows.
    private struct Loose: View {
        let isOn: Bool
        var body: some View {
            FlayerFittingPicker(label: "C", selection: .constant(0), items: [(0, "HHHHHHHH"), (1, "NNNNNNNN")], menuForm: .compact).menu.disabled(!isOn)
        }
    }

    /// The brightest pixel, and the largest distance between the channels of any pixel.
    private func drawn(_ rows: some View, _ tint: NSColor, size: CGSize = CGSize(width: 260, height: 160)) throws -> (light: Double, colour: Double) {
        // Only the window in front draws the value in the tint.
        let host = NSHostingView(rootView: rows.frame(width: size.width, height: size.height).background(Color(white: 0.1))
            .flayerFamilyRoot(.room).tint(Color(nsColor: tint)).environment(\.colorScheme, .dark).environment(\.controlActiveState, .key))
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        for _ in 0..<6 { host.layoutSubtreeIfNeeded(); _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02)) }
        let picture = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: picture)
        var light = 0.0, colour = 0.0
        for x in 0..<picture.pixelsWide { for y in 0..<picture.pixelsHigh {
            guard let c = picture.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            let channels = [c.redComponent, c.greenComponent, c.blueComponent].map(Double.init)
            light = max(light, channels.min() ?? 0)
            colour = max(colour, (channels.max() ?? 0) - (channels.min() ?? 0))
        } }
        return (light, colour)
    }

    @Test(arguments: [CGFloat(0), 0.33, 0.62]) func theValueIsWhiteWhateverTheFilm(hue: CGFloat) throws {
        let tint = RoomInk(hue: hue, saturation: 0.5, dark: true).tint
        for (name, on, off) in [("in a form", AnyView(Rows(isOn: true)), AnyView(Rows(isOn: false))), ("loose", AnyView(Loose(isOn: true)), AnyView(Loose(isOn: false)))] {
            let on = try drawn(on, tint), off = try drawn(off, tint)
            #expect(on.light > 0.95 && on.colour < 0.06, "\(name): \(on)")
            #expect(off.light > 0.40 && off.colour < 0.06, "\(name): \(off)")
        }
    }

    /// 追更偏好 hangs on a page of the room and takes its tint along, but it stands in the system's colours.
    @Test(arguments: [CGFloat(0), 0.33, 0.62]) func aPopoverInTheSystemsColoursKeepsTheFilmOutOfItsValues(hue: CGFloat) throws {
        let tint = RoomInk(hue: hue, saturation: 0.5, dark: true).tint
        let source = VodFollowPreferencesModel.Source(id: UUID(), name: "HHHH")
        // Without the switch, which has a colour of its own.
        let model = VodFollowPreferencesModel(
            current: VodFollowPreferences(preferredSourceID: source.id, preferredLine: "NNNN", minimumHeight: 1080, allowUpgrade: true),
            showsChoices: true, showsUpgrade: false, sources: [source], lineNames: ["NNNN", "MMMM"], failure: nil)
        let size = CGSize(width: FlayerMetrics.vodFollowPopoverWidth, height: 280)
        let popover = try drawn(VodFollowPreferencesPopover(model: model, apply: { _ in }), tint, size: size)
        #expect(popover.light > 0.7 && popover.colour < 0.06, "\(popover)")
        // A pop-up without the correction does take the film's colour here, so the picture can show it.
        let plain = Picker("D", selection: .constant(0)) { Text(verbatim: "HHHHHHHH").tag(0) }.labelsHidden().pickerStyle(.menu).fixedSize()
        #expect(try drawn(plain, tint).colour > 0.1)
    }
}
