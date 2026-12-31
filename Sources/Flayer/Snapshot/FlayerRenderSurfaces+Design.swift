import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    static let design: [FlayerRenderSurface] = [
        .init(name: "design-components", group: "design", size: CGSize(width: 1400, height: 2480)) { env in
            env.fixture.apply(.home)
            var built = FlayerRenderBuilt(view: env.host(FlayerDesignGallery().flayerTextScaleRoot()))
            built.notes.append("Every surface component and state of the design language on the surface background, including the shared pieces every surface uses (button family, rows, fields, group labels, plates, empty state, floating panels over the home surface and over video); posters are drawn in code with invented titles. Hover and field focus are forced; the window's own focus ring is not shown.")
            return built
        },
        .init(name: "design-room", group: "design", size: FlayerRoomGallery.size) { env in
            env.fixture.apply(.home)
            var built = FlayerRenderBuilt(view: env.host(FlayerRoomGallery().flayerTextScaleRoot()))
            built.configureWindow = { $0.appearance = NSAppearance(named: .darkAqua) }
            built.notes.append("The pieces of the main window on a ground made from a bright 16:9 picture drawn in code: controls at rest, hovered, chosen and disabled, lists and words, pictures, a page's hero and top row, the drawer, a toast and a dialog; long German and Japanese text; and the controls again as they are before macOS 26, under Reduce Transparency, Increase Contrast and Reduce Motion. Glass cannot be captured offscreen: a flat tint stands in for it.")
            return built
        },
        .init(name: "design-tiles", group: "design", size: FlayerTileGallery.size) { env in
            env.fixture.apply(.home)
            guard let folder = try? env.fixture.homeFixture().pictures.appendingPathComponent("tiles", isDirectory: true) else { return FlayerRenderBuilt(view: NSView()) }
            var built = FlayerRenderBuilt(view: env.host(FlayerTileGallery(folder: folder).flayerTextScaleRoot()))
            built.configureWindow = { $0.appearance = NSAppearance(named: .darkAqua) }
            built.notes.append("The wide tiles at the widths of a wide and a small window: a still, posters set in 16:9, two and three posters side by side, blanks, a picture that is being read, rooms with and without a cover; hovered, focused, finished and in progress; then the same with Increase Contrast and with the largest text. The films are drawn in code.")
            return built
        },
        .init(name: "design-shared-073", group: "design", size: CGSize(width: 1040, height: 1520)) { env in
            env.fixture.apply(.home)
            var built = FlayerRenderBuilt(view: env.host(FlayerShared073Gallery().flayerTextScaleRoot()))
            built.notes.append("Shared poster progress and overlays, text placeholders, slider ranges, rows, notice actions, busy states, long localized buttons and line sheets. The grey-scale pictures are synthetic.")
            return built
        },
        .init(name: "design-empty-state-large", group: "design", size: CGSize(width: 1100, height: 440)) { env in
            env.fixture.apply(.home)
            var built = FlayerRenderBuilt(view: env.host(FlayerEmptyStateLargeGallery().flayerTextScaleRoot()))
            built.notes.append("The large empty state (56 pt square, sectionTitle, surfaceBody, regular capsule) in a 640 × 400 container, and the same adaptive block in a 300 × 240 container, which keeps the small block.")
            return built
        },
    ]
}

/// The large empty state beside the adaptive block in a container that is too small for it.
private struct FlayerEmptyStateLargeGallery: View {
    var body: some View {
        HStack(alignment: .top, spacing: FlayerSpace.xl) {
            FlayerEmptyState(symbol: "externaldrive.badge.xmark", title: "No drives are mounted",
                             message: "Connect a network volume or add a server to browse it here.", actionTitle: "Add a server", action: {}, scale: .adaptive)
                .frame(width: 640, height: 400)
                .background(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).fill(FlayerPalette.quietFill))
            FlayerEmptyState(symbol: "star", title: "No favourites yet", message: "Add the file you are playing from the Favourites menu.",
                             actionTitle: "Add file", action: {}, scale: .adaptive)
                .frame(width: 300, height: 240)
                .background(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).fill(FlayerPalette.quietFill))
        }
        .padding(FlayerSpace.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(FlayerPalette.Surface.background)
    }
}


private struct FlayerShared073Gallery: View {
    private let languages: [FlayerL10n.Language] = [.de, .fr, .ru]
    private let fractions = [0.02, 0.5, 0.98]
    private let lightPicture = swatch(.white, .lightGray)
    private let darkPicture = swatch(.darkGray, .black)

    // Fixed synthetic picture grounds reveal the scrim even when the surface appearance changes.
    private static func swatch(_ top: NSColor, _ bottom: NSColor) -> NSImage {
        NSImage(size: FlayerMetrics.detailStill, flipped: false) { rect in
            NSGradient(starting: top, ending: bottom)?.draw(in: rect, angle: -70)
            return true
        }
    }

    private func label(_ text: String) -> some View {
        Text(verbatim: text).flayerFont(.eyebrow).foregroundStyle(FlayerPalette.textSecondary)
    }

    private func chip(_ hovered: Bool) -> AnyView {
        AnyView(FlayerBadge(text: "Local").flayerPosterCornerPadding(FlayerSpace.sm))
    }

    private var tiles: some View {
        HStack(alignment: .top, spacing: FlayerSpace.xl) {
            FlayerPosterTile(title: "Light picture", caption: "2% · short dot", image: lightPicture, progress: fractions[0]) {}
            FlayerPosterTile(title: "Dark picture", caption: "50% · hover play", image: darkPicture, progress: fractions[1], playOnHover: {}) {}
                .environment(\.flayerHoverOverride, true)
            FlayerPosterTile(title: "No picture", caption: "98% · chip", progress: fractions[2], pictureChip: chip) {}
            FlayerPosterTile(title: "One line", caption: "Fallback text", placeholderText: "Short note") {}
            FlayerPosterTile(title: "Two lines", caption: "Fallback text", placeholderText: "A note across two lines") {}
            FlayerPosterTile(title: "Three lines", caption: "Chip and progress", progress: fractions[1],
                             placeholderText: "An evening in the quiet reading room", pictureChip: chip) {}
        }
        .frame(width: FlayerMetrics.galleryTileWidth * 6 + FlayerSpace.xl * 5)
    }

    private func preview(_ index: Int, size: CGSize, radius: CGFloat) -> some View {
        let outline = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return Rectangle().fill(FlayerPalette.fillHover)
            .overlay {
                if index == 2 {
                    Image(systemName: "film").font(.flayerGlyph(FlayerMetrics.posterPlaceholderGlyph)).foregroundStyle(FlayerPalette.textTertiary)
                } else {
                    Image(nsImage: index == 0 ? lightPicture : darkPicture).resizable().aspectRatio(contentMode: .fill)
                }
            }
            .frame(width: size.width, height: size.height)
            .overlay { FlayerPosterProgress(progress: fractions[index]) }
            .clipShape(outline)
            .overlay(outline.strokeBorder(FlayerPalette.hairline, lineWidth: FlayerMetrics.outlineWidth))
    }

    private func previewStrip(_ title: String, size: CGSize, radius: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            label(title)
            HStack(spacing: FlayerSpace.md) {
                ForEach(fractions.indices, id: \.self) { index in preview(index, size: size, radius: radius) }
            }
        }
    }

    private func slider(_ name: String, _ value: Double, range: ClosedRange<Double> = -1...1, mark: Double? = 0) -> some View {
        HStack(spacing: FlayerSpace.md) {
            Text(verbatim: name).flayerFont(.cardCaption)
                .frame(width: FlayerMetrics.galleryTileWidth, alignment: .leading)
            FlayerSlider(value: .constant(value), range: range, centerMark: mark, accessibilityTitle: name)
        }
    }

    private var sliders: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xs) {
            label("SLIDER FILL")
            slider("Minimum  −1", -1)
            slider("Below zero  −0.5", -0.5)
            slider("Neutral  0", 0)
            slider("Above zero  +0.5", 0.5)
            slider("Maximum  +1", 1)
            slider("One-way minimum", 0, range: 0...1, mark: nil)
            slider("Volume  150%", 1.5, range: 0...2, mark: 1)
        }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            label("LIST ROWS AND NOTICE ACTIONS")
            FlayerRow(title: "Selected audio", subtitle: "Second line in secondary ink", symbol: "waveform", isSelected: true) {}
            FlayerRow(title: "Now playing", symbol: "play.fill", isPlaying: true) {}
            FlayerInlineNotice(text: "Choose which changes to keep.", actions: [
                FlayerNoticeAction(title: "Apply", isPrimary: true) {}, FlayerNoticeAction(title: "Not now") {}
            ])
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            label("SETTINGS ACTION ROWS")
            FlayerSettingsActionRow(title: "Folder") { SettingsButton("Choose folder") {} }
            FlayerSettingsActionRow(title: "Captions", subtitle: "Applies to new files.") { SettingsButton("Configure") {} }
            FlayerSettingsActionRow(title: "Storage", value: "128 MB") { SettingsButton("Review") {} }
            Divider()
            // These are the two real settings buttons, looked up without changing the process language.
            ForEach(languages) { language in
                let audio = FlayerL10n.$override.withValue(language) { FL("恢复默认音频处理") }
                let reset = FlayerL10n.$override.withValue(language) { FL("全部恢复默认…") }
                HStack(alignment: .top, spacing: FlayerSpace.xl) {
                    Text(verbatim: language.endonym).flayerFont(.cardCaption)
                        .frame(width: FlayerMetrics.galleryTileWidth, alignment: .leading)
                    FlayerSettingsActionRow(title: "Audio processing preferences", subtitle: "Output controls") { SettingsButton(audio) {} }
                        .frame(width: FlayerMetrics.galleryTileWidth * 2 + FlayerSpace.xxl * 2)
                    FlayerPillButton(title: reset, trailingSymbol: "chevron.down") {}
                }
            }
        }
    }

    private var busyStates: some View {
        HStack(spacing: FlayerSpace.xl) {
            FlayerEmptyState(symbol: "folder", title: "Reading folder", message: "Small icon square", scale: .small, isBusy: true)
            FlayerEmptyState(symbol: "film", title: "Reading library", message: "Large icon square", scale: .large, isBusy: true)
        }
        .frame(height: FlayerMetrics.galleryTileWidth + 2 * FlayerSpace.xxl)
        .background(RoundedRectangle(cornerRadius: FlayerRadius.md).fill(FlayerPalette.quietFill))
    }

    private var lineSheets: some View {
        HStack(alignment: .top, spacing: FlayerSpace.xl) {
            FlayerSheet(title: "Playback lines", symbol: "list.bullet", width: FlayerMetrics.galleryTileWidth * 3, onClose: {}) {
                VodSectionHeading(title: "Standard heading", caption: "Default bottom inset")
            }
            FlayerSheet(title: "Embedded lines", symbol: "list.bullet", width: FlayerMetrics.galleryTileWidth * 3,
                        bottomInset: FlayerSpace.xs, showsCloseButton: false, onClose: {}) {
                VodSectionHeading(title: "Compact heading", caption: "No close button", titleStyle: .cardTitle)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xl) {
            label("POSTER PROGRESS, CORNER CONTROLS AND FALLBACK TEXT")
            tiles
            HStack(alignment: .top, spacing: FlayerSpace.xxl) {
                previewStrip("EPISODE STILL · 2 / 50 / 98%", size: FlayerMetrics.detailStill, radius: FlayerRadius.sm)
                previewStrip("FILM THUMBNAIL · 2 / 50 / 98%", size: FlayerMetrics.detailFilmPosterCompact, radius: FlayerRadius.xs)
            }
            HStack(alignment: .top, spacing: FlayerSpace.xxl) {
                sliders
                rows
            }
            settings
            label("BUSY EMPTY STATES")
            busyStates
            label("LINE SHEET VARIANTS")
            lineSheets
        }
        .padding(FlayerSpace.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(FlayerPalette.Surface.background)
    }
}

/// Pictures for the gallery, drawn in code.
private enum FlayerGalleryImages {
    /// A generated 2:3 poster with an invented title (Core Graphics only, the renderer the app uses without artwork).
    static func poster(_ title: String) -> NSImage? {
        guard let image = GeneratedPosterRenderer.render(GeneratedPosterContent(title: title), width: 300) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    /// A landscape picture, to show the 2:3 crop of an image that has another shape.
    static func landscape() -> NSImage {
        NSImage(size: NSSize(width: 480, height: 270), flipped: false) { rect in
            NSGradient(colors: [NSColor(srgbRed: 0.10, green: 0.32, blue: 0.45, alpha: 1), NSColor(srgbRed: 0.93, green: 0.52, blue: 0.28, alpha: 1)])?
                .draw(in: rect, angle: 20)
            NSColor.white.withAlphaComponent(0.85).setFill()
            NSBezierPath(ovalIn: NSRect(x: rect.midX - 40, y: rect.midY - 40, width: 80, height: 80)).fill()
            NSColor.black.withAlphaComponent(0.35).setFill()
            NSRect(x: 0, y: 0, width: rect.width, height: 54).fill()
            return true
        }
    }
}

/// The design gallery: every component of the design language in each of its states.
struct FlayerDesignGallery: View {
    private let tiles: [(title: String, caption: String, image: NSImage?, progress: Double?, finished: Bool, hover: Bool)] = [
        ("Harbor Lights", "Season 2 · Episode 5 · 12 min left", FlayerGalleryImages.poster("Harbor Lights"), 0.35, false, false),
        ("The Quiet Tide", "2017", FlayerGalleryImages.poster("The Quiet Tide"), nil, true, false),
        ("Salt and Ash", "No poster yet", nil, 0.6, false, false),
        ("A Very Long Title That Cannot Fit On One Line", "2019", FlayerGalleryImages.poster("North Line"), 0.12, false, false),
        ("Landscape Picture", "Cropped to 2:3", FlayerGalleryImages.landscape(), nil, false, false),
        ("Hovered Tile", "Lifted by 3 %", FlayerGalleryImages.poster("Paper Kite"), 0.72, false, true),
    ]

    private func label(_ text: String) -> some View {
        Text(text).flayerFont(.eyebrow).foregroundStyle(FlayerPalette.textTertiary)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xl) {
            HStack(alignment: .top, spacing: FlayerSpace.xxl) {
                sidebar
                brandPanel
                VStack(alignment: .leading, spacing: FlayerSpace.md) {
                    label("SECTION HEADER AND NOTICE")
                    FlayerSectionHeader(title: "Recently played", count: "23 titles")
                    FlayerSectionHeader(title: "Recent live rooms", count: nil)
                    FlayerInlineNotice(text: "Flayer sends the titles you have played to Bangumi, TVmaze and TMDB to find posters, never file paths.",
                                       actions: [FlayerNoticeAction(title: "Got it") {}, FlayerNoticeAction(title: "Turn off matching") {}])
                    FlayerInlineNotice(text: "A notice without buttons reads the same way.")
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            VStack(alignment: .leading, spacing: FlayerSpace.md) {
                label("POSTER TILES (132 PT WIDE; PROGRESS, FINISHED, PLACEHOLDER, LONG TITLE, CROP, HOVER)")
                HStack(alignment: .top, spacing: FlayerSpace.xl - 4) {
                    ForEach(Array(tiles.enumerated()), id: \.offset) { _, tile in
                        FlayerPosterTile(title: tile.title, caption: tile.caption, image: tile.image, progress: tile.progress, isFinished: tile.finished) {}
                            .environment(\.flayerHoverOverride, tile.hover ? true : nil)
                            .frame(width: FlayerMetrics.galleryTileWidth)
                    }
                }
            }
            HStack(alignment: .top, spacing: FlayerSpace.xxl) {
                VStack(alignment: .leading, spacing: FlayerSpace.md) {
                    label("ACTION CARDS, HORIZONTAL (SECOND ONE HOVERED)")
                    FlayerActionCard(symbol: "folder", title: "Open a file or folder", caption: "A folder plays as a whole") {}
                    FlayerActionCard(symbol: "link", title: "Paste an address", caption: "A video page, a live room or shared text") {}
                        .environment(\.flayerHoverOverride, true)
                    FlayerActionCard(symbol: "dot.radiowaves.left.and.right", title: "Watch live", caption: "Pick a platform in the live browser") {}
                }
                .frame(width: 340)
                VStack(alignment: .leading, spacing: FlayerSpace.md) {
                    label("ACTION CARDS, VERTICAL")
                    HStack(alignment: .top, spacing: FlayerSpace.lg) {
                        FlayerActionCard(symbol: "folder", title: "Open a file or folder", caption: "A folder plays as a whole", layout: .vertical) {}
                        FlayerActionCard(symbol: "link", title: "Paste an address", caption: "A video page, a live room or shared text", layout: .vertical) {}
                        FlayerActionCard(symbol: "dot.radiowaves.left.and.right", title: "Watch live", caption: "Pick a platform in the live browser", layout: .vertical) {}
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            HStack(alignment: .top, spacing: FlayerSpace.xxl) {
                imageryButtons
                surfaceButtons
            }
            buttonFamily
            HStack(alignment: .top, spacing: FlayerSpace.xxl) {
                rowsSection
                fieldsSection
            }
            HStack(alignment: .top, spacing: FlayerSpace.xxl) {
                groupLabelAndPlates
                emptyStateSection
            }
            floatingPanels
        }
        .padding(FlayerSpace.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(FlayerPalette.Surface.background)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            label("SIDEBAR AND BRAND ROW")
                .padding(.bottom, FlayerSpace.sm)
            HStack(spacing: FlayerMetrics.sidebarBrandGap) {
                FlayerBrandImage(size: FlayerMetrics.sidebarBrandMark)
                FlayerWordmark(cut: .small, capHeight: FlayerWordmark.capHeight(typeSize: FlayerMetrics.sidebarWordmarkType, cut: .small))
            }
            .padding(.horizontal, FlayerSpace.xs)
            .padding(.bottom, FlayerMetrics.sidebarBrandBottom)
            FlayerSidebarRow(symbol: "house", title: "Home", isSelected: true) {}
            FlayerSidebarRow(symbol: "clock", title: "Recently played") {}
                .environment(\.flayerHoverOverride, true)
            Text("Open").flayerFont(.eyebrow).foregroundStyle(FlayerPalette.textTertiary)
                .padding(.horizontal, FlayerSpace.control).padding(.top, FlayerSpace.lg).padding(.bottom, FlayerSpace.xs)
            FlayerSidebarRow(symbol: "folder", title: "Files or folders…") {}
            FlayerSidebarRow(symbol: "link", title: "Web address…") {}
        }
        .padding(FlayerSpace.control)
        .frame(width: 208 + FlayerSpace.control * 2, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).fill(FlayerPalette.fillSubtle))
    }

    private var brandPanel: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            label("MARK AND WORDMARK")
            HStack(alignment: .center, spacing: FlayerSpace.lg) {
                FlayerBrandImage(size: FlayerMetrics.firstLaunchMark)
                FlayerWordmark(cut: .large, capHeight: FlayerWordmark.capHeight(typeSize: FlayerMetrics.launchWordmarkType, cut: .large))
            }
            HStack(alignment: .center, spacing: FlayerSpace.lg) {
                FlayerBrandImage(size: 16)
                FlayerBrandImage(size: 28)
                FlayerBrandImage(size: 29)
                FlayerBrandImage(size: 64)
                FlayerWordmark(cut: .small, capHeight: FlayerWordmark.capHeight(typeSize: FlayerMetrics.sidebarWordmarkType, cut: .small))
            }
            Text("Simplified cut at 28 pt and below, full cut above. No tile, shadow or glow.")
                .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 360, alignment: .topLeading)
    }

    private var imageryButtons: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            label("CAPSULE BUTTONS ON IMAGERY (SECOND SECONDARY HOVERED)")
            ZStack {
                LinearGradient(colors: [Color(hex: 0x1F4E79), Color(hex: 0x6A3FA0), Color(hex: 0xD0603A)], startPoint: .leading, endPoint: .trailing)
                FlayerPalette.OnImage.heroScrim
                HStack(spacing: FlayerSpace.md) {
                    FlayerCapsuleButton(title: "Resume", symbol: "play.fill", style: .onImagePrimary) {}
                    FlayerCapsuleButton(title: "Start over", style: .onImageSecondary) {}
                    FlayerCapsuleButton(title: "Hovered", style: .onImageSecondary) {}.environment(\.flayerHoverOverride, true)
                }
                .flayerFamilyRoot(.onVideo)
            }
            .frame(width: 440, height: 84)
            .clipShape(RoundedRectangle(cornerRadius: FlayerRadius.hero, style: .continuous))
        }
    }

    private var surfaceButtons: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            label("CAPSULE BUTTONS ON SURFACES AND CHIPS")
            HStack(spacing: FlayerSpace.md) {
                FlayerCapsuleButton(title: "Resume", symbol: "play.fill", style: .surfacePrimary) {}
                FlayerCapsuleButton(title: "Start over", style: .surfaceSecondary) {}
                FlayerCapsuleButton(title: "Hovered", style: .surfaceSecondary) {}.environment(\.flayerHoverOverride, true)
                FlayerCapsuleButton(title: "Disabled", style: .surfaceSecondary, isEnabled: false) {}
            }
            HStack(spacing: FlayerSpace.md) {
                FlayerCapsuleButton(title: "Got it", style: .surfaceSecondary, size: .chip) {}
                FlayerCapsuleButton(title: "Turn off matching", style: .surfaceSecondary, size: .chip) {}
                FlayerCapsuleButton(title: "Primary chip", style: .surfacePrimary, size: .chip) {}
            }
        }
    }
}

// MARK: - The shared pieces every surface uses

extension FlayerDesignGallery {
    /// Stands in for a video frame (and for the home surface's poster wall below).
    private var videoGround: some View {
        LinearGradient(colors: [Color(hex: 0x16324F), Color(hex: 0x3B2A57), Color(hex: 0x7A3E2B)], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text).flayerFont(.eyebrow).foregroundStyle(FlayerPalette.textTertiary)
    }

    private func buttonRow(_ size: FlayerPillButton.Size) -> some View {
        HStack(spacing: FlayerSpace.md) {
            FlayerPillButton(title: "Resume", symbol: "play.fill", style: .prominent, size: size) {}
            FlayerPillButton(title: "Secondary", style: .secondary, size: size) {}
            FlayerPillButton(title: "Ghost", style: .ghost, size: size) {}
            FlayerPillButton(title: "Remove", style: .destructive, size: size) {}
            FlayerPillButton(title: "Delete", style: .destructiveConfirm, size: size) {}
            FlayerPillButton(title: "Hovered", style: .secondary, size: size) {}.environment(\.flayerHoverOverride, true)
            FlayerPillButton(title: "Hovered", style: .prominent, size: size) {}.environment(\.flayerHoverOverride, true)
            FlayerPillButton(title: "Disabled", style: .prominent, size: size, isEnabled: false) {}
            FlayerPillButton(title: "Disabled", style: .secondary, size: size, isEnabled: false) {}
            FlayerPillButton(title: "Disabled", style: .ghost, size: size, isEnabled: false) {}
        }
    }

    var buttonFamily: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            sectionLabel("BUTTON FAMILY: REGULAR (34) AND COMPACT (26) IN EVERY STYLE; HOVERED; DISABLED (8 % FILL EXCEPT GHOST, TERTIARY TEXT) — ON SURFACES, THEN OVER VIDEO")
            buttonRow(.regular)
            buttonRow(.compact)
            ZStack(alignment: .leading) {
                videoGround
                FlayerPalette.overlayScrim
                VStack(alignment: .leading, spacing: FlayerSpace.md) {
                    buttonRow(.regular)
                    buttonRow(.compact)
                }
                .padding(FlayerSpace.lg)
                .flayerFamilyRoot(.onVideo)
            }
            .clipShape(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous))
        }
    }

    private func rowList() -> some View {
        VStack(spacing: FlayerSpace.xxs) {
            FlayerRow(title: "Plain row", symbol: "film") {}
            FlayerRow(title: "Selected row (8 % fill, semibold, accent icon)", symbol: "captions.bubble", isSelected: true) {}
            FlayerRow(title: "Hovered row", symbol: "waveform") {}.environment(\.flayerHoverOverride, true)
            FlayerRow(title: "Playing item: semibold, no selection fill", symbol: "play.fill", isPlaying: true) {}
            FlayerRow(title: "Two lines", subtitle: "English · SRT · 24 KB", symbol: "doc.text") {}
            FlayerRow(title: "A chosen option keeps its check", isSelected: true, showsCheckmark: true) {}
            FlayerRow(title: "Multi-selected: the same fill", symbol: "film", isSelected: true) {}
        }
    }

    var rowsSection: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            sectionLabel("ROWS: 34 / 44 HIGH, SELECTED, HOVER, PLAYING — SURFACE, THEN OVER VIDEO")
            HStack(alignment: .top, spacing: FlayerSpace.lg) {
                rowList().frame(width: 330)
                ZStack {
                    videoGround
                    FlayerPalette.overlayScrim
                    rowList().padding(FlayerSpace.sm).frame(width: 330).flayerFamilyRoot(.onVideo)
                }
                .frame(width: 346)
                .clipShape(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous))
            }
        }
    }

    private func fieldList() -> some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            FlayerField(placeholder: "Address", text: .constant(""), symbol: "link")
            FlayerField(placeholder: "Address", text: .constant("https://example.invalid/watch"), symbol: "link")
                .environment(\.flayerFocusOverride, true)
            FlayerField(placeholder: "Seconds", text: .constant("1:2x"), isInvalid: true)
            FlayerField(placeholder: "Search playlist", text: .constant(""), style: .search)
            FlayerField(placeholder: "Search playlist", text: .constant("harbor"), style: .search)
        }
    }

    var fieldsSection: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            sectionLabel("FIELDS: 34 REGULAR (REST, FOCUS, INVALID) AND 30 COMPACT SEARCH — SURFACE, THEN OVER VIDEO")
            HStack(alignment: .top, spacing: FlayerSpace.lg) {
                fieldList().frame(width: 260)
                ZStack {
                    videoGround
                    FlayerPalette.overlayScrim
                    fieldList().padding(FlayerSpace.md).frame(width: 260).flayerFamilyRoot(.onVideo)
                }
                .frame(width: 284)
                .clipShape(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous))
            }
        }
    }

    var groupLabelAndPlates: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            sectionLabel("GROUP LABEL (12 SEMIBOLD, 16 ABOVE, 6 BELOW), CARD PLATE (5 %, RADIUS 14), NOTICE (RADIUS 12)")
            FlayerSectionHeader(title: "Subtitles")
            FlayerRow(title: "Off", symbol: "nosign") {}
            FlayerRow(title: "English", symbol: "captions.bubble", isSelected: true) {}
            FlayerSectionHeader(title: "Sync", trailing: AnyView(Text("Reset all").flayerFont(.cardCaption).foregroundStyle(FlayerPalette.accent)))
            FlayerPanel {
                VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                    Text("A card").flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary)
                    Text("Fill 5 %, no stroke, radius 14.").flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            FlayerInlineNotice(text: "A notice is a quieter plate with a smaller radius.", actions: [FlayerNoticeAction(title: "Got it") {}])
        }
        .frame(width: 520, alignment: .topLeading)
    }

    var emptyStateSection: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            sectionLabel("EMPTY STATE: ONE COMPOSED BLOCK, CENTRED (SURFACE, OVER VIDEO)")
            HStack(alignment: .top, spacing: FlayerSpace.lg) {
                FlayerEmptyState(symbol: "star", title: "No favourites yet", message: "Add the file you are playing from the Favourites menu.",
                                 actionTitle: "Add file") {}
                    .frame(width: 300, height: 240)
                    .background(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).fill(FlayerPalette.quietFill))
                ZStack {
                    videoGround
                    FlayerPalette.overlayScrim
                    FlayerEmptyState(symbol: "list.bullet", title: "The playlist is empty", message: "Drag files or a folder here.")
                        .flayerFamilyRoot(.onVideo)
                }
                .frame(width: 300, height: 240)
                .clipShape(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous))
            }
        }
    }

    private func panelContent() -> some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xs) {
            FlayerField(placeholder: "Search", text: .constant("har"), style: .search)
            FlayerRow(title: "Harbor Lights", subtitle: "Season 2 · Episode 5", symbol: "film", isSelected: true) {}
            FlayerRow(title: "The Quiet Tide", symbol: "film") {}
            FlayerRow(title: "Paper Kite", symbol: "film") {}
        }
        .padding(FlayerSpace.control)
        .frame(width: 380)
        .flayerGlass(.chrome, cornerRadius: FlayerRadius.panel)
        .flayerShadow(.popover)
    }

    private var homeWall: some View {
        HStack(spacing: FlayerSpace.md) {
            ForEach([0xC9503B, 0x2F6FA8, 0xD7A63A, 0x4B8F6B, 0x7B4FA3], id: \.self) { hex in
                RoundedRectangle(cornerRadius: FlayerRadius.sm, style: .continuous).fill(Color(hex: UInt32(hex)))
                    .overlay(Text("Poster title").flayerFont(.cardTitle).foregroundStyle(.white))
            }
        }
        .padding(FlayerSpace.lg)
        .background(FlayerPalette.Surface.background)
    }

    var floatingPanels: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            sectionLabel("FLOATING PANEL (RADIUS 18): OPAQUE SURFACE PANEL WITH A DIM OVER THE HOME SURFACE, GLASS OVER VIDEO")
            HStack(alignment: .top, spacing: FlayerSpace.lg) {
                ZStack {
                    homeWall
                    FlayerOverlayDim()
                    panelContent()
                }
                .frame(width: 520, height: 300)
                .clipShape(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous))
                ZStack {
                    videoGround
                    FlayerOverlayDim()
                    panelContent()
                }
                .flayerFamilyRoot(.onVideo)
                .frame(width: 520, height: 300)
                .clipShape(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous))
            }
        }
    }
}

// MARK: - The room

/// A picture for the ground and the stills, drawn in code: a bright sky, a low sun and dark hills, 16:9. Bright on purpose, because the
/// text of the room has to stand on the brightest still there is.
enum FlayerRoomGalleryPicture {
    static func still(hue: CGFloat = 0.58, size: CGSize = CGSize(width: 1280, height: 720)) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            NSGradient(colors: [NSColor(hue: hue, saturation: 0.35, brightness: 0.55, alpha: 1), NSColor(hue: 0.11, saturation: 0.18, brightness: 0.98, alpha: 1),
                                NSColor(hue: hue, saturation: 0.30, brightness: 0.86, alpha: 1)])?.draw(in: rect, angle: 90)
            NSColor(hue: 0.13, saturation: 0.10, brightness: 1, alpha: 0.9).setFill()
            NSBezierPath(ovalIn: NSRect(x: rect.width * 0.62, y: rect.height * 0.46, width: rect.height * 0.22, height: rect.height * 0.22)).fill()
            for (base, shade) in [(0.42, 0.42), (0.26, 0.24)] {
                let hills = NSBezierPath()
                hills.move(to: .zero)
                hills.line(to: NSPoint(x: 0, y: rect.height * base))
                hills.curve(to: NSPoint(x: rect.width, y: rect.height * (base - 0.06)), controlPoint1: NSPoint(x: rect.width * 0.35, y: rect.height * (base + 0.16)),
                            controlPoint2: NSPoint(x: rect.width * 0.6, y: rect.height * (base - 0.20)))
                hills.line(to: NSPoint(x: rect.width, y: 0))
                hills.close()
                NSColor(hue: hue, saturation: 0.45, brightness: shade, alpha: 1).setFill()
                hills.fill()
            }
            return true
        }
    }

    @MainActor static func ground(_ size: CGSize, contentX: CGFloat = 0, dark: Bool = true) -> RoomGround? {
        var box = CGRect(x: 0, y: 0, width: 1280, height: 720)
        guard let picture = still().cgImage(forProposedRect: &box, context: nil, hints: nil) else { return nil }
        return RoomGroundMaker.make(picture: picture, kind: .still, geometry: RoomGeometry(size: size, contentX: contentX, scale: 1, dark: dark))
    }
}

/// Every piece of the main window in each of its states. See the surface's note.
struct FlayerRoomGallery: View {
    static let width: CGFloat = 1180
    static let heights: [CGFloat] = [760, 560, 560, 560, 640]
    static let size = CGSize(width: width, height: heights.reduce(0, +) + 520)

    private struct Film: Identifiable { let id: Int; let title: String; let left: String; let progress: Double; let hue: CGFloat }
    private static let films: [Film] = [
        Film(id: 0, title: "时轨之门", left: "剩余 1 小时 52 分钟", progress: 0.34, hue: 0.58), // l10n-ignore
        Film(id: 1, title: "星环战记", left: "剩余 47 分钟", progress: 0.72, hue: 0.03), // l10n-ignore
        Film(id: 2, title: "晴空物语", left: "剩余 2 小时 3 分钟", progress: 0.25, hue: 0.48), // l10n-ignore
        Film(id: 3, title: "雾港的回声", left: "剩余 12 分钟", progress: 0.9, hue: 0.75), // l10n-ignore
        Film(id: 4, title: "时轨之门", left: "剩余 38 分钟", progress: 0.5, hue: 0.30), // l10n-ignore
    ]

    private func label(_ text: String) -> some View { Text(text).flayerFont(.eyebrow).foregroundStyle(FlayerPalette.textTertiary) }

    /// One stage: a ground of its own and the pieces on it, in the family of the main window.
    private func stage<V: View>(_ height: CGFloat, soft: Bool = true, contentX: CGFloat = 0, dark: Bool = true, @ViewBuilder _ content: () -> V) -> some View {
        let size = CGSize(width: Self.width, height: height)
        let ground = FlayerRoomGalleryPicture.ground(size, contentX: contentX, dark: dark)
        return ZStack(alignment: .topLeading) {
            if let ground { Image(decorative: soft ? ground.soft : ground.clear, scale: 1).resizable().frame(width: size.width, height: size.height) }
            content()
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .clipped()
        .environment(\.roomInk, ground?.ink ?? .empty(dark: dark))
        .tint(Color(nsColor: (ground?.ink ?? .empty(dark: dark)).tint))
        .flayerFamilyRoot(.room)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            page
            stage(Self.heights[1]) { controls.padding(FlayerSpace.xxl) }
            stage(Self.heights[2]) { lists.padding(FlayerSpace.xxl) }
            stage(Self.heights[3], dark: false) { longText.padding(FlayerSpace.xxl) }
            stage(Self.heights[4]) { overlays }
            stage(520) { environments.padding(FlayerSpace.xl) }
        }
        .frame(width: Self.width, alignment: .topLeading)
    }

    // MARK: A page as it stands in the window

    private var page: some View {
        let frame = RoomLayout.frame(windowSize: CGSize(width: Self.width, height: Self.heights[0]))
        return stage(Self.heights[0], soft: false, contentX: frame.contentX) {
            HStack(spacing: 0) {
                HomeSidebar(page: .home, select: { _ in }, openAction: { _ in }, openSettings: {}, width: frame.contentX, cinemaEnabled: true)
                ZStack(alignment: .topLeading) {
                    RoomPage(page: 0, scrolls: false) { frame in
                        VStack(alignment: .leading, spacing: 0) {
                            RoomHero(title: Self.films[0].title, meta: "2014 · 科幻、冒险 · 2 小时 49 分钟", progress: Self.films[0].progress, remaining: Self.films[0].left) { // l10n-ignore
                                FlayerPillButton(title: FL("继续播放"), symbol: "play.fill", style: .prominent, size: .hero) {}
                                FlayerPillButton(title: FL("从头播放"), size: .hero) {}
                                FlayerIconButton(symbol: "info", label: FL("查看详情"), size: RoomMetrics.heroButton) {}
                            }
                            .frame(height: frame.heroBottom, alignment: .bottomLeading)
                            RoomShelf(title: FL("继续观看"), items: Self.films, itemWidth: frame.stillWidth, open: { _ in }) { film in
                                RoomStillCard(title: film.title, caption: film.left, image: FlayerRoomGalleryPicture.still(hue: film.hue, size: CGSize(width: 480, height: 270)),
                                              progress: film.progress, isCurrent: film.id == 0) {}
                            }
                            .padding(.top, RoomMetrics.heroShelfGap)
                        }
                    }
                    HomeTopRow(compact: false, scrolled: false, page: .home, selectPage: { _ in }, openSearch: {}, openPalette: {}, openAction: { _ in })
                }
            }
            .environment(\.roomFrame, frame)
        }
    }

    // MARK: Controls

    private func buttons(_ size: FlayerPillButton.Size) -> some View {
        HStack(spacing: FlayerSpace.md) {
            FlayerPillButton(title: "Resume", symbol: "play.fill", style: .prominent, size: size) {}
            FlayerPillButton(title: "Secondary", size: size) {}
            FlayerPillButton(title: "Hovered", size: size) {}.environment(\.flayerHoverOverride, true)
            FlayerPillButton(title: "Ghost", style: .ghost, size: size) {}
            FlayerPillButton(title: "Remove", style: .destructive, size: size) {}
            FlayerPillButton(title: "Delete", style: .destructiveConfirm, size: size) {}
            FlayerPillButton(title: "Disabled", style: .prominent, size: size, isEnabled: false) {}
            FlayerPillButton(title: "Disabled", size: size, isEnabled: false) {}
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.lg) {
            label("BUTTONS: HERO 42, REGULAR 34, COMPACT 26")
            buttons(.hero)
            buttons(.regular)
            buttons(.compact)
            label("ROUND BUTTONS: 44, 42, 32; ON; DISABLED; 26 INSIDE A ROW")
            HStack(spacing: FlayerSpace.md) {
                FlayerIconButton(symbol: "chevron.left", label: "Back", size: RoomMetrics.topButton) {}
                FlayerIconButton(symbol: "info", label: "Details", size: RoomMetrics.heroButton) {}
                FlayerIconButton(symbol: "chevron.right", label: "Next") {}
                FlayerIconButton(symbol: "bookmark.fill", label: "Kept", size: RoomMetrics.topButton, isOn: true) {}
                FlayerIconButton(symbol: "ellipsis", label: "More", size: RoomMetrics.topButton, isEnabled: false) {}
                FlayerIconButton(symbol: "xmark", label: "Close", size: FlayerMetrics.rowButton) {}
                FlayerBadge(text: "4K")
                FlayerBadge(text: "Live", tone: .live)
                FlayerBadge(text: "Offline", tone: .warning, symbol: "wifi.slash")
                FlayerBadge(text: "4K").environment(\.flayerMarkOnPicture, true)
            }
            label("FIELDS: SEARCH AT REST, IN USE; AN ADDRESS AT REST, IN USE, INVALID")
            HStack(spacing: FlayerSpace.md) {
                RoomSearchButton(title: "Search titles") {}.frame(width: 300)
                FlayerField(placeholder: "Search titles", text: .constant("harbor"), style: .search).environment(\.flayerFocusOverride, true).frame(width: 300)
            }
            HStack(spacing: FlayerSpace.md) {
                FlayerField(placeholder: "Address", text: .constant(""), symbol: "link").frame(width: 260)
                FlayerField(placeholder: "Address", text: .constant("https://example.invalid/watch"), symbol: "link").environment(\.flayerFocusOverride, true).frame(width: 260)
                FlayerField(placeholder: "Seconds", text: .constant("1:2x"), isInvalid: true).frame(width: 120)
                FlayerToggleRow(title: "Autoplay", subtitle: "Counts down ten seconds.", isOn: .constant(true)).frame(width: 240)
            }
        }
    }

    // MARK: Lists, words, notices, pictures

    private var lists: some View {
        HStack(alignment: .top, spacing: FlayerSpace.xxl) {
            VStack(alignment: .leading, spacing: FlayerSpace.md) {
                RoomWords(items: [RoomWord(id: 0, title: "Studio NAS"), RoomWord(id: 1, title: "Library", count: "860"), RoomWord(id: 2, title: "Cloud", isEnabled: false)],
                          selection: .constant(0))
                RoomWords(items: [RoomWord(id: 0, title: "Popular"), RoomWord(id: 1, title: "Browse"), RoomWord(id: 2, title: "Following", count: "12")], selection: .constant(1), style: .tab)
                FlayerSegmented(selection: .constant(1), items: [FlayerSegmentItem(value: 0, title: "Original"), FlayerSegmentItem(value: 1, title: "Cinema"), FlayerSegmentItem(value: 2, title: "Vivid")])
                FlayerSectionHeader(title: "Play from", count: "3 places", more: {})
                RoomBeamList(selection: 0) {
                    RoomLine(title: "4K Dolby Vision", columns: ["This Mac", "62.4 GB"], isCurrent: true) {}.roomBeamRow(0)
                    RoomLine(title: "1080p Blu-ray", columns: ["Studio NAS", "14.8 GB"]) {}.roomBeamRow(1).environment(\.flayerHoverOverride, true)
                    RoomLine(title: "Stream", columns: ["3 lines", "Picks the fastest"]) {}.roomBeamRow(2)
                }
                .padding(.leading, -RoomMetrics.beamLead)
                FlayerActionCard(symbol: "folder", title: "Open a file or folder", caption: "A folder plays as a whole") {}
                    .padding(.leading, -RoomMetrics.beamLead)
            }
            .frame(width: 600, alignment: .leading)
            VStack(alignment: .leading, spacing: FlayerSpace.md) {
                FlayerRow(title: "Selected row", symbol: "captions.bubble", isSelected: true) {}
                FlayerRow(title: "Hovered row", subtitle: "English · SRT", symbol: "waveform") {}.environment(\.flayerHoverOverride, true)
                FlayerInlineNotice(text: "Flayer looks up posters by title, never by file path.", actions: [FlayerNoticeAction(title: "Got it", isPrimary: true) {}, FlayerNoticeAction(title: "Turn off") {}])
                FlayerInlineNotice(text: "The drive did not answer.", status: .warning, title: "Disconnected")
                HStack(alignment: .top, spacing: RoomMetrics.pictureGap) {
                    FlayerPosterTile(title: "Harbor Lights", caption: "2019", image: FlayerGalleryImages.poster("Harbor Lights"), progress: 0.4) {}
                    FlayerPosterTile(title: "Hovered", caption: "2021", image: FlayerGalleryImages.poster("Paper Kite")) {}.environment(\.flayerHoverOverride, true)
                    FlayerPosterTile(title: "No picture yet", caption: "2017") {}
                }
                .frame(width: 136 * 3 + RoomMetrics.pictureGap * 2)
            }
        }
    }

    // MARK: Long text, on the ground of the light appearance

    private var longText: some View {
        HStack(alignment: .top, spacing: FlayerSpace.xxl) {
            VStack(alignment: .leading, spacing: FlayerSpace.lg) {
                RoomHero(title: "Die unvollständige Geschichte der Leuchttürme an der Küste", meta: "2019 · Dokumentarfilm, Geschichte · 1 Std. 58 Min.",
                         overview: "Ein Wärter schreibt vierzig Jahre lang jeden Abend auf, was er vom Turm aus sieht. Seine Enkelin findet die Hefte und fährt die Küste ab, um die Lichter zu zählen, die noch brennen.",
                         progress: 0.2, remaining: "noch 1 Std. 34 Min.", isLarge: true) {
                    FlayerPillButton(title: "Wiedergabe fortsetzen", symbol: "play.fill", style: .prominent, size: .hero) {}
                    FlayerPillButton(title: "Von Anfang an abspielen", size: .hero) {}
                    FlayerPillButton(title: "Zur Merkliste hinzufügen", size: .hero) {}
                }
                RoomLine(title: "Eine Quelle mit einem sehr langen Namen 2160p", columns: ["Netzlaufwerk im Arbeitszimmer", "62,4 GB"], isCurrent: true) {}
            }
            .frame(width: 560, alignment: .leading)
            VStack(alignment: .leading, spacing: FlayerSpace.lg) {
                RoomWords(items: ["ネットワークドライブ", "メディアライブラリ", "クラウドストレージ", "外付けディスク"].enumerated().map { RoomWord(id: $0.offset, title: $0.element) }, selection: .constant(0)) // l10n-ignore
                RoomStillCard(title: "とても長いタイトルの映画はここで切れます", caption: "残り 1 時間 52 分", image: FlayerRoomGalleryPicture.still(hue: 0.9, size: CGSize(width: 480, height: 270)), progress: 0.3) {} // l10n-ignore
                FlayerInlineNotice(text: "このフォルダは別のデバイスで開かれているため、変更はまだ保存されていません。接続を確かめてからもう一度試してください。", // l10n-ignore
                                   actions: [FlayerNoticeAction(title: "もう一度試す", isPrimary: true) {}, FlayerNoticeAction(title: "あとで") {}], status: .error) // l10n-ignore
            }
            .frame(width: 490, alignment: .leading)
        }
    }

    // MARK: Drawer, toast, dialog, empty state

    private var overlays: some View {
        HStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                FlayerEmptyState(symbol: "film", title: "Nothing here yet", message: "Titles you open are listed here.", actionTitle: "Open a file", action: {}, scale: .large)
                    .padding(.leading, 300)
                RoomDrawer(width: FlayerMetrics.homeSidebarWidth, close: {}) {
                    HomeSidebar(page: .drives, select: { _ in }, openAction: { _ in }, openSettings: {}, cinemaEnabled: true)
                }
                RoomToast(text: "Added to the list", symbol: "checkmark").frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom).padding(.bottom, RoomMetrics.toastBottom)
            }
            .frame(width: 620)
            .clipped()
            RoomDialogStage {
                RoomDialogFrame(title: "Match a poster", message: "Choose the title this file belongs to.", confirmTitle: "Use this one", onCancel: {}, onConfirm: {}) {
                    VStack(alignment: .leading, spacing: FlayerSpace.md) {
                        FlayerField(placeholder: "Title", text: .constant("Harbor Lights"))
                        FlayerSegmented(selection: .constant(0), items: [FlayerSegmentItem(value: 0, title: "Film"), FlayerSegmentItem(value: 1, title: "Series"), FlayerSegmentItem(value: 2, title: "Anime")])
                    }
                }
            }
            .frame(width: 560)
        }
    }

    // MARK: The four environments

    private func sample(_ name: String) -> some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            label(name)
            HStack(spacing: FlayerSpace.md) {
                FlayerPillButton(title: "Resume", symbol: "play.fill", style: .prominent, size: .hero) {}
                FlayerPillButton(title: "Start over", size: .hero) {}
                FlayerIconButton(symbol: "info", label: "Details", size: RoomMetrics.heroButton) {}
                RoomSearchButton(title: "Search") {}.frame(width: 150)
            }
            HStack(alignment: .top, spacing: FlayerSpace.lg) {
                RoomBeamList(selection: 0) {
                    RoomLine(title: "Chosen", isCurrent: true) {}.roomBeamRow(0)
                    RoomLine(title: "Hovered") {}.roomBeamRow(1).environment(\.flayerHoverOverride, true)
                }
                .frame(width: 240)
                RoomStillCard(title: "Harbor Lights", image: FlayerRoomGalleryPicture.still(size: CGSize(width: 480, height: 270)), progress: 0.4, width: 180) {}
                    .environment(\.flayerHoverOverride, true)
            }
        }
        .frame(width: 540, height: 220, alignment: .topLeading)
    }

    private var environments: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.lg) {
            HStack(spacing: FlayerSpace.xl) {
                sample("BEFORE MACOS 26").environment(\.flayerSnapshot, FlayerSnapshotContext(legacyMaterials: true))
                sample("REDUCE TRANSPARENCY").environment(\.flayerAccessibility, FlayerAccessibilityOverride(reduceTransparency: true))
            }
            HStack(spacing: FlayerSpace.xl) {
                sample("INCREASE CONTRAST").environment(\.flayerAccessibility, FlayerAccessibilityOverride(increaseContrast: true))
                sample("REDUCE MOTION").environment(\.flayerAccessibility, FlayerAccessibilityOverride(reduceMotion: true))
            }
        }
    }
}
