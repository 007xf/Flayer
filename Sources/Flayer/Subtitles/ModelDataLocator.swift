import CryptoKit
import Foundation

/// Looks for the model data shipped under Contents/Resources, with the same
/// explicit override convention as AudioDataLocator.
enum ModelDataLocator {
    static let environmentVariable = "FLAYER_MODEL_DATA_DIR"
    static let bundleFolderName = "ModelData"
    static let bundledVADFileName = "ggml-silero-v5.1.2.bin"
    /// Size and SHA-256 of the bundled file; they equal the record third_party/model-data/index.json that the packaging script checks.
    static let bundledVADBytes: Int64 = 885_098
    static let bundledVADSHA256 = "29940d98d42b91fbd05ce489f3ecf7c72f0a42f027e4875919a28fb4c04ea2cf"

    static func directory(environment: [String: String], resourceURL: URL?) -> URL? {
        if let value = environment[environmentVariable]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            return URL(fileURLWithPath: value, isDirectory: true)
        }
        return resourceURL?.appendingPathComponent(bundleFolderName, isDirectory: true)
    }

    static var currentDirectory: URL? {
        directory(environment: ProcessInfo.processInfo.environment, resourceURL: Bundle.main.resourceURL)
    }

    /// The bundled VAD model, only when it is exactly the recorded file (size and SHA-256); a damaged or replaced copy is not used.
    static func bundledVAD(in folder: URL?) -> URL? {
        guard let folder, let directory = WhisperModelFileValidation.openDirectory(folder) else { return nil }
        defer { close(directory) }
        guard let opened = WhisperModelFileValidation.openModel(directory: directory, name: bundledVADFileName,
                                                                 bytes: bundledVADBytes...bundledVADBytes),
              (try? opened.handle.seek(toOffset: 0)) != nil,
              let data = try? opened.handle.read(upToCount: Int(bundledVADBytes) + 1), data.count == Int(bundledVADBytes),
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == bundledVADSHA256 else { return nil }
        return folder.appendingPathComponent(bundledVADFileName)
    }
}
