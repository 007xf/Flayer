import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// L3: a Return that confirms an input-method candidate in either VOD source field must not also add the source.
/// The hidden AppKit editor checks composition ownership. The guard below pins the actual SwiftUI field
/// and footer routes that deliver Return to the live draft, regardless of where their declarations move.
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

    /// A source guard is needed for the SwiftUI submit/default-button wiring: the AppKit field-editor
    /// test below can prove marked-text ownership, but not deliver Return through an active SwiftUI
    /// key window in the isolated host. The behavioural matrix still exercises these two handlers.
    private static func bracedBody(after marker: String, in source: String) -> String? {
        let code = String(blanked(source))
        guard let declaration = code.range(of: marker, options: .regularExpression) else { return nil }
        let suffix = code[declaration.upperBound...].drop(while: \.isWhitespace)
        guard suffix.first == "{" else { return nil }
        var depth = 1
        for index in suffix.indices.dropFirst() {
            if suffix[index] == "{" { depth += 1 }
            if suffix[index] == "}" {
                depth -= 1
                if depth == 0 { return String(suffix[suffix.index(after: suffix.startIndex)..<index]) }
            }
        }
        return nil
    }

    private static func routedFieldSubmit(in source: String) -> Bool {
        guard let section = bracedBody(after: #"\bprivate\s+var\s+addSection\s*:\s*some\s+View"#, in: source) else { return false }
        let handlers = onSubmitClosures(in: section)
        guard handlers.count == 1, let only = handlers.first else { return false }
        // A guarded direct actions.add() was the *old* route: it could leave Done handling the same Return.
        return only.filter { !$0.isWhitespace } == "submitAddFields(acceptsReturn:!" + guardName + ")"
    }

    /// The Return-key submit route must claim `returnGate` before calling `actions.add()`, so Done cannot also fire on that Return.
    private static func submitPathClaimsReturnGate(in source: String) -> Bool {
        guard let submitBody = bracedBody(after: #"\bfunc\s+submitAddFields\s*\([^)]*\)"#, in: source),
              let addBody = bracedBody(after: #"\bprivate\s+func\s+addIfPossible\s*\(\s*\)"#, in: source) else { return false }
        let flatSubmit = submitBody.filter { !$0.isWhitespace }
        guard flatSubmit.contains("case.add:addIfPossible()") else { return false }
        let flatAdd = addBody.filter { !$0.isWhitespace }
        guard let claim = flatAdd.range(of: "returnGate.claim()"),
              let addCall = flatAdd.range(of: "actions.add()") else { return false }
        return claim.lowerBound < addCall.lowerBound
    }

    private static func routedListFooter(in source: String) -> Bool {
        guard let list = bracedBody(after: #"\bprivate\s+func\s+list\s*\([^)]*\)\s*->\s*some\s+View"#, in: source),
              let footer = bracedBody(after: #"}\s*footer\s*:"#, in: list),
              let control = bracedBody(after: #"\bVodSourceSubpageFooter"#, in: footer) else { return false }
        return control.filter { !$0.isWhitespace }
            == "Self.doneButton(draft:{fixture?.draft??state.draft},returnGate:state.returnGate,close:close)"
    }

    @Test func vodSourceFormGuardsReturnWhileComposing() throws {
        let source = try String(contentsOf: Self.sourceFile, encoding: .utf8)
        #expect(Self.routedFieldSubmit(in: source), "The actual .onSubmit in addSection must use submitAddFields and live IME ownership")
        #expect(Self.submitPathClaimsReturnGate(in: source), "The Return-key submit path must claim returnGate before actions.add()")
        #expect(Self.routedListFooter(in: source), "The actual list footer must use doneButton with the shared Return gate and current draft")
    }

    @Test func returnWiringGuardRejectsOldFieldAndFooterPathsEvenWithNewHelpersPresent() throws {
        let source = try String(contentsOf: Self.sourceFile, encoding: .utf8)
        let submit = ".onSubmit { submitAddFields(acceptsReturn: !FlayerInputOwnership.composingForCurrentEvent) }"
        try #require(source.contains(submit))
        let old = source.replacingOccurrences(of: submit,
            with: ".onSubmit { if !FlayerInputOwnership.composingForCurrentEvent { actions.add() } }")
        #expect(!Self.routedFieldSubmit(in: old))
        #expect(Self.routedListFooter(in: old), "Changing only the field leaves the real footer route intact")
        let unclaimed = source.replacingOccurrences(of: "guard VodSourceManagerRules.canAdd(draft), returnGate.claim() else { return }",
            with: "guard VodSourceManagerRules.canAdd(draft) else { return }")
        try #require(unclaimed != source)
        #expect(!Self.submitPathClaimsReturnGate(in: unclaimed), "Dropping returnGate.claim() from addIfPossible must fail the guard")
        let directAdd = source.replacingOccurrences(of: "case .add: addIfPossible()", with: "case .add: actions.add()")
        try #require(directAdd != source)
        #expect(!Self.submitPathClaimsReturnGate(in: directAdd), "Bypassing addIfPossible in submitAddFields must fail the guard")
        let footerStart = try #require(source.range(of: "} footer: {\n            VodSourceSubpageFooter {"))
        let ignored = String(source[..<footerStart.upperBound])
            + "\n                /* Self.doneButton(draft: { fixture?.draft ?? state.draft }, returnGate: state.returnGate, close: close) */\n"
            + "                SettingsButton(FL(\"完成\"), action: close)\n            }\n        }\n    }"
        #expect(!Self.routedListFooter(in: ignored), "A comment or the separate helper declaration cannot satisfy the guard")
    }

    @Test @MainActor func submitAddFieldsClaimsReturnGateSoSameReturnCannotTriggerDone() throws {
        let returnEvent = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                        windowNumber: 0, context: nil, characters: "\r",
                                                        charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        let gate = VodSourceReturnGate(currentEvent: { returnEvent }, composing: { false })
        var draft = VodSourceDraft(address: "https://example.invalid/api", name: "")
        var added = 0, closed = 0
        var actions = VodSourceManagerActions()
        actions.add = { added += 1; draft = VodSourceDraft() }
        let sections = VodSourceManagerSections(rows: [], draft: Binding(get: { draft }, set: { draft = $0 }),
                                                actions: actions, returnGate: gate)
        sections.submitAddFields(acceptsReturn: true)
        #expect(added == 1)
        #expect(!gate.claim(), "submitAddFields must have claimed returnGate for this Return event")
        let done = VodSourceManagerSheet.doneButton(draft: { draft }, returnGate: gate, close: { closed += 1 })
        done.action()
        #expect(closed == 0, "doneButton must not also close on the same Return event after add cleared the draft")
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
