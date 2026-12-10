import Foundation
import Carbon.HIToolbox

struct Hotkey: Hashable {
    let key: Int
    let modifiers: Int
    let label: String

    static func == (lhs: Hotkey, rhs: Hotkey) -> Bool {
        lhs.key == rhs.key && lhs.modifiers == rhs.modifiers
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(key)
        hasher.combine(modifiers)
    }
}

/// Parses a hotkey like "ctrl+opt+space" into a Carbon key code, modifiers and a display label.
func parseHotkey(_ spec: String) -> Hotkey? {
    let letters: [Int] = [kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F, kVK_ANSI_G, kVK_ANSI_H,
                          kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L, kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P,
                          kVK_ANSI_Q, kVK_ANSI_R, kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X,
                          kVK_ANSI_Y, kVK_ANSI_Z]
    let digits: [Int] = [kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7,
                         kVK_ANSI_8, kVK_ANSI_9]
    let fkeys: [Int] = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12]
    var keys: [String: Int] = ["space": kVK_Space, "return": kVK_Return, "tab": kVK_Tab, "esc": kVK_Escape]
    for (i, c) in "abcdefghijklmnopqrstuvwxyz".enumerated() { keys[String(c)] = letters[i] }
    for i in 0..<10 { keys[String(i)] = digits[i] }
    for i in 0..<12 { keys["f\(i + 1)"] = fkeys[i] }
    let modifierKeys: [String: Int] = ["ctrl": controlKey, "control": controlKey, "opt": optionKey, "option": optionKey,
                                      "alt": optionKey, "shift": shiftKey, "cmd": cmdKey, "command": cmdKey]
    var parts = spec.lowercased().split(separator: "+", omittingEmptySubsequences: false)
        .map { $0.trimmingCharacters(in: .whitespaces) }
    guard let last = parts.popLast(), let key = keys[last] else { return nil }
    var modifiers = 0
    for part in parts {
        guard let flag = modifierKeys[part] else { return nil }
        modifiers |= flag
    }
    let symbols = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
    let label = symbols.filter { modifiers & $0.0 != 0 }.map(\.1).joined() + (last.count == 1 ? last.uppercased() : last.capitalized)
    return Hotkey(key: key, modifiers: modifiers, label: label)
}

func knownSystemHotkeys(from entries: [[String: Any]]) -> [Hotkey] {
    entries.compactMap { entry in
        guard (entry[kHISymbolicHotKeyEnabled] as? NSNumber)?.boolValue == true,
              let code = entry[kHISymbolicHotKeyCode] as? NSNumber,
              let modifiers = entry[kHISymbolicHotKeyModifiers] as? NSNumber else { return nil }
        return Hotkey(key: code.intValue, modifiers: modifiers.intValue, label: "")
    }
}

/// Carbon reports modifiers in the same representation as RegisterEventHotKey, unlike defaults' Cocoa flags.
func systemHotkeys() -> [Hotkey]? {
    var array: Unmanaged<CFArray>?
    guard CopySymbolicHotKeys(&array) == noErr, let entries = array?.takeRetainedValue() as? [[String: Any]] else { return nil }
    return knownSystemHotkeys(from: entries)
}

func validatedHotkeys(_ specs: [String], systemKeys: [Hotkey]?) throws -> [Hotkey] {
    let keys = try specs.map { spec in
        guard let key = parseHotkey(spec), key.modifiers != 0 else {
            throw DictationError("Invalid shortcut ‘\(spec)’. Use ctrl, opt, shift or cmd plus a key, e.g. ctrl+cmd+d.")
        }
        return key
    }
    guard Set(keys).count == keys.count else { throw DictationError("The two shortcuts must be different.") }
    if let conflict = keys.first(where: { systemKeys?.contains($0) == true }) {
        throw DictationError("\(conflict.label) is assigned to an enabled macOS shortcut. Choose another combination, or change it in System Settings → Keyboard → Keyboard Shortcuts.")
    }
    return keys
}

/// Owns the two Carbon registrations. A failed edit leaves preferences unchanged and attempts to restore both keys.
final class HotkeyBindings {
    private(set) var keys: [Hotkey]
    private(set) var registrationErrors: [String] = []
    private var references: [EventHotKeyRef?] = []
    private let register: (Hotkey, UInt32) -> (OSStatus, EventHotKeyRef?)
    private let unregister: (EventHotKeyRef) -> Void
    var active: [Bool] { references.map { $0 != nil } }

    init(keys: [Hotkey], register: @escaping (Hotkey, UInt32) -> (OSStatus, EventHotKeyRef?) = HotkeyBindings.register,
         unregister: @escaping (EventHotKeyRef) -> Void = { _ = UnregisterEventHotKey($0) }) {
        self.keys = keys
        self.register = register
        self.unregister = unregister
    }

    private static func register(_ key: Hotkey, _ id: UInt32) -> (OSStatus, EventHotKeyRef?) {
        var ref: EventHotKeyRef?
        let result = RegisterEventHotKey(UInt32(key.key), UInt32(key.modifiers),
                                        EventHotKeyID(signature: OSType(0x4344_4354), id: id),
                                        GetApplicationEventTarget(), 0, &ref)
        return (result, ref)
    }

    func install() {
        references.compactMap { $0 }.forEach(unregister)
        references = []
        registrationErrors = []
        for (i, key) in keys.enumerated() {
            let (result, ref) = register(key, UInt32(i + 1))
            references.append(result == noErr ? ref : nil)
            if result != noErr || ref == nil {
                registrationErrors.append("\(key.label) could not be registered (error \(result)); another app may be using it.")
            }
        }
    }

    func update(to desired: [Hotkey]) -> String? {
        if desired == keys && registrationErrors.isEmpty { return nil }
        let previous = keys
        keys = desired
        install()
        guard !registrationErrors.isEmpty else { return nil }
        let failure = registrationErrors.joined(separator: "\n")
        keys = previous
        install()
        if !registrationErrors.isEmpty {
            return failure + "\nCould not restore all previous shortcuts:\n" + registrationErrors.joined(separator: "\n")
        }
        return failure + "\nPrevious shortcuts restored. Settings were not saved."
    }
}
