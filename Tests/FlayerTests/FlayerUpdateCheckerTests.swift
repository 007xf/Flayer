import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite("Flayer application update checks")
struct FlayerUpdateCheckerTests {
    nonisolated private static let page = "https://github.com/007xf/Flayer/releases/tag/v0.3.10"

    @Test func versionComparisonTable() throws {
        let increasing = ["0.3.9", "0.3.10-alpha", "0.3.10-alpha.1", "0.3.10-alpha.beta", "0.3.10-beta.2",
                          "0.3.10-beta.10", "0.3.10-rc.1", "0.3.10", "0.3.10.1", "1.0.0"]
        for (index, first) in increasing.enumerated() {
            let left = try #require(FlayerReleaseVersion(first))
            for second in increasing.dropFirst(index + 1) {
                let right = try #require(FlayerReleaseVersion(second))
                #expect(left < right, "\(first) < \(second)")
                #expect(right > left, "\(second) > \(first)")
            }
        }
        let canonical = try #require(FlayerReleaseVersion("0.3.10"))
        #expect(FlayerReleaseVersion("v0.03.10.0+build.2") == canonical)
        for invalid in ["", "v", "latest", "0.3..10", "0.3.10-", "0.3.10-rc..1", "0.3.10+", "0.3.10\n", "0.3.１０"] {
            #expect(FlayerReleaseVersion(invalid) == nil, "\(invalid.debugDescription)")
        }
    }

    @Test func parsesReleaseAndSendsOnlyGenericRequestHeaders() async throws {
        let notes = "First line\u{0000}\n" + String(repeating: "🎞", count: 2_000)
        let script = Script([.success(Self.release(body: notes))])
        let harness = Harness()
        let checker = harness.checker { try await script.send($0, maximumBytes: $1) }

        guard case .newerAvailable(let release) = await checker.checkManually() else {
            Issue.record("A valid newer release was not reported")
            return
        }
        #expect(release.version == "0.3.10")
        #expect(release.pageURL.absoluteString == Self.page)
        #expect(release.publishedAt == Date(timeIntervalSince1970: 1_767_225_600))
        #expect(release.notes == "First line\n" + String(repeating: "🎞", count: FlayerUpdateChecker.maximumNotesScalars - 12))
        #expect(checker.pendingAutomaticNotice == nil)
        #expect(harness.checks == [harness.now])

        let calls = await script.calls
        let call = try #require(calls.first)
        #expect(calls.count == 1)
        #expect(call.request.url == FlayerUpdateChecker.endpoint)
        #expect(call.request.httpMethod == "GET")
        #expect(call.request.httpBody == nil)
        #expect(!call.request.httpShouldHandleCookies)
        #expect(call.request.value(forHTTPHeaderField: "User-Agent") == "Flayer/0.3.9")
        #expect(call.request.value(forHTTPHeaderField: "Accept-Language") == "*")
        #expect(call.request.allHTTPHeaderFields?.count == 2)
        #expect(call.maximumBytes == FlayerUpdateChecker.maximumResponseBytes)
    }

    @Test func reportsUpToDateForEqualOrOlderReleases() async {
        let script = Script([.success(Self.release(tag: "v0.3.9")), .success(Self.release(tag: "v0.3.9-rc.2")),
                             .success(Self.release(tag: "v0.3.8"))])
        let checker = Harness().checker { try await script.send($0, maximumBytes: $1) }
        for _ in 0..<3 {
            #expect(await checker.checkManually() == .upToDate)
        }
        #expect(await script.calls.count == 3)
    }

    @Test func ignoresSourceArchiveReleasesWithoutAnnouncementOrError() async {
        let ignoredTags = [
            "v0.7.2-sources",
            "0.7.2-SOURCES",
            "v0.7.2-sources+build",
        ]
        var responses: [Result<FlayerUpdateChecker.Response, BoundedHTTPTransfer.TransferError>] = []
        for tag in ignoredTags {
            let tagPage = "https://github.com/007xf/Flayer/releases/tag/\(tag)"
            responses.append(.success(Self.release(tag: tag, page: tagPage)))
            responses.append(.success(Self.release(tag: tag, page: tagPage)))
        }
        let resourcesPage = "https://github.com/007xf/Flayer/releases/tag/v0.7.2-resources"
        let ordinaryPage = "https://github.com/007xf/Flayer/releases/tag/v0.7.2"
        responses.append(.success(Self.release(tag: "v0.7.2-resources", page: resourcesPage)))
        responses.append(.success(Self.release(tag: "v0.7.2", page: ordinaryPage)))
        responses.append(.success(Self.release(tag: "v0.7.2", page: ordinaryPage)))

        let script = Script(responses)
        let harness = Harness()
        let checker = harness.checker(runningVersion: "0.7.1") { try await script.send($0, maximumBytes: $1) }
        var expectedChecks = 0

        for tag in ignoredTags {
            expectedChecks += 1
            #expect(await checker.checkManually() == .upToDate, "manual check ignores \(tag)")
            #expect(checker.pendingAutomaticNotice == nil)
            #expect(checker.takeAutomaticNotice() == nil)
            #expect(harness.schedule.lastAnnouncedVersion == nil)
            #expect(harness.announcements.isEmpty)
            #expect(harness.checks.count == expectedChecks)
            #expect(harness.schedule.lastCheck == harness.now)

            harness.now += FlayerUpdateChecker.automaticInterval
            expectedChecks += 1
            #expect(await checker.checkAutomaticallyIfDue() == .upToDate, "automatic check ignores \(tag)")
            #expect(checker.pendingAutomaticNotice == nil)
            #expect(checker.takeAutomaticNotice() == nil)
            #expect(harness.schedule.lastAnnouncedVersion == nil)
            #expect(harness.announcements.isEmpty)
            #expect(harness.checks.count == expectedChecks)
            #expect(harness.schedule.lastCheck == harness.now)

            harness.now += FlayerUpdateChecker.automaticInterval
        }

        // A newer tag that merely contains similar letters (`-resources`) is still announced.
        expectedChecks += 1
        let resourcesResult = await checker.checkAutomaticallyIfDue()
        if case .newerAvailable(let release) = resourcesResult {
            #expect(release.version == "0.7.2-resources")
        } else {
            Issue.record("expected v0.7.2-resources to be announced as newer, got \(String(describing: resourcesResult))")
        }
        #expect(checker.pendingAutomaticNotice?.version == "0.7.2-resources")
        #expect(checker.takeAutomaticNotice()?.version == "0.7.2-resources")
        #expect(harness.schedule.lastAnnouncedVersion == "0.7.2-resources")
        #expect(harness.announcements == ["0.7.2-resources"])
        #expect(harness.checks.count == expectedChecks)

        // An ordinary newer release is still announced automatically and returned manually.
        harness.now += FlayerUpdateChecker.automaticInterval
        expectedChecks += 1
        let ordinaryAutoResult = await checker.checkAutomaticallyIfDue()
        if case .newerAvailable(let release) = ordinaryAutoResult {
            #expect(release.version == "0.7.2")
        } else {
            Issue.record("expected v0.7.2 to be announced as newer, got \(String(describing: ordinaryAutoResult))")
        }
        #expect(checker.pendingAutomaticNotice?.version == "0.7.2")
        #expect(checker.takeAutomaticNotice()?.version == "0.7.2")
        #expect(harness.schedule.lastAnnouncedVersion == "0.7.2")
        #expect(harness.announcements == ["0.7.2-resources", "0.7.2"])
        #expect(harness.checks.count == expectedChecks)

        expectedChecks += 1
        let ordinaryManualResult = await checker.checkManually()
        if case .newerAvailable(let release) = ordinaryManualResult {
            #expect(release.version == "0.7.2")
        } else {
            Issue.record("expected manual check to return v0.7.2, got \(String(describing: ordinaryManualResult))")
        }
        #expect(harness.checks.count == expectedChecks)
        #expect(await script.calls.count == expectedChecks)
    }

    @Test func rejectsMalformedAndOversizedBodies() async {
        let oversized = Data(repeating: 32, count: FlayerUpdateChecker.maximumResponseBytes + 1)
        let script = Script([
            .success(.init(statusCode: 200, data: Data("{".utf8))),
            .success(.init(statusCode: 200, data: Data("{}".utf8))),
            .success(Self.release(tag: "nightly")),
            .success(Self.release(date: "pending")),
            .success(.init(statusCode: 200, data: oversized)),
            .failure(.tooLarge),
        ])
        let checker = Harness().checker { try await script.send($0, maximumBytes: $1) }
        let expected: [FlayerUpdateChecker.Failure] = [.invalidResponse, .invalidResponse, .invalidResponse,
                                                     .invalidResponse, .responseTooLarge, .responseTooLarge]
        for failure in expected {
            #expect(await checker.checkManually() == .couldNotCheck(failure))
        }
        #expect(await script.calls.count == expected.count)
    }

    @Test func classifiesHTTPStatusBeforeReadingReleaseFields() async {
        let nonRelease = Data("not a JSON response".utf8)
        let script = Script([
            .success(.init(statusCode: 404, data: nonRelease)),
            .success(.init(statusCode: 403, data: nonRelease)),
            .success(.init(statusCode: 403, data: nonRelease, remainingRateLimit: "0")),
            .success(.init(statusCode: 403, data: nonRelease, retryAfter: "60")),
            .success(.init(statusCode: 429, data: nonRelease)),
            .success(.init(statusCode: 503, data: nonRelease)),
            .failure(.redirectRefused),
            .failure(.network),
        ])
        let checker = Harness().checker { try await script.send($0, maximumBytes: $1) }
        let expected: [FlayerUpdateChecker.Failure] = [.noPublicRelease, .repositoryUnavailable, .rateLimited,
                                                     .rateLimited, .rateLimited, .repositoryUnavailable,
                                                     .repositoryUnavailable, .offline]
        for failure in expected {
            #expect(await checker.checkManually() == .couldNotCheck(failure))
        }
        #expect(await script.calls.count == expected.count)
    }

    @Test func restrictsReleaseAddressesToTheHTTPSRepository() async {
        let invalid = [
            "http://github.com/007xf/Flayer/releases/tag/v0.3.10",
            "https://github.com.example.invalid/007xf/Flayer/releases/tag/v0.3.10",
            "https://github.com:8443/007xf/Flayer/releases/tag/v0.3.10",
            "https://github.com/another/Flayer/releases/tag/v0.3.10",
            "https://github.com/007xf/Flayer-other/releases/tag/v0.3.10",
            "https://github.com/007xf/Flayer/../another",
            "https://github.com/007xf/Flayer/%2e%2e/another",
            "https://github.com/007xf/Flayer/%252e%252e/another",
            "https://github.com/007xf/Flayer/releases%2ftag/v0.3.10",
            "https://github.com/007xf/Flayer/releases%252ftag/v0.3.10",
            "https://github.com/007xf/Flayer/releases/tag/v0.3.10?source=example",
            "https://github.com/007xf/Flayer/releases/tag/v0.3.10#example",
            "/007xf/Flayer/releases/tag/v0.3.10",
        ]
        let script = Script(invalid.map { .success(Self.release(page: $0)) } + [.success(Self.release())])
        let checker = Harness().checker { try await script.send($0, maximumBytes: $1) }
        for address in invalid {
            #expect(await checker.checkManually() == .couldNotCheck(.invalidResponse), "\(address)")
        }
        if case .newerAvailable(let release) = await checker.checkManually() {
            #expect(release.pageURL.absoluteString == Self.page)
        } else {
            Issue.record("The public HTTPS release page should be offered")
        }
    }

    @Test func weeklyScheduleCountsAttemptsAndManualChecksBypassIt() async {
        let script = Script([.failure(.network), .success(Self.release()), .success(Self.release())])
        let harness = Harness()
        let checker = harness.checker { try await script.send($0, maximumBytes: $1) }

        #expect(await checker.checkAutomaticallyIfDue() == .couldNotCheck(.offline))
        let firstAttempt = harness.now
        #expect(harness.checks == [firstAttempt])
        harness.now += FlayerUpdateChecker.automaticInterval - 1
        #expect(await checker.checkAutomaticallyIfDue() == nil)
        #expect(await script.calls.count == 1)

        harness.now += 1
        #expect(await checker.checkAutomaticallyIfDue() != nil)
        let secondAttempt = harness.now
        #expect(harness.checks == [firstAttempt, secondAttempt])
        #expect(await checker.checkAutomaticallyIfDue() == nil)

        harness.schedule.automaticEnabled = false
        harness.now += 1
        #expect(await checker.checkManually() != .couldNotCheck(.disabled))
        let manualAttempt = harness.now
        harness.schedule.automaticEnabled = true
        harness.now += FlayerUpdateChecker.automaticInterval - 1
        #expect(await checker.checkAutomaticallyIfDue() == nil)
        harness.schedule.automaticEnabled = false
        harness.now += FlayerUpdateChecker.automaticInterval
        #expect(await checker.checkAutomaticallyIfDue() == nil)
        #expect(harness.checks == [firstAttempt, secondAttempt, manualAttempt])
        #expect(await script.calls.count == 3)
    }

    @Test func announcesEachNewVersionOnceAcrossCheckerInstances() async {
        let script = Script([.success(Self.release()), .success(Self.release(tag: "0.3.10.0+rebuild")),
                             .success(Self.release(tag: "v0.3.11")), .success(Self.release())])
        let harness = Harness()
        let checker = harness.checker { try await script.send($0, maximumBytes: $1) }
        await checker.checkAutomaticallyIfDue()
        #expect(checker.pendingAutomaticNotice?.version == "0.3.10")
        #expect(harness.announcements.isEmpty)
        #expect(checker.takeAutomaticNotice()?.version == "0.3.10")
        #expect(checker.takeAutomaticNotice() == nil)

        let relaunched = harness.checker { try await script.send($0, maximumBytes: $1) }
        harness.now += FlayerUpdateChecker.automaticInterval
        await relaunched.checkAutomaticallyIfDue()
        #expect(relaunched.pendingAutomaticNotice == nil)
        harness.now += FlayerUpdateChecker.automaticInterval
        await relaunched.checkAutomaticallyIfDue()
        #expect(relaunched.takeAutomaticNotice()?.version == "0.3.11")
        harness.now += FlayerUpdateChecker.automaticInterval
        await relaunched.checkAutomaticallyIfDue()
        #expect(relaunched.pendingAutomaticNotice == nil)
        #expect(harness.announcements == ["0.3.10", "0.3.11"])
        #expect(await script.calls.count == 4)
    }

    @Test func manualCheckCountsAsAnnouncementAndClearsTheAutomaticNotice() async {
        let script = Script([.success(Self.release(tag: "0.3.10.0+rebuild")), .success(Self.release()),
                             .success(Self.release(tag: "v0.3.11")), .success(Self.release(tag: "v0.3.11"))])
        let harness = Harness()
        let checker = harness.checker { try await script.send($0, maximumBytes: $1) }

        #expect(await checker.checkManually() != .couldNotCheck(.disabled))
        #expect(harness.announcements == ["0.3.10.0"])
        #expect(checker.pendingAutomaticNotice == nil)

        harness.now += FlayerUpdateChecker.automaticInterval
        await checker.checkAutomaticallyIfDue()
        #expect(checker.pendingAutomaticNotice == nil)
        #expect(checker.takeAutomaticNotice() == nil)

        harness.now += FlayerUpdateChecker.automaticInterval
        await checker.checkAutomaticallyIfDue()
        #expect(checker.pendingAutomaticNotice?.version == "0.3.11")
        // A manual look at the same version consumes the waiting notice.
        harness.schedule.lastCheck = nil
        _ = await checker.checkManually()
        #expect(checker.pendingAutomaticNotice == nil)
        #expect(harness.announcements.last == "0.3.11")
    }

    @Test func isolatedModesPreventBothKindsOfCheck() async {
        let script = Script([])
        let harness = Harness()
        let checker = harness.checker { try await script.send($0, maximumBytes: $1) }
        harness.isUITest = true
        #expect(await checker.checkManually() == .couldNotCheck(.disabled))
        #expect(await checker.checkAutomaticallyIfDue() == nil)
        harness.isUITest = false
        harness.isSnapshot = true
        #expect(await checker.checkManually() == .couldNotCheck(.disabled))
        #expect(await checker.checkAutomaticallyIfDue() == nil)
        #expect(await script.calls.isEmpty)
        #expect(harness.checks.isEmpty)
        #expect(harness.announcements.isEmpty)
    }

    @Test func missingBundleVersionPreventsSendingARequest() async {
        let script = Script([])
        let harness = Harness()
        let checker = harness.checker(runningVersion: nil) { try await script.send($0, maximumBytes: $1) }
        #expect(await checker.checkManually() == .couldNotCheck(.invalidRunningVersion))
        #expect(await checker.checkAutomaticallyIfDue() == .couldNotCheck(.invalidRunningVersion))
        #expect(await script.calls.isEmpty)
        #expect(harness.checks.isEmpty)
    }

    @Test func concurrentActivationCannotStartAnotherAutomaticRequest() async {
        let harness = Harness()
        let (started, announceStart) = AsyncStream<Void>.makeStream()
        let (responses, sendResponse) = AsyncStream<FlayerUpdateChecker.Response>.makeStream()
        let checker = harness.checker { _, _ in
            announceStart.yield(())
            var iterator = responses.makeAsyncIterator()
            return await iterator.next() ?? .init(statusCode: 503)
        }
        let first = Task { await checker.checkAutomaticallyIfDue() }
        var starts = started.makeAsyncIterator()
        _ = await starts.next()
        #expect(checker.isChecking)
        let (attempted, announceAttempt) = AsyncStream<Void>.makeStream()
        let second = Task {
            announceAttempt.yield(())
            return await checker.checkAutomaticallyIfDue()
        }
        var attempts = attempted.makeAsyncIterator()
        _ = await attempts.next()
        sendResponse.yield(Self.release())
        sendResponse.finish()
        announceStart.finish()
        announceAttempt.finish()
        #expect(await second.value == nil)
        #expect(await first.value != nil)
        #expect(!checker.isChecking)
        #expect(harness.checks == [harness.now])
        #expect(checker.takeAutomaticNotice()?.version == "0.3.10")
    }

    private static func release(tag: String = "v0.3.10", page: String = FlayerUpdateCheckerTests.page,
                                date: String = "2026-01-01T00:00:00Z",
                                body: String? = nil) -> FlayerUpdateChecker.Response {
        struct Payload: Encodable {
            let tag_name: String
            let html_url: String
            let published_at: String
            let body: String?
            let ignored = "unrelated field"
        }
        let payload = Payload(tag_name: tag, html_url: page, published_at: date, body: body)
        return .init(statusCode: 200, data: try! JSONEncoder().encode(payload))
    }

    @MainActor private final class Harness {
        var now = Date(timeIntervalSince1970: 1_767_225_600)
        var schedule = FlayerUpdateChecker.Schedule(automaticEnabled: true, lastCheck: nil, lastAnnouncedVersion: nil)
        var isUITest = false
        var isSnapshot = false
        private(set) var checks: [Date] = []
        private(set) var announcements: [String] = []

        func checker(runningVersion: String? = "0.3.9", transport: @escaping FlayerUpdateChecker.Transport) -> FlayerUpdateChecker {
            FlayerUpdateChecker(runningVersion: runningVersion, readSchedule: { self.schedule },
                                recordCheck: { self.schedule.lastCheck = $0; self.checks.append($0) },
                                recordAnnouncement: { self.schedule.lastAnnouncedVersion = $0; self.announcements.append($0) },
                                clock: { self.now }, isUITest: { self.isUITest }, isSnapshot: { self.isSnapshot }, transport: transport)
        }
    }

    private actor Script {
        struct Call: Sendable {
            let request: URLRequest
            let maximumBytes: Int
        }

        private let replies: [Result<FlayerUpdateChecker.Response, BoundedHTTPTransfer.TransferError>]
        private(set) var calls: [Call] = []

        init(_ replies: [Result<FlayerUpdateChecker.Response, BoundedHTTPTransfer.TransferError>]) {
            self.replies = replies
        }

        func send(_ request: URLRequest, maximumBytes: Int) throws -> FlayerUpdateChecker.Response {
            let index = calls.count
            calls.append(.init(request: request, maximumBytes: maximumBytes))
            guard replies.indices.contains(index) else { throw BoundedHTTPTransfer.TransferError.invalidResponse }
            return try replies[index].get()
        }
    }
}
