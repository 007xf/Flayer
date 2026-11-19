import Foundation

public struct CommandCatalog: FlayerCommandCataloging, Sendable {
    public struct Action: Decodable, Sendable, Equatable {
        public let name: String
        public let number: Double?
        public let parameter: String?
    }
    public struct Evidence: Decodable, Sendable, Equatable {
        public let kind: String
        public let reference: String
    }
    public struct Record: Decodable, Sendable {
        public let id: String
        public let sourceKey: String?
        public let resource: Int?
        public let titleZH: String
        public let titleEN: String
        public let path: [String]
        public let pathEN: [String]
        public let defaultShortcut: String?
        public let availability: String
        public let reason: String?
        public let featureIDs: [String]
        public let action: Action?
        public let evidence: [Evidence]
        public var entry: FlayerCommandEntry {
            let status: FlayerCommandAvailability
            switch availability {
            case "implemented": status = .implemented
            case "partial": status = .partial(reason ?? FL("部分实现"))
            case "notApplicable": status = .notApplicable(alternative: reason)
            default: status = .planned(reason ?? FL("尚未实现"))
            }
            return .init(id: .init(rawValue: id), titleZH: titleZH, titleEN: titleEN, path: path,
                         defaultShortcut: defaultShortcut, availability: status, featureIDs: featureIDs)
        }
    }
    private struct Source: Decodable { let path: String; let sha256: String }
    private struct Document: Decodable { let schemaVersion: Int; let originalLeafCount: Int; let sources: [Source]; let commands: [Record] }
    public let entries: [FlayerCommandEntry]
    public let records: [Record]
    public let originalLeafCount: Int
    private let byID: [String: Record]
    /// Chinese crumb → the English the catalog's own paths use for it ("播放" is "Playback").
    private let englishCrumbs: [String: String]
    public var resources: [Int] { Array(Set(records.compactMap(\.resource))).sorted() }
    public init(data: Data? = nil) throws {
        let bytes: Data
        if let data { bytes = data }
        else {
            guard let folder = FlayerResources.bundle.url(forResource: "Resources", withExtension: nil) else { throw CatalogError.unavailable }
            bytes = try Data(contentsOf: folder.appendingPathComponent("CommandCatalog/commands.json"))
        }
        let document = try JSONDecoder().decode(Document.self, from: bytes)
        guard document.schemaVersion == 1, document.commands.count <= 10000,
              Set(document.commands.map(\.id)).count == document.commands.count,
              document.commands.filter({ $0.sourceKey != nil }).count == document.originalLeafCount,
              document.commands.allSatisfy({ !$0.id.isEmpty && !$0.titleZH.isEmpty && !$0.titleEN.isEmpty }) else { throw CatalogError.invalid }
        self.records = document.commands
        self.entries = document.commands.map(\.entry)
        self.originalLeafCount = document.originalLeafCount
        self.byID = Dictionary(uniqueKeysWithValues: document.commands.map { ($0.id, $0) })
        var uses: [String: [String: Int]] = [:]
        for record in document.commands where record.pathEN.count == record.path.count {
            for (zh, en) in zip(record.path, record.pathEN) { uses[zh, default: [:]][en, default: 0] += 1 }
        }
        self.englishCrumbs = uses.mapValues { counts in
            counts.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }!.key
        }
    }
    /// The English breadcrumb as far as the catalog names it. Flayer's own commands have no
    /// classic English path, so their crumbs take the English the classic records use for
    /// the same crumb; a crumb no record names stays Chinese for the translation table.
    public func englishPath(of record: Record) -> [String] {
        record.pathEN.count == record.path.count ? record.pathEN : record.path.map { englishCrumbs[$0] ?? $0 }
    }
    /// Identifies what a command does, so that entries that do the same thing can be told apart from entries that
    /// merely share a title. nil for a command without a typed action.
    public func actionKey(for id: FlayerCommandID) -> String? {
        guard let action = record(for: id)?.action else { return nil }
        return [action.name, action.number.map { String($0) } ?? "", action.parameter ?? ""].joined(separator: "|")
    }

    public func record(for id: FlayerCommandID) -> Record? { byID[Self.aliases[id.rawValue] ?? id.rawValue] }
    public func records(resource: Int) -> [Record] { records.filter { $0.resource == resource } }
    public static let aliases: [String: String] = [
        "ID_PLAY_PAUSE":"flayer.menu.101_0_9_0", "flayer.play.toggle":"flayer.menu.101_0_9_0",
        "ID_CLOSE_MEDIA":"flayer.menu.101_0_4", "ID_STOP":"flayer.play.stop",
        "ID_SEEK_FORWARD":"flayer.menu.101_0_9_6_6", "ID_SEEK_BACKWARD":"flayer.menu.101_0_9_6_5",
        "ID_VOLUME_UP":"flayer.menu.101_0_12_10", "ID_VOLUME_DOWN":"flayer.menu.101_0_12_11",
        "ID_MUTE":"flayer.menu.101_0_12_12", "ID_PLAY_SPEED_UP":"flayer.menu.101_0_9_7_2",
        "ID_PLAY_SPEED_DOWN":"flayer.menu.101_0_9_7_1", "ID_PLAY_RESET_SPEED":"flayer.menu.101_0_9_7_0",
        "ID_SUBITITLE_DELAY_PLUS":"flayer.menu.101_0_10_10_1", "ID_SUBITITLE_DELAY_MINUS":"flayer.menu.101_0_10_10_2",
        "ID_CAPTURE":"flayer.menu.101_0_11_12_13", "flayer.snapshot":"flayer.menu.101_0_11_12_13"
    ]
    public enum CatalogError: LocalizedError {
        case unavailable, invalid
        public var errorDescription: String? { FL("命令目录缺失或损坏，请重新安装应用。") }
    }
}

public struct CommandMenuNode: Sendable {
    public let id: String
    public let title: String
    public let commandID: FlayerCommandID?
    public var children: [CommandMenuNode]
}

extension CommandCatalog {
    /// The original resource's exact leaf identities survive grouping. Disabled
    /// planned/platform-specific leaves remain reachable with an honest reason.
    /// With `listedOnly` the tree holds the commands that work on macOS (implemented or partial); groups left
    /// without a command disappear with them. The catalog data itself is never changed.
    public func menuTree(resource: Int, language: String = "zh", listedOnly: Bool = false) -> [CommandMenuNode] {
        let isEnglish = language.lowercased().hasPrefix("en")
        return menuTree(resource: resource, listedOnly: listedOnly,
                        title: { isEnglish ? $0.titleEN : $0.titleZH },
                        path: { isEnglish ? englishPath(of: $0).map(FlayerL10n.display) : $0.path })
    }

    /// The tree in an interface language. Chinese and English read as above; every other language shows its own table's text for the
    /// Chinese title or crumb where it has one and the catalog's English where it does not.
    public func menuTree(resource: Int, interface language: FlayerL10n.Language, listedOnly: Bool = false) -> [CommandMenuNode] {
        switch language {
        case .zhHans: return menuTree(resource: resource, language: "zh", listedOnly: listedOnly)
        case .en: return menuTree(resource: resource, language: "en", listedOnly: listedOnly)
        default:
            return menuTree(resource: resource, listedOnly: listedOnly,
                            title: { FlayerL10n.commandName(of: FlayerCommandText.title($0.titleZH), in: language) ?? $0.titleEN },
                            path: { record in
                                zip(record.path, englishPath(of: record)).map { zh, en in
                                    FlayerL10n.commandName(of: FlayerCommandText.title(zh), in: language) ?? FlayerL10n.display(FlayerCommandText.title(en))
                                }
                            })
        }
    }

    /// `path` returns the whole breadcrumb of a record, root included; the first crumb is dropped.
    public func menuTree(resource: Int, listedOnly: Bool = false, title: (Record) -> String, path pathOf: (Record) -> [String]) -> [CommandMenuNode] {
        let selected = records(resource: resource).filter { !listedOnly || $0.entry.availability.isUsable }
        var nodes: [CommandMenuNode] = []
        for record in selected {
            let path = pathOf(record)
            let crumbs = Array(path.dropFirst())
            let components = record.sourceKey?.split(separator: "_").map(String.init) ?? []
            func insert(_ list: inout [CommandMenuNode], depth: Int) {
                if depth == crumbs.count {
                    list.append(.init(id: record.id, title: title(record),
                                      commandID: .init(rawValue: record.id), children: [])); return
                }
                let parentID = components.isEmpty ? "group.\(depth).\(crumbs[depth])" : components.prefix(depth + 3).joined(separator: "_")
                if let index = list.firstIndex(where: { $0.id == parentID }) { insert(&list[index].children, depth: depth + 1) }
                else {
                    list.append(.init(id: parentID, title: crumbs[depth], commandID: nil, children: []))
                    insert(&list[list.count - 1].children, depth: depth + 1)
                }
            }
            insert(&nodes, depth: 0)
        }
        return nodes
    }
}
