import Darwin
import Foundation

/// One request and its answer over a fresh connection to a Unix socket. Each is a length of four bytes, big-endian, and that many bytes.
enum QuarkFSSaveSocket {
    enum Failure: Error {
        /// The last byte of the request was not taken, so nobody can have acted on it.
        case notSent
        /// The whole request was taken, and no whole answer came.
        case lost
    }
    private static let queue = DispatchQueue(label: "app.flayer.quarkfs-save", qos: .userInitiated, attributes: .concurrent)

    /// `accepts` gets the process ID of the other side before any byte is sent.
    /// A cancelled task closes the connection, unless `keepsWaiting` and the whole request was taken: then the answer is worth more.
    static func exchange(_ request: Data, at path: String, within limit: TimeInterval, keepsWaiting: Bool,
                         accepts: @escaping @Sendable (Int32) -> Bool) async throws -> Data {
        let line = Line(keepsWaiting: keepsWaiting)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { continuation.resume(with: Result { try line.exchange(request, at: path, within: limit, accepts: accepts) }) }
            }
        } onCancel: { line.cancel() }
    }

    private final class Line: @unchecked Sendable {
        private let keepsWaiting: Bool
        private let lock = NSLock()
        private var fd: Int32 = -1
        private var isSent = false
        private var isCancelled = false
        init(keepsWaiting: Bool) { self.keepsWaiting = keepsWaiting }

        func cancel() {
            lock.withLock {
                isCancelled = true
                if fd >= 0, !(isSent && keepsWaiting) { shutdown(fd, SHUT_RDWR) }
            }
        }

        func exchange(_ request: Data, at path: String, within limit: TimeInterval, accepts: (Int32) -> Bool) throws -> Data {
            let end = DispatchTime.now().uptimeNanoseconds + UInt64(limit * 1_000_000_000)
            let fd = try connected(to: path)
            lock.withLock { self.fd = fd }
            defer { lock.withLock { self.fd = -1 }; close(fd) }
            guard let peer = peer(of: fd), accepts(peer) else { throw Failure.notSent }
            try send(withUnsafeBytes(of: UInt32(request.count).bigEndian) { Data($0) } + request, to: fd, until: end)
            let length = try receive(4, from: fd, until: end).reduce(0) { $0 << 8 | Int($1) }
            guard (1...2_097_152).contains(length) else { throw Failure.lost }
            return try receive(length, from: fd, until: end)
        }

        private func connected(to path: String) throws -> Int32 {
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8CString)
            guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw Failure.notSent }
            withUnsafeMutableBytes(of: &address.sun_path) { target in bytes.withUnsafeBytes { target.copyMemory(from: $0) } }
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw Failure.notSent }
            var on: Int32 = 1
            let done = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            } }
            guard done == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                close(fd)
                throw Failure.notSent
            }
            return fd
        }

        private func peer(of fd: Int32) -> Int32? {
            var user: uid_t = 0, group: gid_t = 0, pid: pid_t = 0, size = socklen_t(MemoryLayout<pid_t>.size)
            guard getpeereid(fd, &user, &group) == 0, user == geteuid(),
                  getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 else { return nil }
            return pid
        }

        private func send(_ bytes: Data, to fd: Int32, until end: UInt64) throws {
            var offset = 0
            while offset < bytes.count {
                // Under the lock, so that a cancel comes either before the last byte or after `isSent`.
                let (count, code) = lock.withLock { () -> (Int, Int32) in
                    guard !isCancelled else { return (-1, ECANCELED) }
                    let count = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + offset, bytes.count - offset) }
                    let code = errno
                    if count == bytes.count - offset { isSent = true }
                    return (count, code)
                }
                if count > 0 { offset += count; continue }
                guard code == EINTR || (code == EAGAIN && wait(for: POLLOUT, on: fd, until: end)) else { throw Failure.notSent }
            }
        }

        private func receive(_ size: Int, from fd: Int32, until end: UInt64) throws -> Data {
            var data = Data(count: size), offset = 0
            while offset < size {
                guard wait(for: POLLIN, on: fd, until: end) else { throw Failure.lost }
                let count = data.withUnsafeMutableBytes { read(fd, $0.baseAddress! + offset, size - offset) }
                if count > 0 { offset += count; continue }
                guard count < 0, errno == EINTR || errno == EAGAIN else { throw Failure.lost }
            }
            return data
        }

        /// `end` is measured without the time the Mac sleeps. What is there already counts, however late it is.
        private func wait(for events: Int32, on fd: Int32, until end: UInt64) -> Bool {
            while true {
                let now = DispatchTime.now().uptimeNanoseconds
                var entry = pollfd(fd: fd, events: Int16(events), revents: 0)
                let result = poll(&entry, 1, now < end ? Int32(clamping: (end - now) / 1_000_000 + 1) : 0)
                if result > 0 { return true }
                guard result == 0 ? now < end : errno == EINTR else { return false }
            }
        }
    }
}
