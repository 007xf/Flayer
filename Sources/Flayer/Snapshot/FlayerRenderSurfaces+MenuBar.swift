import AppKit
import SwiftUI

/// Pictures for the menu-bar item. A real menu bar and its menu cannot be photographed offscreen, so these are honest stand-ins:
/// the glyph (the real template image) on a light and a dark strip, and the menu model drawn as a plain list. The surface names
/// carry "standin" where the picture is not the system's own drawing.
extension FlayerRenderSurfaces {
    private static let menuBarGlyphSize = CGSize(width: 760, height: 262)
    private static let menuBarMenuWidth: CGFloat = 340

    private static func menuModel(_ input: FlayerStatusMenuModel.Input) -> FlayerStatusMenuModel { FlayerStatusMenuModel.make(input) }

    /// The file names of the recent items in the menu. The latin mode (`--sample-text latin`) gives the Chinese one and the one of a real film an invented English name.
    static var menuRecentNames: [String] {
        FlayerRenderSampleText.pick(["Interstellar.2014.2160p.UHD.mkv", "海边的猫 第 03 集.mp4"],  // l10n-ignore: a file name
                                    latin: ["Silent Orbit.2014.2160p.UHD.mkv", "The Cat by the Sea S01E03.mp4"]) + [
            "Earth Pulse S02E01 The Deep Ocean Currents of the North Atlantic.mkv",
            "Night Piano Radio", "Travel Vlog 2026-10.mov",
            "A sixth item that is cut off",
        ]
    }

    private static var menuRecents: [FlayerStatusMenuModel.RecentEntry] {
        menuRecentNames.map { .init(url: URL(fileURLWithPath: "/Volumes/Media/\($0)"), title: $0) }
    }

    private static func menuSurface(_ name: String, note: String, input: FlayerStatusMenuModel.Input) -> FlayerRenderSurface {
        let model = menuModel(input)
        let size = CGSize(width: menuBarMenuWidth, height: FlayerMenuBarMenuStandIn.height(of: model))
        return .init(name: name, group: "menubar", size: size) { env in
            env.fixture.apply(.playing)
            var built = FlayerRenderBuilt(view: env.host(FlayerMenuBarMenuStandIn(model: model)))
            built.size = size
            built.notes.append("Stand-in: the menu model drawn as a plain list. The real menu is an NSMenu drawn by the system; its row order, texts and enabled states come from the same model.")
            built.notes.append(note)
            return built
        }
    }

    static let menuBar: [FlayerRenderSurface] = [
        .init(name: "menubar-glyph", group: "menubar", size: menuBarGlyphSize) { env in
            env.fixture.apply(.playing)
            var built = FlayerRenderBuilt(view: env.host(FlayerMenuBarGlyphStandIn()))
            built.size = menuBarGlyphSize
            built.notes.append("The real glyph image (template, 18 pt) at true size beside three SF Symbols of the same ink (wifi, battery.75, magnifyingglass), in the pressed state, and enlarged. The strip follows the appearance of the run (light run: light strip and black ink, dark run: dark strip and white ink), so the light and the dark picture differ; the language does not change it. The strips and the pressed highlight are stand-ins; the system tints a template image itself, here a fixed black or white does it.")
            return built
        },
        menuSurface("menubar-menu-standin-idle", note: "Nothing open: the disabled line, then the recent items (the sixth item is not shown).",
                    input: .init(media: nil, recents: menuRecents)),
        menuSurface("menubar-menu-standin-video", note: "A video playing: title, position and length, pause, previous (off), next, recent items.",
                    input: .init(media: .init(title: FlayerRenderSampleText.pick("Interstellar.2014.2160p.UHD.BluRay.REMUX.HDR.HEVC.Atmos.TrueHD.7.1.x265.mkv", latin: "Silent.Orbit.2014.2160p.UHD.BluRay.REMUX.HDR.HEVC.Atmos.TrueHD.7.1.x265.mkv"), isLive: false, position: 2538, duration: 10143),
                                 isPlaying: true, previousEnabled: false, nextEnabled: true, recents: menuRecents)),
        menuSurface("menubar-menu-standin-live", note: "A live stream: the live prefix and the elapsed time.",
                    input: .init(media: .init(title: "Night Piano Radio: Classical and Jazz", isLive: true, position: 3731, duration: nil),
                                 isPlaying: true, recents: menuRecents)),
        menuSurface("menubar-menu-standin-history-off", note: "Play history off: no recent items and the title is hidden; position and length stay.",
                    input: .init(media: .init(title: FlayerRenderSampleText.pick("Interstellar.mkv", latin: "Silent Orbit.mkv"), isLive: false, position: 2538, duration: 10143),
                                 isPlaying: true, recordsHistory: false, recents: menuRecents)),
    ]
}

/// The glyph on a menu-bar strip that follows the appearance of the run: true size beside system symbols, pressed, and enlarged
/// (2x and 8x). The enlarged copies are drawn at their size (the image is a drawing handler), not scaled up from pixels.
private struct FlayerMenuBarGlyphStandIn: View {
    @Environment(\.colorScheme) private var scheme

    private var ink: Color { scheme == .dark ? .white : .black }

    private func glyph(_ side: CGFloat) -> some View {
        Image(nsImage: FlayerMenuBarGlyph.image()).renderingMode(.template).resizable().interpolation(.high)
            .frame(width: side, height: side).foregroundStyle(ink)
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 14)).foregroundStyle(ink).frame(width: 26, height: 22)
    }

    private func label(_ text: String) -> some View {
        Text(verbatim: text).flayerFont(.caption).foregroundStyle(ink.opacity(0.6))
    }

    /// Neighbours as in a real bar: the other items sit left and right of Flayer, 8 pt between the symbols.
    private func neighbours(pressed: Bool) -> some View {
        HStack(spacing: 4) {
            symbol("wifi")
            symbol("battery.75")
            // The pressed state is a rounded highlight behind the item; the system draws it, this one is an approximation.
            glyph(18).frame(width: 30, height: 22)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(ink.opacity(pressed ? 0.22 : 0)))
            symbol("magnifyingglass")
        }
    }

    private func strip(_ title: String, @ViewBuilder content: () -> some View, height: CGFloat) -> some View {
        HStack(alignment: .center, spacing: FlayerSpace.xl) {
            content()
            Spacer(minLength: 0)
            label(title)
        }
        .padding(.horizontal, FlayerSpace.xl)
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .background(scheme == .dark ? Color.black.opacity(0.82) : Color.white.opacity(0.92))
        .overlay(alignment: .bottom) { Rectangle().fill(ink.opacity(0.08)).frame(height: 1) }
    }

    var body: some View {
        VStack(spacing: 0) {
            strip("stand-in strip: true size beside wifi, battery.75, magnifyingglass", content: { neighbours(pressed: false) }, height: 46)
            strip("stand-in: pressed (highlight approximated)", content: { neighbours(pressed: true) }, height: 46)
            strip("stand-in strip: 18, 36, 144 pt", content: {
                HStack(spacing: FlayerSpace.xl) { glyph(18); glyph(36); glyph(144) }
            }, height: 170)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// The menu model as a plain list (the system draws the real menu), in the fonts the real menu uses: the menu font for titles
/// (the font `FlayerStatusMenuModel` measures with when it cuts a title) and the small menu font for subtitles and the section header.
private struct FlayerMenuBarMenuStandIn: View {
    let model: FlayerStatusMenuModel

    private static let titleFont = Font(NSFont.menuFont(ofSize: 0))
    private static let smallFont = Font(NSFont.menuFont(ofSize: NSFont.smallSystemFontSize))

    /// Height of the picture for the rows: the caption above the card, the card and the page margin, no empty band below.
    static func height(of model: FlayerStatusMenuModel) -> CGFloat {
        let rows = model.entries.reduce(CGFloat(0)) { total, entry in
            switch entry {
            case .separator: return total + 11
            case .row(let row): return total + (row.kind == .recentHeader ? 19 : row.subtitle == nil ? 22 : 36)
            }
        }
        return rows + 16 + 24 + 2 * FlayerSpace.lg
    }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            Text(verbatim: "stand-in picture, not the system menu").flayerFont(.caption).foregroundStyle(.secondary).padding(.horizontal, 2)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(model.entries.enumerated()), id: \.offset) { _, entry in
                    switch entry {
                    case .separator:
                        Divider().padding(.vertical, 5)
                    case .row(let row):
                        rowView(row)
                    }
                }
            }
            .padding(.vertical, 8)
            .frame(width: 280 + 2 * 14)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(nsColor: .windowBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.15)))
        }
        .padding(FlayerSpace.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .underPageBackgroundColor))
    }

    @ViewBuilder private func rowView(_ row: FlayerStatusMenuModel.Row) -> some View {
        if row.kind == .recentHeader {
            Text(row.title).font(Self.smallFont.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 14).padding(.top, 2).padding(.bottom, 2)
        } else {
            VStack(alignment: .leading, spacing: 1) {
                Text(row.title).font(Self.titleFont).foregroundStyle(row.isEnabled ? Color.primary : Color.secondary).lineLimit(1)
                if let subtitle = row.subtitle {
                    Text(subtitle).font(Self.smallFont.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
