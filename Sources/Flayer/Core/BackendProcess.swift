import Foundation
import Darwin

/// Executes an argument vector without a shell. Temporary files keep child output
/// from filling a Pipe while the parent waits. Cancellation terminates the child.
public enum BackendProcess {
    public struct Result: Sendable {
        public let status: Int32
        public let stdout: Data
        public let stderr: Data
    }

    public enum Failure: Error, LocalizedError {
        case missingExecutable
        case timedOut
        case outputLimit
        public var errorDescription: String? {
            switch self {
            case .missingExecutable: return "Required backend executable is unavailable."
            case .timedOut: return "Backend operation timed out."
            case .outputLimit: return "Backend output exceeded the configured limit."
            }
        }
    }

    /// `stalled` is polled on the control queue every 20 ms, right after pending stdout updates were delivered, so it
    /// must be cheap and non-blocking. When it answers true the child is stopped and the run fails with `Failure.timedOut`.
    public static func run(executable: URL, arguments: [String], timeout: TimeInterval = 120,
                           outputLimit: Int = 4 * 1024 * 1024, discardStdout: Bool = false,
                           killProcessGroup: Bool = false,
                           environment: [String: String]? = nil,
                           stdoutUpdates: (@Sendable (Data) -> Void)? = nil,
                           stalled: (@Sendable () -> Bool)? = nil) async throws -> Result {
        guard executable.isFileURL, FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw Failure.missingExecutable
        }
        let execution = Execution()
        let limit = max(1, min(outputLimit, 32 * 1024 * 1024))
        let duration = timeout.isFinite ? max(0.1, min(timeout, 10800)) : 120
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-" + UUID().uuidString)
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                               attributes: [.posixPermissions: 0o700])
                        defer { try? FileManager.default.removeItem(at: directory) }
                        let outURL = directory.appendingPathComponent("stdout")
                        let errURL = directory.appendingPathComponent("stderr")
                        FileManager.default.createFile(atPath: outURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
                        FileManager.default.createFile(atPath: errURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
                        let out = try FileHandle(forWritingTo: outURL)
                        let err = try FileHandle(forWritingTo: errURL)
                        defer { try? out.close(); try? err.close() }
                        let process = Process()
                        process.executableURL = executable
                        process.arguments = arguments
                        process.environment = environment
                        process.standardInput = FileHandle.nullDevice
                        process.standardOutput = discardStdout ? FileHandle.nullDevice : out
                        process.standardError = err
                        let progress = try (discardStdout ? nil : stdoutUpdates).map {
                            try OutputUpdates(url: outURL, limit: limit, receive: $0)
                        }
                        let groupPID: pid_t?
                        if killProcessGroup {
                            groupPID = try execution.startGroup(executable: executable, arguments: arguments,
                                                                 environment: environment, out: discardStdout ? nil : out, err: err)
                        } else {
                            try execution.start(process)
                            groupPID = nil
                        }
                        let deadline = DispatchWorkItem { execution.stop(.deadline) }
                        controlQueue.asyncAfter(deadline: .now() + duration, execute: deadline)
                        defer { deadline.cancel() }
                        let monitor = DispatchSource.makeTimerSource(queue: controlQueue)
                        monitor.schedule(deadline: .now() + 0.02, repeating: 0.02)
                        monitor.setEventHandler {
                            if fileSize(outURL) > limit || fileSize(errURL) > limit { execution.stop(.outputMonitor) }
                            progress?.readAvailable()
                            // A stalled child ends like an expired deadline: the caller sees Failure.timedOut.
                            if stalled?() == true { execution.stop(.deadline) }
                        }
                        monitor.resume()
                        defer { monitor.cancel() }
                        let status: Int32
                        if let groupPID {
                            status = try execution.waitForGroupLeader(groupPID)
                        } else {
                            process.waitUntilExit()
                            status = process.terminationStatus
                        }
                        deadline.cancel()
                        // The verdict is taken from the captured sizes, not from which handler ran first.
                        try execution.finish(outputExceedsLimit: fileSize(outURL) > limit || fileSize(errURL) > limit)
                        controlQueue.sync { progress?.readAvailable() }
                        let outHandle = try FileHandle(forReadingFrom: outURL)
                        let errHandle = try FileHandle(forReadingFrom: errURL)
                        defer { try? outHandle.close(); try? errHandle.close() }
                        let stdout = try outHandle.read(upToCount: limit + 1) ?? Data()
                        let stderr = try errHandle.read(upToCount: limit + 1) ?? Data()
                        guard stdout.count <= limit, stderr.count <= limit else { throw Failure.outputLimit }
                        continuation.resume(returning: Result(status: status, stdout: stdout, stderr: stderr))
                    } catch { continuation.resume(throwing: error) }
                }
            }
        }, onCancel: { execution.stop(.cancellation) })
    }

    /// Deadline and output monitor run on this queue, never on the shared global pool, so
    /// work that parks global-pool threads cannot delay them. Handlers are short and non-blocking.
    private static let controlQueue = DispatchQueue(label: "Flayer.BackendProcess.control", qos: .userInitiated)

    private static func fileSize(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// A second file descriptor tails the bounded stdout capture without blocking the child.
    /// Calls to readAvailable are confined to controlQueue.
    private final class OutputUpdates: @unchecked Sendable {
        private let handle: FileHandle
        private let receive: @Sendable (Data) -> Void
        private var remaining: Int

        init(url: URL, limit: Int, receive: @escaping @Sendable (Data) -> Void) throws {
            self.handle = try FileHandle(forReadingFrom: url)
            self.remaining = limit
            self.receive = receive
        }

        func readAvailable() {
            guard remaining > 0, let data = try? handle.read(upToCount: remaining), !data.isEmpty else { return }
            remaining -= data.count
            receive(data)
        }
    }

    enum Stop: Equatable { case deadline, outputMonitor, cancellation }
    enum Outcome: Equatable { case success, timedOut, outputLimit, cancelled }

    /// Decides the result from facts. Execution.stop keeps the first recorded stop reason, so a deadline or
    /// output-monitor stop recorded before a cancellation still yields timed out or the output limit.
    /// The order here only decides the remaining cases: when cancellation was the recorded reason, it is
    /// reported as cancelled even if the captured output is also over the limit (the caller maps
    /// CancellationError to its cancelled state, so a cancelled run must not surface as a failure);
    /// otherwise captured output above the limit wins over an expired deadline (a starved scheduler can
    /// run both handlers together); then the deadline; with no stop recorded the child ended on its own
    /// and the run is a success, whatever the clock says. The Live helper runner (LiveToolRunner) also
    /// keeps the first recorded reason.
    static func classify(outputExceedsLimit: Bool, stop: Stop?) -> Outcome {
        if stop == .cancellation { return .cancelled }
        if outputExceedsLimit { return .outputLimit }
        switch stop {
        case .none: return .success
        case .deadline: return .timedOut
        case .outputMonitor: return .outputLimit
        case .cancellation: return .cancelled
        }
    }

    final class Execution: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var groupLeader: pid_t?
        private var stopReason: Stop?
        private var finished = false
        func start(_ process: Process) throws {
            lock.lock(); defer { lock.unlock() }
            guard stopReason != .cancellation else { throw CancellationError() }
            try process.run()
            self.process = process
        }
        func startGroup(executable: URL, arguments: [String], environment: [String: String]?,
                        out: FileHandle?, err: FileHandle) throws -> pid_t {
            lock.lock(); defer { lock.unlock() }
            guard stopReason != .cancellation else { throw CancellationError() }
            let leader = try Self.spawnGroup(executable: executable, arguments: arguments, environment: environment,
                                             out: out, err: err)
            groupLeader = leader
            return leader
        }

        private static func spawnGroup(executable: URL, arguments: [String], environment: [String: String]?,
                                       out: FileHandle?, err: FileHandle) throws -> pid_t {
            func check(_ code: Int32) throws {
                guard code == 0 else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            }
            var actions: posix_spawn_file_actions_t?
            try check(posix_spawn_file_actions_init(&actions))
            defer { posix_spawn_file_actions_destroy(&actions) }
            try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
            if let out { try check(posix_spawn_file_actions_adddup2(&actions, out.fileDescriptor, STDOUT_FILENO)) }
            else { try check(posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)) }
            try check(posix_spawn_file_actions_adddup2(&actions, err.fileDescriptor, STDERR_FILENO))
            var attributes: posix_spawnattr_t?
            try check(posix_spawnattr_init(&attributes))
            defer { posix_spawnattr_destroy(&attributes) }
            try check(posix_spawnattr_setpgroup(&attributes, 0))
            var signals = sigset_t()
            sigemptyset(&signals)
            try check(posix_spawnattr_setsigmask(&attributes, &signals))
            let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK
            try check(posix_spawnattr_setflags(&attributes, Int16(flags)))
            let values = [executable.path] + arguments
            let settings = (environment ?? ProcessInfo.processInfo.environment).map { "\($0.key)=\($0.value)" }
            guard !(values + settings).contains(where: { $0.utf8.contains(0) }) else { throw POSIXError(.EINVAL) }
            var argv = values.map { strdup($0) } + [nil]
            var envp = settings.map { strdup($0) } + [nil]
            defer {
                argv.forEach { free($0) }
                envp.forEach { free($0) }
            }
            guard argv.dropLast().allSatisfy({ $0 != nil }), envp.dropLast().allSatisfy({ $0 != nil }) else {
                throw POSIXError(.ENOMEM)
            }
            var pid: pid_t = 0
            try check(posix_spawn(&pid, executable.path, &actions, &attributes, &argv, &envp))
            return pid
        }

        func waitForGroupLeader(_ leader: pid_t) throws -> Int32 {
            // Keep the exited leader waitable while releasing the group, so its PID cannot be recycled
            // between the exit and a concurrent group signal.
            var info = siginfo_t()
            var result: Int32
            repeat { result = waitid(P_PID, id_t(leader), &info, WEXITED | WNOWAIT) } while result == -1 && errno == EINTR
            lock.lock()
            if result == 0 { kill(-leader, SIGKILL) }
            groupLeader = nil
            lock.unlock()
            guard result == 0 else { throw POSIXError(.ECHILD) }
            var status: Int32 = 0
            repeat { result = waitpid(leader, &status, 0) } while result == -1 && errno == EINTR
            guard result == leader else { throw POSIXError(.ECHILD) }
            let signal = status & 0x7f
            return signal == 0 ? (status >> 8) & 0xff : signal
        }
        /// Records the first stop request and terminates the child. Invariant: a deadline or
        /// monitor stop is only recorded while the child is still running, checked under the same
        /// lock that finish() uses, so a child that already exited on its own can never be
        /// reported as timed out by a late deadline.
        func stop(_ reason: Stop) {
            lock.lock()
            guard stopReason == nil, !finished else { lock.unlock(); return }
            if let leader = groupLeader {
                var info = siginfo_t()
                if reason != .cancellation,
                   waitid(P_PID, id_t(leader), &info, WEXITED | WNOWAIT | WNOHANG) == 0,
                   info.si_pid != 0 { lock.unlock(); return }
                stopReason = reason
                // These outputs are private scratch files, so there is no partial output to salvage.
                kill(-leader, SIGKILL)
                lock.unlock()
                return
            }
            let child = process
            if reason != .cancellation, child?.isRunning != true { lock.unlock(); return }
            stopReason = reason
            if child?.isRunning == true { child?.terminate() }
            lock.unlock()
            // A child ignoring SIGTERM must not leave cancellation waiting forever.
            if let child {
                BackendProcess.controlQueue.asyncAfter(deadline: .now() + 1) {
                    self.lock.lock(); defer { self.lock.unlock() }
                    if self.process === child, child.isRunning { kill(child.processIdentifier, SIGKILL) }
                }
            }
        }
        func finish(outputExceedsLimit: Bool) throws {
            lock.lock(); defer { lock.unlock() }
            process = nil
            finished = true
            switch BackendProcess.classify(outputExceedsLimit: outputExceedsLimit, stop: stopReason) {
            case .success: return
            case .timedOut: throw Failure.timedOut
            case .outputLimit: throw Failure.outputLimit
            case .cancelled: throw CancellationError()
            }
        }
    }
}
