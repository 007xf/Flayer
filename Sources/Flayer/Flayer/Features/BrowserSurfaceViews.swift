import SwiftUI

/// A column of at most `maxWidth`, centred in its container both ways. Content taller than the container scrolls, so a
/// short page (an add form, the live browser's start page) never sits in one corner of an empty window.
struct FlayerCenteredColumn<Content: View>: View {
    var maxWidth: CGFloat
    var padding: CGFloat = FlayerSpace.xl
    var alignment: Alignment = .center
    @ViewBuilder let content: Content

    var body: some View {
        GeometryReader { proxy in
            FlayerScrollView {
                content
                    .frame(maxWidth: maxWidth)
                    .padding(padding)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: alignment)
            }
        }
    }
}
