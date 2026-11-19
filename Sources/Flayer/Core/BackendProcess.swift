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

    public static func run(executable: URL, arguments: [String], timeout: TimeInterval = 120,
                           outputLimit: Int = 4 * 1024 * 1024, discardStdout: Bool = false) async throws -> Result {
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
                        process.standardInput = FileHandle.nullDevice
                        process.standardOutput = discardStdout ? FileHandle.nullDevice : out
                        process.standardError = err
                        try execution.start(process)
                        let deadline = DispatchWorkItem { execution.stop(.deadline) }
                        controlQueue.asyncAfter(deadline: .now() + duration, execute: deadline)
                        let monitor = DispatchSource.makeTimerSource(queue: controlQueue)
                        monitor.schedule(deadline: .now() + 0.02, repeating: 0.02)
                        monitor.setEventHandler {
                            if fileSize(outURL) > limit || fileSize(errURL) > limit { execution.stop(.outputMonitor) }
                        }
                        monitor.resume()
                        defer { monitor.cancel() }
                        process.waitUntilExit()
                        deadline.cancel()
                        // The verdict is taken from the captured sizes, not from which handler ran first.
                        try execution.finish(outputExceedsLimit: fileSize(outURL) > limit || fileSize(errURL) > limit)
                        let outHandle = try FileHandle(forReadingFrom: outURL)
                        let errHandle = try FileHandle(forReadingFrom: errURL)
                        defer { try? outHandle.close(); try? errHandle.close() }
                        let stdout = try outHandle.read(upToCount: limit + 1) ?? Data()
                        let stderr = try errHandle.read(upToCount: limit + 1) ?? Data()
                        guard stdout.count <= limit, stderr.count <= limit else { throw Failure.outputLimit }
                        continuation.resume(returning: Result(status: process.terminationStatus, stdout: stdout, stderr: stderr))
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
        private var stopReason: Stop?
        private var finished = false
        func start(_ process: Process) throws {
            lock.lock(); defer { lock.unlock() }
            guard stopReason != .cancellation else { throw CancellationError() }
            try process.run()
            self.process = process
        }
        /// Records the first stop request and terminates the child. Invariant: a deadline or
        /// monitor stop is only recorded while the child is still running, checked under the same
        /// lock that finish() uses, so a child that already exited on its own can never be
        /// reported as timed out by a late deadline.
        func stop(_ reason: Stop) {
            lock.lock()
            guard stopReason == nil, !finished else { lock.unlock(); return }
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
