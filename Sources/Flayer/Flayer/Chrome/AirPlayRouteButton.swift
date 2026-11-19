import AVKit
import SwiftUI

/// The system AirPlay route picker for the coordinator's AVPlayer. There is no API to
/// open it programmatically, so every path to AirPlay ends with the user clicking it.
struct FlayerRoutePickerView: NSViewRepresentable {
    let player: AVPlayer
    let ui: FlayerUIState

    func makeCoordinator() -> Coordinator { Coordinator(ui: ui) }

    func makeNSView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.player = player
        view.isRoutePickerButtonBordered = false
        view.setRoutePickerButtonColor(NSColor(FlayerPalette.OnVideo.text), for: .normal)
        view.setRoutePickerButtonColor(NSColor(FlayerPalette.OnVideo.text).withAlphaComponent(FlayerPalette.textOpacity(.secondary)), for: .normalHighlighted)
        view.setRoutePickerButtonColor(NSColor(FlayerPalette.accent), for: .active)
        view.setRoutePickerButtonColor(FlayerPalette.activeRouteNS, for: .activeHighlighted)
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: AVRoutePickerView, context: Context) {
        if view.player !== player { view.player = player }
        context.coordinator.ui = ui
    }

    static func dismantleNSView(_ view: AVRoutePickerView, coordinator: Coordinator) {
        view.delegate = nil
        view.player = nil
        coordinator.endPresentation()
    }

    @MainActor
    final class Coordinator: NSObject, @preconcurrency AVRoutePickerViewDelegate {
        var ui: FlayerUIState
        private var presenting = false

        init(ui: FlayerUIState) { self.ui = ui }

        func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            presenting = true
            ui.routePickerOpen = true
        }

        func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            endPresentation()
        }

        func endPresentation() {
            guard presenting else { return }
            presenting = false
            ui.routePickerOpen = false
            ui.routePickerRevealed = false
            ui.noteActivity()
        }
    }
}

/// Transport-bar AirPlay control: the route picker when AVPlayer owns the media, a menu
/// that switches to the system engine when mpv plays something AVFoundation can play,
/// and a disabled icon that explains why otherwise.
struct AirPlayRouteButton: View {
    let session: FlayerSession
    /// The glyph the system picker draws on macOS, so the control keeps one shape across engines.
    private static let symbol = "airplayaudio"

    var body: some View {
        let route = session.controller.route
        Group {
            switch route.offer {
            case .ready?:
                FlayerRoutePickerView(player: session.controller.avEngine.player, ui: session.ui)
                    .frame(width: FlayerMetrics.iconButton, height: FlayerMetrics.iconButton)
                    .help(route.externalPlaybackActive ? FL("AirPlay（正在投放）") : "AirPlay")
            case .switchToSystemEngine?:
                Menu {
                    Button(FL("切换到系统内核以使用 AirPlay")) { session.switchEngineForAirPlay() }
                    Divider()
                    Text(FL("只投声音：在控制中心选 AirPlay 扬声器（mpv 跟随系统输出，前提是未固定输出设备）"))
                } label: {
                    Image(systemName: Self.symbol)
                        .font(.flayerGlyph(FlayerGlyph.md, weight: .semibold))
                        .foregroundStyle(FlayerPalette.textPrimary)
                        .frame(width: FlayerMetrics.iconButton, height: FlayerMetrics.iconButton)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("AirPlay")
            case .unavailable(let reason)?:
                disabledIcon.help(reason)
            case nil:
                disabledIcon.help(FL("打开媒体后可使用 AirPlay"))
            }
        }
        .accessibilityLabel("AirPlay")
    }

    private var disabledIcon: some View {
        Image(systemName: Self.symbol)
            .font(.flayerGlyph(FlayerGlyph.md, weight: .semibold))
            .foregroundStyle(FlayerPalette.textDisabled)
            .frame(width: FlayerMetrics.iconButton, height: FlayerMetrics.iconButton)
            .contentShape(Rectangle())
    }

    /// Narrow bars show the button only on request or while AirPlay video is active.
    static func isShown(compact: Bool, session: FlayerSession) -> Bool {
        !compact || session.ui.routePickerRevealed || session.controller.route.externalPlaybackActive
    }
}

/// 更多 › AirPlay… for narrow windows.
struct AirPlayMoreMenuItems: View {
    let session: FlayerSession

    var body: some View {
        switch session.controller.route.offer {
        case .ready?:
            Button("AirPlay…") { session.revealRoutePicker() }
        case .switchToSystemEngine?:
            Button(FL("切换到系统内核以使用 AirPlay")) { session.switchEngineForAirPlay() }
        case .unavailable(let reason)?:
            Button("AirPlay…") {}.disabled(true)
            Text(reason)
        case nil:
            Button("AirPlay…") {}.disabled(true)
        }
    }
}

/// Shown instead of the (black) local picture while a receiver plays the video.
struct AirPlayActiveBackdrop: View {
    let session: FlayerSession

    var body: some View {
        ZStack {
            RadialGradient(colors: [FlayerPalette.airPlayBackdropGlow, FlayerPalette.OnVideo.canvas],
                           center: .center, startRadius: 20, endRadius: 520)
            VStack(spacing: 0) {
                Spacer()
                VStack(spacing: FlayerSpace.control) {
                    Image(systemName: "airplayvideo")
                        .font(.flayerGlyph(FlayerGlyph.display, weight: .light))
                        .foregroundStyle(FlayerPalette.played)
                    Text(FL("正在通过 AirPlay 播放")).flayerFont(.headline).foregroundStyle(FlayerPalette.textPrimary)
                    if let title = session.model.media?.title, !title.isEmpty {
                        Text(title).flayerFont(.caption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
                    }
                }
                .padding(.horizontal, FlayerSpace.xl)
                .padding(.vertical, FlayerSpace.lg + FlayerSpace.xxs)
                .flayerGlass(.chrome, cornerRadius: FlayerRadius.md)
                .flayerShadow(.hud)
                .padding(.horizontal, FlayerMetrics.airPlayBackdropGutter)
                Spacer()
                // Keeps the card clear of the centred play/pause indicator.
                Spacer()
            }
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}

extension FlayerSession {
    /// Reopens the current media on AVFoundation at the same position; the route picker
    /// then replaces the menu and the user picks the receiver from it.
    func switchEngineForAirPlay() {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.controller.switchEngine(.avfoundation)
                self.ui.routePickerRevealed = true
                self.ui.showOSD(FL("已切换到系统内核，再点一次 AirPlay 按钮选择接收设备"), symbol: "airplayvideo")
            } catch is CancellationError {
            } catch let error as FlayerError where error.category == .cancelled {
            } catch {
                self.report(error as? FlayerError ?? FlayerError(category: .engineUnavailable, message: FL("切换内核失败"), detail: error.localizedDescription))
            }
        }
    }

    func revealRoutePicker() {
        ui.routePickerRevealed = true
        ui.showOSD(FL("点击 AirPlay 按钮选择接收设备"), symbol: "airplayvideo")
    }
}
