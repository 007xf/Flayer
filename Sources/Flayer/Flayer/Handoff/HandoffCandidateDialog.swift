import SwiftUI

/// A snapshot of the choices of a single hand-off. A choice is only an ID; the live caller checks it again before playing.
struct HandoffCandidateDialog: View {
    let prompt: HandoffCandidatePrompt
    let finish: (UUID?) -> Void
    @StateObject private var selection: FlayerLocal<UUID?>
    @FocusState private var pickerFocused: Bool
    @Environment(\.flayerTextScale) private var textScale

    static let visibleRows = 6

    init(prompt: HandoffCandidatePrompt, selection: UUID? = nil, finish: @escaping (UUID?) -> Void) {
        self.prompt = prompt
        self.finish = finish
        _selection = StateObject(wrappedValue: FlayerLocal(selection ?? prompt.candidates.first?.id))
    }

    static func caption(for video: HandoffArrival) -> String {
        guard let size = video.size else { return video.folderName }
        return video.folderName + " · " + FlayerFileFacts.size(size)
    }

    var body: some View {
        let title = HandoffDownloadNotice.shortened(prompt.resourceTitle)
        FlayerDialogFrame(title: FL("选择要播放的视频"), symbol: "play.rectangle",
                          message: FL("这些视频是在你交给夸克保存“\(verbatim: title)”之后出现在网盘里的。只有你选中的视频会被播放。"),
                          confirmTitle: FL("就是这个，播放"), canConfirm: selection.value != nil, isDestructive: false,
                          onCancel: { finish(nil) }, onConfirm: { finish(selection.value) }) {
            if prompt.candidates.count > Self.visibleRows {
                FlayerScrollView { choices }
                    .frame(height: CGFloat(Self.visibleRows) * rowHeight)
            } else {
                choices
            }
        }
        .defaultFocus($pickerFocused, true)
    }

    private var rowHeight: CGFloat {
        (FlayerMetrics.sidebarRowHeight + FlayerSpace.sm) * max(1, textScale)
    }

    private var choices: some View {
        Picker(FL("候选视频"), selection: $selection.value) {
            ForEach(prompt.candidates) { item in
                let caption = Self.caption(for: item)
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    Text(verbatim: item.name)
                        .flayerFont(.rowLabel)
                        .foregroundStyle(FlayerPalette.textPrimary)
                        .flayerFullText(item.name)
                    Text(verbatim: caption)
                        .flayerFont(.cardCaption)
                        .foregroundStyle(FlayerPalette.textSecondary)
                        .flayerFullText(caption)
                }
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: item.name))
                .accessibilityValue(Text(verbatim: caption))
                .tag(Optional(item.id))
            }
        }
        .pickerStyle(.radioGroup)
        .labelsHidden()
        .accessibilityLabel(FL("候选视频"))
        .focused($pickerFocused)
    }
}
