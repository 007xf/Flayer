import AppKit

/// Menu, command palette and hotkey browsers consume the same leaf catalog.
/// The menu includes unavailable leaves with their actual disabled reason.
@MainActor
public enum CommandCatalogMenuBuilder {
    public static func makeMenu(catalog: CommandCatalog, runtime: CommandCatalogRuntime,
                                resource: Int? = nil, language: String = "zh",
                                useOriginalShortcuts: Bool = false) -> NSMenu {
        let target = CatalogMenuTarget(runtime: runtime)
        let menu = CatalogNSMenu(title: "Flayer", target: target)
        let isEnglish = language.lowercased().hasPrefix("en")
        func append(_ nodes: [CommandMenuNode], to menu: NSMenu) {
            for node in nodes {
                let item = NSMenuItem(title: node.title, action: node.commandID == nil ? nil : #selector(CatalogMenuTarget.invoke(_:)), keyEquivalent: "")
                if let command = node.commandID {
                    item.representedObject = command.rawValue
                    item.target = target
                    if useOriginalShortcuts, let record = catalog.record(for: command), let shortcut = record.defaultShortcut,
                       let parsed = originalShortcut(shortcut) {
                        item.keyEquivalent = parsed.0; item.keyEquivalentModifierMask = parsed.1
                    }
                    if let state = runtime.state(of: command) {
                        item.isEnabled = state.isEnabled; item.state = state.isChecked ? .on : .off
                        item.toolTip = state.disabledReason
                    }
                } else {
                    let child = NSMenu(title: node.title)
                    append(node.children, to: child)
                    item.submenu = child
                }
                menu.addItem(item)
            }
        }
        if let resource { append(catalog.menuTree(resource: resource, language: language), to: menu) }
        else {
            for resource in catalog.resources {
                let title = isEnglish ? "Original Menu \(resource)" : "原菜单 \(resource)"
                let group = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                let child = NSMenu(title: title)
                append(catalog.menuTree(resource: resource, language: language), to: child)
                group.submenu = child; menu.addItem(group)
            }
            let additions = catalog.records.filter { $0.resource == nil }
            if !additions.isEmpty {
                let group = NSMenuItem(title: "Flayer", action: nil, keyEquivalent: "")
                let child = NSMenu(title: "Flayer")
                append(additions.map { .init(id: $0.id, title: isEnglish ? $0.titleEN : $0.titleZH,
                                            commandID: .init(rawValue: $0.id), children: []) }, to: child)
                group.submenu = child; menu.addItem(group)
            }
        }
        return menu
    }
    private static func originalShortcut(_ text: String) -> (String, NSEvent.ModifierFlags)? {
        // Multiple alternatives and numeric keypad variants belong in the hotkey
        // editor; never manufacture an ambiguous keyboard binding here.
        guard !text.contains(" or "), !text.contains("Numpad"), !text.contains("%") else { return nil }
        var parts = text.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let key = parts.popLast(), !key.isEmpty else { return nil }
        var modifiers: NSEvent.ModifierFlags = []
        for part in parts {
            switch part.lowercased() { case "ctrl": modifiers.insert(.control); case "shift": modifiers.insert(.shift); case "alt": modifiers.insert(.option); default: return nil }
        }
        let special: [String: UInt16] = ["Left": 0xF702, "Right": 0xF703, "Up": 0xF700, "Down": 0xF701,
            "PgUp": 0xF72C, "PgDn": 0xF72D, "Home": 0xF729, "End": 0xF72B]
        if let scalar = special[key].flatMap(UnicodeScalar.init) { return (String(Character(scalar)), modifiers) }
        if key.hasPrefix("F"), let number = Int(key.dropFirst()), (1...20).contains(number), let scalar = UnicodeScalar(0xF703 + number) { return (String(Character(scalar)), modifiers) }
        if key == "Space" { return (" ", modifiers) }
        if key == "Enter" { return ("\r", modifiers) }
        if key == "BackSpace" { return ("\u{8}", modifiers) }
        if key.count == 1 { return (key.lowercased(), modifiers) }
        return nil
    }
}

@MainActor
private final class CatalogMenuTarget: NSObject, NSMenuItemValidation {
    weak var runtime: CommandCatalogRuntime?
    init(runtime: CommandCatalogRuntime) { self.runtime = runtime }
    @objc func invoke(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        runtime?.perform(.init(rawValue: id))
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let id = item.representedObject as? String,
              let state = runtime?.state(of: .init(rawValue: id)) else { return false }
        item.state = state.isChecked ? .on : .off
        item.toolTip = state.disabledReason
        return state.isEnabled
    }
}
@MainActor
private final class CatalogNSMenu: NSMenu {
    let retainedTarget: CatalogMenuTarget
    init(title: String, target: CatalogMenuTarget) { retainedTarget = target; super.init(title: title) }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
@MainActor
extension MenuBuilder {
    static func catalogMenu(catalog: CommandCatalog, runtime: CommandCatalogRuntime,
                            resource: Int? = nil, language: String = "zh") -> NSMenu {
        CommandCatalogMenuBuilder.makeMenu(catalog: catalog, runtime: runtime, resource: resource, language: language)
    }
}
