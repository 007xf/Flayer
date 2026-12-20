import CryptoKit
import Foundation

// MARK: - Errors and progress

/// Why a model download did not produce a verified file. None of these is retried automatically: the person presses 重新下载.
enum WhisperDownloadError: Error, Equatable, LocalizedError, Sendable {
    /// The models folder's volume has less than the file plus 10 %.
    case notEnoughSpace(needed: Int64, available: Int64)
    /// The finished file's SHA-256 is not the catalogue's. The file was deleted.
    case checksumMismatch
    /// The finished file's size is not the catalogue's. The file was deleted.
    case wrongSize(expected: Int64, actual: Int64)
    /// A redirect led somewhere other than https on a Hugging Face host (or the address itself was not allowed).
    case redirectRefused
    /// The server answered with something other than 200.
    case httpStatus(Int)
    /// A transport failure (DNS, connection, timeout, TLS, interrupted transfer).
    case network
    /// The file could not be moved into the models folder.
    case cannotWrite
    case cancelled
    /// A download is already running on this downloader.
    case busy

    var errorDescription: String? {
        switch self {
        case .notEnoughSpace(let needed, let available):
            return FL("磁盘空间不足：需要 \(WhisperModelCatalog.sizeText(needed))，可用 \(WhisperModelCatalog.sizeText(available))。")
        case .checksumMismatch: return FL("文件校验不符，已删除。可能是下载中断或文件被改动。")
        case .wrongSize: return FL("下载的文件大小不对，已删除。")
        case .redirectRefused: return FL("下载被拒绝：服务器要求转到不受信任的地址。")
        case .httpStatus(let code): return FL("服务器返回了错误（HTTP \(code)）。")
        case .network: return FL("下载失败，请检查网络连接后重试。")
        case .cannotWrite: return FL("无法保存下载的文件。")
        case .cancelled: return FL("已取消")
        case .busy: return FL("下载失败，请检查网络连接后重试。")
        }
    }
}

/// How far a download is. `expectedBytes` is the catalogue's size, so a bar can be drawn before the server has said anything.
struct WhisperDownloadProgress: Equatable, Sendable {
    var receivedBytes: Int64
    var expectedBytes: Int64
    var bytesPerSecond: Double

    var fraction: Double { expectedBytes > 0 ? min(max(Double(receivedBytes) / Double(expectedBytes), 0), 1) : 0 }

    /// Seconds left at the current speed; nil while the speed is unknown.
    var secondsRemaining: Double? {
        guard bytesPerSecond > 1, expectedBytes > receivedBytes else { return nil }
        return Double(expectedBytes - receivedBytes) / bytesPerSecond
    }
}

/// The transfer speed over the last few seconds (a moving window, so a stall shows and a burst does not stay).
struct WhisperSpeedMeter: Sendable {
    private var samples: [(time: TimeInterval, bytes: Int64)] = []
    let window: TimeInterval

    init(window: TimeInterval = 4) { self.window = window }

    mutating func add(time: TimeInterval, bytes: Int64) {
        samples.append((time, bytes))
        samples.removeAll { time - $0.time > window }
    }

    var bytesPerSecond: Double {
        guard let first = samples.first, let last = samples.last, last.time > first.time else { return 0 }
        return Double(last.bytes - first.bytes) / (last.time - first.time)
    }
}

/// What a download needs from its downloader: the dialog's view model works against this, the tests inject a fake.
protocol WhisperModelDownloading: AnyObject, Sendable {
    /// Downloads `entry` into the models folder and returns the verified file. Throws `WhisperDownloadError`.
    func download(_ entry: WhisperModelEntry, progress: @escaping @Sendable (WhisperDownloadProgress) -> Void) async throws -> URL
    /// Stops the running download and removes its partial file.
    func cancel()
}

// MARK: - Downloader

/// Downloads one catalogue file with a `URLSession` download task, verifies it, and puts it in the models folder.
///
/// The file goes to `<folder>/<file name>.partial` (the folder is created with mode 0700, the file has mode 0600). When the
/// transfer ends the size must be the catalogue's and the streamed SHA-256 must be the catalogue's; a mismatch deletes the file and
/// is an error. Only a verified file is renamed to its final name, atomically. A cancel removes the partial file. Redirects are
/// followed only to https addresses on `huggingface.co`, `*.huggingface.co` and `*.hf.co`. Nothing is retried. The file name is
/// always the catalogue's constant, never anything the server says.
///
/// The session is made from `sessionConfiguration`, so a test passes a configuration whose `protocolClasses` is a `URLProtocol`
/// stub and nothing reaches the network.
final class WhisperModelDownloader: NSObject, WhisperModelDownloading, URLSessionDownloadDelegate, @unchecked Sendable {
    typealias FreeSpace = @Sendable (URL) -> Int64?

    private struct Active {
        let id = UUID()
        let entry: WhisperModelEntry
        let partial: URL
        let progress: @Sendable (WhisperDownloadProgress) -> Void
        var task: URLSessionDownloadTask?
        var meter = WhisperSpeedMeter()
        var redirects = 0
        var refusedRedirect = false
        var status: Int?
        var moved = false
        var moveFailed = false
        var cancelRequested = false
        /// Set when the server declared, or sent, more or other than the catalogue's size: the transfer is stopped at once.
        var wrongSize: Int64?
        var continuation: CheckedContinuation<URL, Error>?
    }

    let modelsFolder: URL
    private let freeSpace: FreeSpace
    private let now: @Sendable () -> TimeInterval
    private let lock = NSLock()
    private var active: Active?
    private var invalidated = false
    private var session: URLSession!

    init(modelsFolder: URL, sessionConfiguration: URLSessionConfiguration = .ephemeral,
         freeSpace: @escaping FreeSpace = WhisperModelDownloader.availableSpace,
         now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.modelsFolder = modelsFolder
        self.freeSpace = freeSpace
        self.now = now
        super.init()
        let configuration = sessionConfiguration
        configuration.httpCookieStorage = nil; configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 6 * 3600
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "Flayer.WhisperModelDownloader"
        session = URLSession(configuration: configuration, delegate: Delegate(owner: self), delegateQueue: queue)
    }

    /// URLSession retains its delegate until invalidation. Keep an idle downloader releasable
    /// even when a client does not explicitly call invalidate after the last verified download.
    private final class Delegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        weak var owner: WhisperModelDownloader?
        init(owner: WhisperModelDownloader) { self.owner = owner }
        func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
            owner?.urlSession(session, didBecomeInvalidWithError: error)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            guard let owner else { completionHandler(nil); return }
            owner.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request, completionHandler: completionHandler)
        }
        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytes: Int64,
                        totalBytesWritten total: Int64, totalBytesExpectedToWrite expected: Int64) {
            owner?.urlSession(session, downloadTask: downloadTask, didWriteData: bytes, totalBytesWritten: total, totalBytesExpectedToWrite: expected)
        }
        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            owner?.urlSession(session, downloadTask: downloadTask, didFinishDownloadingTo: location)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            owner?.urlSession(session, task: task, didCompleteWithError: error)
        }
    }

    deinit { session?.invalidateAndCancel() }

    /// Ends the session (a URLSession keeps its delegate alive until it is invalidated). The downloader cannot be used afterwards.
    func invalidate() {
        lock.withLock { invalidated = true; active?.cancelRequested = true }
        session.invalidateAndCancel()
    }
    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        let pending = lock.withLock {
            invalidated = true
            let continuation = active?.continuation
            active?.continuation = nil
            return continuation
        }
        pending?.resume(throwing: WhisperDownloadError.cancelled)
    }

    /// The free space of the volume that holds `url` (or its nearest existing parent), as the system reports it for important uses.
    static let availableSpace: FreeSpace = { url in
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 { probe.deleteLastPathComponent() }
        let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage { return important }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    /// The room a download needs: the file plus 10 %.
    static func requiredSpace(forBytes bytes: Int64) -> Int64 { bytes + bytes / 10 }

    /// The partial file of an entry.
    func partialURL(for entry: WhisperModelEntry) -> URL { modelsFolder.appendingPathComponent(entry.fileName + ".partial") }

    // MARK: Download

    func download(_ entry: WhisperModelEntry, progress: @escaping @Sendable (WhisperDownloadProgress) -> Void) async throws -> URL {
        guard Self.isPlainFileName(entry.fileName) else { throw WhisperDownloadError.cannotWrite }
        guard WhisperModelCatalog.isAllowedDownloadHost(entry.url) else { throw WhisperDownloadError.redirectRefused }
        try Task.checkCancellation()
        try prepareFolder()
        let needed = Self.requiredSpace(forBytes: entry.bytes)
        if let available = freeSpace(modelsFolder), available < needed {
            throw WhisperDownloadError.notEnoughSpace(needed: needed, available: available)
        }
        let partial = partialURL(for: entry)
        let id = try begin(entry: entry, partial: partial, progress: progress)
        defer { end(id) }
        // The owner is retained through verification and cleanup. A second job rejected
        // as busy must never remove the owner's partial file.
        try? FileManager.default.removeItem(at: partial)
        do {
            return try await withTaskCancellationHandler {
                let file = try await transfer(id: id, entry: entry)
                return try await withCheckedThrowingContinuation { continuation in
                    DispatchQueue.global(qos: .utility).async {
                        continuation.resume(with: Result { try self.verifyAndPublish(partial: file, entry: entry, id: id) })
                    }
                }
            } onCancel: { [weak self] in self?.cancel(id: id) }
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw Self.mapped(error)
        }
    }

    func cancel() { cancel(id: nil) }
    private func cancel(id: UUID?) {
        let task = lock.withLock { () -> URLSessionDownloadTask? in
            guard id == nil || active?.id == id else { return nil }
            active?.cancelRequested = true
            return active?.task
        }
        task?.cancel()
    }

    private static func mapped(_ error: Error) -> WhisperDownloadError {
        if let error = error as? WhisperDownloadError { return error }
        if error is CancellationError { return .cancelled }
        return .network
    }

    private static func isPlainFileName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && !name.contains("\0") && name != "." && name != ".." && !name.hasPrefix(".")
    }

    private func prepareFolder() throws {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        if manager.fileExists(atPath: modelsFolder.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else { throw WhisperDownloadError.cannotWrite }
            return
        }
        do {
            try manager.createDirectory(at: modelsFolder.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.createDirectory(at: modelsFolder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch { throw WhisperDownloadError.cannotWrite }
    }

    // MARK: Transfer

    private func begin(entry: WhisperModelEntry, partial: URL, progress: @escaping @Sendable (WhisperDownloadProgress) -> Void) throws -> UUID {
        lock.lock(); defer { lock.unlock() }
        guard !invalidated else { throw WhisperDownloadError.cancelled }
        guard active == nil else { throw WhisperDownloadError.busy }
        let state = Active(entry: entry, partial: partial, progress: progress)
        active = state
        return state.id
    }

    private func end(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        if active?.id == id { active = nil }
    }

    private func transfer(id: UUID, entry: WhisperModelEntry) async throws -> URL {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            var request = URLRequest(url: entry.url)
            request.httpShouldHandleCookies = false
            request.cachePolicy = .reloadIgnoringLocalCacheData
            lock.lock()
            guard !invalidated, active?.id == id, active?.cancelRequested == false else {
                lock.unlock(); continuation.resume(throwing: WhisperDownloadError.cancelled); return
            }
            let task = session.downloadTask(with: request)
            active?.task = task
            active?.continuation = continuation
            let cancelled = active?.cancelRequested ?? false
            lock.unlock()
            if cancelled { task.cancel() }
            task.resume()
        }
    }

    // MARK: URLSession delegate

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let allowed = lock.withLock { () -> Bool in
            guard let state = active, state.task === task, !state.cancelRequested else { return false }
            guard let url = request.url, WhisperModelCatalog.isAllowedDownloadHost(url), state.redirects < 6 else {
                active?.refusedRedirect = true; return false
            }
            active?.redirects += 1; return true
        }
        guard allowed else { task.cancel(); completionHandler(nil); return }
        var next = request
        next.httpShouldHandleCookies = false
        completionHandler(next)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        lock.lock()
        guard active?.task === downloadTask, var state = active, !state.cancelRequested else { lock.unlock(); return }
        // The catalogue's size is the only size a file may have: a server that declares another size, or sends more than the catalogue
        // says, is stopped while it transfers, not after a whole disk of it has arrived.
        let declared = totalBytesExpectedToWrite
        let isFile = (downloadTask.response as? HTTPURLResponse)?.statusCode == 200   // an error page is judged by its status, not its size
        if isFile, state.wrongSize == nil, (declared > 0 && declared != state.entry.bytes) || totalBytesWritten > state.entry.bytes {
            active?.wrongSize = declared > 0 && declared != state.entry.bytes ? declared : totalBytesWritten
            lock.unlock()
            downloadTask.cancel()
            return
        }
        if state.wrongSize != nil { lock.unlock(); return }
        state.meter.add(time: now(), bytes: totalBytesWritten)
        active = state
        lock.unlock()
        let expected = state.entry.bytes
        state.progress(WhisperDownloadProgress(receivedBytes: totalBytesWritten, expectedBytes: expected, bytesPerSecond: state.meter.bytesPerSecond))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        lock.lock()
        guard active?.task === downloadTask, let state = active, !state.cancelRequested else { lock.unlock(); return }
        let refused = state.refusedRedirect
        lock.unlock()
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode
        lock.lock(); active?.status = status; lock.unlock()
        guard !refused, status == 200 else { return }
        // The file at `location` is deleted when this method returns: it is moved into the models folder now.
        let manager = FileManager.default
        do {
            try? manager.removeItem(at: state.partial)
            try manager.moveItem(at: location, to: state.partial)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: state.partial.path)
            lock.lock(); active?.moved = true; lock.unlock()
        } catch {
            try? manager.removeItem(at: state.partial)
            lock.lock(); active?.moveFailed = true; lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard active?.task === task, let state = active else { lock.unlock(); return }
        active?.continuation = nil
        lock.unlock()
        guard let continuation = state.continuation else { return }
        if state.cancelRequested { continuation.resume(throwing: WhisperDownloadError.cancelled); return }
        if state.refusedRedirect { continuation.resume(throwing: WhisperDownloadError.redirectRefused); return }
        if let size = state.wrongSize { continuation.resume(throwing: WhisperDownloadError.wrongSize(expected: state.entry.bytes, actual: size)); return }
        if let error {
            let code = (error as NSError).code
            let cancelled = (error as NSError).domain == NSURLErrorDomain && code == NSURLErrorCancelled
            continuation.resume(throwing: cancelled || state.cancelRequested ? WhisperDownloadError.cancelled : WhisperDownloadError.network)
            return
        }
        if let status = state.status, status != 200 { continuation.resume(throwing: WhisperDownloadError.httpStatus(status)); return }
        if state.moveFailed { continuation.resume(throwing: WhisperDownloadError.cannotWrite); return }
        if state.moved { continuation.resume(returning: state.partial) } else { continuation.resume(throwing: WhisperDownloadError.network) }
    }

    // MARK: Verification

    /// Checks the finished partial file against the catalogue (size, then streamed SHA-256) and renames it to its final name.
    private func verifyAndPublish(partial: URL, entry: WhisperModelEntry, id: UUID) throws -> URL {
        let size = ((try? FileManager.default.attributesOfItem(atPath: partial.path)[.size]) as? NSNumber)?.int64Value ?? -1
        guard size == entry.bytes else { throw WhisperDownloadError.wrongSize(expected: entry.bytes, actual: size) }
        let digest: String
        do { digest = try Self.sha256Hex(of: partial, shouldContinue: { self.lock.withLock { self.active?.id == id && self.active?.cancelRequested == false } }) } catch let error as WhisperDownloadError { throw error } catch { throw WhisperDownloadError.cannotWrite }
        guard digest == entry.sha256.lowercased() else { throw WhisperDownloadError.checksumMismatch }
        lock.lock(); defer { lock.unlock() }
        guard active?.id == id, active?.cancelRequested == false else { throw WhisperDownloadError.cancelled }
        let final = modelsFolder.appendingPathComponent(entry.fileName)
        do {
            if FileManager.default.fileExists(atPath: final.path) {
                _ = try FileManager.default.replaceItemAt(final, withItemAt: partial)
            } else {
                try FileManager.default.moveItem(at: partial, to: final)
            }
        } catch { throw WhisperDownloadError.cannotWrite }
        return final
    }

    /// The SHA-256 of a file as lower-case hexadecimal, read in 1 MiB pieces so that a model of any size takes no memory.
    /// `shouldContinue` is asked between pieces; false stops with `WhisperDownloadError.cancelled`.
    static func sha256Hex(of url: URL, shouldContinue: () -> Bool = { true }) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try sha256Hex(reading: handle, shouldContinue: shouldContinue)
    }

    /// Shared with discovery, which hashes the same open file descriptor it checked the header on.
    static func sha256Hex(reading handle: FileHandle, shouldContinue: () -> Bool) throws -> String {
        var hasher = SHA256()
        while true {
            guard shouldContinue() else { throw WhisperDownloadError.cancelled }
            let piece = try handle.read(upToCount: 1 << 20) ?? Data()
            if piece.isEmpty { break }
            hasher.update(data: piece)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
