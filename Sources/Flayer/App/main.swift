import AppKit

// First: decide the interface language (explicit choice, else the first system language, else English) and hand it to
// the system for this launch, before anything asks a Bundle for a localization or creates the application object.
FlayerL10n.prepareLaunchLanguage()

// Headless diagnostics: verify the Metal shader catalog, Core Image pipeline and
// audio processor without opening the UI. Used by CI and by users diagnosing ports.
let processArguments = ProcessInfo.processInfo.arguments
// Offscreen interface snapshots (see FlayerRenderUI): handled first, before anything reads the user's data.
if FlayerRenderUI.handles(processArguments) {
    exit(MainActor.assumeIsolated { FlayerRenderUI.run(arguments: processArguments, processWide: true) })
}
if processArguments.contains("--write-shortcuts-doc") {
    exit(MainActor.assumeIsolated { FlayerShortcutsDocument.runCommandLine(arguments: processArguments) })
}
let backendArguments = Array(processArguments.dropFirst())
if BackendCLI.handles(backendArguments) {
    let needsWindow = BackendCLI.needsWindow(backendArguments)
    if needsWindow { NSApplication.shared.setActivationPolicy(.regular) }
    Task { @MainActor in
        let status = await BackendCLI.run(backendArguments)
        exit(status)
    }
    if needsWindow { NSApplication.shared.run() } else { dispatchMain() }
}
if processArguments.contains("--self-test") {
    let lines = MediaSelfTests.runAll()
    print(lines.joined(separator: "\n"))
    let failed = lines.contains { line in
        let lower = line.lowercased()
        return lower.contains("failure") || lower.contains("failed")
    }
    exit(failed ? 1 : 0)
}
if processArguments.contains("--version") {
    print("Flayer \(AppInfo.version) (build \(AppInfo.build))")
    exit(0)
}

let application = NSApplication.shared
let appDelegate = AppDelegate()
application.delegate = appDelegate
application.setActivationPolicy(.regular)
application.run()
