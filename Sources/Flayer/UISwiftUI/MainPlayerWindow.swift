import SwiftUI
import AppKit
import AVFoundation
import UniformTypeIdentifiers
import Combine

// MARK: - Main player window
//
// PlayerRootView is the SwiftUI root installed by FlayerApp. It hosts the
// video surface + playlist sidebar split (HSplitView), a classic-style top
// bar, the OSD, subtitle overlay and the transport controls. Mini-player mode
// swaps in MiniPlayerView. The window chrome is managed by AppDelegate and
// PlayerWindowConfigurator.

struct PlayerRootView: View {
    @EnvironmentObject private var app: AppState

    var body: some View {
        PlayerRootContent(
            playback: app.playback,
            playlist: app.playlist,
            settingsStore: app.settings,
            themes: app.themes
        )
        .environmentObject(app)
    }
}

struct PlayerRootContent: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject var playback: PlaybackEngine
    @ObservedObject var playlist: PlaylistStore
    @ObservedObject var settingsStore: SettingsStore
    @ObservedObject var themes: ThemeManager

    @State private var controlsVisible = true
    @State private var hideWorkItem: DispatchWorkItem?
    @State private var dropTargeted = false
    @State private var showPlayInfo = false
    @State private var showAbout = false

    private var theme: Theme { themes.current }
    private var settings: AppSettings { settingsStore.settings }
    private var ui: UISettings { settingsStore.settings.ui }

    var body: some View {
        ZStack {
            theme.colors.backgroundC.ignoresSafeArea()
            if app.isMiniPlayer {
                MiniPlayerView(playback: playback, playlist: playlist, settingsStore: settingsStore)
                    .padding(8)
            } else {
                fullPlayer
            }
        }
        .playerTheme(theme)
        .background(
            WindowAccessor { window in
                guard let window else { return }
                Task { @MainActor in
                    PlayerKeyMonitor.shared.install(app: self.app, window: window)
                }
            }
        )
        .playerWindowConfiguration(settingsStore: settingsStore, miniPlayer: app.isMiniPlayer)
        .sheet(isPresented: $showPlayInfo) {
            PlayInfoView().environmentObject(app).playerTheme(theme)
        }
        .sheet(isPresented: $showAbout) {
            AboutPane().environmentObject(app).playerTheme(theme).frame(width: 480, height: 440)
        }
        .onReceive(NotificationCenter.default.publisher(for: .playerShowPlayInfo)) { _ in
            showPlayInfo = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .playerShowAbout)) { _ in
            showAbout = true
        }
        .onAppear { revealControls() }
        .onDisappear { PlayerKeyMonitor.shared.uninstall() }
        .onChange(of: playback.state) { _, _ in revealControls() }
        .onChange(of: app.isMiniPlayer) { _, _ in revealControls() }
        .onChange(of: app.isFullscreen) { _, _ in revealControls() }
    }

    // MARK: Full layout

    private var fullPlayer: some View {
        VStack(spacing: 0) {
            if topBarVisible {
                topBar
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            HSplitView {
                videoStage
                    .frame(minWidth: 480, maxWidth: .infinity, maxHeight: .infinity)
                if app.isPlaylistVisible {
                    PlaylistView(playlist: playlist, settingsStore: settingsStore)
                        .frame(minWidth: 240,
                               idealWidth: CGFloat(theme.metrics.playlistWidth),
                               maxWidth: 560,
                               maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if ui.showStatusBar && !app.isFullscreen {
                statusBar
            }
        }
        .background(theme.colors.backgroundC)
    }

    private var topBarVisible: Bool {
        !app.isFullscreen && controlsVisible
    }

    // MARK: Top bar

    private var topBar: some View {
        HStack(spacing: 6) {
            ZStack(alignment: .leading) {
                WindowDragArea()
                HStack(spacing: 8) {
                    Image(systemName: "play.rectangle.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(theme.colors.accentC)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(titleText)
                            .font(PlayerFont.ui(theme.metrics.titleFontSize, weight: .semibold, theme: theme))
                            .foregroundStyle(theme.colors.titleBarTextC)
                            .lineLimit(1)
                        Text(subtitleText)
                            .font(PlayerFont.ui(theme.metrics.smallFontSize - 1, theme: theme))
                            .foregroundStyle(theme.colors.secondaryTextC)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 10)
                .allowsHitTesting(false)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: CGFloat(theme.metrics.titleBarHeight))

            PlayerIconButton(icon: "folder", help: L("menu.openFile", "Open File…")) { app.openFilePanel() }
            PlayerIconButton(icon: "info.circle", help: L("menu.playInfo", "Play Info")) { showPlayInfo = true }
            PlayerIconButton(icon: "pin", help: L("settings.alwaysOnTop", "Always on top"),
                             active: ui.alwaysOnTop) {
                settingsStore.settings.ui.alwaysOnTop.toggle()
            }
            PlayerIconButton(icon: app.isPlaylistVisible ? "sidebar.right" : "sidebar.left",
                             help: L("controls.playlist", "Playlist"),
                             active: app.isPlaylistVisible) { app.togglePlaylist() }
            PlayerIconButton(icon: "pip", help: L("menu.miniPlayer", "Mini Player")) { app.toggleMiniPlayer() }
            PlayerIconButton(icon: "gearshape", help: L("controls.settings", "Settings")) { app.openSettings() }
            PlayerIconButton(icon: "xmark", help: L("button.close", "Close")) {
                NSApp.keyWindow?.performClose(nil)
            }
        }
        .padding(.leading, app.isFullscreen ? 8 : 70)
        .padding(.trailing, 8)
        .background(
            ZStack {
                theme.colors.titleBarC.opacity(0.95)
                WindowDragArea().allowsHitTesting(true)
            }
        )
        .onHover { inside in if inside { revealControls() } }
    }

    // MARK: Video stage

    private var videoStage: some View {
        ZStack {
            theme.colors.videoBackgroundC
            stageContent
            subtitleLayer
            osdLayer
            controlsLayer
            if dropTargeted { dropOverlay }
        }
        .clipped()
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            if case .active = phase { revealControls() }
        }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $dropTargeted) { providers in
            FileDropLoader.loadURLs(providers) { urls in
                Task { @MainActor in
                    guard !urls.isEmpty else { return }
                    app.openFiles(urls)
                }
            }
            return true
        }
    }

    @ViewBuilder
    private var stageContent: some View {
        if playback.state == .idle && playback.currentSource == nil {
            emptyState
        } else if playback.isVideo || playback.videoNaturalSize != .zero {
            PlayerSurfaceView(
                player: playback.player,
                naturalSize: playback.videoNaturalSize,
                aspectMode: settings.video.aspectRatio,
                customAspect: settings.video.customAspect,
                rotation: settings.video.rotate,
                flipHorizontal: settings.video.flipHorizontal,
                flipVertical: settings.video.flipVertical,
                onSingleClick: { revealControls(); app.playPause() },
                onDoubleClick: {
                    if settingsStore.settings.ui.fullscreenOnDoubleClick { app.toggleFullscreen() }
                },
                onContextMenu: { event in presentContextMenu(event) },
                onScrollVolume: { delta in app.changeVolume(by: Float(delta)) },
                onScrollSeek: { delta in app.seek(by: delta) },
                onMouseMoved: { revealControls() }
            )
        } else {
            audioOnlyState
        }

        if playback.state == .loading {
            ProgressView()
                .progressViewStyle(.circular)
                .controlSize(.large)
                .tint(theme.colors.accentC)
        }
        if let error = playback.errorMessage {
            errorCard(error)
        }
    }

    private var subtitleLayer: some View {
        VStack {
            Spacer()
            SubtitleOverlayView(
                text: app.currentSubtitleText,
                settings: settingsStore.settings.subtitles,
                fallbackColor: theme.colors.subtitleTextC
            )
            .padding(.horizontal, 40)
            .padding(.bottom, subtitleBottomPadding)
            .allowsHitTesting(false)
        }
        .animation(.easeInOut(duration: 0.12), value: app.currentSubtitleText)
    }

    private var subtitleBottomPadding: CGFloat {
        var padding = CGFloat(settingsStore.settings.subtitles.bottomMargin)
        if showControls {
            padding += CGFloat(theme.metrics.controlBarHeight)
        }
        return padding
    }

    private var osdLayer: some View {
        VStack {
            HStack {
                OSDView(message: app.osdMessage ?? "", osdEnabled: ui.osdEnabled)
                Spacer()
            }
            Spacer()
        }
        .padding(18)
        .animation(.easeInOut(duration: 0.18), value: app.osdMessage)
        .allowsHitTesting(false)
    }

    private var controlsLayer: some View {
        VStack {
            Spacer()
            if showControls {
                PlayerControlsView(playback: playback, playlist: playlist, settingsStore: settingsStore)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .onHover { inside in if inside { revealControls() } }
            }
        }
        .animation(.easeInOut(duration: 0.25), value: showControls)
    }

    private var showControls: Bool {
        controlsVisible || !playback.state.isPlaying
    }

    // MARK: Empty / audio states

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "play.rectangle.on.rectangle")
                .font(.system(size: 56, weight: .ultraLight))
                .foregroundStyle(theme.colors.accentC.opacity(0.75))
            VStack(spacing: 4) {
                Text(AppInfo.name)
                    .font(PlayerFont.ui(theme.metrics.titleFontSize + 7, weight: .semibold, theme: theme))
                    .foregroundStyle(theme.colors.foregroundC)
                Text(L("player.noMedia", "Open a media file to start playback"))
                    .font(PlayerFont.ui(theme.metrics.fontSize, theme: theme))
                    .foregroundStyle(theme.colors.secondaryTextC)
            }
            HStack(spacing: 10) {
                Button(L("menu.openFile", "Open File…")) { app.openFilePanel() }
                    .buttonStyle(.borderedProminent)
                    .tint(theme.colors.accentC)
                Button(L("menu.openURL", "Open URL…")) { app.openURLPanel() }
                    .buttonStyle(.bordered)
                Button(L("menu.openFolder", "Open Folder…")) {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    if panel.runModal() == .OK, let url = panel.url {
                        let added = playlist.addFolder(url: url)
                        if let first = added.first { app.open(first) }
                    }
                }
                .buttonStyle(.bordered)
            }
            Text(L("player.dropHint", "Drop media files here"))
                .font(PlayerFont.ui(theme.metrics.smallFontSize, theme: theme))
                .foregroundStyle(theme.colors.secondaryTextC.opacity(0.8))
                .padding(.top, 4)
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var audioOnlyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "waveform.circle")
                .font(.system(size: 88, weight: .ultraLight))
                .foregroundStyle(theme.colors.accentC.opacity(0.85))
                .symbolEffect(.variableColor.iterative, options: .repeating, isActive: playback.state.isPlaying)
            Text(titleText)
                .font(PlayerFont.ui(theme.metrics.titleFontSize + 4, weight: .semibold, theme: theme))
                .foregroundStyle(theme.colors.foregroundC)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            if !playback.metadata.artist.isEmpty || !playback.metadata.album.isEmpty {
                Text([playback.metadata.artist, playback.metadata.album]
                    .filter { !$0.isEmpty }.joined(separator: " — "))
                    .font(PlayerFont.ui(theme.metrics.fontSize, theme: theme))
                    .foregroundStyle(theme.colors.secondaryTextC)
            }
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorCard(_ message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 30))
                .foregroundStyle(theme.colors.errorC)
            Text(L("error.playback", "Playback failed"))
                .font(PlayerFont.ui(theme.metrics.fontSize + 2, weight: .semibold, theme: theme))
                .foregroundStyle(theme.colors.foregroundC)
            Text(message)
                .font(PlayerFont.ui(theme.metrics.smallFontSize, theme: theme))
                .foregroundStyle(theme.colors.secondaryTextC)
                .multilineTextAlignment(.center)
                .lineLimit(3)
            Button(L("button.close", "Close")) { playback.unload() }
                .buttonStyle(.bordered)
        }
        .padding(20)
        .background(RoundedRectangle(cornerRadius: 10).fill(theme.colors.controlC.opacity(0.95)))
        .padding(40)
    }

    private var dropOverlay: some View {
        ZStack {
            theme.colors.backgroundC.opacity(0.7)
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(theme.colors.accentC, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                .padding(18)
            VStack(spacing: 8) {
                Image(systemName: "arrow.down.doc.fill")
                    .font(.system(size: 32))
                    .foregroundStyle(theme.colors.accentC)
                Text(L("player.dropHint", "Drop media files here"))
                    .font(PlayerFont.ui(theme.metrics.fontSize + 2, weight: .semibold, theme: theme))
                    .foregroundStyle(theme.colors.foregroundC)
            }
        }
        .allowsHitTesting(false)
    }

    // MARK: Status bar

    private var statusBar: some View {
        HStack(spacing: 14) {
            Label(String(Int(playback.videoNaturalSize.width)) + "x" + String(Int(playback.videoNaturalSize.height)),
                  systemImage: "rectangle.on.rectangle")
            if let video = playback.metadata.videoTracks.first, !video.codec.isEmpty {
                Label(video.codec.uppercased(), systemImage: "film")
            }
            if let audio = playback.metadata.audioTracks.first, !audio.codec.isEmpty {
                Label(audio.codec.uppercased(), systemImage: "waveform")
            }
            if app.subtitles.externalURL != nil {
                Label(L("status.subtitle", "Subtitle"), systemImage: "captions.bubble")
            }
            Spacer()
            Text(L("status.speed", "Speed") + " " + String(format: "%.2fx", playback.rate))
            Text(L("status.volume", "Volume") + " " + String(Int(playback.volume * 100)) + "%")
            Text(String(playlist.items.count) + " " + L("status.items", "items"))
        }
        .labelStyle(.titleAndIcon)
        .font(PlayerFont.ui(theme.metrics.smallFontSize - 1, theme: theme))
        .foregroundStyle(theme.colors.secondaryTextC)
        .padding(.horizontal, 10)
        .frame(height: 20)
        .background(theme.colors.titleBarC)
    }

    // MARK: Titles

    private var titleText: String {
        if !app.currentSourceTitle.isEmpty { return app.currentSourceTitle }
        if !playback.mediaTitle.isEmpty { return playback.mediaTitle }
        return AppInfo.name
    }

    private var subtitleText: String {
        guard let source = playback.currentSource else {
            return "Native macOS video player"
        }
        if source.isLocalFile {
            return source.url.deletingLastPathComponent().path
        }
        return source.url.absoluteString
    }

    // MARK: Actions

    private func presentContextMenu(_ event: NSEvent) {
        let menu = PlayerContextMenu.makeMenu(for: app)
        let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? .zero
        menu.popUp(positioning: nil, at: point, in: nil)
    }

    private func revealControls() {
        if !controlsVisible {
            withAnimation(.easeOut(duration: 0.2)) { controlsVisible = true }
        }
        hideWorkItem?.cancel()
        guard playback.state.isPlaying else { return }
        let item = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.3)) { controlsVisible = false }
        }
        hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8, execute: item)
    }
}

// MARK: - Video surface

struct PlayerSurfaceView: NSViewRepresentable {
    let player: AVPlayer
    let naturalSize: CGSize
    let aspectMode: AspectRatioMode
    let customAspect: Double
    let rotation: Int
    let flipHorizontal: Bool
    let flipVertical: Bool
    var onSingleClick: () -> Void = {}
    var onDoubleClick: () -> Void = {}
    var onContextMenu: (NSEvent) -> Void = { _ in }
    var onScrollVolume: (Double) -> Void = { _ in }
    var onScrollSeek: (Double) -> Void = { _ in }
    var onMouseMoved: () -> Void = {}

    func makeNSView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.playerLayer.player = player
        apply(to: view)
        return view
    }

    func updateNSView(_ nsView: PlayerLayerView, context: Context) {
        apply(to: nsView)
    }

    private func apply(to view: PlayerLayerView) {
        if view.playerLayer.player !== player {
            view.playerLayer.player = player
        }
        view.naturalSize = naturalSize
        view.aspectMode = aspectMode
        view.customAspect = customAspect
        view.rotation = rotation
        view.flipHorizontal = flipHorizontal
        view.flipVertical = flipVertical
        view.onSingleClick = onSingleClick
        view.onDoubleClick = onDoubleClick
        view.onContextMenu = onContextMenu
        view.onScrollVolume = onScrollVolume
        view.onScrollSeek = onScrollSeek
        view.onMouseMoved = onMouseMoved
        view.needsLayout = true
    }
}

/// Hosts the AVPlayerLayer produced by PlaybackEngine.player. The layer is
/// resized on every layout change to reproduce the classic aspect handling:
/// original / 16:9 / 4:3 / custom ratios letterbox the video inside the stage,
/// fill-screen uses aspect-fill, and rotation/flip are applied as layer
/// transforms (so the underlying AVPlayer keeps decoding untouched).
final class PlayerLayerView: NSView {
    let playerLayer = AVPlayerLayer()

    var naturalSize: CGSize = .zero
    var aspectMode: AspectRatioMode = .original
    var customAspect: Double = 0
    var rotation: Int = 0
    var flipHorizontal = false
    var flipVertical = false
    var onSingleClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    var onContextMenu: ((NSEvent) -> Void)?
    var onScrollVolume: ((Double) -> Void)?
    var onScrollSeek: ((Double) -> Void)?
    var onMouseMoved: (() -> Void)?

    private var trackingArea: NSTrackingArea?
    private var pendingSingleClick: DispatchWorkItem?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
        playerLayer.videoGravity = .resize
        playerLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func layout() {
        super.layout()
        layoutPlayerLayer()
    }

    private func layoutPlayerLayer() {
        let size = bounds.size
        guard size.width > 1, size.height > 1 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let rotated = rotation == 90 || rotation == 270
        let displayAspect: CGFloat
        switch aspectMode {
        case .original:
            displayAspect = naturalSize.width > 0 && naturalSize.height > 0
                ? naturalSize.width / naturalSize.height
                : 16.0 / 9.0
        case .ratio16x9:
            displayAspect = 16.0 / 9.0
        case .ratio4x3:
            displayAspect = 4.0 / 3.0
        case .fillScreen:
            displayAspect = 0
        case .custom:
            displayAspect = customAspect > 0 ? CGFloat(customAspect) : (naturalSize.width > 0 && naturalSize.height > 0 ? naturalSize.width / naturalSize.height : 16.0 / 9.0)
        }

        var layerSize: CGSize
        if aspectMode == .fillScreen {
            layerSize = size
            playerLayer.videoGravity = .resizeAspectFill
        } else {
            let aspect = rotated && displayAspect > 0 ? 1 / displayAspect : displayAspect
            var displaySize = size
            if aspect > 0 {
                if size.width / size.height > aspect {
                    displaySize = CGSize(width: size.height * aspect, height: size.height)
                } else {
                    displaySize = CGSize(width: size.width, height: size.width / aspect)
                }
            }
            layerSize = rotated ? CGSize(width: displaySize.height, height: displaySize.width) : displaySize
            playerLayer.videoGravity = .resize
        }

        playerLayer.bounds = CGRect(origin: .zero, size: layerSize)
        playerLayer.position = CGPoint(x: size.width / 2, y: size.height / 2)
        var transform = CATransform3DIdentity
        transform = CATransform3DRotate(transform, CGFloat(rotation) * .pi / 180, 0, 0, 1)
        if flipHorizontal { transform = CATransform3DScale(transform, -1, 1, 1) }
        if flipVertical { transform = CATransform3DScale(transform, 1, -1, 1) }
        playerLayer.transform = transform
        CATransaction.commit()
    }

    // MARK: Tracking

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                  owner: self,
                                  userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        onMouseMoved?()
    }

    override func mouseEntered(with event: NSEvent) {
        onMouseMoved?()
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if event.clickCount == 2 {
            pendingSingleClick?.cancel()
            pendingSingleClick = nil
            onDoubleClick?()
            return
        }
        pendingSingleClick?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.onSingleClick?()
        }
        pendingSingleClick = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    override func rightMouseDown(with event: NSEvent) {
        onContextMenu?(event)
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 10 : event.scrollingDeltaY
        guard abs(delta) > 0.01 else { return }
        if event.modifierFlags.contains(.control) {
            onScrollSeek?(delta > 0 ? 5 : -5)
        } else {
            onScrollVolume?(delta > 0 ? 0.05 : -0.05)
        }
    }
}

// MARK: - File drop helper

enum FileDropLoader {
    static func loadURLs(_ providers: [NSItemProvider], completion: @escaping ([URL]) -> Void) {
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                var resolved: URL?
                if let data = item as? Data {
                    resolved = URL(dataRepresentation: data, relativeTo: nil)
                } else if let nsurl = item as? NSURL {
                    resolved = nsurl as URL
                } else if let string = item as? String {
                    resolved = URL(fileURLWithPath: string)
                }
                guard let url = resolved else { return }
                lock.lock()
                urls.append(url)
                lock.unlock()
            }
        }
        group.notify(queue: .main) {
            completion(urls)
        }
    }
}
