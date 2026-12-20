import Foundation

/// How an item reaches an application.
enum HandoffMethod: Equatable, Sendable {
    /// The link or file is passed to the application as a URL (the application is in the system's list for it).
    case openDirectly
    /// The link goes to the pasteboard and the application is opened; the user pastes it there.
    case copyAndOpen
    /// The file is selected in Finder and the application is opened; the user drags the file in.
    case revealAndOpen
}

/// An application an item can be handed to.
struct HandoffTarget: Equatable, Sendable, Identifiable {
    enum Kind: Equatable, Sendable {
        /// The user's cloud-drive application (today the one in `HandoffTargets.cloudDriveBundleIdentifiers`).
        case cloudDrive
        /// Any other application the system lists for the item: a BitTorrent client.
        case bitTorrentClient
    }

    let bundleIdentifier: String
    let displayName: String
    let applicationURL: URL
    let kind: Kind
    let method: HandoffMethod
    var id: String { bundleIdentifier }
}

/// Finds the applications an item can go to and picks the one to preselect.
@MainActor
struct HandoffTargets {
    /// Cloud-drive applications by bundle identifier. Today only one.
    static let cloudDriveBundleIdentifiers: [String] = ["com.quark.clouddrive.desktop"]
    /// The BitTorrent client whose per-torrent options the guidance names.
    nonisolated static let qBittorrentBundleIdentifier = "org.qbittorrent.qBittorrent"
    /// A syntactically valid magnet URL used only to ask which applications handle the `magnet` scheme.
    static let schemeProbe = URL(string: "magnet:?xt=urn:btih:0000000000000000000000000000000000000000")!

    let system: any HandoffSystem
    /// Whether the helper that mounts the cloud drive is installed (`QuarkFSBridge`), read when asked.
    let cloudHelperInstalled: @MainActor () -> Bool
    /// Whether the interface language is Simplified Chinese.
    let prefersCloudByLanguage: @MainActor () -> Bool

    init(system: any HandoffSystem,
         cloudHelperInstalled: @escaping @MainActor () -> Bool = { QuarkFSBridge().version != nil },
         prefersCloudByLanguage: @escaping @MainActor () -> Bool = { FlayerL10n.current == .zhHans }) {
        self.system = system
        self.cloudHelperInstalled = cloudHelperInstalled
        self.prefersCloudByLanguage = prefersCloudByLanguage
    }

    /// The cloud client, when the cloud mode is available: the helper is installed **and** the client resolves by bundle identifier.
    func cloudClient() -> HandoffApplication? {
        guard cloudHelperInstalled() else { return nil }
        for identifier in Self.cloudDriveBundleIdentifiers {
            if let application = system.application(forBundleIdentifier: identifier), !isOwn(application) { return application }
        }
        return nil
    }

    var cloudAvailable: Bool { cloudClient() != nil }

    /// The applications `item` can be handed to, best first: the system's list with Flayer removed, plus the cloud client
    /// when the cloud mode is available. With the cloud mode unavailable no cloud client is ever listed.
    func candidates(for item: HandoffItem) -> [HandoffTarget] {
        let cloud = cloudClient()
        var targets: [HandoffTarget] = []
        func add(_ application: HandoffApplication, method: HandoffMethod) {
            guard let identifier = application.bundleIdentifier, !isOwn(application),
                  !targets.contains(where: { $0.bundleIdentifier == identifier }) else { return }
            let isCloud = Self.cloudDriveBundleIdentifiers.contains(identifier)
            if isCloud, cloud == nil { return }
            targets.append(HandoffTarget(bundleIdentifier: identifier, displayName: application.displayName,
                                         applicationURL: application.url, kind: isCloud ? .cloudDrive : .bitTorrentClient,
                                         method: method))
        }
        switch item {
        case .magnet:
            for application in system.applications(toOpen: Self.schemeProbe) { add(application, method: .openDirectly) }
            if let cloud { add(cloud, method: .copyAndOpen) }
        case .torrentFile(let file):
            for application in system.applications(toOpen: file) { add(application, method: .openDirectly) }
            // Applications that take magnet links but are not listed for this file can still be chosen: the file is shown in Finder.
            for application in system.applications(toOpen: Self.schemeProbe) { add(application, method: .revealAndOpen) }
            if let cloud { add(cloud, method: .revealAndOpen) }
        case .shareLink:
            if let cloud { add(cloud, method: .copyAndOpen) }
        }
        return targets
    }

    /// The applications that take magnet links, best first (with the cloud client when the cloud mode is available): the choices of
    /// the settings.
    func magnetCandidates() -> [HandoffTarget] {
        let probe = HandoffMagnet(link: Self.schemeProbe.absoluteString, hashes: ["btih:" + String(repeating: "0", count: 40)], displayName: nil)
        return candidates(for: .magnet(probe))
    }

    /// The target to preselect: the user's chosen application when it is a candidate; otherwise by the mode (D3 "Default"):
    /// automatic is the cloud client when the language is Simplified Chinese and it is available, else a BitTorrent client.
    func preselected(from candidates: [HandoffTarget], mode: HandoffMode, chosenBundleIdentifier: String?) -> HandoffTarget? {
        // The stored application counts only when it is of the kind the chosen mode asks for: an explicit mode is not overridden by it.
        if let chosenBundleIdentifier,
           let chosen = candidates.first(where: { $0.bundleIdentifier == chosenBundleIdentifier }),
           HandoffTargets.kind(of: mode).map({ $0 == chosen.kind }) ?? true { return chosen }
        let preferred: HandoffTarget.Kind
        switch mode {
        case .cloud: preferred = .cloudDrive
        case .local: preferred = .bitTorrentClient
        case .automatic: preferred = prefersCloudByLanguage() && cloudAvailable ? .cloudDrive : .bitTorrentClient
        }
        return candidates.first(where: { $0.kind == preferred }) ?? candidates.first
    }

    /// The kind of application an explicit mode asks for; nil for automatic.
    static func kind(of mode: HandoffMode) -> HandoffTarget.Kind? {
        switch mode {
        case .automatic: return nil
        case .cloud: return .cloudDrive
        case .local: return .bitTorrentClient
        }
    }

    private func isOwn(_ application: HandoffApplication) -> Bool {
        if let own = system.ownBundleIdentifier, application.bundleIdentifier == own { return true }
        return application.url.standardizedFileURL == system.ownBundleURL.standardizedFileURL
    }
}

/// The user's choice of where hand-offs go.
enum HandoffMode: String, Codable, CaseIterable, Sendable {
    /// Cloud client for Simplified Chinese when it is available, otherwise a local BitTorrent client.
    case automatic
    case cloud
    case local
}

/// Text only: how to play a file while it downloads. Playing a file that is still downloading is not implemented.
enum HandoffGuidance {
    static func playWhileDownloading(for target: HandoffTarget, displayedName: String? = nil) -> String? {
        guard target.kind == .bitTorrentClient else { return nil }
        if target.bundleIdentifier == HandoffTargets.qBittorrentBundleIdentifier
            || target.displayName.lowercased().contains("qbittorrent") {
            return FL("想早点开始看：在 \(verbatim: displayedName ?? target.displayName) 里给这个任务打开“按顺序下载”。下完后 Flayer 会在首页提醒你。")
        }
        return FL("请先等下载完成，再在 Flayer 里播放。")
    }
}
