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
                let run = ChildRun(execution: execution, executable: executable, arguments: arguments,
                                   duration: duration, limit: limit, discard: discardStdout, grouped: killProcessGroup,
                                   environment: environment, updates: stdoutUpdates, stalled: stalled, continuation: continuation)
                controlQueue.async { run.start() }
            }
        }, onCancel: { execution.stop(.cancellation) })
    }

    /// Deadline and output monitor run on this queue, never on the shared global pool, so
    /// work that parks global-pool threads cannot delay them. Handlers are short and non-blocking.
    private static let controlQueue = DispatchQueue(label: "Flayer.BackendProcess.control", qos: .userInitiated)

    /// The control queue serializes launch, monitoring and the exit callback. No thread is
    /// parked for the child's lifetime; grouped children are reaped only once exit was observed.
    private final class ChildRun: @unchecked Sendable {
        let execution: Execution
        let executable: URL, arguments: [String], duration: TimeInterval, limit: Int, discard: Bool, grouped: Bool
        let environment: [String: String]?, updates: (@Sendable (Data) -> Void)?, stalled: (@Sendable () -> Bool)?
        let continuation: CheckedContinuation<Result, Error>
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-" + UUID().uuidString)
        var outURL: URL { directory.appendingPathComponent("stdout") }
        var errURL: URL { directory.appendingPathComponent("stderr") }
        var out: FileHandle?, err: FileHandle?, progress: OutputUpdates?
        var deadline: DispatchWorkItem?, monitor: DispatchSourceTimer?, exitSource: DispatchSourceProcess?
        var finished = false
        init(execution: Execution, executable: URL, arguments: [String], duration: TimeInterval,
             limit: Int, discard: Bool, grouped: Bool, environment: [String: String]?,
             updates: (@Sendable (Data) -> Void)?, stalled: (@Sendable () -> Bool)?,
             continuation: CheckedContinuation<Result, Error>) {
            self.execution = execution; self.executable = executable; self.arguments = arguments
            self.duration = duration; self.limit = limit; self.discard = discard; self.grouped = grouped
            self.environment = environment; self.updates = updates; self.stalled = stalled; self.continuation = continuation
        }
        func start() {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                for url in [outURL, errURL] {
                    guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
                    else { throw POSIXError(.EIO) }
                }
                let out = try FileHandle(forWritingTo: outURL); self.out = out
                let err = try FileHandle(forWritingTo: errURL); self.err = err
                progress = try (discard ? nil : updates).map { try OutputUpdates(url: outURL, limit: limit, receive: $0) }
                if grouped {
                    let leader = try execution.startGroup(executable: executable, arguments: arguments,
                                                          environment: environment, out: discard ? nil : out, err: err)
                    let source = DispatchSource.makeProcessSource(identifier: leader, eventMask: .exit, queue: controlQueue)
                    exitSource = source
                    source.setEventHandler { self.groupExited(leader) }
                    source.resume()
                    // Also handle the child that exits before the EVFILT_PROC subscription is installed.
                    var info = siginfo_t()
                    if waitid(P_PID, id_t(leader), &info, WEXITED | WNOWAIT | WNOHANG) == 0 && info.si_pid != 0 {
                        groupExited(leader); return
                    }
                } else {
                    let process = Process()
                    process.executableURL = executable; process.arguments = arguments; process.environment = environment
                    process.standardInput = FileHandle.nullDevice; process.standardOutput = discard ? FileHandle.nullDevice : out
                    process.standardError = err
                    process.terminationHandler = { child in
                        let status = child.terminationStatus
                        controlQueue.async { self.complete(.success(status)) }
                    }
                    try execution.start(process)
                }
                let stop = DispatchWorkItem { [weak self] in self?.execution.stop(.deadline) }
                deadline = stop; controlQueue.asyncAfter(deadline: .now() + duration, execute: stop)
                let timer = DispatchSource.makeTimerSource(queue: controlQueue)
                let interval: DispatchTimeInterval = progress == nil && stalled == nil ? .milliseconds(250) : .milliseconds(20)
                timer.schedule(deadline: .now() + interval, repeating: interval); monitor = timer
                timer.setEventHandler { [weak self] in
                    guard let self, !self.finished else { return }
                    if fileSize(self.outURL) > self.limit || fileSize(self.errURL) > self.limit { self.execution.stop(.outputMonitor) }
                    self.progress?.readAvailable()
                    if self.stalled?() == true { self.execution.stop(.deadline) }
                }
                timer.resume()
            } catch { complete(.failure(error)) }
        }
        func groupExited(_ leader: pid_t) {
            guard !finished else { return }
            complete(Swift.Result { try execution.waitForGroupLeader(leader) })
        }
        func complete(_ result: Swift.Result<Int32, Error>) {
            guard !finished else { return }; finished = true
            monitor?.cancel(); monitor = nil; deadline?.cancel(); deadline = nil; exitSource?.cancel(); exitSource = nil
            progress?.readAvailable(); progress = nil
            let outcome = Swift.Result { () throws -> Int32 in
                let status = try result.get()
                try execution.finish(outputExceedsLimit: fileSize(outURL) > limit || fileSize(errURL) > limit)
                return status
            }
            try? out?.close(); try? err?.close(); out = nil; err = nil
            DispatchQueue.global(qos: .userInitiated).async {
                let answer = Swift.Result { () throws -> Result in
                    let status = try outcome.get()
                    func read(_ url: URL) throws -> Data {
                        let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
                        let bytes = try h.read(upToCount: self.limit + 1) ?? Data()
                        guard bytes.count <= self.limit else { throw Failure.outputLimit }
                        return bytes
                    }
                    return try Result(status: status, stdout: read(self.outURL), stderr: read(self.errURL))
                }
                try? FileManager.default.removeItem(at: self.directory)
                self.continuation.resume(with: answer)
            }
        }
    }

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
                        out: FileHandle?, err: FileHandle, directory: URL? = nil) throws -> pid_t {
            lock.lock(); defer { lock.unlock() }
            guard stopReason != .cancellation else { throw CancellationError() }
            let leader = try Self.spawnGroup(executable: executable, arguments: arguments, environment: environment,
                                             out: out, err: err, directory: directory)
            groupLeader = leader
            return leader
        }

        private static func spawnGroup(executable: URL, arguments: [String], environment: [String: String]?,
                                       out: FileHandle?, err: FileHandle, directory: URL?) throws -> pid_t {
            func check(_ code: Int32) throws {
                guard code == 0 else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            }
            var actions: posix_spawn_file_actions_t?
            try check(posix_spawn_file_actions_init(&actions))
            defer { posix_spawn_file_actions_destroy(&actions) }
            if let directory {
                guard directory.isFileURL, !directory.path.utf8.contains(0) else { throw POSIXError(.EINVAL) }
                // Child-only cwd, supported from macOS 10.15. Do not change the parent's cwd.
                try check(posix_spawn_file_actions_addchdir_np(&actions, directory.path))
            }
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

        // Only the group we atomically created with POSIX_SPAWN_SETPGROUP may be signalled.
        // WNOWAIT keeps the leader's PID reserved after exit, until the single owner reaps it.
        private enum GroupState { case running, exited }
        private static func groupState(_ leader: pid_t) -> GroupState? {
            guard leader > 1 else { return nil }
            var info = siginfo_t()
            var result: Int32
            repeat { result = waitid(P_PID, id_t(leader), &info, WEXITED | WNOWAIT | WNOHANG) } while result == -1 && errno == EINTR
            guard result == 0 else { return nil }
            if info.si_pid == 0 { return .running }
            return info.si_pid == leader ? .exited : nil
        }

        var groupIsRunning: Bool {
            lock.lock(); defer { lock.unlock() }
            return groupLeader.flatMap(Self.groupState) == .running
        }

        // Never signal a new or observed group. If delivering to our original group fails,
        // or the direct child is no longer in it, the still-waitable positive PID is our
        // one safe fallback. This preserves direct-child cancellation without chasing descendants.
        // Called with the ownership lock; the kernel cannot recycle our unreaped child's PID.
        private func signalOwned(_ leader: pid_t, _ signal: Int32, state: GroupState,
                                 groupDelivery: (pid_t, Int32) -> Int32 = Darwin.kill) {
            let delivered = groupDelivery(-leader, signal) == 0
            if state == .running, !delivered || getpgid(leader) != leader,
               Self.groupState(leader) == .running {
                kill(leader, signal)
            }
        }

        func signalRunningGroup(_ signal: Int32, groupDelivery: (pid_t, Int32) -> Int32 = Darwin.kill) {
            lock.lock(); defer { lock.unlock() }
            guard let leader = groupLeader, Self.groupState(leader) == .running else { return }
            signalOwned(leader, signal, state: .running, groupDelivery: groupDelivery)
        }

        func waitForGroupLeader(_ leader: pid_t) throws -> Int32 {
            lock.lock()
            let owned = leader > 1 && groupLeader == leader
            lock.unlock()
            guard owned else { throw POSIXError(.ECHILD) }
            // Keep the exited leader waitable while releasing the group, so its PID cannot be recycled
            // between the exit and a concurrent group signal.
            var info = siginfo_t()
            var result: Int32
            repeat { result = waitid(P_PID, id_t(leader), &info, WEXITED | WNOWAIT) } while result == -1 && errno == EINTR
            lock.lock()
            guard groupLeader == leader else { lock.unlock(); throw POSIXError(.ECHILD) }
            let waitable = result == 0 && info.si_pid == leader
            if waitable { kill(-leader, SIGKILL) } // Clean up same-group descendants even after a normal leader exit.
            groupLeader = nil
            lock.unlock()
            guard waitable else { throw POSIXError(.ECHILD) }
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
                let state = Self.groupState(leader)
                if reason != .cancellation, state != .running { lock.unlock(); return }
                stopReason = reason
                // These outputs are private scratch files, so there is no partial output to salvage.
                if let state { signalOwned(leader, SIGKILL, state: state) }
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
