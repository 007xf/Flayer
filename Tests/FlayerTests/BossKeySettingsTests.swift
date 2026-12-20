import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// The global boss key's rows in the keyboard pane (settings › 键盘与鼠标): the rules, the live actions against a fake registry, and
/// the overlap checks. Synthetic data only; nothing here registers a real system hot key.
@MainActor
@Suite("Global boss key settings")
struct BossKeySettingsTests {
    private func inLanguage<T>(_ language: FlayerL10n.Language, _ body: () throws -> T) rethrows -> T {
        try FlayerL10n.$override.withValue(language) { try body() }
    }

    private func source<T>(_ body: () throws -> T) rethrows -> T { try inLanguage(.zhHans, body) }

    /// What the registry saw; a chord in `conflict` is refused as taken.
    private final class Registry: VodBossRegistering {
        var chord: VodBossShortcut?
        var action: (@MainActor () -> Void)?
        var conflict: VodBossShortcut?
        var additions = 0
        func register(_ chord: VodBossShortcut, pressed: @escaping @MainActor () -> Void) throws {
            if conflict == chord { throw VodBossError.shortcutInUse }
            additions += 1
            self.chord = chord
            action = pressed
        }
        func unregister() {
            chord = nil
            action = nil
        }
    }

    @MainActor private struct Rig {
        let dir: URL
        let store: FlayerPreferencesStore
        let registry: Registry
        let attempt = FlayerLocal<BossKeyAttempt?>(nil)
        let saveFailed = FlayerLocal(false)
        let revision = FlayerLocal(0)
        let recorder: FlayerKeyRecorder
        var announced: [String] { announcements.value }
        let announcements = FlayerLocal<[String]>([])

        var actions: BossKeySettingsActions {
            BossKeyLive.actions(store: store, recorder: recorder, window: { nil }, attempt: attempt, saveFailed: saveFailed, revision: revision,
                                letter: { _ in nil }, announce: { [announcements] in announcements.value.append($0) })
        }
    }

    private func rig(master: Bool = true, optedIn: Bool = true) throws -> Rig {
        let dir = try ArtworkTestSupport.scratchFolder("boss-key-settings")
        let store = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
        let registry = Registry()
        store.vodBossCommand = VodBossCommand(registry: registry, preferences: { store.value }, hide: {})
        store.value.vodEnabled = master
        if optedIn { try store.setVodFeature(.bossKey, enabled: true) }
        let recorder = FlayerKeyRecorder(bindings: FlayerKeyBindings(defaults: TemporaryDefaults.make()))
        return Rig(dir: dir, store: store, registry: registry, recorder: recorder)
    }

    private func chord(_ keyCode: UInt32, _ modifiers: UInt8) throws -> VodBossShortcut { try VodBossShortcut(keyCode: keyCode, modifiers: modifiers) }

    // MARK: Keys

    @Test func letterKeyCodesMatchTheBackEnd() {
        for code in UInt16(0)...127 {
            let accepted = (try? VodBossShortcut(keyCode: UInt32(code), modifiers: 6)) != nil
            #expect(BossKeyRules.letterKeyCodes.contains(code) == accepted, "key code \(code)")
        }
        #expect(BossKeyRules.letterKeyCodes.count == 26)
        #expect(Set(BossKeyRules.letterKeyCodes.map(BossKeyRules.ansiLetter)).count == 26, "26 different letters, none unknown")
        #expect(!BossKeyRules.letterKeyCodes.map(BossKeyRules.ansiLetter).contains("?"))
    }

    @Test func maskIgnoresCapsLockFunctionAndKeypad() {
        let plain = BossKeyRules.mask([.control, .option])
        #expect(BossKeyRules.mask([.control, .option, .capsLock, .function, .numericPad]) == plain)
        #expect(BossKeyRules.mask(.control) == 4 && BossKeyRules.mask(.option) == 2 && BossKeyRules.mask(.shift) == 8 && BossKeyRules.mask(.command) == 1)
        #expect(BossKeyRules.mask([.control, .option, .shift, .command]) == 15)
        #expect(BossKeyRules.mask([.capsLock, .function, .numericPad]) == 0)
        #expect(BossKeyRules.flags(15) == [.control, .option, .shift, .command])
    }

    @Test func shortcutFromEventUsesTheKeyCodeNotTheCharacter() throws {
        // Key code 12 is the Q key of an ANSI keyboard and the A key of an AZERTY one; only the code counts.
        let shortcut = try BossKeyRules.shortcut(keyCode: 12, flags: [.control, .option]).get()
        #expect(shortcut.keyCode == 12 && shortcut.modifiers == 6)
        #expect(BossKeyRules.display(shortcut, letter: { _ in nil }) == "⌃⌥Q")
        #expect(BossKeyRules.display(shortcut, letter: { _ in "a" }) == "⌃⌥A", "the key cap shown by the layout in use")
    }

    @Test func rejectionReasons() {
        for (code, flags) in [(UInt16(18), NSEvent.ModifierFlags([.control, .option])), (49, [.control, .option]), (123, [.control, .option]), (41, [.control, .option]),
                              (53, [.control, .option]), (36, [.control, .option])] {
            #expect(BossKeyRules.shortcut(keyCode: code, flags: flags) == .failure(.letterOnly), "\(code)")
        }
        for flags in [NSEvent.ModifierFlags.command, [.shift, .command], .option, []] {
            #expect(BossKeyRules.shortcut(keyCode: 11, flags: flags) == .failure(.needsModifiers), "\(flags)")
        }
        for flags in [NSEvent.ModifierFlags([.option, .command]), [.control, .shift], [.control, .option, .command]] {
            #expect((try? BossKeyRules.shortcut(keyCode: 11, flags: flags).get()) != nil, "\(flags)")
        }
        // Two modifiers without ⌥ or ⌃ are not enough either.
        #expect(BossKeyRules.shortcut(keyCode: 11, flags: [.shift, .command]) == .failure(.needsModifiers))
    }

    @Test func displayOrderAndLetter() throws {
        #expect(BossKeyRules.display(try chord(11, 7), letter: { _ in nil }) == "⌃⌥⌘B")
        #expect(BossKeyRules.display(try chord(11, 15), letter: { _ in nil }) == "⌃⌥⇧⌘B", "macOS order")
        #expect(BossKeyRules.display(try chord(12, 7), letter: { _ in "q" }) == "⌃⌥⌘Q")
        #expect(BossKeyRules.display(try chord(11, 7), letter: { _ in "1" }) == "⌃⌥⌘B", "not a letter: the ANSI letter stands in")
        #expect(BossKeyRules.display(try chord(11, 7), letter: { _ in "ab" }) == "⌃⌥⌘B")
        #expect(BossKeyRules.display(try chord(11, 7), letter: { _ in "ф" }) == "⌃⌥⌘B", "not Latin")
        #expect(BossKeyRules.display(nil, letter: { _ in "b" }) == nil)
    }

    @Test func theLiveLetterIsNilOrOneLatinLetter() {
        for code in BossKeyRules.letterKeyCodes {
            if let letter = BossKeyLive.letter(keyCode: code) { #expect(letter.count == 1 && letter.first?.isLetter == true, "\(code)") }
        }
    }

    // MARK: State

    @Test func statusMapping() throws {
        let saved = try chord(11, 7), other = try chord(40, 6)
        #expect(BossKeyRules.status(shortcut: nil, registered: nil, lastError: nil, hasCommand: true) == .notSet)
        #expect(BossKeyRules.status(shortcut: nil, registered: nil, lastError: nil, hasCommand: false) == .notSet)
        #expect(BossKeyRules.status(shortcut: saved, registered: saved, lastError: nil, hasCommand: false) == nil, "no registry: nothing is claimed")
        #expect(BossKeyRules.status(shortcut: saved, registered: saved, lastError: nil, hasCommand: true) == .active)
        #expect(BossKeyRules.status(shortcut: saved, registered: saved, lastError: .shortcutInUse, hasCommand: true) == .active, "registered wins over a stale error")
        #expect(BossKeyRules.status(shortcut: saved, registered: nil, lastError: .shortcutInUse, hasCommand: true) == .inUse)
        #expect(BossKeyRules.status(shortcut: saved, registered: other, lastError: .shortcutInUse, hasCommand: true) == .inUse)
        #expect(BossKeyRules.status(shortcut: saved, registered: nil, lastError: .registrationUnavailable, hasCommand: true) == .unavailable)
        #expect(BossKeyRules.status(shortcut: saved, registered: nil, lastError: nil, hasCommand: true) == .unavailable)
        #expect(BossKeyRules.status(shortcut: saved, registered: nil, lastError: .storage, hasCommand: true) == .unavailable)
    }

    @Test func rowsPerState() {
        func data(master: Bool = true, opted: Bool = true, shortcut: String? = "⌃⌥⌘B", status: BossKeyStatus? = .active, recording: Bool = false,
                  rejection: BossKeyRejection? = nil, attempt: BossKeyAttempt? = nil, conflict: BossKeyConflict? = nil, failed: Bool = false) -> BossKeySettingsData {
            BossKeySettingsData(masterOn: master, optedIn: opted, shortcutText: shortcut, status: status, recording: recording, rejection: rejection,
                                attempt: attempt, inAppConflict: conflict, saveFailed: failed)
        }
        let conflict = BossKeyConflict(title: "x", chord: "y"), rejection = BossKeyRejection(hint: .letterOnly, pressed: nil)
        // Without the master switch nothing exists, whatever else is set.
        #expect(BossKeyRules.rows(for: data(master: false)).isEmpty)
        #expect(BossKeyRules.rows(for: data(master: false, opted: false, failed: true)).isEmpty)
        #expect(BossKeyRules.rows(for: data(master: false, recording: true, rejection: rejection, attempt: .storage, conflict: conflict, failed: true)).isEmpty)
        // The boss-key switch off: the switch, the save failure, a saved chord's clear line.
        #expect(BossKeyRules.rows(for: data(opted: false, shortcut: nil, status: nil)) == [.toggle])
        #expect(BossKeyRules.rows(for: data(opted: false, status: nil)) == [.toggle, .storedClear])
        #expect(BossKeyRules.rows(for: data(opted: false, shortcut: nil, status: nil, failed: true)) == [.toggle, .saveFailed])
        #expect(BossKeyRules.rows(for: data(opted: false, status: nil, recording: true, attempt: .storage, conflict: conflict, failed: true)) == [.toggle, .saveFailed, .storedClear])
        // On, not recording.
        #expect(BossKeyRules.rows(for: data(shortcut: nil, status: .notSet)) == [.toggle, .recorder, .status])
        #expect(BossKeyRules.rows(for: data(status: nil)) == [.toggle, .recorder])
        #expect(BossKeyRules.rows(for: data()) == [.toggle, .recorder, .status])
        #expect(BossKeyRules.rows(for: data(attempt: .inUse("⌥⌘K"), conflict: conflict, failed: true)) == [.toggle, .saveFailed, .recorder, .inAppConflict, .attempt, .status])
        // Recording: the guide, or the refusal instead of it; nothing else under the capsule.
        #expect(BossKeyRules.rows(for: data(status: nil, recording: true)) == [.toggle, .recorder, .recordingGuide])
        #expect(BossKeyRules.rows(for: data(status: nil, recording: true, rejection: rejection, attempt: .storage, conflict: conflict)) == [.toggle, .recorder, .rejection])
    }

    @Test func clearingASavedChordWritesNilAndAnnouncesIt() throws {
        let rig = try rig(optedIn: false)
        try rig.store.setVodFeature(.bossKey, enabled: true)
        try rig.store.setVodBossShortcut(try chord(11, 7))
        try rig.store.setVodFeature(.bossKey, enabled: false)
        #expect(rig.store.value.vodBossShortcut != nil && rig.registry.chord == nil, "off: saved, not registered")
        source { rig.actions.clear() }
        #expect(rig.store.value.vodBossShortcut == nil && rig.attempt.value == nil)
        #expect(rig.announced == [source { FL("已清除老板键") }] && rig.revision.value == 1)
    }

    @Test(.enabled(if: getuid() != 0, "a root user ignores the folder mode, so the write would not fail"))
    func aFailedClearIsShownAndKeepsTheChord() throws {
        let rig = try rig()
        try rig.store.setVodBossShortcut(try chord(11, 7))
        // The folder stops taking new files: the write fails and the back end rolls the registration back.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: rig.dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rig.dir.path) }
        rig.actions.clear()
        #expect(rig.attempt.value == .storage)
        #expect(rig.store.value.vodBossShortcut != nil && rig.registry.chord == rig.store.value.vodBossShortcut)
    }

    @Test func turningTheSwitchOffStopsARecordingAndRegistersNothing() throws {
        let rig = try rig()
        try rig.store.setVodBossShortcut(try chord(11, 7))
        #expect(rig.registry.chord != nil)
        rig.attempt.value = .storage
        rig.actions.setEnabled(false)
        #expect(!rig.store.value.featureOptedIn(.bossKey) && rig.registry.chord == nil && rig.store.value.vodBossShortcut != nil, "off removes the key, not the saved chord")
        #expect(rig.attempt.value == nil && !rig.saveFailed.value)
        rig.actions.setEnabled(true)
        #expect(rig.registry.chord == rig.store.value.vodBossShortcut, "on again: the saved chord is in force")
    }

    @Test(.enabled(if: getuid() != 0, "a root user ignores the folder mode, so the write would not fail"))
    func aFailedSwitchWriteIsReportedAndLeavesTheSwitch() throws {
        let rig = try rig(optedIn: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: rig.dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rig.dir.path) }
        source { rig.actions.setEnabled(true) }
        #expect(rig.saveFailed.value && !rig.store.value.featureOptedIn(.bossKey))
        #expect(rig.announced == [source { FL("无法保存设置，请重试。") }])
    }

    @Test func retryAsksTheRegistryAgainAndCountsTheRevision() throws {
        let rig = try rig()
        let saved = try chord(11, 7)
        rig.registry.conflict = saved
        #expect(throws: VodBossError.shortcutInUse) { try rig.store.setVodBossShortcut(saved) }
        rig.store.value.vodBossShortcut = saved
        try? rig.store.vodBossCommand?.refresh(rig.store.value)
        let live = BossKeyLive.data(store: rig.store, recorder: rig.recorder, attempt: nil, saveFailed: false, commands: { [] }, letter: { _ in nil }, menuItems: { [] })
        #expect(live.status == .inUse)
        rig.registry.conflict = nil
        rig.actions.retry()
        #expect(rig.registry.chord == saved && rig.store.vodBossCommand?.registered == saved && rig.revision.value == 1)
    }

    @Test func thePauseUnregistersOnlyAndTheResumeRestoresTheSavedChord() throws {
        let rig = try rig()
        let saved = try chord(11, 7)
        try rig.store.setVodBossShortcut(saved)
        let keys = BossKeyLive.hotKeys(store: rig.store)
        keys.suspend()
        #expect(rig.registry.chord == nil && rig.store.vodBossCommand?.registered == nil, "the system key is let go")
        #expect(rig.store.value.vodBossShortcut == saved && rig.store.value.featureOptedIn(.bossKey), "the saved preference is not touched")
        keys.suspend()
        #expect(rig.registry.chord == nil, "a second pause is harmless")
        keys.resume()
        #expect(rig.registry.chord == saved && rig.store.vodBossCommand?.registered == saved)
        // A chord that was never registered stays unregistered, and a store with no registry is left alone.
        let bare = FlayerPreferencesStore(fileURL: rig.dir.appendingPathComponent("bare.json"))
        BossKeyLive.hotKeys(store: bare).suspend()
        BossKeyLive.hotKeys(store: bare).resume()
        #expect(bare.vodBossCommand == nil)
    }

    // MARK: Live data

    @Test func theLiveDataNeverShowsAnythingWithoutTheMasterSwitchAndNeverClaimsWithoutARegistry() throws {
        let dir = try ArtworkTestSupport.scratchFolder("boss-key-live")
        let store = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
        let recorder = FlayerKeyRecorder(bindings: FlayerKeyBindings(defaults: TemporaryDefaults.make()))
        func data() -> BossKeySettingsData {
            BossKeyLive.data(store: store, recorder: recorder, attempt: .storage, saveFailed: true, commands: { [] }, letter: { _ in nil }, menuItems: { [] })
        }
        #expect(BossKeyRules.rows(for: data()).isEmpty, "a new install: the master switch is off")
        store.value.vodEnabled = true
        #expect(BossKeyRules.rows(for: data()) == [.toggle, .saveFailed])
        try store.setVodFeature(.bossKey, enabled: true)
        #expect(data().status == .notSet)
        store.value.vodBossShortcut = try chord(11, 7)
        #expect(data().status == nil && data().shortcutText == "⌃⌥⌘B", "no registry (UI tests): the row does not pretend")
        store.value.vodEnabled = false
        #expect(BossKeyRules.rows(for: data()).isEmpty && data().shortcutText == nil)
        #expect(store.value.vodBossShortcut != nil, "turning the master switch off keeps the saved chord")
    }

    // MARK: Texts

    @Test func textsPerRow() {
        source {
            func text(_ row: BossKeyRow, _ data: BossKeySettingsData) -> String? { BossKeyRules.text(for: row, data: data) }
            var data = BossKeySettingsData(masterOn: true, optedIn: true, shortcutText: "⌃⌥⌘B")
            #expect(text(.toggle, data) == "在任何应用里按下快捷键都会立即隐藏 Flayer。只隐藏 Flayer，播放不会暂停。")
            #expect(text(.recorder, data) == nil)
            #expect(text(.saveFailed, data) == "无法保存设置，请重试。")
            #expect(text(.storedClear, data) == "已保存的快捷键 ⌃⌥⌘B 现在不起作用。")
            #expect(text(.recordingGuide, data) == "请按下字母键，并同时按住至少两个修饰键，其中要有 ⌥ 或 ⌃。")
            for (status, expected) in [(BossKeyStatus.notSet, "还没有设置快捷键。"), (.active, "已生效：在任何应用里按 ⌃⌥⌘B 都会隐藏 Flayer。"),
                                       (.inUse, "被其他应用占用：⌃⌥⌘B 现在不起作用。请换一个组合，或退出占用它的应用后点“重试”。"),
                                       (.unavailable, "当前无法注册：⌃⌥⌘B 现在不起作用。可以点“重试”，或换一个组合。")] {
                data.status = status
                #expect(text(.status, data) == expected)
            }
            data.status = nil
            #expect(text(.status, data) == nil)
            data.rejection = BossKeyRejection(hint: .letterOnly, pressed: "1")
            #expect(text(.rejection, data) == "1 不能用：只能用字母键，个别键盘布局下有些字母键也不行。")
            data.rejection = BossKeyRejection(hint: .needsModifiers, pressed: "⌘B")
            #expect(text(.rejection, data) == "⌘B 不能用：至少要按住两个修饰键，其中要有 ⌥ 或 ⌃。")
            data.rejection = BossKeyRejection(hint: .needsModifiers, pressed: nil)
            #expect(text(.rejection, data) == "这个键 不能用：至少要按住两个修饰键，其中要有 ⌥ 或 ⌃。")
            data.rejection = nil
            #expect(text(.rejection, data) == nil)
            for (attempt, expected) in [(BossKeyAttempt.inUse("⌥⌘K"), "⌥⌘K 已被其他应用或系统占用，快捷键没有更改。"), (.unavailable("⌥⌘K"), "当前无法注册 ⌥⌘K，快捷键没有更改。"),
                                        (.invalid("⌘B"), "⌘B 不能用：至少要按住两个修饰键，其中要有 ⌥ 或 ⌃。"), (.storage, "无法保存设置，请重试。"),
                                        (.disabled, "请先打开“全局老板键”。")] {
                data.attempt = attempt
                #expect(text(.attempt, data) == expected)
            }
            data.attempt = nil
            #expect(text(.attempt, data) == nil)
            data.inAppConflict = BossKeyConflict(title: "全屏", chord: "⌃⌘F")
            #expect(text(.inAppConflict, data) == "Flayer 的“全屏”也用 ⌃⌘F；老板键生效时，按它只会隐藏 Flayer。")
        }
    }

    @Test func tonesAndRetry() {
        var data = BossKeySettingsData(masterOn: true, optedIn: true, shortcutText: "x", status: .active)
        #expect(BossKeyRules.tone(of: .status, data: data) == .success && !BossKeyRules.hasRetry(data))
        data.status = .notSet
        #expect(BossKeyRules.tone(of: .status, data: data) == .neutral)
        for status in [BossKeyStatus.inUse, .unavailable] {
            data.status = status
            #expect(BossKeyRules.tone(of: .status, data: data) == .warning && BossKeyRules.hasRetry(data))
        }
        for row in [BossKeyRow.saveFailed, .inAppConflict, .attempt, .rejection] { #expect(BossKeyRules.tone(of: row, data: data) == .warning) }
        for row in [BossKeyRow.toggle, .storedClear, .recorder, .recordingGuide] { #expect(BossKeyRules.tone(of: row, data: data) == .neutral) }
    }

    @Test func attemptMappingCoversEveryBossError() {
        #expect(BossKeyRules.attempt(for: VodBossError.shortcutInUse, shortcutText: "A") == .inUse("A"))
        #expect(BossKeyRules.attempt(for: VodBossError.registrationUnavailable, shortcutText: "A") == .unavailable("A"))
        #expect(BossKeyRules.attempt(for: VodBossError.invalidShortcut, shortcutText: "A") == .invalid("A"))
        #expect(BossKeyRules.attempt(for: VodBossError.storage, shortcutText: "A") == .storage)
        #expect(BossKeyRules.attempt(for: VodBossError.disabled, shortcutText: "A") == .disabled)
        #expect(BossKeyRules.attempt(for: URLError(.badURL), shortcutText: "A") == .storage, "an error that is not the back end's")
        // The invalid case reads as the modifier text, as the spec says.
        source { #expect(BossKeyRules.attemptText(.invalid("⌘B")) == BossKeyRules.rejectionText(BossKeyRejection(hint: .needsModifiers, pressed: "⌘B"))) }
    }

    // MARK: Commit

    @Test func commitFailureKeepsTheOldShortcut() throws {
        let rig = try rig()
        let old = try chord(11, 7), taken = try chord(40, 3)
        try rig.store.setVodBossShortcut(old)
        rig.registry.conflict = taken
        BossKeyLive.commit(taken, store: rig.store, attempt: rig.attempt, revision: rig.revision, letter: { _ in nil }, announce: { _ in })
        #expect(rig.store.value.vodBossShortcut == old)
        #expect(rig.attempt.value == .inUse("⌥⌘K"))
        #expect(BossKeyRules.status(shortcut: rig.store.value.vodBossShortcut, registered: rig.store.vodBossCommand?.registered,
                                    lastError: rig.store.vodBossCommand?.lastError, hasCommand: true) == .active, "the old chord is still in force")
        #expect(rig.registry.chord == old && rig.revision.value == 1)
    }

    @Test func aGoodChordIsSavedRegisteredAndAnnounced() throws {
        let rig = try rig()
        var heard: [String] = []
        let fresh = try chord(40, 3)
        source { BossKeyLive.commit(fresh, store: rig.store, attempt: rig.attempt, revision: rig.revision, letter: { _ in nil }, announce: { heard.append($0) }) }
        #expect(rig.store.value.vodBossShortcut == fresh && rig.registry.chord == fresh && rig.attempt.value == nil)
        #expect(heard == [source { FL("老板键已设为 ⌥⌘K") }])
        // A refusal is announced with the row's own text.
        rig.registry.conflict = try chord(46, 6)
        let refused = try chord(46, 6)
        source { BossKeyLive.commit(refused, store: rig.store, attempt: rig.attempt, revision: rig.revision, letter: { _ in nil }, announce: { heard.append($0) }) }
        #expect(heard.last == source { BossKeyRules.attemptText(.inUse("⌃⌥M")) })
    }

    @Test func aChordRecordedWhileTheSwitchWasTurnedOffIsRefusedAsDisabled() throws {
        let rig = try rig(optedIn: false)
        BossKeyLive.commit(try chord(11, 7), store: rig.store, attempt: rig.attempt, revision: rig.revision, letter: { _ in nil }, announce: { _ in })
        #expect(rig.attempt.value == .disabled && rig.store.value.vodBossShortcut == nil)
    }

    @Test func recordingThroughTheActionsEndsInTheCommit() throws {
        _ = NSApplication.shared
        let rig = try rig()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        let actions = BossKeyLive.actions(store: rig.store, recorder: rig.recorder, window: { window }, attempt: rig.attempt, saveFailed: rig.saveFailed,
                                          revision: rig.revision, letter: { _ in nil }, announce: { _ in })
        actions.toggleRecording()
        #expect(rig.recorder.isRecordingBossKey)
        actions.toggleRecording()
        #expect(!rig.recorder.isRecordingBossKey, "the capsule again cancels")
        actions.toggleRecording()
        let press = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control, .option, .command], timestamp: 0, windowNumber: window.windowNumber,
                                                  context: nil, characters: "b", charactersIgnoringModifiers: "b", isARepeat: false, keyCode: 11))
        #expect(rig.recorder.handle(press, from: window, keyWindow: window) == nil)
        #expect(!rig.recorder.isRecordingBossKey && rig.recorder.installedMonitors == 0)
        #expect(rig.store.value.vodBossShortcut == (try chord(11, 7)) && rig.registry.chord == rig.store.value.vodBossShortcut)
    }

    // MARK: Overlaps

    @Test func inAppConflictPrefersMenuItems() throws {
        let boss = try chord(3, 5)   // ⌃⌘F
        let menu = [BossKeyMenuItem(title: "全屏", key: "f", modifiers: [.control, .command])]
        let commands = [(title: "进入全屏", chord: FlayerKeyChord(key: "f", command: true, control: true))]
        #expect(BossKeyRules.inAppConflict(shortcut: boss, letter: "F", menuItems: menu, commands: commands) == BossKeyConflict(title: "全屏", chord: "⌃⌘F"))
        #expect(BossKeyRules.inAppConflict(shortcut: boss, letter: "F", menuItems: [], commands: commands) == BossKeyConflict(title: "进入全屏", chord: "⌃⌘F"))
        // The modifiers must be the same set.
        let wider = [BossKeyMenuItem(title: "x", key: "f", modifiers: [.control, .command, .shift])]
        let narrower = [BossKeyMenuItem(title: "x", key: "f", modifiers: [.command])]
        #expect(BossKeyRules.inAppConflict(shortcut: boss, letter: "F", menuItems: wider + narrower, commands: []) == nil)
        #expect(BossKeyRules.inAppConflict(shortcut: boss, letter: "F", menuItems: [], commands: [(title: "y", chord: FlayerKeyChord(key: "f", command: true))]) == nil)
        // The key compares without regard to case.
        let upper = [BossKeyMenuItem(title: "上", key: "F", modifiers: [.control, .command])]
        #expect(BossKeyRules.inAppConflict(shortcut: boss, letter: "f", menuItems: upper, commands: []) != nil)
        #expect(BossKeyRules.inAppConflict(shortcut: boss, letter: "G", menuItems: menu, commands: commands) == nil)
        #expect(BossKeyRules.matches(chord: FlayerKeyChord(key: "f", command: true, control: true), shortcut: boss, letter: "F"))
        #expect(!BossKeyRules.matches(chord: FlayerKeyChord(key: "f", command: true), shortcut: boss, letter: "F"))
    }

    @Test func menuConflictFindsNestedItems() {
        let menu = NSMenu()
        let top = NSMenuItem(title: "显示", action: nil, keyEquivalent: "")
        let sub = NSMenu(title: "显示")
        let full = NSMenuItem(title: "全屏…", action: nil, keyEquivalent: "f")
        full.keyEquivalentModifierMask = [.command, .control]
        let hidden = NSMenuItem(title: "隐藏的", action: nil, keyEquivalent: "h")
        hidden.keyEquivalentModifierMask = [.command, .option]
        hidden.isHidden = true
        let plain = NSMenuItem(title: "无键", action: nil, keyEquivalent: "")
        let nested = NSMenuItem(title: "更深", action: nil, keyEquivalent: "")
        let deeper = NSMenu(title: "更深")
        let upper = NSMenuItem(title: "大写", action: nil, keyEquivalent: "P")
        upper.keyEquivalentModifierMask = [.command]
        deeper.addItem(upper)
        nested.submenu = deeper
        for item in [full, hidden, plain, .separator(), nested] { sub.addItem(item) }
        top.submenu = sub
        menu.addItem(top)
        #expect(FlayerKeyMenuConflicts.title(for: FlayerKeyChord(key: "f", command: true, control: true), in: menu) == "全屏", "nested, trailing ellipsis dropped")
        #expect(FlayerKeyMenuConflicts.title(for: FlayerKeyChord(key: "f", option: false, control: true, shift: false), in: menu) == nil, "the modifier set must be equal")
        #expect(FlayerKeyMenuConflicts.title(for: FlayerKeyChord(key: "h", command: true, option: true), in: menu) == nil, "a hidden item does not count")
        #expect(FlayerKeyMenuConflicts.title(for: FlayerKeyChord(key: "p", command: true, shift: true), in: menu) == "大写", "an upper-case key equivalent carries Shift")
        #expect(FlayerKeyMenuConflicts.title(for: FlayerKeyChord(key: "z", command: true), in: menu) == nil)
        #expect(FlayerKeyMenuConflicts.title(for: FlayerKeyChord(key: "f", command: true, control: true), in: nil as NSMenu?) == nil)
    }

    // MARK: Height

    @Test func formHeightAdditionIsZeroWhenMasterOff() {
        let off = BossKeySettingsData(masterOn: false, optedIn: true, shortcutText: "⌃⌥⌘B", status: .active, attempt: .storage, saveFailed: true)
        for width in [CGFloat(0), 400, 520, 860] { #expect(BossKeyRules.formHeightAddition(data: off, paneWidth: width) == 0) }
        #expect(BossKeyRules.formHeightAddition(rows: [], texts: [:], paneWidth: 520) == 0)
        #expect(BossKeyRules.formHeightAddition(data: BossKeySettingsData(masterOn: true, optedIn: false), paneWidth: 0) == 0, "no measured width yet")
    }

    @Test func formHeightGrowsWithWrappedLines() {
        let data = BossKeySettingsData(masterOn: true, optedIn: true, shortcutText: "⌃⌥⌘B", status: .inUse, attempt: .inUse("⌥⌘K"))
        let zh = source { BossKeyRules.formHeightAddition(data: data, paneWidth: 520) }
        let de = inLanguage(.de) { BossKeyRules.formHeightAddition(data: data, paneWidth: 520) }
        let wide = inLanguage(.de) { BossKeyRules.formHeightAddition(data: data, paneWidth: 1200) }
        #expect(de > zh, "German takes more lines than Chinese at the least pane width")
        #expect(de > wide)
        let rows = BossKeyRules.rows(for: data)
        let fixed = InputPaneLayout.captionToggleRowPitch + InputPaneLayout.controlRowPitch + 3 * InputPaneLayout.noteRowPitch
        #expect(rows == [.toggle, .recorder, .attempt, .status])
        #expect(wide >= fixed - InputPaneLayout.noteRowPitch)
    }

    @Test func theStackedFormsAreMeasuredFromTheTextAndTheWidth() {
        let data = BossKeySettingsData(masterOn: true, optedIn: true, shortcutText: "⌃⌥⌘B", status: .unavailable)
        #expect(!source { BossKeyRules.recorderStacks(data: data, paneWidth: 660) })
        #expect(inLanguage(.de) { BossKeyRules.recorderStacks(data: BossKeySettingsData(masterOn: true, optedIn: true, recording: true), paneWidth: 520) },
                "the long recording title does not fit beside the label in German at the least width")
        #expect(source { BossKeyRules.retryStacks(text: BossKeyRules.statusText(.inUse, shortcut: "⌃⌥⌘B"), paneWidth: 520) })
        #expect(!source { BossKeyRules.retryStacks(text: BossKeyRules.statusText(.unavailable, shortcut: "⌃⌥⌘B"), paneWidth: 900) })
        let single = source { BossKeyRules.formHeightAddition(data: data, paneWidth: 900) }
        let stacked = source { BossKeyRules.formHeightAddition(data: data, paneWidth: 420) }
        #expect(stacked > single)
    }

    // MARK: The rows at the least window width

    /// The pane's width in a settings window of 720 pt (the least) in the language in use: the window less its sidebar.
    private func leastPaneWidth() -> CGFloat { 720 - FlayerSettingsSidebarMetrics.current.ideal }

    private func shortcut(_ text: String? = "⌃⌥⌘B", optedIn: Bool = true, status: BossKeyStatus? = nil, recording: Bool = false,
                          rejection: BossKeyRejection? = nil, attempt: BossKeyAttempt? = nil, conflict: BossKeyConflict? = nil,
                          saveFailed: Bool = false) -> BossKeySettingsData {
        BossKeySettingsData(masterOn: true, optedIn: optedIn, shortcutText: text, status: status, recording: recording, rejection: rejection,
                            attempt: attempt, inAppConflict: conflict, saveFailed: saveFailed)
    }

    /// The sentences of the rows of one state, keyed by row.
    private func sentences(of data: BossKeySettingsData) -> [BossKeyRow: String] {
        var texts: [BossKeyRow: String] = [:]
        for row in BossKeyRules.rows(for: data) { if let text = BossKeyRules.text(for: row, data: data) { texts[row] = text } }
        return texts
    }

    /// Every state the render fixtures draw (K-a to K-i), and the recording state without a refusal as well.
    private var fixtureStates: [(name: String, data: BossKeySettingsData)] {
        [("off", shortcut(nil, optedIn: false)),
         ("off, chord saved", shortcut(optedIn: false)),
         ("not set", shortcut(nil, status: .notSet)),
         ("active", shortcut(status: .active)),
         ("recording, refused", shortcut(recording: true, rejection: BossKeyRejection(hint: .needsModifiers, pressed: "⌘B"))),
         ("recording", shortcut(recording: true)),
         ("recording, not set", shortcut(nil, recording: true)),
         ("in use result", shortcut(status: .active, attempt: .inUse("⌥⌘K"))),
         ("in use", shortcut(status: .inUse)),
         ("unavailable", shortcut(status: .unavailable)),
         ("overlap", shortcut("⌃⌘F", status: .active, conflict: BossKeyConflict(title: "全屏", chord: "⌃⌘F"))),  // l10n-ignore
         ("save error", shortcut(nil, optedIn: false, saveFailed: true))]
    }

    /// In every language and every state of the fixtures, at the pane width of a 720 pt window: the form the rules choose for the shortcut
    /// row needs no more than the card's content width, and is the first of the three that does; the retry line and the clear line beside
    /// their buttons can wrap into the width they have; and the height counts the form that is shown. Simplified Chinese keeps one line.
    @Test(arguments: FlayerL10n.Language.allCases)
    func everyRowFitsTheCardAtTheLeastWindowWidth(_ language: FlayerL10n.Language) {
        inLanguage(language) {
            let pane = leastPaneWidth()
            let content = BossKeyRules.contentWidth(paneWidth: pane)
            let pillFont = FlayerFit.nsFont(.cardCaption, emphasized: true)
            let font = FlayerFit.nsFont(.cardCaption)
            for (name, data) in fixtureStates {
                let id = "\(language.rawValue) / \(name)"
                let rows = BossKeyRules.rows(for: data)
                if rows.contains(.recorder) {
                    let form = BossKeyRules.recorderForm(data: data, paneWidth: pane)
                    #expect(BossKeyRules.recorderWidthNeeded(form, data: data) <= content, "\(id): the \(form) form needs more than the \(content) pt of the card")
                    if form != .oneLine { #expect(BossKeyRules.recorderWidthNeeded(.oneLine, data: data) > content, "\(id): one line would have fitted") }
                    if form == .capsuleAlone { #expect(BossKeyRules.recorderWidthNeeded(.stacked, data: data) > content, "\(id): the stacked form would have fitted") }
                    if language == .zhHans { #expect(form == .oneLine, "\(id): the source language keeps its single line") }
                    let extra = BossKeyRules.recorderExtraHeight(form, extraCapsuleLines: form == .capsuleAlone ? BossKeyRules.capsuleExtraLines(data: data, paneWidth: pane) : 0)
                    let texts = sentences(of: data)
                    let retry = rows.contains(.status) && BossKeyRules.hasRetry(data) && BossKeyRules.retryStacks(text: texts[.status] ?? "", paneWidth: pane)
                    #expect(BossKeyRules.formHeightAddition(data: data, paneWidth: pane)
                            == BossKeyRules.formHeightAddition(rows: rows, texts: texts, paneWidth: pane, recorderExtra: extra, retryStacked: retry),
                            "\(id): the height counts the form that is shown")
                }
                if rows.contains(.status), BossKeyRules.hasRetry(data), let text = BossKeyRules.text(for: .status, data: data) {
                    let button = FlayerFit.textWidth(FL("重试"), font: pillFont) + 2 * FlayerMetrics.chipPadding
                    let needed = BossKeyRules.retryStacks(text: text, paneWidth: pane)
                        ? button
                        : FlayerFit.textWidth(text, font: font) + FlayerSpace.xs + 14 + FlayerSpace.sm + button
                    #expect(needed <= content, "\(id): the retry line needs \(needed) pt of \(content)")
                    #expect(FlayerFit.widestUnbreakable(in: text, font: font) + FlayerSpace.xs + 14 <= content, "\(id): a word of the status line is wider than the card")
                }
                if rows.contains(.storedClear), let text = BossKeyRules.text(for: .storedClear, data: data) {
                    let beside = BossKeyRules.storedClearTextWidth(paneWidth: pane)
                    #expect(beside > 0 && FlayerFit.widestUnbreakable(in: text, font: font) <= beside, "\(id): a word of the saved-chord line does not fit beside its button")
                    let lines = FlayerFit.lineCount(text, font: font, width: beside)
                    let counted = BossKeyRules.formHeightAddition(rows: [.storedClear], texts: [.storedClear: text], paneWidth: pane)
                    #expect(counted == InputPaneLayout.noteRowPitch + CGFloat(lines - 1) * InputPaneLayout.lineHeight(font), "\(id): the saved-chord line is counted at the width it has")
                }
            }
        }
    }

    /// The least-width recording state is the one that broke: German and Russian take the third form (label, capsule, clear button), the
    /// source language keeps its single line, and the height grows by exactly the lines of the form that is shown.
    @Test func theRecordingStateTakesTheThirdFormWhereTheCapsuleAndTheClearButtonDoNotFitTogether() {
        let recording = shortcut(recording: true, rejection: BossKeyRejection(hint: .needsModifiers, pressed: "⌘B"))
        for language in [FlayerL10n.Language.de, .ru] {
            inLanguage(language) {
                let pane = leastPaneWidth()
                let content = BossKeyRules.contentWidth(paneWidth: pane)
                #expect(BossKeyRules.recorderWidthNeeded(.stacked, data: recording) > content, "\(language.rawValue): capsule and clear button do not fit side by side")
                #expect(BossKeyRules.recorderForm(data: recording, paneWidth: pane) == .capsuleAlone, "\(language.rawValue)")
                #expect(BossKeyRules.recorderStacks(data: recording, paneWidth: pane))
                #expect(BossKeyRules.capsuleExtraLines(data: recording, paneWidth: pane) == 0, "\(language.rawValue): the capsule fits its own line")
                let rows = BossKeyRules.rows(for: recording)
                let texts = sentences(of: recording)
                func height(_ extra: CGFloat) -> CGFloat { BossKeyRules.formHeightAddition(rows: rows, texts: texts, paneWidth: pane, recorderExtra: extra) }
                let one = height(BossKeyRules.recorderExtraHeight(.oneLine))
                let two = height(BossKeyRules.recorderExtraHeight(.stacked))
                let three = height(BossKeyRules.recorderExtraHeight(.capsuleAlone))
                #expect(two - one == BossKeyRules.stackedLabelExtra, "the label's own line")
                #expect(three - two == FlayerSpace.sm + FlayerMetrics.chipHeight, "the clear button's line")
                #expect(BossKeyRules.formHeightAddition(data: recording, paneWidth: pane) == three, "\(language.rawValue): the height is that of the third form")
            }
        }
        source {
            let pane = leastPaneWidth()
            #expect(BossKeyRules.recorderForm(data: recording, paneWidth: pane) == .oneLine)
            #expect(BossKeyRules.formHeightAddition(data: recording, paneWidth: pane)
                    == BossKeyRules.formHeightAddition(rows: BossKeyRules.rows(for: recording), texts: sentences(of: recording), paneWidth: pane))
        }
    }

    /// A capsule whose text does not fit one line even alone wraps; every line it wraps onto is counted.
    @Test func aCapsuleThatDoesNotFitItsOwnLineWrapsAndTheHeightCountsTheLines() {
        let recording = shortcut(recording: true)
        inLanguage(.de) {
            let pane: CGFloat = 270
            let content = BossKeyRules.contentWidth(paneWidth: pane)
            #expect(BossKeyRules.recorderForm(data: recording, paneWidth: pane) == .capsuleAlone)
            let lines = BossKeyRules.capsuleExtraLines(data: recording, paneWidth: pane)
            #expect(lines >= 1, "the long title does not fit \(content) pt on one line")
            #expect(BossKeyRules.recorderWidthNeeded(.capsuleAlone, data: recording) <= content, "the longest word of the title fits")
            let rows = BossKeyRules.rows(for: recording)
            let texts = sentences(of: recording)
            #expect(BossKeyRules.formHeightAddition(data: recording, paneWidth: pane)
                    == BossKeyRules.formHeightAddition(rows: rows, texts: texts, paneWidth: pane, recorderExtra: BossKeyRules.recorderExtraHeight(.capsuleAlone, extraCapsuleLines: lines)))
            #expect(BossKeyRules.recorderExtraHeight(.capsuleAlone, extraCapsuleLines: lines) - BossKeyRules.recorderExtraHeight(.capsuleAlone)
                    == CGFloat(lines) * InputPaneLayout.lineHeight(FlayerFit.nsFont(.cardCaption, emphasized: true)))
        }
    }

    /// The retry button that falls under its status line adds the gap and its own height to the form, nothing else.
    @Test func aRetryButtonUnderItsLineAddsTheGapAndTheButton() {
        let texts: [BossKeyRow: String] = [.status: "x"]
        let plain = BossKeyRules.formHeightAddition(rows: [.status], texts: texts, paneWidth: 520)
        let stacked = BossKeyRules.formHeightAddition(rows: [.status], texts: texts, paneWidth: 520, retryStacked: true)
        #expect(stacked - plain == BossKeyRules.stackedRetryExtra)
        #expect(BossKeyRules.stackedRetryExtra == FlayerSpace.xs + FlayerMetrics.chipHeight)
    }

    /// Asks a view what width it wants when it is offered `width`, without a window: the layout is run by a hosting view.
    private struct OfferedWidthProbe: Layout {
        let width: CGFloat
        let measured: @Sendable (CGSize) -> Void

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            guard let subview = subviews.first else { return .zero }
            measured(subview.sizeThatFits(ProposedViewSize(width: width, height: nil)))
            return subview.sizeThatFits(proposal)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        }
    }

    private final class SizeBox: @unchecked Sendable { var size: CGSize = .zero }

    private func sizeOffered(_ width: CGFloat, to data: BossKeySettingsData) -> CGSize {
        _ = NSApplication.shared
        let box = SizeBox()
        let host = NSHostingView(rootView: AnyView(OfferedWidthProbe(width: width, measured: { box.size = $0 }) { BossKeyRecorderRow(data: data) }))
        host.frame = NSRect(x: 0, y: 0, width: width, height: 300)
        _ = host.fittingSize
        return box.size
    }

    /// The row as drawn, not only as measured: offered the card's content width at the least window width it asks for no more, in every
    /// language and every state that has a shortcut row (the German and Russian recording states did).
    @Test(arguments: FlayerL10n.Language.allCases)
    func theShortcutRowDrawnAtTheLeastWindowWidthIsNotWiderThanTheCard(_ language: FlayerL10n.Language) {
        inLanguage(language) {
            let content = BossKeyRules.contentWidth(paneWidth: leastPaneWidth())
            for (name, data) in fixtureStates where BossKeyRules.rows(for: data).contains(.recorder) {
                let size = sizeOffered(content, to: data)
                #expect(size.height > 20, "\(language.rawValue) / \(name): the row was measured (\(size))")
                #expect(size.width <= content + 0.5, "\(language.rawValue) / \(name): the row asks for \(size.width) pt of \(content)")
            }
        }
    }

    private func sizeOffered(_ width: CGFloat, toView view: AnyView) -> CGSize {
        _ = NSApplication.shared
        let box = SizeBox()
        let host = NSHostingView(rootView: AnyView(OfferedWidthProbe(width: width, measured: { box.size = $0 }) { view }))
        host.frame = NSRect(x: 0, y: 0, width: width, height: 300)
        _ = host.fittingSize
        return box.size
    }

    /// The keyboard pane's own toolbar (search field, filter, count and the two reset buttons) as drawn: offered what the pane gives it at the
    /// least window width it asks for no more, in every language. Spanish used to push the pane wider than the window with its long reset
    /// button next to the count, even with the boss key off.
    @Test(arguments: FlayerL10n.Language.allCases)
    func theToolbarDrawnAtTheLeastWindowWidthIsNotWiderThanThePane(_ language: FlayerL10n.Language) {
        inLanguage(language) {
            let offered = leastPaneWidth() - 2 * FlayerMetrics.settingsCardInset
            for count in [0, 12, 128] {
                let toolbar = InputPaneToolbar(query: .constant(""), onlyBound: .constant(false), customCount: count, restoreKeysEnabled: true,
                                               onRestoreAll: {}, onRestoreKeys: {})
                let size = sizeOffered(offered, toView: AnyView(toolbar))
                #expect(size.height > 20, "\(language.rawValue) / \(count): the toolbar was measured (\(size))")
                #expect(size.width <= offered + 0.5, "\(language.rawValue) / \(count): the toolbar asks for \(size.width) pt of \(offered)")
            }
        }
    }

    /// The pictures that show the forms the 720 pt pictures of the first fixtures could not.
    @Test func theNarrowFormsHavePicturesOfTheirOwn() {
        let names = FlayerRenderSurfaces.all.map(\.name)
        for name in ["settings-input-boss-recording-720", "settings-input-boss-recording-de-800", "settings-input-boss-off-stored-720", "settings-input-boss-unavailable-720"] {
            #expect(names.contains(name), "missing surface \(name)")
        }
    }

    // MARK: Search and texts

    @Test func theSettingsSearchFindsTheKeyboardPaneByTheBossKeyWordsAndTheNotes() {
        #expect(FlayerSettingsPane.matching("老板键").contains(.input))
        #expect(FlayerSettingsPane.matching("boss").contains(.input))
        #expect(FlayerSettingsPane.matching("VoiceOver 交给").contains(.input), "a word of the note behind the info button")
        #expect(SettingsHelpText.texts(for: .input) == BossKeyRules.helpTexts && BossKeyRules.helpTexts.count == 2)
        for pane in FlayerSettingsPane.allCases where pane != .input { #expect(!SettingsHelpText.texts(for: pane).contains(BossKeyRules.helpTexts[0])) }
    }

    @Test func everyNewTextHasATranslationInEveryLanguage() {
        let samples = ["全局老板键", "快捷键", "还没有设置快捷键。", "已生效：在任何应用里按 %@ 都会隐藏 Flayer。", "这个键", "清除老板键", "正在录制", "录制新的组合键",
                       "无法保存设置，请重试。", "%@ 也是菜单“%@”的快捷键。菜单优先，这条命令按它不会执行。"]
        for language in FlayerL10n.Language.allCases where language != .zhHans {
            for key in samples {
                let translated = FlayerL10n.translation(of: key, in: language)
                #expect(translated != nil && translated != key, "\(language.rawValue): \(key)")
            }
        }
    }

    @Test func theRenderSurfacesOfThisGroupAreRegisteredOnceEach() {
        let names = FlayerRenderSurfaces.all.map(\.name)
        #expect(Set(names).count == names.count)
        #expect(FlayerRenderExpected.keys.count == 11)
        for name in FlayerRenderExpected.keys { #expect(names.contains(name), "missing surface \(name)") }
        #expect(FlayerRenderExpected.keysPolish1.count == 5)
        #expect(Set(FlayerRenderExpected.keysPolish1).count == 5)
        for name in FlayerRenderExpected.keysPolish1 { #expect(names.contains(name), "missing surface \(name)") }
    }

    /// The height the rows view really takes when drawn at `width` (0 when it draws nothing).
    private func drawnHeight(_ data: BossKeySettingsData, width: CGFloat = 600) -> CGFloat {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: AnyView(VStack(alignment: .leading, spacing: 0) { BossKeySettingsRows(data: data) }.frame(width: width)))
        host.frame = NSRect(x: 0, y: 0, width: width, height: 1200)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    /// The rows view draws what its fixture carries and nothing else: the shared preferences of this process (master switch off, no
    /// registry, nothing saved) do not decide what it draws.
    @Test func theRowsViewDrawsItsFixtureWhateverTheSharedPreferencesSay() {
        let preferences = FlayerPreferencesStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("boss-rows-" + UUID().uuidString + ".json"))
        #expect(!preferences.value.vodEnabled && preferences.vodBossCommand == nil)
        FlayerPreferencesStore.$scopedStore.withValue(preferences) {
            let fixture = BossKeySettingsFixture(data: BossKeySettingsData(masterOn: true, optedIn: true, shortcutText: "⌃⌥⌘B", status: .active))
            #expect(BossKeyRules.rows(for: fixture.data) == [.toggle, .recorder, .status])
            let switchOnly = drawnHeight(BossKeySettingsData(masterOn: true, optedIn: false))
            #expect(switchOnly > 20 && drawnHeight(fixture.data) > switchOnly + 20,
                    "the three rows of the fixture are drawn although the shared store has the master switch off: \(drawnHeight(fixture.data)) against \(switchOnly)")
            #expect(drawnHeight(BossKeySettingsFixture().data) < 1, "an empty fixture draws nothing")
        }
        #expect(!preferences.value.vodEnabled && preferences.vodBossCommand == nil, "drawing the fixture changed nothing")
    }

    // MARK: Switches, rejections, fixtures

    enum SwitchOff: CaseIterable { case master, bossKey }

    /// Each switch the entry depends on, turned off in turn: the entry is absent (not disabled), nothing is registered, nothing fires.
    @Test(arguments: SwitchOff.allCases)
    func everySwitchTheEntryDependsOnRemovesIt(_ off: SwitchOff) throws {
        let rig = try rig()
        try rig.store.setVodBossShortcut(try chord(11, 7))
        func data() -> BossKeySettingsData {
            BossKeyLive.data(store: rig.store, recorder: rig.recorder, attempt: .storage, saveFailed: false, commands: { [] }, letter: { _ in nil }, menuItems: { [] })
        }
        #expect(rig.registry.chord != nil && rig.registry.action != nil && BossKeyRules.rows(for: data()).contains(.recorder), "both on: the entry exists")
        switch off {
        case .master: rig.store.value.vodEnabled = false
        case .bossKey: try rig.store.setVodFeature(.bossKey, enabled: false)
        }
        try rig.store.vodBossCommand?.refresh(rig.store.value)
        #expect(!rig.store.value.allowsVod(.bossKey))
        #expect(rig.registry.chord == nil && rig.registry.action == nil, "no system key and no action once a switch is off: \(off)")
        let rows = BossKeyRules.rows(for: data())
        switch off {
        case .master:
            #expect(rows.isEmpty, "the master switch off: nothing at all")
            #expect(BossKeyRules.formHeightAddition(data: data(), paneWidth: 860) == 0, "and no extra height")
        case .bossKey:
            #expect(rows == [.toggle, .storedClear], "only the switch itself stays, so that it can be turned on again")
            #expect(!rows.contains(.recorder) && !rows.contains(.status))
        }
        // The view the pane embeds, given what the live path reads, draws no recorder row and no status row: the master switch off draws nothing
        // at all, the boss key's own switch off draws its switch row (and the clear row) only.
        let on = BossKeySettingsData(masterOn: true, optedIn: true, shortcutText: "⌃⌥⌘B", status: .active)
        let drawn = drawnHeight(data())
        switch off {
        case .master: #expect(drawn < 1, "nothing is drawn: \(drawn)")
        case .bossKey: #expect(drawn > 20 && drawn < drawnHeight(on), "only the switch row is drawn: \(drawn) against \(drawnHeight(on))")
        }
        // The same switches through the fixture path of the pane: its data carries them too.
        let fixture = BossKeySettingsData(masterOn: off != .master, optedIn: off != .bossKey, shortcutText: "⌃⌥⌘B", status: .active)
        #expect(BossKeyRules.rows(for: fixture).contains(.recorder) == false)
        #expect(drawnHeight(fixture) < drawnHeight(on))
    }

    /// Every refusal while recording is announced with the text of the rejection row, also the same one twice in a row.
    @Test func everyRefusedPressWhileRecordingIsAnnounced() throws {
        _ = NSApplication.shared
        let rig = try rig()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        let actions = BossKeyLive.actions(store: rig.store, recorder: rig.recorder, window: { window }, attempt: rig.attempt, saveFailed: rig.saveFailed,
                                          revision: rig.revision, letter: { _ in nil }, announce: { [announcements = rig.announcements] in announcements.value.append($0) })
        source { actions.toggleRecording() }
        #expect(rig.recorder.isRecordingBossKey)
        let bare = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0, windowNumber: window.windowNumber,
                                                 context: nil, characters: "b", charactersIgnoringModifiers: "b", isARepeat: false, keyCode: 11))
        source {
            #expect(rig.recorder.handle(bare, from: window, keyWindow: window) == nil)
            let first = rig.recorder.bossKeyRejection.map(BossKeyRules.rejectionText)
            #expect(first != nil && rig.announced == [first].compactMap { $0 })
            #expect(rig.recorder.handle(bare, from: window, keyWindow: window) == nil)
            #expect(rig.announced.count == 2 && rig.announced[0] == rig.announced[1], "the same refusal again is announced again")
        }
        #expect(rig.recorder.isRecordingBossKey, "the recording goes on")
        rig.recorder.stop()
    }

    /// Spec 4.2: after a recording ends the focus stays where it was (on the recording capsule). The recorder never moves the first
    /// responder of a control that is not a text field, whichever way the recording ends.
    @Test func endingARecordingLeavesTheFocusWhereItWas() throws {
        _ = NSApplication.shared
        let rig = try rig()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        let capsule = NSButton(frame: NSRect(x: 10, y: 10, width: 120, height: 26))
        window.contentView?.addSubview(capsule)
        #expect(window.makeFirstResponder(capsule))
        let valid = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control, .option, .command], timestamp: 0,
                                                  windowNumber: window.windowNumber, context: nil, characters: "b", charactersIgnoringModifiers: "b",
                                                  isARepeat: false, keyCode: 11))
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                   context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        for ending in [valid, escape] {
            var saved: [VodBossShortcut] = []
            rig.recorder.startBossKey(in: window, commit: { saved.append($0) })
            #expect(rig.recorder.isRecordingBossKey)
            #expect(window.firstResponder === capsule, "starting does not move the focus")
            #expect(rig.recorder.handle(ending, from: window, keyWindow: window) == nil)
            #expect(!rig.recorder.isRecordingBossKey)
            #expect(window.firstResponder === capsule, "the recording ended (\(saved.isEmpty ? "Esc" : "a chord")) and the capsule still has the focus")
        }
    }

    /// The boss-key fixtures of the render surfaces draw from values only: building and laying them out creates no 影视 store, no cinema
    /// service and no offline controller.
    @Test func theBossKeyFixturesCreateNoBackendObject() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-boss-fixtures-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: work)
        let inMemory = FlayerInMemoryDefaults()
        try FlayerUITestEnvironment.$renderRoot.withValue(root) {
            try FlayerUITestEnvironment.$renderDefaults.withValue(inMemory) {
                let preferences = FlayerPreferencesStore(fileURL: FlayerPreferencesStore.fileURL)
                try FlayerPreferencesStore.$scopedStore.withValue(preferences) {
                    let fixture = try FlayerRenderFixture(work: work)
                    defer { fixture.library.close() }
                    for name in FlayerRenderExpected.keys + FlayerRenderExpected.keysPolish1 {
                        let surface = try #require(FlayerRenderSurfaces.all.first { $0.name == name }, "\(name)")
                        let env = FlayerRenderEnv(fixture: fixture, options: FlayerRenderOptions(), appearance: .light, frame: nil, size: surface.size)
                        let built = try surface.build(env)
                        built.view.frame = NSRect(origin: .zero, size: built.size ?? surface.size)
                        built.view.layoutSubtreeIfNeeded()
                        let session = try fixture.homeFixture().session
                        #expect(!session.hasVodLoaded, "\(name): no 影视 store")
                        #expect(!session.hasCinemaLoaded, "\(name): no cinema service")
                        #expect(session.offlineIfLoaded == nil, "\(name): no offline controller")
                        #expect(!fixture.session.hasVodLoaded && !fixture.session.hasCinemaLoaded && fixture.session.offlineIfLoaded == nil, "\(name): the main session neither")
                    }
                }
            }
        }
    }

    @Test func inputSettingsPaneDoesNotRefreshMainMenuSubmenusDuringBody() throws {
        _ = NSApplication.shared
        final class MenuSpy: NSObject, NSMenuDelegate {
            var refreshCount = 0
            func menuNeedsUpdate(_ menu: NSMenu) { refreshCount += 1 }
        }
        let spy = MenuSpy()
        let testMenu = NSMenu(title: "Main")
        testMenu.delegate = spy
        let sub = NSMenu(title: "Playback")
        sub.delegate = spy
        let subItem = NSMenuItem(title: "Playback", action: nil, keyEquivalent: "")
        subItem.submenu = sub
        testMenu.addItem(subItem)

        let previousMenu = NSApp.mainMenu
        NSApp.mainMenu = testMenu
        defer { NSApp.mainMenu = previousMenu }

        let rig = try rig()
        try rig.store.setVodBossShortcut(try chord(11, 7))
        let folder = try ArtworkTestSupport.scratchFolder("boss-key-pane-body")
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                             library: library)
        let session = FlayerSession(controller: controller)
        rig.store.attach(to: session)

        FlayerPreferencesStore.$scopedStore.withValue(rig.store) {
            let host = NSHostingView(rootView: InputSettingsPane(session: session)
                .frame(width: 680, height: 640)
                .flayerTextScaleRoot()
                .flayerHostedRoot())
            host.frame = NSRect(origin: .zero, size: CGSize(width: 680, height: 640))
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                _ = RunLoop.main.run(mode: .default, before: .distantPast)
            }
            // Initial onAppear refreshes the cached menu items; subsequent body evaluations must not call refreshSubmenus.
            spy.refreshCount = 0
            session.ui.options.trackpadGestures.toggle()
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                _ = RunLoop.main.run(mode: .default, before: .distantPast)
            }
            #expect(spy.refreshCount == 0, "InputSettingsPane.body must read cached menu items instead of calling refreshSubmenus (got \(spy.refreshCount))")
        }
    }
}
