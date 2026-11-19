import Foundation
import Testing
@testable import Flayer

/// The surround data file ties three places together: the name the code looks for, the record in third_party/audio-data/index.json, and the
/// name the packaging script gives the copy inside the bundle (scripts/package-flayer.py copies each record's `file` to
/// Resources/AudioData/<last component of `dest`>).
@Suite("Surround data file")
struct AudioDataFileConsistencyTests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static var dataFolder: URL { root.appendingPathComponent("third_party/audio-data", isDirectory: true) }

    private func records() throws -> [[String: Any]] {
        let data = try Data(contentsOf: Self.dataFolder.appendingPathComponent("index.json"))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try #require(object["files"] as? [[String: Any]])
    }

    @Test func theCodesFileNameIsTheOneRecordInTheIndexAndItExistsBesideIt() throws {
        let files = try records()
        #expect(files.count == 1, "one data file in 0.3.0")
        let entry = try #require(files.first)
        #expect(entry["file"] as? String == AudioDataLocator.sofaFileName)
        #expect(FileManager.default.fileExists(atPath: Self.dataFolder.appendingPathComponent(AudioDataLocator.sofaFileName).path),
                "the file the index lists is committed beside it")
    }

    @Test func thePackagerCopiesItUnderTheNameTheLocatorLooksFor() throws {
        let entry = try #require(try records().first)
        let dest = try #require(entry["dest"] as? String)
        #expect(URL(fileURLWithPath: dest).lastPathComponent == AudioDataLocator.sofaFileName, "the bundle copy is named by the last component of dest")
        let script = try String(contentsOf: Self.root.appendingPathComponent("scripts/package-flayer.py"), encoding: .utf8)
        #expect(script.contains("pathlib.Path(entry['dest']).name"), "the packager names the copy from dest")
        let records = try String(contentsOf: Self.root.appendingPathComponent("scripts/flayer_release_records.py"), encoding: .utf8)
        #expect(records.contains("AUDIO_DATA_FOLDER = \"\(AudioDataLocator.bundleFolderName)\""), "and puts it in the folder the locator reads")
    }
}
