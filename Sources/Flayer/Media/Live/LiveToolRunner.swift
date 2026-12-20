import Foundation
import Darwin

public struct LiveToolCapabilities: Sendable {
    public let streamlink: URL?
    public let ytDLP: URL?
    /// Deno handed to yt-dlp with `--js-runtimes` so YouTube's top formats can be solved.
    public let ytDLPJSRuntime: URL?
    public init(streamlink: URL? = nil, ytDLP: URL? = nil, ytDLPJSRuntime: URL? = nil) {
        self.streamlink = streamlink; self.ytDLP = ytDLP; self.ytDLPJSRuntime = ytDLPJSRuntime
    }
    public var canResolveWebpages: Bool { streamlink != nil || ytDLP != nil }
    /// Discovery only; never installs or downloads anything. Empty/relative PATH
    /// entries are ignored so the current working directory cannot inject a helper.
    public static func discover(environment: [String: String] = ProcessInfo.processInfo.environment,
                                components: HelperComponentPaths = .standard) -> Self {
        let ytDLP = BackendToolLocator.executable("yt-dlp", environment: environment, components: components)
        // Older yt-dlp rejects the option, so it is passed only when the version is known.
        var deno: URL?
        if let ytDLP, HelperComponentStore.ytDLPSupportsJSRuntimes(ytDLP, paths: components) {
            deno = BackendToolLocator.executable("deno", environment: environment, components: components)
        }
        return Self(streamlink: BackendToolLocator.executable("streamlink", environment: environment, components: components),
                    ytDLP: ytDLP, ytDLPJSRuntime: deno)
    }
}

public enum LiveToolFailureKind: String, Sendable {
    case loginRequired, regionBlocked, offline, unsupportedSite, drmProtected
    /// The site refused an anonymous request (HTTP 412, "fresh cookies are needed"): visitor cookies from
    /// Flayer's own browser store may be enough, a login is not necessarily required.
    case needsSiteCookies
    /// Members-only, VIP, premium or paid content.
    case membershipRequired
    /// Removed, private or otherwise gone.
    case videoUnavailable
    /// The helper could not read the chosen browser's cookies (Keychain prompt declined, Full Disk
    /// Access missing for Safari, browser profile not found). Used for YouTube and explicit account imports.
    case browserCookiesUnreadable
    /// Bounded stderr is classified in memory and discarded. It never becomes an
    /// error description, log line, persisted diagnostic or public payload.
    public static func classify(_ stderr: Data) -> Self? {
        let text = String(decoding: stderr.prefix(256 * 1024), as: UTF8.self).lowercased()
        if ["drm protected", "drm-protected", "protected by drm"].contains(where: text.contains) { return .drmProtected }
        if Self.readsBrowserCookies(text) { return .browserCookiesUnreadable }
        if ["geo-restricted", "georestricted", "not available in your country", "not available in your region", "country restriction"].contains(where: text.contains) { return .regionBlocked }
        if ["http error 412", "precondition failed", "fresh cookies", "not necessarily logged in"].contains(where: text.contains) { return .needsSiteCookies }
        if ["members-only", "members only", "subscriber-only", "vip members", "premium members", "premium-only", "requires payment", "paid video", "membership"].contains(where: text.contains) { return .membershipRequired }
        if ["login required", "log in", "sign in", "authentication required", "requires authentication", "use --cookies", "confirm you’re not a bot", "confirm you're not a bot"].contains(where: text.contains) { return .loginRequired }
        if ["video unavailable", "this video is unavailable", "video is private", "private video", "has been removed", "no longer available", "http error 404"].contains(where: text.contains) { return .videoUnavailable }
        if ["is offline", "currently offline", "not currently live", "not live", "no live stream", "no playable streams found"].contains(where: text.contains) { return .offline }
        if ["no plugin can handle", "unsupported url", "no suitable extractor"].contains(where: text.contains) { return .unsupportedSite }
        return nil
    }
    /// The helper's own wording when it fails to read a browser's cookie store. "--cookies-from-browser" alone is not a marker:
    /// a sign-in refusal names it as a suggestion.
    static func readsBrowserCookies(_ text: String) -> Bool {
        if ["cookies database", "cookie database", "binarycookies", "keychain", "failed to decrypt", "could not decrypt", "unable to decrypt",
            "cannot decrypt"].contains(where: text.contains) { return true }
        guard text.contains("cookie") else { return false }
        if text.contains("operation not permitted") || text.contains("permission denied") { return true }
        return text.contains("profile") && ["not found", "could not find", "no such"].contains(where: text.contains)
    }
    /// Wording that does not know what the address is; `LinkFailure.error(_:context:)` words it for a video page or a live room.
    public var error: NativeLiveError { LinkFailure.error(self, context: .unknown) }
}

public struct LiveToolOutput: Sendable {
    public let stdout: Data
    public let exitCode: Int32
    public let failureKind: LiveToolFailureKind?
    /// Bounded, transient diagnostics when reading browser cookies. Never publish these as an error or log.
    let stderr: Data
    public init(stdout: Data, exitCode: Int32, failureKind: LiveToolFailureKind? = nil) {
        self.init(stdout: stdout, exitCode: exitCode, failureKind: failureKind, stderr: Data())
    }
    init(stdout: Data, exitCode: Int32, failureKind: LiveToolFailureKind? = nil, stderr: Data) {
        self.stdout = stdout
        self.exitCode = exitCode
        self.failureKind = failureKind
        self.stderr = stderr
    }
}

public protocol LiveToolRunning: Sendable {
    /// The input owner passes its 0700 workspace. Without one, the built-in runner creates and owns a fresh one.
    func run(executable: URL, arguments: [String], timeout: TimeInterval, privateDirectory: URL?) async throws -> LiveToolOutput
}

public extension LiveToolRunning {
    func run(executable: URL, arguments: [String], timeout: TimeInterval) async throws -> LiveToolOutput {
        try await run(executable: executable, arguments: arguments, timeout: timeout, privateDirectory: nil)
    }
}

/// No shell, no inherited stdin, bounded stdout/stderr and cooperative cancellation
/// with SIGKILL fallback for a helper that ignores SIGTERM.
public struct LiveProcessRunner: LiveToolRunning {
    public var maximumOutputBytes: Int
    /// Test hook (internal): with the GCD timer off, only the deadline checked by the drain loop enforces the timeout.
    var usesTimeoutTimer = true
    /// Test hook (internal): gives the test access to blocking stderr for a readiness signal before draining starts.
    var afterChildStart: (@Sendable (LiveProcessJob, FileHandle) -> Void)?
    /// Test hook (internal): runs on the job's thread right after the child has exited and been reaped, before the job
    /// is marked finished. It lets a test deliver a late stop to a child that is already gone.
    var afterChildExit: (@Sendable (LiveProcessJob) -> Void)?
    public init(maximumOutputBytes: Int = 8 * 1024 * 1024) { self.maximumOutputBytes = maximumOutputBytes }
    public func run(executable: URL, arguments: [String], timeout: TimeInterval, privateDirectory: URL?) async throws -> LiveToolOutput {
        if Task.isCancelled { throw LiveResolverError.cancelled }
        // Covers callers with no input file (e.g. session checks), including launch failures and task cancellation.
        // A caller-supplied directory stays the caller's property.
        let workspace: URL
        if let privateDirectory {
            guard LiveHelperWorkspace.isPrivateDirectory(privateDirectory) else { throw LiveResolverError.launchFailed }
            workspace = privateDirectory
        } else {
            do { workspace = try LiveHelperWorkspace.create(.helper) }
            catch { throw LiveResolverError.launchFailed }
        }
        defer { if privateDirectory == nil { try? FileManager.default.removeItem(at: workspace) } }
        let job = LiveProcessJob(limit: maximumOutputBytes, usesTimer: usesTimeoutTimer,
                                 afterChildStart: afterChildStart, afterChildExit: afterChildExit)
        return try await withTaskCancellationHandler(operation: {
            if Task.isCancelled { throw LiveResolverError.cancelled }
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result {
                        try job.execute(executable: executable, arguments: arguments, timeout: timeout, privateDirectory: workspace)
                    })
                }
            }
        }, onCancel: { job.stop(.cancelled) })
    }
}

final class LiveProcessJob: @unchecked Sendable {
    private let lock = NSLock()
    private let group = BackendProcess.Execution()
    private var reason: LiveResolverError?
    private var wasCancelled = false
    private var finished = false
    /// Monotonic moment the first stop was requested (any reason); the loop escalates to SIGKILL from it.
    private var stopRequestedAt: DispatchTime?
    private var killSent = false
    private let limit: Int
    private let usesTimer: Bool
    private let afterChildStart: (@Sendable (LiveProcessJob, FileHandle) -> Void)?
    private let afterChildExit: (@Sendable (LiveProcessJob) -> Void)?
    /// A child that ignores SIGTERM is killed this long after the first stop request.
    private static let killGrace: Double = 0.3
    init(limit: Int, usesTimer: Bool = true, afterChildStart: (@Sendable (LiveProcessJob, FileHandle) -> Void)? = nil,
         afterChildExit: (@Sendable (LiveProcessJob) -> Void)? = nil) {
        self.limit = max(1024, limit); self.usesTimer = usesTimer
        self.afterChildStart = afterChildStart; self.afterChildExit = afterChildExit
    }

    private var stopRecorded: Bool { lock.lock(); defer { lock.unlock() }; return reason != nil }

    /// The drain loop escalates the first stop even when shared timer queues are busy.
    private func killIfOverdue() {
        lock.lock(); defer { lock.unlock() }
        guard !finished, !killSent, let requested = stopRequestedAt,
              DispatchTime.now() >= requested + Self.killGrace else { return }
        killSent = true
        group.signalRunningGroup(SIGKILL)
    }

    func stop(_ error: LiveResolverError) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        // A timeout only counts while the child is still running: a child that already exited on its own before the timer
        // or the loop got here is a normal exit, not a timeout.
        if error == .timedOut, !group.groupIsRunning { lock.unlock(); return }
        // Preserve the first stop reason and track cancellation independently for the verdict.
        if error == .cancelled { wasCancelled = true }
        if reason == nil { reason = error }
        if stopRequestedAt == nil {
            stopRequestedAt = .now()
            group.signalRunningGroup(SIGTERM)
        }
        lock.unlock()
        // No SIGKILL fallback is queued here: execute() loops from launch until the child has exited and sends it itself.
    }

    /// Helper interpreters are separate programs. Do not pass Flayer's private controls or
    /// dynamic-loader overrides; preserve user proxy settings and ordinary environment keys.
    static func launchEnvironment(inherited: [String: String], privateDirectory: URL?) -> [String: String] {
        var result = inherited.filter { !$0.key.hasPrefix("DYLD_") && !$0.key.hasPrefix("FLAYER_") }
        if let privateDirectory {
            for key in ["TMPDIR", "TEMP", "TMP"] { result[key] = privateDirectory.path }
        }
        return result
    }

    func execute(executable: URL, arguments: [String], timeout: TimeInterval, privateDirectory: URL) throws -> LiveToolOutput {
        guard executable.isFileURL else { throw LiveResolverError.launchFailed }
        let stdout = Pipe(), stderr = Pipe()
        let directory = privateDirectory
        let environment = Self.launchEnvironment(inherited: ProcessInfo.processInfo.environment, privateDirectory: directory)
        // Monotonic deadline, taken before the child starts so launch time counts against the timeout.
        let deadline = DispatchTime.now() + max(0.05, min(timeout, 300))
        lock.lock()
        if let reason { finished = true; lock.unlock(); throw reason }
        let leader: pid_t
        do {
            leader = try group.startGroup(executable: executable, arguments: arguments, environment: environment,
                                          out: stdout.fileHandleForWriting, err: stderr.fileHandleForWriting,
                                          directory: directory)
        } catch { finished = true; lock.unlock(); throw LiveResolverError.launchFailed }
        lock.unlock()
        // posix_spawn duplicated these endpoints into the child. Retaining the parent's
        // writers would obscure EOF on a helper that closes one of its streams early.
        try? stdout.fileHandleForWriting.close(); try? stderr.fileHandleForWriting.close()
        // The timer is kept as a second, independent trigger (it fires even while this job's thread is slow); the drain
        // loop below enforces the same deadline itself, so a delayed timer can no longer let the child run to completion.
        // (An unresumed dispatch source must never be released, hence it is only created when it is used.)
        let timer: DispatchSourceTimer? = usesTimer ? DispatchSource.makeTimerSource(queue: .global()) : nil
        if let timer {
            timer.schedule(deadline: deadline)
            timer.setEventHandler { [weak self] in self?.stop(.timedOut) }
            timer.resume()
        }
        defer { timer?.cancel() }
        afterChildStart?(self, stderr.fileHandleForReading)
        let handles = [stdout.fileHandleForReading, stderr.fileHandleForReading]
        for handle in handles {
            let flags = fcntl(handle.fileDescriptor, F_GETFL)
            _ = fcntl(handle.fileDescriptor, F_SETFL, flags | O_NONBLOCK)
        }
        defer { for handle in handles { try? handle.close() } }
        var output = Data(), diagnostic = Data(), totalBytes = 0
        var buffer = [UInt8](repeating: 0, count: 16_384)
        func drain() {
            for (index, handle) in handles.enumerated() {
                // Bound each pass so a noisy helper cannot starve timeout/cancel.
                for _ in 0..<64 {
                    let count = Darwin.read(handle.fileDescriptor, &buffer, buffer.count)
                    guard count > 0 else { break }
                    totalBytes += count
                    if totalBytes > limit { stop(.outputTooLarge); break }
                    if index == 0 { output.append(contentsOf: buffer.prefix(count)) }
                    else if diagnostic.count < 256 * 1024 { diagnostic.append(contentsOf: buffer.prefix(min(count, 256 * 1024 - diagnostic.count))) }
                }
            }
        }
        // Timeout rule: a child that exited before the deadline stays a success; that is enforced by the re-check of
        // isRunning inside stop(.timedOut). A child that exits within one loop period after the deadline may still be
        // reported as a success: its exit time is not observable, so that window cannot be closed.
        while group.groupIsRunning {
            // Account for buffered output before requesting a timeout on a delayed iteration. This ordering is
            // defensive: it only decides which reason is recorded first. The verdict itself comes from the facts
            // (cancelled, bytes over the limit, recorded reason) read after the final drain below.
            drain()
            if DispatchTime.now() >= deadline, !stopRecorded { stop(.timedOut) }
            killIfOverdue()
            usleep(10_000)
        }
        let exit = Result { try group.waitForGroupLeader(leader) }
        afterChildExit?(self)
        // Nonblocking drain means grandchildren inheriting stdout cannot hold this
        // await forever after the helper exits. No unbounded reader threads remain.
        drain()

        lock.lock()
        finished = true
        let failure: LiveResolverError?
        if wasCancelled { failure = .cancelled }
        else if totalBytes > limit { failure = .outputTooLarge }
        else { failure = reason }
        lock.unlock()
        if let failure { throw failure }
        guard case .success(let status) = exit else { throw LiveResolverError.launchFailed }
        return LiveToolOutput(stdout: output, exitCode: status,
                              failureKind: status == 0 ? nil : LiveToolFailureKind.classify(diagnostic),
                              stderr: arguments.contains("--cookies-from-browser") ? diagnostic : Data())
    }
}

