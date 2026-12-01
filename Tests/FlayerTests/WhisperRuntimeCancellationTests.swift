import Darwin
import Foundation
import Testing
@testable import Flayer

/// Explicitly gated real-process acceptance. No model download or personal media.
@Suite("Whisper actual cancellation", .serialized)
struct WhisperRuntimeCancellationTests {
    private static var enabled: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["FLAYER_WHISPER_CANCEL_ACCEPTANCE"] == "1"
            && env["FLAYER_WHISPER_MODEL"] != nil && env["FLAYER_WHISPER_AUDIO"] != nil
    }

    @Test(.enabled(if: enabled), arguments: [false, true])
    func cancellingRunningWhisperTerminatesChildAndRemovesTemporaryFiles(cancelParentTask: Bool) async throws {
        let env = ProcessInfo.processInfo.environment
        let model = URL(fileURLWithPath: try #require(env["FLAYER_WHISPER_MODEL"]))
        let sample = URL(fileURLWithPath: try #require(env["FLAYER_WHISPER_AUDIO"]))
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-WhisperCancelAcceptance-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let longAudio = folder.appendingPathComponent("01 generated repeated audio.wav")
        let extracted = try await BackendProcess.run(executable: ffmpeg,
            arguments: ["-v", "error", "-nostdin", "-stream_loop", "-1", "-i", sample.path,
                        "-t", "120", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", longAudio.path])
        #expect(extracted.status == 0)
        let transcriber = WhisperCLITranscriber(modelURL: model)
        #expect(transcriber.isAvailable)
        // Finish the optional helper capability process before watching for the inference child.
        _ = try await transcriber.fullJSONCapability()
        let temporaryBefore = try whisperFolders()
        let operation = Task { try await transcriber.transcribe(mediaURL: longAudio, language: "en", progress: nil) }
        defer { operation.cancel(); transcriber.cancel() }
        var child: Int32?
        var observedFolders = Set<URL>()
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            observedFolders.formUnion(try whisperFolders().subtracting(temporaryBefore))
            child = try whisperChildPIDs().first
            if child != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let actualChild = try #require(child, "A real whisper-cli child must be running before cancellation")
        #expect(kill(actualChild, 0) == 0)
        #expect(!observedFolders.isEmpty)
        let cancellationStarted = Date()
        if cancelParentTask { operation.cancel() } else { transcriber.cancel() }
        var cancellationErrorObserved = false
        do {
            _ = try await operation.value
            Issue.record("Running Whisper cancellation must throw CancellationError")
        } catch {
            cancellationErrorObserved = error is CancellationError
            #expect(cancellationErrorObserved)
        }
        let elapsed = Date().timeIntervalSince(cancellationStarted)
        #expect(elapsed < 3, "Cancellation must reap the actual child promptly")
        let childReaped = kill(actualChild, 0) == -1 && errno == ESRCH
        #expect(childReaped)
        #expect(try whisperChildPIDs().isEmpty)
        let temporaryFilesRemoved = observedFolders.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }
        #expect(temporaryFilesRemoved)
        let result: [String: Any] = ["cancelParentTask": cancelParentTask, "realChildObserved": true,
            "cancellationErrorObserved": cancellationErrorObserved, "childReaped": childReaped, "temporaryFilesRemoved": temporaryFilesRemoved,
            "cancelElapsedSeconds": elapsed, "subtitleTextPersisted": false]
        if let directory = env["FLAYER_WHISPER_CANCEL_RESULT_DIR"] {
            let url = URL(fileURLWithPath: directory).appendingPathComponent(cancelParentTask ? "12 Task取消结果.json" : "11 API取消结果.json")
            let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: url, options: .withoutOverwriting)
        }
    }

    private func whisperFolders() throws -> Set<URL> {
        Set(try FileManager.default.contentsOfDirectory(at: FileManager.default.temporaryDirectory,
            includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("Flayer-Whisper-") })
    }

    /// Enumerate only this test process's immediate children, never process arguments.
    private func whisperChildPIDs() throws -> [Int32] {
        let pids = try command("/usr/bin/pgrep", ["-P", String(ProcessInfo.processInfo.processIdentifier)])
            .split(whereSeparator: \.isWhitespace).compactMap { Int32($0) }
        return try pids.filter { pid in
            let executable = try command("/bin/ps", ["-p", String(pid), "-o", "comm="])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return URL(fileURLWithPath: executable).lastPathComponent == "whisper-cli"
        }
    }

    private func command(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
        process.standardInput = FileHandle.nullDevice; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
