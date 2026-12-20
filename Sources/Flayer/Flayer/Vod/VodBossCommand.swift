import AppKit
import Carbon
import Foundation

/// Virtual key codes for ANSI letters; registration requires a deliberate multi-modifier chord.
struct VodBossShortcut: Codable, Equatable, Sendable {
  static let command: UInt8 = 1, option: UInt8 = 2, control: UInt8 = 4, shift: UInt8 = 8
  let keyCode: UInt32, modifiers: UInt8
  init(keyCode: UInt32, modifiers: UInt8) throws {
    let letters: Set<UInt32> = [
      0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 11, 12, 13, 14, 15, 16, 17, 31, 32, 34, 35, 37, 38, 40, 45, 46,
    ]
    guard letters.contains(keyCode), modifiers & 0xf == modifiers, modifiers.nonzeroBitCount >= 2,
      modifiers & (Self.option | Self.control) != 0
    else { throw VodBossError.invalidShortcut }
    self.keyCode = keyCode
    self.modifiers = modifiers
  }
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(
      keyCode: c.decode(UInt32.self, forKey: .keyCode),
      modifiers: c.decode(UInt8.self, forKey: .modifiers))
  }
}
enum VodBossError: Error, Equatable {
  case disabled, invalidShortcut, shortcutInUse, registrationUnavailable, storage
}
@MainActor protocol VodBossRegistering: AnyObject {
  func register(_ chord: VodBossShortcut, pressed: @escaping @MainActor () -> Void) throws
  func unregister()
}
/// Single carbon hotkey, not an NSEvent keyboard monitor. No key logger, Accessibility or Input
/// Monitoring prompt; the existing ordinary macOS Hide (⌘H) is untouched.
@MainActor final class VodSystemBossRegister: VodBossRegistering {
  private var hotkey: EventHotKeyRef?, handler: EventHandlerRef?
  private var action: (@MainActor () -> Void)?
  private var serial: UInt32 = 0
  private static let signature: UInt32 = 0x4656_4F44  // FVOD
  func register(_ chord: VodBossShortcut, pressed: @escaping @MainActor () -> Void) throws {
    unregister()
    guard let target = GetApplicationEventTarget() else {
      throw VodBossError.registrationUnavailable
    }
    var kind = EventTypeSpec(
      eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    let status = InstallEventHandler(
      target,
      { _, event, ctx in
        guard let event, let ctx else { return OSStatus(eventNotHandledErr) }
        var key = EventHotKeyID(signature: 0, id: 0)
        let read = GetEventParameter(
          event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
          MemoryLayout<EventHotKeyID>.size, nil, &key)
        guard read == noErr, Thread.isMainThread else { return OSStatus(eventNotHandledErr) }
        let owner = Unmanaged<VodSystemBossRegister>.fromOpaque(ctx).takeUnretainedValue()
        return MainActor.assumeIsolated {
          guard key.signature == VodSystemBossRegister.signature, key.id == owner.serial,
            let action = owner.action
          else { return OSStatus(eventNotHandledErr) }
          action()
          return noErr
        }
      }, 1, &kind, Unmanaged.passUnretained(self).toOpaque(), &handler)
    guard status == noErr else {
      unregister()
      throw VodBossError.registrationUnavailable
    }
    var mask: UInt32 = 0
    for (bit, carbon) in [
      (VodBossShortcut.command, cmdKey), (.init(2), optionKey), (.init(4), controlKey),
      (.init(8), shiftKey),
    ] where chord.modifiers & bit != 0 { mask |= UInt32(carbon) }
    serial &+= 1
    let rc = RegisterEventHotKey(
      chord.keyCode, mask, EventHotKeyID(signature: Self.signature, id: serial), target,
      UInt32(kEventHotKeyExclusive), &hotkey)
    guard rc == noErr else {
      unregister()
      throw rc == OSStatus(eventHotKeyExistsErr)
        ? VodBossError.shortcutInUse : VodBossError.registrationUnavailable
    }
    action = pressed
  }
  func unregister() {
    action = nil
    if let hotkey {
      UnregisterEventHotKey(hotkey)
      self.hotkey = nil
    }
    if let handler {
      RemoveEventHandler(handler)
      self.handler = nil
    }
  }
  deinit {
    if let hotkey { UnregisterEventHotKey(hotkey) }
    if let handler { RemoveEventHandler(handler) }
  }
}
@MainActor final class VodBossCommand {
  private let registry: any VodBossRegistering
  private let preferences: @MainActor () -> FlayerPreferences?
  private let hide: @MainActor () -> Void
  private(set) var registered: VodBossShortcut?
  private var generation: UInt64 = 0
  private(set) var lastError: VodBossError?
  init(
    registry: any VodBossRegistering, preferences: @escaping @MainActor () -> FlayerPreferences?,
    hide: @escaping @MainActor () -> Void
  ) {
    self.registry = registry
    self.preferences = preferences
    self.hide = hide
  }
  func refresh(_ p: FlayerPreferences) throws {
    let expected = p.allowsVod(.bossKey) ? p.vodBossShortcut : nil
    guard expected != registered else {
      if expected == nil { lastError = nil }
      return
    }
    generation &+= 1
    let generation = self.generation
    registry.unregister()
    registered = nil
    lastError = nil
    guard let expected else { return }
    do {
      try registry.register(expected) { [weak self] in
        guard let self, self.generation == generation, self.registered == expected,
          let current = self.preferences(),
          current.allowsVod(.bossKey), current.vodBossShortcut == expected
        else { return }
        self.hide()
      }
      registered = expected
    } catch {
      let failure = (error as? VodBossError) ?? .registrationUnavailable
      lastError = failure
      throw failure
    }
  }
}
extension FlayerPreferencesStore {
  func setVodBossShortcut(_ chord: VodBossShortcut?) throws {
    guard chord == nil || value.allowsVod(.bossKey) else { throw VodBossError.disabled }
    var next = value
    next.vodBossShortcut = chord
    do { try vodBossCommand?.refresh(next) } catch {
      try? vodBossCommand?.refresh(value)
      throw error
    }
    do { try commitVodSupply(next) } catch {
      try? vodBossCommand?.refresh(value)
      throw VodBossError.storage
    }
  }
}
