import AppKit

/// The licence documents that ship inside the application and the About panel that points to them.
/// The files live in `Resources/Notices` next to the danmaku source notices; the repository root holds the same
/// texts for readers of the source, and a test keeps the two in step.
enum FlayerLegalDocuments {
    enum Kind: CaseIterable {
        case acknowledgements
        case thirdPartyNotices

        var fileName: String {
            switch self {
            case .acknowledgements: return "ACKNOWLEDGEMENTS.md"
            case .thirdPartyNotices: return "THIRD_PARTY_NOTICES.md"
            }
        }
    }

    /// The public repository; the same address the keyboard shortcut document uses.
    static let repositoryURL = URL(string: "https://github.com/007xf/Flayer")!

    /// The licence text in the public repository (the source link; the About window's 许可证 button opens the bundled copy).
    static var licenseURL: URL { repositoryURL.appendingPathComponent("blob/main/LICENSE") }

    /// The licence text that ships inside the application (a copy of the repository's LICENSE, kept by the notices generator).
    static let licenseFileName = "LICENSE.txt"

    /// The bundled licence text, or nil when the resource bundle lacks it.
    static func bundledLicenseURL(bundle: Bundle = FlayerResources.bundle) -> URL? {
        bundledFile(licenseFileName, bundle: bundle)
    }

    private static func bundledFile(_ name: String, bundle: Bundle) -> URL? {
        guard let root = bundle.url(forResource: "Resources", withExtension: nil) else { return nil }
        let url = root.appendingPathComponent("Notices", isDirectory: true).appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The bundled copy of a document, or nil when the resource bundle lacks it.
    static func bundledURL(for kind: Kind, bundle: Bundle = FlayerResources.bundle) -> URL? {
        bundledFile(kind.fileName, bundle: bundle)
    }

    /// The same document in the public repository, used when the bundled copy cannot be opened.
    static func repositoryDocumentURL(for kind: Kind) -> URL {
        repositoryURL.appendingPathComponent("blob/main").appendingPathComponent(kind.fileName)
    }

    /// The private folder the bundled documents are copied into before they are opened. It lives in the temporary directory, which the
    /// system does not protect, so opening a document never makes the system ask for access to the folder the application sits in
    /// (Documents, Desktop, Downloads, a volume).
    static var documentsFolder: URL { FileManager.default.temporaryDirectory.appendingPathComponent("Flayer Documents", isDirectory: true) }

    /// Copies `source` into `folder` under its own file name, replacing the copy a previous call made, and makes the copy read-only.
    /// The name is stable, so repeated calls never pile up files. Returns the copy, or nil when it could not be made.
    static func privateCopy(of source: URL, in folder: URL = documentsFolder, fileManager: FileManager = .default) -> URL? {
        let target = folder.appendingPathComponent(source.lastPathComponent, isDirectory: false)
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if fileManager.fileExists(atPath: target.path) { try fileManager.removeItem(at: target) }
            try fileManager.copyItem(at: source, to: target)
            try fileManager.setAttributes([.posixPermissions: 0o444], ofItemAtPath: target.path)
            return target
        } catch {
            return nil
        }
    }

    /// Opens the bundled document (through a private copy) in the default viewer for Markdown, or in TextEdit when no application is
    /// registered for it, and falls back to the repository page when the file is missing. `opener` replaces the viewer (tests).
    @MainActor
    @discardableResult
    static func open(_ kind: Kind, workspace: NSWorkspace = .shared, bundle: Bundle = FlayerResources.bundle,
                     folder: URL = documentsFolder, opener: ((URL) -> Bool)? = nil) -> Bool {
        openBundled(bundledURL(for: kind, bundle: bundle), fallback: repositoryDocumentURL(for: kind), workspace: workspace, folder: folder, opener: opener)
    }

    /// Opens the bundled licence text (through a private copy); the repository page only when the file is missing from the bundle.
    @MainActor
    @discardableResult
    static func openLicense(workspace: NSWorkspace = .shared, bundle: Bundle = FlayerResources.bundle,
                            folder: URL = documentsFolder, opener: ((URL) -> Bool)? = nil) -> Bool {
        openBundled(bundledLicenseURL(bundle: bundle), fallback: licenseURL, workspace: workspace, folder: folder, opener: opener)
    }

    /// The bundled file is never handed to another application: it is copied first and the copy is opened. When the copy cannot be
    /// made the repository page is opened instead.
    @MainActor
    private static func openBundled(_ bundled: URL?, fallback: URL, workspace: NSWorkspace, folder: URL, opener: ((URL) -> Bool)?) -> Bool {
        guard let bundled, let copy = privateCopy(of: bundled, in: folder) else { return workspace.open(fallback) }
        return (opener ?? { openFile($0, workspace: workspace) })(copy)
    }

    /// The default application, then TextEdit, then the file revealed in Finder.
    @MainActor
    private static func openFile(_ url: URL, workspace: NSWorkspace) -> Bool {
        if workspace.urlForApplication(toOpen: url) != nil { return workspace.open(url) }
        if let textEdit = workspace.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") {
            workspace.open([url], withApplicationAt: textEdit, configuration: NSWorkspace.OpenConfiguration())
            return true
        }
        workspace.activateFileViewerSelecting([url])
        return true
    }
}

/// The About window's notice, as GPL section 5(d) asks of an interactive program: copyright, no warranty, where to read the licence.
@MainActor
enum FlayerAboutPanel {
    /// The no-warranty sentence with the address of the source code (the address is a link).
    static func noticeText() -> AttributedString {
        let address = FlayerLegalDocuments.repositoryURL.absoluteString
        var text = AttributedString(FL("自由软件，不提供任何担保。许可证与致谢见“帮助”菜单。源代码：") + address)
        if let range = text.range(of: address) { text[range].link = FlayerLegalDocuments.repositoryURL }
        return text
    }

    /// The notice as separate sentences, one per line, the words unchanged. The last one carries the source address as a link.
    static func noticeLines() -> [AttributedString] {
        let whole = noticeText()
        let plain = String(whole.characters)
        let address = FlayerLegalDocuments.repositoryURL.absoluteString
        var lines: [String] = []
        var current = ""
        var iterator = plain.makeIterator()
        var previous: Character = " "
        while let character = iterator.next() {
            // A sentence ends after "。" or after ". " (the address has neither).
            if character == " ", previous == ".", !current.contains(address) { lines.append(current.trimmingCharacters(in: .whitespaces)); current = ""; previous = character; continue }
            current.append(character)
            previous = character
            if character.unicodeScalars.first?.value == 0x3002 {  // the ideographic full stop
                 lines.append(current); current = "" }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty { lines.append(current.trimmingCharacters(in: .whitespaces)) }
        return lines.map { line in
            var text = AttributedString(line)
            if let range = text.range(of: address) { text[range].link = FlayerLegalDocuments.repositoryURL }
            return text
        }
    }

    static func show() {
        FlayerAboutWindowController.show()
    }
}
