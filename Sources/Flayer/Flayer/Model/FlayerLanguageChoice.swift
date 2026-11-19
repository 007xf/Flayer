import AppKit

/// The interface languages the picker offers: the ten of `FlayerL10n.Language`, one list for the picker, the launch decision and the
/// tables. There is no "follow the system" choice: the first launch follows the system language by itself (see
/// `FlayerL10n.prepareLaunchLanguage`), and a language picked here is stored as the explicit choice.
typealias FlayerLanguageChoice = FlayerL10n.Language

/// Where the explicit choice lives: the application's own AppleLanguages preference, the same value System Settings ›
/// General › Language & Region › Applications writes, so both places agree. A store only ever holds a choice; nothing removes it.
protocol FlayerLanguageStore {
    /// The stored AppleLanguages list, nil when the application has none.
    var storedLanguages: [String]? { get }
    func store(_ languages: [String])
}

struct FlayerApplicationLanguageStore: FlayerLanguageStore {
    let defaults: UserDefaults
    /// The preferences domain of the application (its bundle identifier).
    let domain: String

    var storedLanguages: [String]? { defaults.persistentDomain(forName: domain)?["AppleLanguages"] as? [String] }
    func store(_ languages: [String]) { defaults.set(languages, forKey: "AppleLanguages") }
}

extension FlayerLanguageChoice {
    /// Only a packaged app has localizations to choose between; isolated GUI test
    /// runs pass -AppleLanguages instead of writing the real defaults domain.
    static var isAvailable: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil && !FlayerUITestEnvironment.requested
    }

    /// The language in use.
    static var current: FlayerLanguageChoice { FlayerL10n.current }

    /// What the picker shows: the language the NEXT launch will use. That is the stored explicit choice, mapped the way the launch
    /// maps it (rule L2), when there is one, and the language in use otherwise. After a relaunch both are the same language.
    static func pendingSelection(stored: [String]?, inUse: FlayerLanguageChoice) -> FlayerLanguageChoice {
        guard let entry = stored?.first, !entry.trimmingCharacters(in: .whitespaces).isEmpty else { return inUse }
        return matching(entry)
    }

    /// `pendingSelection` for this application: reads the stored choice where a packaged app keeps it.
    static var selection: FlayerLanguageChoice {
        let stored = isAvailable ? Bundle.main.bundleIdentifier.flatMap { FlayerApplicationLanguageStore(defaults: .standard, domain: $0).storedLanguages } : nil
        return pendingSelection(stored: stored, inUse: current)
    }

    /// Stores the choice as the explicit one, also when it equals the language the system would give; true when the
    /// running language differs from it (a relaunch is needed).
    static func select(_ choice: FlayerLanguageChoice) -> Bool {
        guard isAvailable, let id = Bundle.main.bundleIdentifier else { return false }
        return select(choice, in: FlayerApplicationLanguageStore(defaults: .standard, domain: id))
    }

    /// The choice written to `store` (always `[rawValue]`, never a removal); true when `running` differs from it.
    static func select(_ choice: FlayerLanguageChoice, in store: some FlayerLanguageStore, running: FlayerLanguageChoice = FlayerL10n.current) -> Bool {
        store.store([choice.rawValue])
        return choice != running
    }

    /// The helper a confirmed language change started, and the write end of its stdin. It
    /// holds until the quit is final: a "go" line lets it reopen the app, end of file (the
    /// quit was cancelled, or this process ended first) makes it exit without opening anything.
    @MainActor private(set) static var pendingRelaunch: (helper: Process, gate: FileHandle)?

    /// Quits and opens the app again once this process has exited. Only a pid, the bundle
    /// path, /new and /autoplay go to the helper shell; `reopenLast` brings the item that was
    /// playing back through the library instead of passing its address. False, without
    /// quitting, when the helper cannot be started: the app could not reopen itself.
    @MainActor static func relaunch(reopenLast: Bool, shell: String = "/bin/sh") -> Bool {
        guard prepareRelaunch(reopenLast: reopenLast, shell: shell) != nil else { return false }
        NSApp.terminate(nil)
        return true
    }

    /// Starts the helper held for a relaunch, replacing any earlier one; nil when it cannot start.
    @MainActor @discardableResult
    static func prepareRelaunch(reopenLast: Bool, pid: Int32 = ProcessInfo.processInfo.processIdentifier, shell: String = "/bin/sh",
                                opener: String = "/usr/bin/open", attempts: Int = 150) -> Process? {
        cancelPendingRelaunch()
        let gate = Pipe()
        // The helper (and anything spawned later) must not hold the write end, or cancelling
        // would never reach it; a helper that already exited must not raise SIGPIPE here.
        let fd = gate.fileHandleForWriting.fileDescriptor
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: shell)
        helper.arguments = relaunchArguments(pid: pid, bundlePath: Bundle.main.bundleURL.path, reopenLast: reopenLast,
                                             opener: opener, attempts: attempts)
        helper.standardInput = gate.fileHandleForReading
        let started = (try? helper.run()) != nil
        try? gate.fileHandleForReading.close()
        guard started else {
            try? gate.fileHandleForWriting.close()
            return nil
        }
        pendingRelaunch = (helper, gate.fileHandleForWriting)
        return helper
    }

    /// The quit was cancelled (正在播放，确定退出？ › 取消): the helper exits, and a later quit does not reopen the app.
    @MainActor static func cancelPendingRelaunch() {
        guard let pending = pendingRelaunch else { return }
        pendingRelaunch = nil
        try? pending.gate.close()
    }

    /// Lets the pending helper reopen the app once this process has exited; called while the
    /// app terminates, when the quit can no longer be cancelled.
    @MainActor @discardableResult static func confirmPendingRelaunch() -> Process? {
        guard let pending = pendingRelaunch else { return nil }
        pendingRelaunch = nil
        let sent = (try? pending.gate.write(contentsOf: Data("go\n".utf8))) != nil
        try? pending.gate.close()
        return sent ? pending.helper : nil
    }

    /// Arguments for /bin/sh: wait for a "go" line on stdin (anything else, or end of file,
    /// exits), then up to `attempts` × 0.2 s for `pid` to exit, then open the bundle. A process
    /// still running by then opens nothing. `open -n` with /new starts a separate instance even
    /// while another one (/new, or single-instance off) is running, which would otherwise take
    /// the open and drop its arguments.
    static func relaunchArguments(pid: Int32, bundlePath: String, reopenLast: Bool,
                                  opener: String = "/usr/bin/open", attempts: Int = 150) -> [String] {
        let script = "IFS= read -r g && [ \"$g\" = go ] || exit 0; "
            + "i=0; while /bin/kill -0 \"$0\" 2>/dev/null && [ $i -lt \(attempts) ]; do /bin/sleep 0.2; i=$((i+1)); done; "
            + "/bin/kill -0 \"$0\" 2>/dev/null && exit 0; o=$1; shift; exec \"$o\" \"$@\""
        return ["-c", script, String(pid), opener, "-n", bundlePath, "--args", "/new"] + (reopenLast ? ["/autoplay"] : [])
    }

    /// The relaunch alert's note on the open item, nil when nothing is open. Resume positions
    /// are kept for local files only, so a page (or disc) that comes back starts over.
    static func relaunchNote(hasMedia: Bool, reopening current: MediaSource?) -> String? {
        guard hasMedia else { return nil }
        guard let current else { return FL("重新打开后不会自动继续正在播放的内容。") }
        return current.isLocalFile ? FL("正在播放的内容会在重新打开后从当前位置继续（需开启“记忆播放位置”）。")
            : FL("正在播放的内容会在重新打开后重新载入，但不会从当前位置继续。")
    }

    /// Whether `/autoplay` on the next launch reopens `current`: it plays the library's most
    /// recent item, which is the current one only when history recorded it.
    static func reopensAfterRelaunch(_ current: MediaSource, lastPlayed: URL?, persistHistory: Bool) -> Bool {
        guard persistHistory, let saved = MediaPersistence.source(current), let lastPlayed else { return false }
        if saved.url.isFileURL { return lastPlayed.isFileURL && lastPlayed.standardizedFileURL.path == saved.url.standardizedFileURL.path }
        return lastPlayed.absoluteString == saved.url.absoluteString
    }
}

extension FlayerSession {
    /// The open item, when it comes back after a language relaunch.
    var reopenedAfterRelaunch: MediaSource? {
        guard hasMedia, let current = controller.originalSource,
              FlayerLanguageChoice.reopensAfterRelaunch(current, lastPlayed: controller.library.recent(limit: 1).first?.url,
                                                        persistHistory: controller.configuration.persistHistory) else { return nil }
        return current
    }
}
