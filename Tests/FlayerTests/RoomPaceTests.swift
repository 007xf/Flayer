import Foundation
import Testing
@testable import Flayer

@Suite("Measuring the way into the film")
@MainActor struct RoomPaceTests {
    @Test func onlyAFrameThatStoodTooLongIsLate() {
        let length = 1.0 / 60
        let times = [0, 1, 2, 4, 5, 9].map { Double($0) * length }
        let pace = RoomPace.lateFrames(times.map { .init(time: $0, length: length) })
        #expect(pace.late == 2 && abs(pace.worst - 4 * length) < 1e-9)
        #expect(RoomPace.lateFrames([]).late == 0)
    }

    /// The camera asks for no frames while it waits for the film's first picture. That wait is not a frame that came late.
    @Test func aPauseIsNoLateFrame() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-pace-" + UUID().uuidString + ".jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let pace = RoomPace(file: file), length = 1.0 / 60
        pace.begin("in")
        for n in 0..<3 { pace.frame(at: 1 + Double(n) * length, length: length) }
        pace.pause()
        for n in [30.0, 31, 33] { pace.frame(at: 1 + n * length, length: length) }
        pace.finish()
        let line = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(line["lateFrames"] as? Int == 1 && line["worstFrameMS"] as? Double == 33.3 && (line["resumedAtMS"] as? [Double])?.count == 1)
    }

    @Test func aWayIsWrittenAsOneLineWithoutNames() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-pace-" + UUID().uuidString + ".jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let pace = RoomPace(file: file)
        for way in ["in", "out", "in"] {
            pace.begin(way)
            pace.frame(at: 1, length: 0.016); pace.frame(at: 1.016, length: 0.016)
            pace.arrive()
            pace.finish()
        }
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map { try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
        #expect(lines.map { $0["way"] as? String } == ["in", "out", "in"] && lines.map { $0["number"] as? Int } == [1, 1, 2])
        #expect(lines.allSatisfy { $0["frames"] as? Int == 2 && $0["lateFrames"] as? Int == 0 })
    }

    /// With a session and with a file that asks for it: the isolated data root alone decides.
    @Test func nothingIsMeasuredAndNoOrderIsTakenInAnOrdinaryRun() async throws {
        #expect(RoomPace.shared == nil)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-order-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: c), state = folder.appendingPathComponent("state.json"), order = state.appendingPathExtension("command")
        try "zoom".write(to: order, atomically: true, encoding: .utf8)
        var commands = 0
        session.onWindowCommand = { _ in commands += 1 }
        #expect(!FlayerUITestSupport.takeCommand(session: session, destination: state, isIsolated: FlayerUITestEnvironment.rootURL != nil))
        #expect(commands == 0 && FileManager.default.fileExists(atPath: order.path), "not even read")
        #expect(FlayerUITestSupport.takeCommand(session: session, destination: state, isIsolated: true))
        #expect(commands == 1 && !FileManager.default.fileExists(atPath: order.path))
        try "quit".write(to: order, atomically: true, encoding: .utf8)
        #expect(!FlayerUITestSupport.takeCommand(session: session, destination: state, isIsolated: true) && commands == 1)
        await c.shutdown(); c.library.close()
    }
}
