import SwiftUI

/// An ordered shader stack being edited. Links carry their own identity so the same
/// shader can appear twice (for example two sharpening passes).
struct FlayerShaderChain: Equatable {
    struct Link: Identifiable, Equatable {
        let id = UUID()
        let shaderID: String
    }

    private(set) var links: [Link]

    init(_ shaderIDs: [String]) { links = shaderIDs.map { Link(shaderID: $0) } }

    var shaderIDs: [String] { links.map(\.shaderID) }

    mutating func append(_ shaderID: String) { links.append(Link(shaderID: shaderID)) }
    mutating func remove(at index: Int) { guard links.indices.contains(index) else { return }; links.remove(at: index) }
    mutating func removeAll() { links.removeAll() }
    mutating func replace(with shaderIDs: [String]) { links = shaderIDs.map { Link(shaderID: $0) } }

    /// Moves one link up (negative) or down (positive), clamped to the ends.
    mutating func move(at index: Int, by offset: Int) {
        guard links.indices.contains(index) else { return }
        let target = min(max(index + offset, 0), links.count - 1)
        guard target != index else { return }
        links.insert(links.remove(at: index), at: target)
    }

    /// Identifiers in the chain that the editor cannot offer: removed user files, or shaders this Mac cannot run.
    func problems(in choices: [MPVShaderChoice]) -> [String: String] {
        var result: [String: String] = [:]
        for id in shaderIDs where result[id] == nil {
            if let choice = choices.first(where: { $0.id == id }) {
                if let reason = choice.unavailableReason { result[id] = reason }
            } else {
                result[id] = FL("着色器文件夹中找不到这个文件，应用时会跳过")
            }
        }
        return result
    }
}

/// What the chain editor hands back: the shaders in order and the sharpening level of those that have one.
struct FlayerShaderChainEdit: Equatable {
    var ids: [String]
    var levels: [String: ShaderSharpenLevel]
}

/// 编辑缩放前 / 缩放后着色器: any bundled classic port, upscaler or user `.glsl`, in order.
struct FlayerShaderChainDialog: View {
    let title: String
    let presets: [FlayerShaderPreset]
    let choices: [MPVShaderChoice]
    let finish: (FlayerShaderChainEdit?) -> Void
    @StateObject private var chain: FlayerLocal<FlayerShaderChain>
    @StateObject private var levels: FlayerLocal<[String: ShaderSharpenLevel]>

    init(title: String, initial: [String], levels: [String: ShaderSharpenLevel] = [:], presets: [FlayerShaderPreset], choices: [MPVShaderChoice],
         finish: @escaping (FlayerShaderChainEdit?) -> Void) {
        self.title = title; self.presets = presets; self.choices = choices; self.finish = finish
        _chain = StateObject(wrappedValue: FlayerLocal(FlayerShaderChain(initial)))
        _levels = StateObject(wrappedValue: FlayerLocal(levels))
    }

    var body: some View {
        let links = chain.value.links
        let problems = chain.value.problems(in: choices)
        FlayerDialogFrame(title: title, symbol: "wand.and.stars", message: FL("从上到下依次处理。仅 mpv 内核可用；每个着色器作用在哪个画面阶段由它自身决定。"),
                          confirmTitle: FL("应用"), onCancel: { finish(nil) }, onConfirm: { finish(FlayerShaderChainEdit(ids: chain.value.shaderIDs, levels: shownLevels())) }) {
            if links.isEmpty {
                FlayerShortText(text: FL("链中还没有着色器。用下方「添加着色器」或「载入预设」开始。"), style: .surfaceBody)
                    .foregroundStyle(FlayerPalette.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: FlayerMetrics.shaderEmptyHeight)
                    .padding(.horizontal, FlayerSpace.md)
                    .background(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).fill(FlayerPalette.quietFill))
            } else {
                FlayerScrollView {
                    VStack(spacing: FlayerSpace.gap) {
                        ForEach(Array(links.enumerated()), id: \.element.id) { index, link in
                            row(index: index, link: link, count: links.count, problem: problems[link.shaderID])
                        }
                    }
                }
                .frame(maxHeight: FlayerMetrics.dialogListMaxHeight)
            }
            HStack(spacing: FlayerSpace.sm) {
                Menu {
                    ForEach(MPVShaderChoice.Group.allCases, id: \.self) { group in
                        let members = choices.filter { $0.group == group }
                        if !members.isEmpty {
                            Section(group.title) {
                                ForEach(members) { choice in
                                    Button(choice.unavailableReason == nil ? choice.name : choice.name + FL("（此 Mac 不支持）")) { chain.value.append(choice.id) }
                                        .disabled(choice.unavailableReason != nil)
                                        .help(choice.note ?? "")
                                }
                            }
                        }
                    }
                } label: { FlayerMenuCapsuleLabel(title: FL("添加着色器"), symbol: "plus") }
                    .menuStyle(.button).menuIndicator(.hidden)
                    .buttonStyle(FlayerPressStyle(focusShape: .capsule)).focusEffectDisabled()
                    .fixedSize()
                Menu {
                    ForEach(presets) { preset in Button(preset.name) { chain.value.replace(with: preset.shaderIDs) } }
                } label: { FlayerMenuCapsuleLabel(title: FL("载入预设")) }
                    .menuStyle(.button).menuIndicator(.hidden)
                    .buttonStyle(FlayerPressStyle(focusShape: .capsule)).focusEffectDisabled()
                    .fixedSize()
                Spacer()
                FlayerPillButton(title: FL("清空"), style: .secondary, isEnabled: !links.isEmpty) { chain.value.removeAll() }
            }
        }
    }

    /// The level shown for every shader that has one, so what the picker displays is what gets stored.
    private func shownLevels() -> [String: ShaderSharpenLevel] {
        var result: [String: ShaderSharpenLevel] = [:]
        for id in chain.value.shaderIDs where choices.first(where: { $0.id == id })?.hasLevels == true { result[id] = levels.value[id] ?? .standard }
        return result
    }

    private func row(index: Int, link: FlayerShaderChain.Link, count: Int, problem: String?) -> some View {
        let choice = choices.first { $0.id == link.shaderID }
        let name = choice?.name ?? link.shaderID
        return FlayerPanel(padding: FlayerSpace.md) {
            VStack(alignment: .leading, spacing: FlayerSpace.gap) {
                HStack(spacing: FlayerSpace.sm) {
                    Text("\(index + 1)").flayerFont(.time).foregroundStyle(FlayerPalette.textTertiary).frame(width: FlayerMetrics.dialogIndexWidth)
                    VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                        Text(name).flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1)
                        if let problem { Text(problem).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warning).lineLimit(2) }
                        else if let note = choice?.note { Text(note).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(2) }
                    }
                    Spacer(minLength: FlayerSpace.xs)
                    FlayerIconButton(symbol: "chevron.up", label: FL("上移 \(name)"), size: FlayerMetrics.rowButton, isEnabled: index > 0) { chain.value.move(at: index, by: -1) }
                    FlayerIconButton(symbol: "chevron.down", label: FL("下移 \(name)"), size: FlayerMetrics.rowButton, isEnabled: index < count - 1) { chain.value.move(at: index, by: 1) }
                    FlayerIconButton(symbol: "minus.circle", label: FL("移除 \(name)"), size: FlayerMetrics.rowButton) { chain.value.remove(at: index) }
                }
                if choice?.hasLevels == true {
                    // The sharpening level gets a row of its own: label on the left, the choice at the trailing edge.
                    FlayerFormRow(FL("强度")) {
                        FlayerChoiceMenu(label: FL("\(name) 的强度"),
                                         selection: Binding(get: { levels.value[link.shaderID] ?? .standard }, set: { levels.value[link.shaderID] = $0 }),
                                         items: ShaderSharpenLevel.allCases.map { ($0, $0.title) })
                    }
                    .padding(.leading, FlayerSpace.xl)
                }
            }
        }
    }
}
