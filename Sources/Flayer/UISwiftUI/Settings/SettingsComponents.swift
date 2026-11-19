import SwiftUI
import AppKit

// MARK: - Settings form kit
//
// Shared building blocks for the preference screens. The visual language follows
// a native macOS grouped form while option labels track the classic
// option dialogs.

struct SettingsGroup<Content: View>: View {
    @Environment(\.playerTheme) private var theme
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(title.uppercased())
                    .font(PlayerFont.ui(theme.metrics.smallFontSize, weight: .semibold, theme: theme))
                    .foregroundStyle(theme.colors.secondaryTextC)
            }
            VStack(spacing: 0) {
                content
            }
            .background(
                RoundedRectangle(cornerRadius: CGFloat(theme.metrics.cornerRadius))
                    .fill(theme.colors.controlC)
            )
            .overlay(
                RoundedRectangle(cornerRadius: CGFloat(theme.metrics.cornerRadius))
                    .strokeBorder(theme.colors.controlBorderC.opacity(0.7), lineWidth: 1)
            )
        }
    }
}

struct SettingsRow<Control: View>: View {
    @Environment(\.playerTheme) private var theme
    let label: String
    var description: String?
    let control: Control

    init(_ label: String, description: String? = nil, @ViewBuilder control: () -> Control) {
        self.label = label
        self.description = description
        self.control = control()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(PlayerFont.ui(theme.metrics.fontSize, theme: theme))
                    .foregroundStyle(theme.colors.foregroundC)
                if let description, !description.isEmpty {
                    Text(description)
                        .font(PlayerFont.ui(theme.metrics.smallFontSize - 1, theme: theme))
                        .foregroundStyle(theme.colors.secondaryTextC)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            control
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.colors.controlBorderC.opacity(0.35)).frame(height: 0.5)
        }
    }
}

struct SettingsToggleRow: View {
    let label: String
    var description: String? = nil
    @Binding var isOn: Bool

    var body: some View {
        SettingsRow(label, description: description) {
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}

struct SettingsSliderRow: View {
    @Environment(\.playerTheme) private var theme
    let label: String
    var description: String? = nil
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double? = nil
    var format: String = "%.2f"
    var suffix: String = ""

    var body: some View {
        SettingsRow(label, description: description) {
            HStack(spacing: 8) {
                if let step {
                    Slider(value: $value, in: range, step: step)
                        .frame(width: 180)
                } else {
                    Slider(value: $value, in: range)
                        .frame(width: 180)
                }
                Text(valueText)
                    .font(PlayerFont.monospaced(theme.metrics.smallFontSize, theme: theme))
                    .foregroundStyle(theme.colors.secondaryTextC)
                    .frame(width: 64, alignment: .trailing)
            }
        }
    }

    private var valueText: String {
        String(format: format, value) + suffix
    }
}

struct SettingsStepperRow: View {
    @Environment(\.playerTheme) private var theme
    let label: String
    var description: String? = nil
    @Binding var value: Int
    let range: ClosedRange<Int>
    var suffix: String = ""

    var body: some View {
        SettingsRow(label, description: description) {
            HStack(spacing: 8) {
                Text(String(value) + suffix)
                    .font(PlayerFont.monospaced(theme.metrics.smallFontSize, theme: theme))
                    .foregroundStyle(theme.colors.secondaryTextC)
                    .frame(width: 70, alignment: .trailing)
                Stepper("", value: $value, in: range)
                    .labelsHidden()
            }
        }
    }
}

struct SettingsTextFieldRow: View {
    let label: String
    var description: String? = nil
    @Binding var text: String
    var placeholder: String = ""
    var width: CGFloat = 240

    var body: some View {
        SettingsRow(label, description: description) {
            TextField(placeholder, text: $text)
                .textFieldStyle(.roundedBorder)
                .frame(width: width)
        }
    }
}

struct SettingsFolderRow: View {
    let label: String
    var description: String? = nil
    @Binding var path: String

    var body: some View {
        SettingsRow(label, description: description) {
            HStack(spacing: 6) {
                Text(path.isEmpty ? "—" : abbreviatedPath)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(width: 220, alignment: .trailing)
                Button(L("button.browse", "Browse…")) {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.allowsMultipleSelection = false
                    if panel.runModal() == .OK, let url = panel.url {
                        path = url.path
                    }
                }
                .controlSize(.small)
            }
        }
    }

    private var abbreviatedPath: String {
        (path as NSString).abbreviatingWithTildeInPath
    }
}

struct SettingsColorRow: View {
    let label: String
    var description: String? = nil
    @Binding var hex: String

    var body: some View {
        SettingsRow(label, description: description) {
            HStack(spacing: 8) {
                Text(hex.uppercased())
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                ColorPicker("", selection: colorBinding, supportsOpacity: true)
                    .labelsHidden()
            }
        }
    }

    private var colorBinding: Binding<Color> {
        Binding(
            get: { Color(hex: hex) },
            set: { hex = $0.hexString }
        )
    }
}

struct SettingsHint: View {
    @Environment(\.playerTheme) private var theme
    let text: String
    var systemImage: String = "info.circle"

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(size: 10))
            Text(text)
                .font(PlayerFont.ui(theme.metrics.smallFontSize - 1, theme: theme))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(theme.colors.secondaryTextC)
        .padding(.horizontal, 4)
    }
}

struct SettingsPaneHeader: View {
    @Environment(\.playerTheme) private var theme
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(PlayerFont.ui(theme.metrics.titleFontSize + 7, weight: .bold, theme: theme))
                .foregroundStyle(theme.colors.foregroundC)
            Text(subtitle)
                .font(PlayerFont.ui(theme.metrics.smallFontSize + 1, theme: theme))
                .foregroundStyle(theme.colors.secondaryTextC)
        }
    }
}

// MARK: - Settings bindings

@MainActor
func settingsBinding<T>(_ store: SettingsStore, _ keyPath: WritableKeyPath<AppSettings, T>) -> Binding<T> {
    Binding(
        get: { store.settings[keyPath: keyPath] },
        set: { store.settings[keyPath: keyPath] = $0 }
    )
}

extension Color {
    /// Compact sRGB hex representation (#RRGGBB / #RRGGBBAA) for settings storage.
    var hexString: String {
        guard let converted = NSColor(self).usingColorSpace(.sRGB) else { return "#FFFFFF" }
        let r = Int((converted.redComponent * 255).rounded())
        let g = Int((converted.greenComponent * 255).rounded())
        let b = Int((converted.blueComponent * 255).rounded())
        let a = Int((converted.alphaComponent * 255).rounded())
        if a >= 255 {
            return String(format: "#%02X%02X%02X", r, g, b)
        }
        return String(format: "#%02X%02X%02X%02X", r, g, b, a)
    }
}
