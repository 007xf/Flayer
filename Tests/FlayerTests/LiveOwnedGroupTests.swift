import Foundation
import Darwin
import Testing
@testable import Flayer

/// An inherited pipe alone cannot prove its owner exited. A child holding an exclusive
/// lock stays alive until signalled or released by this test. Its marker distinguishes
/// cleanup from a background child that went on working after the runner returned.
@Suite("Live helper process-group ownership")
struct LiveOwnedGroupTests {
    enum End: String, CaseIterable, Sendable { case cancel, timeout, normal }

    @Test(arguments: End.allCases)
    func descendantCannotContinueAfterJobReturns(_ end: End) async throws {
        let fm = FileManager.default
        let root = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? fm.temporaryDirectory
        let folder = root.appendingPathComponent("live-group-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }
        let input = folder.appendingPathComponent("release")
        let locked = folder.appendingPathComponent("owned")
        let late = folder.appendingPathComponent("continued")
        guard mkfifo(input.path, 0o600) == 0 else { throw POSIXError(.EIO) }
        var release = open(input.path, O_RDWR | O_CLOEXEC)
        defer { if release >= 0 { close(release) } }
        guard release >= 0 else { throw POSIXError(.EIO) }
        let lockFD = open(locked.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { throw POSIXError(.EIO) }
        defer { close(lockFD) }

        let ready = AsyncStream<Bool>.makeStream()
        var configured = LiveProcessRunner()
        // Instead of betting on interpreter startup time, arm the deterministic
        // timeout/cancellation only after the child holds its lock and its FIFO.
        configured.afterChildStart = { job, stderr in
            var fd = pollfd(fd: stderr.fileDescriptor, events: Int16(POLLIN), revents: 0)
            var byte: UInt8 = 0
            let armed = poll(&fd, 1, 8_000) > 0 && Darwin.read(fd.fd, &byte, 1) == 1 && byte == 82
            ready.continuation.yield(armed)
            if armed && end == .timeout { job.stop(.timedOut) }
        }
        let runner = configured
        let script = #"""
        use strict; use warnings; use Fcntl qw(:flock);
        alarm 15;
        pipe(my $ack, my $send) or die;
        my $pid = fork(); defined($pid) or die;
        if (!$pid) {
            close($ack); $SIG{TERM} = 'IGNORE'; alarm 15;
            open(my $lock, '+<', $ARGV[1]) or die; flock($lock, LOCK_EX) or die;
            open(my $release, '<', $ARGV[0]) or die;
            syswrite($send, "R", 1) == 1 or die; close($send);
            sysread($release, my $value, 1);
            open(my $continued, '>', $ARGV[2]) or die; print {$continued} "continued"; close($continued);
            exit 0;
        }
        close($send); sysread($ack, my $value, 1) == 1 or die;
        syswrite(STDERR, "R", 1) == 1 or die;
        if ($ARGV[3] eq 'normal') { print "complete"; exit 23; }
        waitpid($pid, 0); exit 0;
        """#
        let task = Task {
            defer { ready.continuation.finish() }
            return try await runner.run(executable: URL(fileURLWithPath: "/usr/bin/perl"),
                arguments: ["-e", script, input.path, locked.path, late.path, end.rawValue], timeout: 25)
        }
        defer { task.cancel() }
        var events = ready.stream.makeAsyncIterator()
        try #require(await events.next() == true)
        switch end {
        case .cancel:
            task.cancel()
            await #expect(throws: LiveResolverError.cancelled) { try await task.value }
        case .timeout:
            await #expect(throws: LiveResolverError.timedOut) { try await task.value }
        case .normal:
            let result = try await task.value
            #expect(result.exitCode == 23)
            #expect(result.stdout == Data("complete".utf8))
        }
        close(release); release = -1
        // If a regression left the descendant running, EOF lets it exit normally
        // and write a marker. Never leave a fixture behind or wait for a guessed PID.
        let deadline = ContinuousClock.now + .seconds(5)
        var obtained = false
        while ContinuousClock.now < deadline {
            if flock(lockFD, LOCK_EX | LOCK_NB) == 0 { obtained = true; break }
            guard errno == EWOULDBLOCK || errno == EINTR else { throw POSIXError(.EIO) }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(obtained)
        let continued = fm.fileExists(atPath: late.path)
        #expect(!continued)
    }

    @Test func helperOwnsAGroupDistinctFromItsCaller() async throws {
        let output = try await LiveProcessRunner().run(executable: URL(fileURLWithPath: "/usr/bin/perl"),
            arguments: ["-e", #"print "$$ ", getpgrp(0)"#], timeout: 5)
        let fields = String(decoding: output.stdout, as: UTF8.self).split(separator: " ").compactMap { pid_t($0) }
        try #require(fields.count == 2)
        #expect(output.exitCode == 0)
        #expect(fields[0] == fields[1])
        #expect(fields[0] > 1 && fields[1] != getpgrp())
    }

    @Test func failedGroupDeliveryFallsBackOnlyToTheOwnedDirectChild() throws {
        let owner = BackendProcess.Execution()
        // FileHandle.nullDevice is a Foundation sentinel, not necessarily a descriptor usable by dup2.
        let errors = Pipe()
        defer { try? errors.fileHandleForReading.close(); try? errors.fileHandleForWriting.close() }
        let leader = try owner.startGroup(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["12"],
                                          environment: ["PATH": "/usr/bin:/bin"], out: nil, err: errors.fileHandleForWriting)
        var attempted: [pid_t] = []
        // Model a refused group signal, not a detached or a third-party process.
        owner.signalRunningGroup(SIGKILL) { group, _ in attempted.append(group); return -1 }
        let status = try owner.waitForGroupLeader(leader)
        #expect(attempted == [-leader])
        #expect(status == SIGKILL)
        #expect(!owner.groupIsRunning)
        owner.signalRunningGroup(SIGKILL) { group, _ in attempted.append(group); return -1 }
        #expect(attempted == [-leader]) // No group or direct delivery once reaped.
    }

    @Test func childEnvironmentKeepsProxyAndOrdinaryKeysWithoutAppOrLoaderOverrides() {
        let directory = URL(fileURLWithPath: "/tmp/synthetic-workspace")
        let ordinary = ["PATH": "/usr/bin", "LANG": "en_US.UTF-8", "TMP": "old",
                        "http_proxy": "http://proxy.invalid:80", "HTTPS_PROXY": "http://proxy.invalid:80",
                        "all_proxy": "socks5://proxy.invalid:1080", "no_proxy": "localhost", "KEEP_FLAYER": "yes"]
        var inherited = ordinary
        inherited["FLAYER_LOCAL_SETTING"] = "private"; inherited["DYLD_LIBRARY_PATH"] = "/fixture"
        let launched = LiveProcessJob.launchEnvironment(inherited: inherited, privateDirectory: directory)
        for key in ["PATH", "LANG", "http_proxy", "HTTPS_PROXY", "all_proxy", "no_proxy", "KEEP_FLAYER"] {
            #expect(launched[key] == ordinary[key])
        }
        #expect(["TMP", "TEMP", "TMPDIR"].allSatisfy { launched[$0] == directory.path })
        #expect(launched["FLAYER_LOCAL_SETTING"] == nil && launched["DYLD_LIBRARY_PATH"] == nil)
        #expect(LiveProcessJob.launchEnvironment(inherited: inherited, privateDirectory: nil)["TMP"] == "old")
    }
}
