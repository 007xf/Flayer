import AppKit

// MARK: - AppKit settings controls
//
// Reusable building blocks for the native (non-SwiftUI) preference window.
// Every control writes straight back into SettingsStore so persistence is
// handled by SettingsStore's debounced JSON save.

@MainActor
final class SettingsActions {
    let app: AppState
    weak var controller: SettingsWindowController?

    init(app: AppState) {
        self.app = app
    }

    var store: SettingsStore { app.settings }

    func refresh() {
        controller?.reloadTabs()
    }

    func reset() {
        app.settings.reset()
        Localization.shared.setLocale(app.settings.settings.general.language)
        app.themes.apply(themeNamed: app.settings.settings.ui.themeName)
        reloadTabsAndKeepSelection()
    }

    private func reloadTabsAndKeepSelection() {
        controller?.reloadTabs()
    }
}

// MARK: - Closure target/action bridge

final class SettingsActionProxy: NSObject {
    private let handler: (NSControl) -> Void

    init(_ handler: @escaping (NSControl) -> Void) {
        self.handler = handler
    }

    @objc func fire(_ sender: NSControl) {
        handler(sender)
    }
}

private var settingsActionProxyKey: UInt8 = 0

extension NSControl {
    /// Wires an AppKit target/action up to a Swift closure. The proxy is retained
    /// through an associated object so the control always has a live target.
    func onAction(_ handler: @escaping (NSControl) -> Void) {
        let proxy = SettingsActionProxy(handler)
        objc_setAssociatedObject(self, &settingsActionProxyKey, proxy, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        target = proxy
        action = #selector(SettingsActionProxy.fire(_:))
    }
}

// MARK: - SettingsUI factory

@MainActor
enum SettingsUI {
    static let labelWidth: CGFloat = 250
    static let controlWidth: CGFloat = 210

    // MARK: Text

    static func label(_ text: String,
                      size: CGFloat = 12,
                      weight: NSFont.Weight = .regular,
                      color: NSColor = .labelColor,
                      wraps: Bool = false) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.isSelectable = false
        field.isEditable = false
        field.isBordered = false
        field.drawsBackground = false
        field.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
        field.maximumNumberOfLines = wraps ? 0 : 1
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    static func hint(_ text: String) -> NSStackView {
        let icon = NSImageView()
        icon.image = SFIcon.image("info.circle")
        icon.contentTintColor = .secondaryLabelColor
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let textField = label(text, size: 10, color: .secondaryLabelColor, wraps: true)
        let stack = NSStackView(views: [icon, textField])
        stack.orientation = .horizontal
        stack.alignment = .top
        stack.spacing = 5
        stack.edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
        return stack
    }

    // MARK: Rows

    static func row(_ title: String, detail: String? = nil, control: NSView) -> NSStackView {
        let titleLabel = label(title, size: 12)
        let textStack = NSStackView(views: [titleLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        if let detail {
            textStack.addArrangedSubview(label(detail, size: 10, color: .secondaryLabelColor, wraps: true))
        }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        spacer.heightAnchor.constraint(equalToConstant: 1).isActive = true

        let row = NSStackView(views: [textStack, spacer, control])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)
        return row
    }

    static func heading(_ title: String, subtitle: String) -> NSStackView {
        let stack = NSStackView(views: [label(title, size: 20, weight: .bold),
                                        label(subtitle, size: 11, color: .secondaryLabelColor, wraps: true)])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        return stack
    }

    static func section(_ title: String, rows: [NSView]) -> NSStackView {
        let headerViews: [NSView] = [label(title.uppercased(), size: 10, weight: .semibold, color: .secondaryLabelColor)]
        let header = NSStackView(views: headerViews)
        header.orientation = .horizontal
        header.alignment = .firstBaseline
        header.spacing = 8

        let content = NSStackView(views: rows)
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 9
        for row in rows {
            row.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        }

        let box = NSBox()
        box.boxType = .custom
        box.titlePosition = .noTitle
        box.borderWidth = 1
        box.borderColor = .separatorColor
        box.fillColor = .controlBackgroundColor
        box.cornerRadius = 8
        box.contentViewMargins = .zero
        box.translatesAutoresizingMaskIntoConstraints = false

        if let contentView = box.contentView {
            content.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(content)
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
                content.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
                content.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 11),
                content.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -11)
            ])
        }

        let section = NSStackView(views: [header, box])
        section.orientation = .vertical
        section.alignment = .leading
        section.spacing = 6
        box.widthAnchor.constraint(equalTo: section.widthAnchor).isActive = true
        return section
    }

    // MARK: Controls

    static func toggle(_ title: String,
                       detail: String? = nil,
                       value: Bool,
                       onChange: @escaping (Bool) -> Void) -> NSView {
        let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        checkbox.state = value ? .on : .off
        checkbox.controlSize = .small
        checkbox.onAction { sender in
            guard let button = sender as? NSButton else { return }
            onChange(button.state == .on)
        }
        return row(title, detail: detail, control: checkbox)
    }

    static func slider(_ title: String,
                       detail: String? = nil,
                       value: Double,
                       range: ClosedRange<Double>,
                       format: String = "%.2f",
                       suffix: String = "",
                       onChange: @escaping (Double) -> Void) -> NSView {
        let slider = NSSlider(value: value, minValue: range.lowerBound, maxValue: range.upperBound, target: nil, action: nil)
        slider.isContinuous = true
        slider.controlSize = .small
        slider.widthAnchor.constraint(equalToConstant: 190).isActive = true
        let valueLabel = NSTextField(labelWithString: String(format: format, value) + suffix)
        valueLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        valueLabel.textColor = .secondaryLabelColor
        valueLabel.alignment = .right
        valueLabel.widthAnchor.constraint(equalToConstant: 68).isActive = true
        slider.onAction { sender in
            let newValue = (sender as? NSSlider)?.doubleValue ?? value
            valueLabel.stringValue = String(format: format, newValue) + suffix
            onChange(newValue)
        }
        let stack = NSStackView(views: [slider, valueLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        return row(title, detail: detail, control: stack)
    }

    static func popup(_ title: String,
                      detail: String? = nil,
                      options: [(title: String, value: String)],
                      selected: String,
                      onChange: @escaping (String) -> Void) -> NSView {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.controlSize = .small
        popup.addItems(withTitles: options.map(\.title))
        if let index = options.firstIndex(where: { $0.value == selected }) {
            popup.selectItem(at: index)
        } else {
            popup.addItem(withTitle: selected)
            popup.selectItem(at: options.count)
        }
        popup.widthAnchor.constraint(greaterThanOrEqualToConstant: controlWidth).isActive = true
        popup.onAction { _ in
            let index = popup.indexOfSelectedItem
            guard index >= 0, index < options.count else { return }
            onChange(options[index].value)
        }
        return row(title, detail: detail, control: popup)
    }

    static func textField(_ title: String,
                          detail: String? = nil,
                          value: String,
                          placeholder: String = "",
                          width: CGFloat = 250,
                          onChange: @escaping (String) -> Void) -> NSView {
        let field = NSTextField(string: value)
        field.placeholderString = placeholder
        field.controlSize = .small
        field.font = .systemFont(ofSize: 12)
        field.lineBreakMode = .byTruncatingTail
        if let cell = field.cell as? NSTextFieldCell {
            cell.sendsActionOnEndEditing = true
        }
        field.widthAnchor.constraint(equalToConstant: width).isActive = true
        field.onAction { sender in
            onChange((sender as? NSTextField)?.stringValue ?? "")
        }
        return row(title, detail: detail, control: field)
    }

    static func numberField(_ title: String,
                            detail: String? = nil,
                            value: Int,
                            range: ClosedRange<Int>,
                            suffix: String = "",
                            onChange: @escaping (Int) -> Void) -> NSView {
        let field = NSTextField(string: String(value))
        field.alignment = .right
        field.controlSize = .small
        field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        field.widthAnchor.constraint(equalToConstant: 86).isActive = true
        if let cell = field.cell as? NSTextFieldCell {
            cell.sendsActionOnEndEditing = true
        }
        let stepper = NSStepper()
        stepper.minValue = Double(range.lowerBound)
        stepper.maxValue = Double(range.upperBound)
        stepper.increment = 1
        stepper.valueWraps = false
        stepper.doubleValue = Double(value)
        stepper.controlSize = .small

        func commit(_ raw: Int) {
            let clamped = min(max(raw, range.lowerBound), range.upperBound)
            field.stringValue = String(clamped)
            stepper.doubleValue = Double(clamped)
            onChange(clamped)
        }
        field.onAction { _ in commit(Int(field.stringValue) ?? value) }
        stepper.onAction { _ in commit(stepper.integerValue) }

        let suffixLabel = label(suffix, size: 10, color: .secondaryLabelColor)
        let stack = NSStackView(views: [field, stepper, suffixLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 5
        return row(title, detail: detail, control: stack)
    }

    static func colorRow(_ title: String,
                         detail: String? = nil,
                         hex: String,
                         onChange: @escaping (String) -> Void) -> NSView {
        let well = NSColorWell(frame: NSRect(x: 0, y: 0, width: 48, height: 24))
        well.color = NSColor(hex: hex) ?? .white
        well.controlSize = .small
        well.widthAnchor.constraint(equalToConstant: 48).isActive = true
        well.heightAnchor.constraint(equalToConstant: 24).isActive = true
        let hexLabel = label(hex.uppercased(), size: 9, color: .secondaryLabelColor)
        hexLabel.font = .monospacedSystemFont(ofSize: 9, weight: .regular)
        hexLabel.widthAnchor.constraint(equalToConstant: 72).isActive = true
        well.onAction { sender in
            guard let well = sender as? NSColorWell,
                  let color = well.color.usingColorSpace(.sRGB) else { return }
            let r = Int((color.redComponent * 255).rounded())
            let g = Int((color.greenComponent * 255).rounded())
            let b = Int((color.blueComponent * 255).rounded())
            let a = Int((color.alphaComponent * 255).rounded())
            let value = a >= 255
                ? String(format: "#%02X%02X%02X", r, g, b)
                : String(format: "#%02X%02X%02X%02X", r, g, b, a)
            hexLabel.stringValue = value.uppercased()
            onChange(value)
        }
        let stack = NSStackView(views: [well, hexLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        return row(title, detail: detail, control: stack)
    }

    static func folderRow(_ title: String,
                          detail: String? = nil,
                          path: String,
                          placeholder: String = "~/Movies",
                          onChange: @escaping (String) -> Void) -> NSView {
        let pathField = NSTextField(string: path.isEmpty ? placeholder : (path as NSString).abbreviatingWithTildeInPath)
        pathField.controlSize = .small
        pathField.font = .systemFont(ofSize: 11)
        pathField.textColor = .secondaryLabelColor
        pathField.lineBreakMode = .byTruncatingMiddle
        pathField.widthAnchor.constraint(equalToConstant: 230).isActive = true
        if let cell = pathField.cell as? NSTextFieldCell {
            cell.sendsActionOnEndEditing = true
        }
        pathField.onAction { sender in
            let text = (sender as? NSTextField)?.stringValue ?? ""
            let expanded = (text as NSString).expandingTildeInPath
            onChange(expanded)
        }
        let browse = NSButton(title: "Browse…", target: nil, action: nil)
        browse.controlSize = .small
        browse.onAction { _ in
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            if panel.runModal() == .OK, let url = panel.url {
                pathField.stringValue = (url.path as NSString).abbreviatingWithTildeInPath
                onChange(url.path)
            }
        }
        let stack = NSStackView(views: [pathField, browse])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        return row(title, detail: detail, control: stack)
    }

    static func buttonsRow(_ title: String, detail: String? = nil, buttons: [NSButton]) -> NSView {
        let stack = NSStackView(views: buttons)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        for button in buttons { button.controlSize = .small }
        return row(title, detail: detail, control: stack)
    }

    static func button(_ title: String, action: @escaping () -> Void) -> NSButton {
        let button = NSButton(title: title, target: nil, action: nil)
        button.controlSize = .small
        button.onAction { _ in action() }
        return button
    }

    // MARK: Pane hosting

    final class PaneViewController: NSViewController {
        private let headerView: NSView
        private let sections: [NSView]

        init(title: String, subtitle: String, sections: [NSView]) {
            self.headerView = SettingsUI.heading(title, subtitle: subtitle)
            self.sections = sections
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) is not supported")
        }

        override func loadView() {
            let scrollView = NSScrollView()
            scrollView.hasVerticalScroller = true
            scrollView.autohidesScrollers = true
            scrollView.drawsBackground = false
            scrollView.borderType = .noBorder

            let documentView = NSView()
            let stack = NSStackView(views: [headerView] + sections)
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 14
            stack.translatesAutoresizingMaskIntoConstraints = false
            documentView.addSubview(stack)
            scrollView.documentView = documentView

            documentView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                documentView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
                documentView.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),
                documentView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
                documentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
                stack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 20),
                stack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -20),
                stack.topAnchor.constraint(equalTo: documentView.topAnchor, constant: 18),
                stack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor, constant: -24)
            ])

            for view in [headerView] + sections {
                view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
            self.view = scrollView
        }
    }

    static func pane(title: String, subtitle: String, sections: [NSView]) -> NSViewController {
        PaneViewController(title: title, subtitle: subtitle, sections: sections)
    }
}
