import XCTest
import Carbon.HIToolbox
@testable import cohere_dictate

final class HotkeysTests: XCTestCase {
    func testParserNormalizesAliasesOrderAndWhitespace() throws {
        let key = try XCTUnwrap(parseHotkey(" Shift + COMMAND + Alt + Control + d "))
        XCTAssertEqual(key, parseHotkey("ctrl+opt+shift+cmd+d"))
        XCTAssertEqual(key.key, kVK_ANSI_D)
        XCTAssertEqual(key.label, "⌃⌥⇧⌘D")
        XCTAssertEqual(parseHotkey("ctrl+f5")?.key, kVK_F5)
        XCTAssertEqual(parseHotkey("Alt + Space")?.label, "⌥Space")
    }

    func testParserRejectsMalformedSpecs() {
        for spec in ["", "hyper+x", "cmd+", "+d", "cmd++d", "cmd+d+", "cmd+f13", "cmd+unknown"] {
            XCTAssertNil(parseHotkey(spec), spec)
        }
    }

    func testSettingsRequireModifiersAndDistinctBindings() throws {
        XCTAssertThrowsError(try validatedHotkeys(["d", "ctrl+shift+d"], systemKeys: []))
        XCTAssertThrowsError(try validatedHotkeys(["cmd+d", "command+d"], systemKeys: []))
        XCTAssertThrowsError(try validatedHotkeys(["cmd+d", "invalid"], systemKeys: []))
        XCTAssertEqual(try validatedHotkeys(["ctrl+cmd+d", "ctrl+cmd+shift+d"], systemKeys: []).count, 2)
    }

    func testOnlyEnabledSystemBindingsConflict() throws {
        let entries: [[String: Any]] = [
            [kHISymbolicHotKeyEnabled: true, kHISymbolicHotKeyCode: kVK_Space,
             kHISymbolicHotKeyModifiers: controlKey | optionKey],
            [kHISymbolicHotKeyEnabled: false, kHISymbolicHotKeyCode: kVK_ANSI_D,
             kHISymbolicHotKeyModifiers: cmdKey],
            [kHISymbolicHotKeyEnabled: true],
        ]
        let systemKeys = knownSystemHotkeys(from: entries)
        XCTAssertEqual(systemKeys.count, 1)
        XCTAssertThrowsError(try validatedHotkeys(["ctrl+opt+space", "cmd+shift+d"], systemKeys: systemKeys))
        XCTAssertNoThrow(try validatedHotkeys(["cmd+d", "cmd+shift+d"], systemKeys: systemKeys))
        XCTAssertNoThrow(try validatedHotkeys(["cmd+d", "cmd+shift+d"], systemKeys: nil))
    }

    func testReplacingAndSwappingBindings() throws {
        let registry = FakeRegistry()
        let original = try keys("ctrl+cmd+d", "ctrl+cmd+shift+d")
        let bindings = HotkeyBindings(keys: original, register: registry.register, unregister: registry.unregister)
        bindings.install()
        XCTAssertTrue(bindings.registrationErrors.isEmpty)
        XCTAssertNil(bindings.update(to: original.reversed()))
        XCTAssertEqual(bindings.keys, original.reversed())
        XCTAssertEqual(registry.active.count, 2)
        XCTAssertEqual(Set(registry.active.values.map(\.id)), Set([1, 2]))
    }

    func testUnchangedBindingsDoNotReregister() throws {
        let registry = FakeRegistry()
        let original = try keys("ctrl+cmd+d", "ctrl+cmd+shift+d")
        let bindings = HotkeyBindings(keys: original, register: registry.register, unregister: registry.unregister)
        bindings.install()
        XCTAssertNil(bindings.update(to: original))
        XCTAssertEqual(registry.attempts, 2)
        XCTAssertEqual(registry.active.count, 2)
    }

    func testFailedReplacementRestoresOldBindingsAndRemovesPartialRegistration() throws {
        let registry = FakeRegistry()
        let original = try keys("ctrl+cmd+d", "ctrl+cmd+shift+d")
        let bindings = HotkeyBindings(keys: original, register: registry.register, unregister: registry.unregister)
        bindings.install()
        registry.failOnAttempts = [4]
        let error = bindings.update(to: try keys("ctrl+cmd+k", "ctrl+cmd+shift+k"))
        XCTAssertNotNil(error)
        XCTAssertEqual(bindings.keys, original)
        XCTAssertTrue(bindings.registrationErrors.isEmpty)
        XCTAssertEqual(Set(registry.active.values.map(\.key)), Set(original))
    }

    func testRollbackFailureIsReportedAndActiveStateIsAccurate() throws {
        let registry = FakeRegistry()
        let original = try keys("ctrl+cmd+d", "ctrl+cmd+shift+d")
        let bindings = HotkeyBindings(keys: original, register: registry.register, unregister: registry.unregister)
        bindings.install()
        registry.failOnAttempts = [4, 6]
        let error = bindings.update(to: try keys("ctrl+cmd+k", "ctrl+cmd+shift+k"))
        XCTAssertTrue(error?.contains("restore") == true)
        XCTAssertEqual(bindings.keys, original)
        XCTAssertEqual(bindings.registrationErrors.count, 1)
        XCTAssertEqual(bindings.active, [true, false])
        XCTAssertEqual(registry.active.count, 1)
    }

    func testStartupRegistrationFailureDoesNotHideOtherBinding() throws {
        let registry = FakeRegistry()
        registry.failOnAttempts = [1]
        let bindings = HotkeyBindings(keys: try keys("ctrl+cmd+d", "ctrl+cmd+shift+d"),
                                     register: registry.register, unregister: registry.unregister)
        bindings.install()
        XCTAssertEqual(bindings.active, [false, true])
        XCTAssertEqual(bindings.registrationErrors.count, 1)
    }

    private func keys(_ first: String, _ second: String) throws -> [Hotkey] {
        try [XCTUnwrap(parseHotkey(first)), XCTUnwrap(parseHotkey(second))]
    }
}

private final class FakeRegistry {
    var attempts = 0
    var failOnAttempts: Set<Int> = []
    var active: [EventHotKeyRef: (key: Hotkey, id: UInt32)] = [:]

    func register(_ key: Hotkey, _ id: UInt32) -> (OSStatus, EventHotKeyRef?) {
        attempts += 1
        if failOnAttempts.contains(attempts) { return (-9878, nil) }
        let ref = EventHotKeyRef(bitPattern: attempts)!
        active[ref] = (key, id)
        return (noErr, ref)
    }

    func unregister(_ ref: EventHotKeyRef) {
        active.removeValue(forKey: ref)
    }
}
