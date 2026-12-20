import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// L3: a Return that confirms an input-method candidate in the 接口地址 or 名字 field of the VOD source form must only put the text
/// in; it must not also add the source. The guard is one expression in the view's source, so these tests read the source. They look
/// for the closure that carries the add action, not for a line, so they hold when other lines of the file change.
@Suite("VOD source form: Return while composing")
struct VodSourceReturnGuardTests {
    private static let guardName = "FlayerInputOwnership.composingForCurrentEvent"

    private static var sourceFile: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Flayer/Flayer/Features/Vod/VodSourceManagerView.swift")
    }

    // MARK: Reading the source

    /// The source with comments and the insides of string literals (interpolations included) replaced by spaces, the length and the
    /// line breaks kept, so that a brace or a name in a comment or a string is neither matched nor counted.
    static func blanked(_ source: String) -> [Character] {
        enum Mode { case code, string, multiline, interpolation(Int) }
        let chars = Array(source)
        var out = chars
        var modes: [Mode] = [.code]
        var i = 0
        func blank(_ index: Int) { if index < chars.count, chars[index] != "\n" { out[index] = " " } }
        func at(_ index: Int) -> Character? { index < chars.count ? chars[index] : nil }
        while i < chars.count {
            let c = chars[i]
            switch modes[modes.count - 1] {
            case .code:
                if c == "/", at(i + 1) == "/" {
                    while i < chars.count, chars[i] != "\n" { blank(i); i += 1 }
                } else if c == "/", at(i + 1) == "*" {
                    blank(i); blank(i + 1); i += 2
                    while i < chars.count, !(chars[i] == "*" && at(i + 1) == "/") { blank(i); i += 1 }
                    blank(i); blank(i + 1); i += 2
                } else if c == "\"", at(i + 1) == "\"", at(i + 2) == "\"" {
                    modes.append(.multiline); i += 3
                } else if c == "\"" {
                    modes.append(.string); i += 1
                } else {
                    i += 1
                }
            case .string:
                if c == "\\", at(i + 1) == "(" {
                    blank(i); blank(i + 1); modes.append(.interpolation(1)); i += 2
                } else if c == "\\" {
                    blank(i); blank(i + 1); i += 2
                } else if c == "\"" {
                    modes.removeLast(); i += 1
                } else {
                    blank(i); i += 1
                }
            case .multiline:
                if c == "\"", at(i + 1) == "\"", at(i + 2) == "\"" {
                    modes.removeLast(); i += 3
                } else if c == "\\", at(i + 1) == "(" {
                    blank(i); blank(i + 1); modes.append(.interpolation(1)); i += 2
                } else if c == "\\" {
                    blank(i); blank(i + 1); i += 2
                } else {
                    blank(i); i += 1
                }
            case .interpolation(let depth):
                if c == "\"" {
                    blank(i); modes.append(.string); i += 1
                } else if c == "(" {
                    blank(i); modes[modes.count - 1] = .interpolation(depth + 1); i += 1
                } else if c == ")" {
                    blank(i)
                    if depth == 1 { modes.removeLast() } else { modes[modes.count - 1] = .interpolation(depth - 1) }
                    i += 1
                } else {
                    blank(i); i += 1
                }
            }
        }
        return out
    }

    /// The code of every `.onSubmit` closure of the source (comments and strings blanked), in order of appearance.
    static func onSubmitClosures(in source: String) -> [String] {
        let code = blanked(source)
        let marker = Array(".onSubmit")
        var closures: [String] = []
        var i = 0
        while i + marker.count <= code.count {
            guard Array(code[i..<(i + marker.count)]) == marker else { i += 1; continue }
            var j = i + marker.count
            func skipSpace() { while j < code.count, code[j].isWhitespace { j += 1 } }
            skipSpace()
            if j < code.count, code[j] == "(" {
                var depth = 0
                while j < code.count {
                    if code[j] == "(" { depth += 1 } else if code[j] == ")" { depth -= 1; if depth == 0 { j += 1; break } }
                    j += 1
                }
                skipSpace()
            }
            guard j < code.count, code[j] == "{" else { i = j; continue }
            var depth = 0, k = j
            while k < code.count {
                if code[k] == "{" { depth += 1 } else if code[k] == "}" { depth -= 1; if depth == 0 { break } }
                k += 1
            }
            guard k < code.count else { break }
            closures.append(String(code[(j + 1)..<k]))
            i = k
        }
        return closures
    }

    /// Whether a closure body reads the composition state before it first calls `action`: negated in front of the call (`if !x { }`,
    /// `guard !x else { return }`), or as an early exit (`if x { return }`).
    static func guardsBefore(_ action: String, in body: String) -> Bool {
        let flat = body.filter { !$0.isWhitespace }
        guard let call = flat.range(of: action) else { return false }
        let forms = ["!" + guardName, "if" + guardName + "{return}"]
        return forms.contains { form in flat.range(of: form).map { $0.lowerBound < call.lowerBound } ?? false }
    }

    /// Whether a closure body reads the composition state in one of the accepted guard forms (anywhere in it).
    static func carriesGuard(_ body: String) -> Bool {
        let flat = body.filter { !$0.isWhitespace }
        return ["!" + guardName, "if" + guardName + "{return}"].contains { flat.contains($0) }
    }

    /// The closures that carry the add action, and whether each is guarded.
    static func addClosures(in source: String) -> [(body: String, guarded: Bool)] {
        onSubmitClosures(in: source).filter { $0.contains("actions.add") }.map { ($0, guardsBefore("actions.add", in: $0)) }
    }

    // MARK: The real source

    @Test func vodSourceFormGuardsReturnWhileComposing() throws {
        let source = try String(contentsOf: Self.sourceFile, encoding: .utf8)
        var adding = Self.addClosures(in: source)
        if adding.isEmpty {
            // The add action was renamed: every `.onSubmit` of the file stands for the form's Return and has to carry the guard.
            adding = Self.onSubmitClosures(in: source).map { (body: $0, guarded: Self.carriesGuard($0)) }
        }
        #expect(!adding.isEmpty, "the file has no .onSubmit closure any more; the form's Return has moved and the guard has to be found again")
        for closure in adding {
            #expect(closure.guarded, "an .onSubmit closure adds the source without asking \(Self.guardName) first: \(closure.body)")
        }
    }

    // MARK: The reader itself (synthetic sources)

    private static let guarded = """
    struct Form: View {
        var body: some View {
            Group {
                SettingsFieldRow(label: "a", text: $draft.address)
                SettingsFieldRow(label: "b", text: $draft.name)
            }
            // A Return that confirms an input-method candidate must not also add the source.
            .onSubmit { if !FlayerInputOwnership.composingForCurrentEvent { actions.add() } }
        }
    }
    """

    @Test func theReaderAcceptsTheGuardedForm() {
        let found = Self.addClosures(in: Self.guarded)
        #expect(found.count == 1 && found[0].guarded)
    }

    @Test func theReaderAcceptsOtherLayoutsOfTheSameGuard() {
        let layouts = [
            ".onSubmit {\n if !FlayerInputOwnership.composingForCurrentEvent {\n actions.add()\n }\n }",
            ".onSubmit(of: .text) { guard !FlayerInputOwnership.composingForCurrentEvent else { return }; actions.add() }",
            ".onSubmit { if !FlayerInputOwnership.composingForCurrentEvent { Task { await actions.add() } } }",
            ".onSubmit { if FlayerInputOwnership.composingForCurrentEvent { return }; actions.addFeed() }",
            ".onSubmit {\n    // unrelated\n    let x = FL(\"}{ \\(1)\")\n    guard !FlayerInputOwnership.composingForCurrentEvent else { return }\n    actions.addSource()\n}",
        ]
        for layout in layouts {
            let found = Self.addClosures(in: layout)
            #expect(found.count == 1 && found[0].guarded, "\(layout)")
        }
    }

    @Test func theReaderCatchesAMissingOrMisplacedGuard() {
        let bad = [
            ".onSubmit { actions.add() }",
            ".onSubmit { actions.add(); if !FlayerInputOwnership.composingForCurrentEvent { } }",
            ".onSubmit { if FlayerInputOwnership.composingForCurrentEvent { actions.add() } }",
            ".onSubmit { // !FlayerInputOwnership.composingForCurrentEvent\n actions.add() }",
            ".onSubmit { let note = \"!FlayerInputOwnership.composingForCurrentEvent\"; actions.add() }",
            "/* .onSubmit { if !FlayerInputOwnership.composingForCurrentEvent { actions.add() } } */",
        ]
        for text in bad {
            let found = Self.addClosures(in: text)
            #expect(found.allSatisfy { !$0.guarded }, "\(text)")
        }
        #expect(Self.addClosures(in: bad[0]).count == 1)
        #expect(Self.addClosures(in: "// .onSubmit { actions.add() }").isEmpty, "a comment is not a closure")
        #expect(Self.addClosures(in: "let s = \".onSubmit { actions.add() }\"").isEmpty, "a string is not a closure")
        #expect(Self.addClosures(in: ".onSubmit { actions.import() }").isEmpty, "other submits are not this form's")
    }

    @Test func aRenamedAddActionFallsBackToEverySubmitClosure() {
        let renamed = ".onSubmit { if !FlayerInputOwnership.composingForCurrentEvent { actions.append() } }"
        let unguarded = ".onSubmit { actions.append() }"
        #expect(Self.addClosures(in: renamed).isEmpty && Self.addClosures(in: unguarded).isEmpty, "the name `actions.add` is gone")
        #expect(Self.onSubmitClosures(in: renamed).map(Self.carriesGuard) == [true])
        #expect(Self.onSubmitClosures(in: unguarded).map(Self.carriesGuard) == [false])
        #expect(Self.onSubmitClosures(in: ".onSubmit { // !FlayerInputOwnership.composingForCurrentEvent\n actions.append() }").map(Self.carriesGuard) == [false], "a comment is not a guard")
    }

    @Test func theReaderDoesNotDependOnLinesOrOnOtherClosures() {
        let before = Self.addClosures(in: Self.guarded)
        let shifted = String(repeating: "let unrelated = 1\n", count: 500) + Self.guarded + String(repeating: "\nfunc more() {}", count: 50)
        let after = Self.addClosures(in: shifted)
        #expect(after.count == before.count && after[0].guarded)
        // Another guarded or unguarded submit elsewhere in the file does not change the verdict on this one.
        let other = Self.guarded + "\n.onSubmit { actions.importConfig() }\n.onSubmit { if !FlayerInputOwnership.composingForCurrentEvent { actions.importConfig() } }"
        let mixed = Self.addClosures(in: other)
        #expect(mixed.count == 1 && mixed[0].guarded)
        #expect(Self.onSubmitClosures(in: other).count == 3)
    }

    // MARK: Behaviour on a real window and field editor

    @MainActor @Test func returnKeyWhileComposingIsBlockedAndCommittedReturnSubmits() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 30))
        window.contentView?.addSubview(editor)
        try #require(window.makeFirstResponder(editor))

        let composingReturn = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                            windowNumber: window.windowNumber, context: nil, characters: "\r",
                                                            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        FlayerInputOwnership.observe(composingReturn, keyWindow: window)
        // Even after IME commits and clears markedText before SwiftUI evaluates .onSubmit for the same Return, isComposing stays true.
        editor.unmarkText()
        #expect(FlayerInputOwnership.isComposing(event: composingReturn, keyWindow: window))

        let plainReturn = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1,
                                                        windowNumber: window.windowNumber, context: nil, characters: "\r",
                                                        charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        FlayerInputOwnership.observe(plainReturn, keyWindow: window)
        #expect(!FlayerInputOwnership.isComposing(event: plainReturn, keyWindow: window))
    }
}
