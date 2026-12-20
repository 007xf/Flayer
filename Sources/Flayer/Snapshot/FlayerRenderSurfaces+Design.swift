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
            .padding(.top, FlayerMetrics.sidebarBrandTop)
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
            FlayerRow(title: "Playing item: the accent glyph alone", symbol: "play.fill", isPlaying: true) {}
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
