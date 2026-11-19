import Foundation
import Testing
@testable import Flayer

@Suite("Catalog evidence resolves to actual test functions")
struct CatalogEvidenceReferenceTests {
    /// Repository root, derived from this file's location.
    private nonisolated static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    /// The development evidence (`docs/Flayer/evidence` and the catalog action maps) ships with the full tree only;
    /// the public source export leaves it out.
    private nonisolated static let developmentEvidencePresent: Bool = {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: root.appendingPathComponent("docs/Flayer/evidence").path, isDirectory: &isDirectory) && isDirectory.boolValue
    }()

    @Test(.enabled(if: developmentEvidencePresent))
    func everyGUIEvidenceKeyAndArtifactActuallyExist() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let payload = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("scripts/catalog-actions/frontend.json"))) as? [String: Any])
        let references = try #require(payload["uiVerified"] as? [String: String])
        let ids = Set(try CommandCatalog().records.map(\.id))
        for (id, reference) in references {
            #expect(ids.contains(id), "Unknown UI command \(id)")
            let artifact = String(reference.split(separator: "#", maxSplits: 1).first ?? "")
            #expect(!artifact.isEmpty && !artifact.hasPrefix("/") && !artifact.split(separator: "/").contains(".."))
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(artifact).path), "Missing UI evidence \(reference)")
            let document = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(artifact))) as? [String: Any])
            let rows = (document["commands"] as? [[String: Any]] ?? []) + (document["extraResults"] as? [[String: Any]] ?? [])
            let matching = rows.filter { ($0["commandID"] as? String) == id }
            #expect(matching.count == 1, "UI evidence must identify exactly one result for \(id)")
            let row = try #require(matching.first)
            #expect(row["passed"] as? Bool == true && row["guiAccepted"] as? Bool == true,
                    "Unaccepted GUI observation cannot promote \(id)")
            #expect(row["status"] as? String == "pass")
            let binary = row["binarySHA256"] as? String ?? ""
            #expect(binary.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil)
            #expect(!(row["timestampUTC"] as? String ?? "").isEmpty)
            #expect(!(row["expected"] as? [String: Any] ?? [:]).isEmpty)
            #expect(!(row["actual"] as? [String: Any] ?? [:]).isEmpty)
        }
    }

    @Test(.enabled(if: !developmentEvidencePresent))
    func exportOmitsDevelopmentEvidenceConsistently() {
        for path in ["docs/Flayer", "scripts/catalog-actions"] {
            #expect(!FileManager.default.fileExists(atPath: Self.root.appendingPathComponent(path).path), "\(path)")
        }
    }

    /// Index of the test sources: per file, the type names declared with `struct`/`class`/`enum` and the function names
    /// declared with `func`. Same notion of "declared" as the regular expressions this replaces
    /// (`\b(?:struct|class|enum)\s+T\b` and `\bfunc\s+F\s*\(`), found in one pass per file. As before, a reference
    /// `Type.function` resolves when ONE FILE declares both the type and the function; the function need not sit inside
    /// that type's extent.
    struct TestSourceIndex {
        private static let typeDeclaration = try! NSRegularExpression(pattern: #"\b(?:struct|class|enum)\s+(?=(\w+))"#)
        private static let functionDeclaration = try! NSRegularExpression(pattern: #"\bfunc\s+(\w+)\s*\("#)
        private var files: [(types: Set<String>, functions: Set<String>)] = []
        private var sources: [String]

        init(sources: [String]) {
            self.sources = sources
            for source in sources {
                let range = NSRange(location: 0, length: source.utf16.count)
                let text = source as NSString
                files.append((
                    Set(Self.typeDeclaration.matches(in: source, range: range).map { text.substring(with: $0.range(at: 1)) }),
                    Set(Self.functionDeclaration.matches(in: source, range: range).map { text.substring(with: $0.range(at: 1)) })))
            }
        }

        /// Whether some file declares both `type` and `function`.
        func resolves(type: String, function: String) -> Bool {
            let word: (String) -> Bool = { !$0.isEmpty && $0.range(of: #"^\w+$"#, options: .regularExpression) != nil }
            guard word(type), word(function) else { return resolvesBySearch(type: type, function: function) }
            return files.contains { $0.types.contains(type) && $0.functions.contains(function) }
        }

        /// The original per-reference search, for a name that is not a plain identifier (none exists today).
        private func resolvesBySearch(type: String, function: String) -> Bool {
            let typePattern = #"\b(?:struct|class|enum)\s+"# + NSRegularExpression.escapedPattern(for: type) + #"\b"#
            let functionPattern = #"\bfunc\s+"# + NSRegularExpression.escapedPattern(for: function) + #"\s*\("#
            return sources.contains { $0.range(of: typePattern, options: .regularExpression) != nil && $0.range(of: functionPattern, options: .regularExpression) != nil }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func everyImplementedCommandCitesAnExistingTestFunction() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let tests = root.appendingPathComponent("Tests")
        let files = try #require(FileManager.default.enumerator(at: tests, includingPropertiesForKeys: nil))
        var sources: [String] = []
        for case let file as URL in files where file.pathExtension == "swift" {
            sources.append(try String(contentsOf: file, encoding: .utf8))
        }
        let index = TestSourceIndex(sources: sources)
        let commands = try CommandCatalog().records
        for command in commands where command.availability == "implemented" {
            let references = command.evidence.filter { $0.kind == "test" }.map(\.reference)
            #expect(!references.isEmpty, "\(command.id) must cite a test")
            for reference in references {
                let pieces = reference.split(separator: ".").map(String.init)
                #expect(pieces.count == 2, "Unrecognized test reference \(reference)")
                guard pieces.count == 2 else { continue }
                #expect(index.resolves(type: pieces[0], function: pieces[1]), "\(command.id) cites missing test \(reference)")
            }
        }
    }

    @Test func theReferenceIndexReportsMissingFunctionsAndFunctionsUnderTheWrongType() {
        let index = TestSourceIndex(sources: [
            "struct Alpha {\n    @Test func one() {}\n    @Test func two () {}\n}\n",
            "final class Beta {\n    func three(_ x: Int) {}\n}\nenum Gamma {}\n",
        ])
        #expect(index.resolves(type: "Alpha", function: "one"))
        #expect(index.resolves(type: "Alpha", function: "two"))
        #expect(index.resolves(type: "Beta", function: "three"))
        #expect(!index.resolves(type: "Alpha", function: "doesNotExist"))   // no such function anywhere
        #expect(!index.resolves(type: "Alpha", function: "three"))         // exists, but only in the file of another type
        #expect(!index.resolves(type: "Beta", function: "one"))
        #expect(!index.resolves(type: "Missing", function: "one"))         // no such type
        #expect(!index.resolves(type: "Alp", function: "one"))             // a prefix is not the type
        #expect(!index.resolves(type: "Alpha", function: "on"))
        #expect(!index.resolves(type: "Gamma", function: "one"))           // type exists in a file that lacks the function
    }
}
