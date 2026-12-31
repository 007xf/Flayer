import SwiftUI

/// The ground drawn by SwiftUI, for offscreen pictures, where the window's own layers are not in the tree.
struct RoomGroundView: View {
    let stage: RoomStage

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                Color(nsColor: stage.ink.color)
                if let ground = stage.ground {
                    Image(decorative: stage.focus == .soft ? ground.soft : ground.clear, scale: 1).resizable().interpolation(.high)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                }
                if stage.focus == .list { shade(height: proxy.size.height) }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func shade(height: CGFloat) -> some View {
        let ink = Color(nsColor: stage.ink.color), height = max(height, 1)
        return LinearGradient(stops: RoomPalette.listShade.map { .init(color: ink.opacity($0.alpha), location: $0.at) }, startPoint: .leading, endPoint: .trailing)
            .overlay {
                LinearGradient(stops: [.init(color: ink, location: min(RoomMetrics.headEnd / height, 1)), .init(color: ink.opacity(0), location: min(RoomMetrics.headFade / height, 1))],
                               startPoint: .top, endPoint: .bottom)
                    .opacity(Double(stage.ground?.head ?? 0))
            }
            .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.50), .init(color: .clear, location: 0.70)], startPoint: .top, endPoint: .bottom))
    }
}
