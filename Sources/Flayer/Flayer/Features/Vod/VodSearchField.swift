import SwiftUI

/// What the page of 影视 does with what is typed and pressed in its search field.
@MainActor final class VodSearchKeys: ObservableObject {
    var typed: (String) -> Void = { _ in }
    var submit: () -> Void = {}
    /// Escape in the field, and whether an input method is composing; false leaves the key to others.
    var escape: (_ composing: Bool) -> Bool = { _ in false }
}

/// What the search field of 影视 shows and does. The field stands in the window's top row, away from the page, and the row keeps the view
/// it was given (`RoomBarItems.field`): so the page writes here what it knows, and the field reads it.
@MainActor @Observable final class VodSearchModel {
    var text = ""
    var isEnabled = false
    /// Raised by ⌘F.
    var focusRequest = 0
    /// The page was entered with nothing to look at: the field takes the keyboard as soon as it stands in the row.
    var wantsFocus = false
    /// The page owns this. What it does leads back to this model, so the model does not hold it: the two would keep each other for ever.
    @ObservationIgnored weak var keys: VodSearchKeys?
}

struct VodSearchField: View {
    let model: VodSearchModel
    @StateObject private var entered = FlayerLocal(0)
    @Environment(\.roomCover) private var cover

    var body: some View {
        // Under a list screen or a dialog only the ground is left, as with the page.
        let isCovered = cover?.isCovered == true
        FlayerField(placeholder: FL("搜索影视"), text: Binding(get: { model.text }, set: { model.text = $0; model.keys?.typed($0) }), style: .search,
                    onSubmit: { model.keys?.submit() }, focusRequest: model.focusRequest + entered.value)
            .disabled(!model.isEnabled)
            .onKeyPress(.escape) { model.keys?.escape(FlayerInputOwnership.composingForCurrentEvent) == true ? .handled : .ignored }
            .task(id: model.wantsFocus) {
                guard model.wantsFocus else { return }
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled else { return }
                model.wantsFocus = false
                entered.value += 1
            }
            .opacity(isCovered ? 0 : 1)
            .allowsHitTesting(!isCovered)
            .accessibilityHidden(isCovered)
            .flayerLayoutProbe("vod.search")
    }
}
