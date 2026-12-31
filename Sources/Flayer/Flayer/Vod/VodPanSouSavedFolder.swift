import Foundation

/// The folder of the user's drive that new saves go to, as chosen last. It counts only while QuarkFS is signed in with the same account.
struct VodPanSouSavedFolder: Codable, Equatable, Sendable, VodPanSouRedacted {
    /// The name QuarkFS made up for the account, not one of Quark.
    let accountID: String
    let folderID: String
    let folderPath: String

    init(_ folder: VodPanSouDestination) { accountID = folder.accountID; folderID = folder.folderID; folderPath = folder.folderPath }

    /// Nil when what was stored cannot be a folder.
    var destination: VodPanSouDestination? { try? .init(accountID: accountID, folderID: folderID, folderPath: folderPath) }
}

extension VodPanSouDestination {
    /// The root of the drive.
    static func root(accountID: String) throws -> Self { try .init(accountID: accountID, folderID: "0", folderPath: "/") }

    /// A folder directly in this one; nil when its name cannot stand in a path.
    func subfolder(id: String, name: String) -> Self? {
        guard !name.isEmpty, !name.utf8.contains(47) else { return nil }
        return try? .init(accountID: accountID, folderID: id, folderPath: pathPrefix + name)
    }

    /// What the user reads: the path below the name of the drive.
    var spoken: String { folderPath == "/" ? FL("夸克网盘") : FL("夸克网盘") + folderPath }

    /// Why QuarkFS would refuse a folder of this name; nil when it is fine. `name` has no space at either end.
    static func nameProblem(_ name: String) -> String? {
        if name.utf8.count > 255 { return FL("名字太长了。") }
        if name.utf8.contains(47) || name.utf8.contains(92) || name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
            return FL("名字里不能有斜线等特殊字符。")
        }
        return validPath("/" + name) ? nil : FL("这个名字不能用。")
    }
}
