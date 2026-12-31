import Foundation

/// Dependencies for the bounded retry used by interactive WebDAV requests.
public struct WebDAVRetryPolicy: Sendable {
    let now: @Sendable () -> ContinuousClock.Instant
    let wallDate: @Sendable () -> Date
    let sleep: @Sendable (Duration) async throws -> Void

    public init(now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock().now },
                wallDate: @escaping @Sendable () -> Date = { Date() },
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.now = now
        self.wallDate = wallDate
        self.sleep = sleep
    }

    struct Budget {
        static let defaultPassiveDeadline: Duration = .seconds(2)
        private let policy: WebDAVRetryPolicy
        /// The retry window opens at the first failure, so a slow first byte never uses it up.
        private var deadline: ContinuousClock.Instant?
        private let passive: Bool
        private var retries = 0
        private var canRetryMissingFile: Bool
        private var canRetryEmptyBody = true

        init(policy: WebDAVRetryPolicy, knownFile: Bool, passive: Bool = false, passiveDeadline: Duration? = nil) {
            self.policy = policy
            self.passive = passive
            if passive { deadline = policy.now() + (passiveDeadline ?? Self.defaultPassiveDeadline) }
            canRetryMissingFile = knownFile
        }

        /// Every attempt keeps the client's normal timeout; the budget only bounds how long retrying may go on.
        func attemptTimeout(maximum: TimeInterval) -> TimeInterval {
            guard passive, let deadline else { return maximum }
            let remaining = policy.now().duration(to: deadline).components
            return min(maximum, max(0.05, Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18))
        }

        mutating func delay(for error: Error) -> Duration? {
            if passive { return nil } // Retry only explicit transient status; no helper startup or blind network retries.
            if error is DriveFileBodyFailure {
                guard canRetryEmptyBody else { return nil }
                canRetryEmptyBody = false
                return reserveRetry(after: backoff)
            }
            guard let code = (error as? URLError)?.code else { return nil }
            switch code {
            case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed, .notConnectedToInternet:
                return reserveRetry(after: backoff)
            default: return nil
            }
        }

        mutating func delay(forStatus status: Int, retryAfter: String?) -> Duration? {
            if passive && status != 429 && status != 503 { return nil }
            if status == 404, canRetryMissingFile {
                canRetryMissingFile = false
                return reserveRetry(after: .milliseconds(400))
            }
            guard status == 408 || status == 425 || status == 429 || (500...599).contains(status) else { return nil }
            return reserveRetry(after: retryAfter.flatMap(retryAfterDelay) ?? backoff)
        }

        private var backoff: Duration { retries == 0 ? .milliseconds(300) : .milliseconds(900) }

        private mutating func reserveRetry(after delay: Duration) -> Duration? {
            let now = policy.now()
            let deadline = self.deadline ?? now + .seconds(4)
            self.deadline = deadline
            guard retries < (passive ? 1 : 2), delay < now.duration(to: deadline) else { return nil }
            retries += 1
            return delay
        }

        private func retryAfterDelay(_ header: String) -> Duration? {
            let value = header.trimmingCharacters(in: .whitespaces)
            if let seconds = Double(value), seconds.isFinite, seconds >= 0 {
                return .seconds(min(3, seconds))
            }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
                formatter.dateFormat = format
                if let date = formatter.date(from: value) {
                    return .seconds(min(3, max(0, date.timeIntervalSince(policy.wallDate()))))
                }
            }
            return nil
        }
    }
}
