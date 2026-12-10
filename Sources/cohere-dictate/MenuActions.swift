import AppKit
import AVFoundation
import Carbon.HIToolbox

final class MenuActions: NSObject, NSMenuDelegate, NSWindowDelegate {
    let menu = NSMenu()
    private(set) var isEditing = false
    private let dictateItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let correctItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let warningItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var diagnosticsWindow: NSWindow?
    private let report = NSTextView()
    private let result = NSTextView()
    private let pasteField = NSTextView()
    private var recordButton: NSButton!
    private var fileButton: NSButton!
    private var testID = 0

    override init() {
        super.init()
        menu.delegate = self
        for item in [dictateItem, correctItem, warningItem, .separator()] { menu.addItem(item) }
        addMenuItem("Configure Shortcuts…", action: #selector(configureShortcuts))
        addMenuItem("Diagnostics…", action: #selector(showDiagnostics))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func addMenuItem(_ title: String, action: Selector) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
    }

    func menuWillOpen(_ menu: NSMenu) { refreshMenu() }

    func refreshMenu() {
        dictateItem.title = "Hold \(bindings.keys[0].label) to dictate"
        correctItem.title = "Hold \(bindings.keys[1].label) to dictate and correct"
        let notes = shortcutNotes()
        warningItem.title = modelLoadError != nil ? "⚠ Model unavailable — see Diagnostics" : "⚠ \(notes.first ?? "")"
        warningItem.isHidden = notes.isEmpty && modelLoadError == nil
        if let window = diagnosticsWindow, window.isVisible { refreshDiagnostics() }
    }

    private func shortcutNotes() -> [String] {
        var notes = hotkeySettingsErrors + bindings.registrationErrors
        if let systemKeys = systemHotkeys() {
            for key in bindings.keys where systemKeys.contains(key) {
                notes.append("\(key.label) conflicts with an enabled macOS shortcut.")
            }
        } else { notes.append("Could not read macOS shortcut assignments.") }
        return notes
    }

    private func alert(_ title: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.runModal()
    }

    @objc private func configureShortcuts() {
        guard recordingWith == 0, !diagnosticsBusy, pendingDictations == 0 else {
            return alert("Dictation is busy", "Finish recording or testing before editing shortcuts.")
        }
        isEditing = true
        defer { isEditing = false }
        app.activate()
        let alert = NSAlert()
        alert.messageText = "Configure dictation shortcuts"
        alert.informativeText = "Use ctrl, opt, shift, cmd plus a-z, 0-9, f1-f12, space, return, tab or esc. Both need a modifier. Known macOS conflicts are rejected; other apps may still intercept a shortcut. Changes apply immediately."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let form = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: 110))
        var fields: [NSTextField] = []
        for (i, setting) in ["hotkey", "llmHotkey"].enumerated() {
            let y = CGFloat(60 - i * 55)
            let label = NSTextField(labelWithString: i == 0 ? "Dictation" : "Dictation + LLM correction")
            label.frame = NSRect(x: 0, y: y + 28, width: 440, height: 18)
            let field = NSTextField(string: UserDefaults.standard.string(forKey: setting)
                                    ?? (i == 0 ? "ctrl+opt+space" : "ctrl+opt+shift+space"))
            field.frame = NSRect(x: 0, y: y, width: 440, height: 24)
            form.addSubview(label)
            form.addSubview(field)
            fields.append(field)
        }
        alert.accessoryView = form
        alert.window.initialFirstResponder = fields[0]
        while alert.runModal() == .alertFirstButtonReturn {
            do {
                let specs = fields.map { $0.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
                let keys = try validatedHotkeys(specs, systemKeys: systemHotkeys())
                if let error = bindings.update(to: keys) { throw DictationError(error) }
                for (i, name) in ["hotkey", "llmHotkey"].enumerated() { UserDefaults.standard.set(specs[i], forKey: name) }
                hotkeySettingsErrors = []
                refreshMenu()
                return
            } catch {
                refreshMenu()
                self.alert("Shortcuts not saved", error.localizedDescription)
            }
        }
    }

    @objc private func showDiagnostics() {
        if diagnosticsWindow == nil { buildDiagnosticsWindow() }
        refreshDiagnostics()
        app.activate()
        diagnosticsWindow?.makeKeyAndOrderFront(nil)
    }

    private func buildDiagnosticsWindow() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 640),
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "CohereDictate — Local Diagnostics"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        let content = window.contentView!
        addTextArea(report, to: content, frame: NSRect(x: 20, y: 400, width: 560, height: 220), editable: false)
        recordButton = NSButton(title: "Start Microphone Test", target: self, action: #selector(toggleMicrophoneTest))
        recordButton.frame = NSRect(x: 20, y: 355, width: 250, height: 32)
        content.addSubview(recordButton)
        fileButton = NSButton(title: "Test Existing Audio File…", target: self, action: #selector(testAudioFile))
        fileButton.frame = NSRect(x: 300, y: 355, width: 280, height: 32)
        content.addSubview(fileButton)
        addTextArea(result, to: content, frame: NSRect(x: 20, y: 175, width: 560, height: 165), editable: false)
        result.string = "Tests run locally, without LLM correction or cloud calls.\nMicrophone test: speak, then Stop (automatically stops after 10 seconds).\nAudio file: choose an existing recording, at most 30 seconds.\nTest transcripts appear here, never in another app."
        let label = NSTextField(labelWithString: "Clipboard insertion test (only in this window; not global ⌘V delivery)")
        label.frame = NSRect(x: 20, y: 140, width: 560, height: 20)
        content.addSubview(label)
        addTextArea(pasteField, to: content, frame: NSRect(x: 20, y: 75, width: 560, height: 55), editable: true)
        let pasteButton = NSButton(title: "Test Clipboard Insertion", target: self, action: #selector(testClipboard))
        pasteButton.frame = NSRect(x: 20, y: 25, width: 250, height: 32)
        content.addSubview(pasteButton)
        let refreshButton = NSButton(title: "Refresh Checks", target: self, action: #selector(refreshDiagnostics))
        refreshButton.frame = NSRect(x: 400, y: 25, width: 180, height: 32)
        content.addSubview(refreshButton)
        diagnosticsWindow = window
    }

    private func addTextArea(_ text: NSTextView, to parent: NSView, frame: NSRect, editable: Bool) {
        let scroll = NSScrollView(frame: frame)
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        text.frame = NSRect(origin: .zero, size: frame.size)
        text.isEditable = editable
        text.isRichText = false
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.font = .systemFont(ofSize: 13)
        scroll.documentView = text
        parent.addSubview(scroll)
    }

    @objc private func refreshDiagnostics() {
        let microphone: String
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: microphone = "allowed"
        case .denied: microphone = "DENIED — allow in Privacy & Security → Microphone"
        case .restricted: microphone = "restricted by macOS"
        case .notDetermined: microphone = "not yet granted"
        @unknown default: microphone = "unknown"
        }
        var lines = [modelLoadError ?? "Model: loaded (local transcription engine)",
                     "Microphone permission: \(microphone)",
                     "Input device: \(AVCaptureDevice.default(for: .audio)?.localizedName ?? "NONE")",
                     "Accessibility (global paste): \(AXIsProcessTrusted() ? "allowed" : "NOT GRANTED — allow in Privacy & Security → Accessibility")"]
        for (i, key) in bindings.keys.enumerated() {
            lines.append("\(i == 0 ? "Dictation" : "LLM dictation"): \(key.label) — \(bindings.active[i] ? "registered" : "NOT REGISTERED")")
        }
        lines += shortcutNotes()
        lines.append("System shortcut checks are partial; other apps can intercept keys.\nGlobal paste must still be checked in your target app.")
        report.string = lines.joined(separator: "\n")
        recordButton.title = recordingWith == 3 ? "Stop and Transcribe" : "Start Microphone Test"
        recordButton.isEnabled = recordingWith == 3 || (!diagnosticsBusy && recordingWith == 0 && pendingDictations == 0 && engine != nil)
        fileButton.isEnabled = !diagnosticsBusy && recordingWith == 0 && pendingDictations == 0 && engine != nil
    }

    @objc private func toggleMicrophoneTest() {
        if recordingWith == 3 {
            recordingWith = 0
            stopRecording(useLLM: false)
            result.string = "Transcribing locally…"
            refreshDiagnostics()
            return
        }
        guard !diagnosticsBusy, recordingWith == 0, pendingDictations == 0 else { return }
        testID += 1
        let id = testID
        diagnosticsBusy = true
        recordingWith = 3  // diagnostic recording, not one of the two hotkeys
        let error = startRecording(destination: .diagnostics { [weak self] value in self?.finishTest(value, id: id) })
        if let error {
            recordingWith = 0
            finishTest(.failure(DictationError(error)), id: id)
            return
        }
        result.string = "Listening… Speak for a few seconds, then press Stop and Transcribe."
        refreshDiagnostics()
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.testID == id, recordingWith == 3 else { return }
            self.toggleMicrophoneTest()
        }
    }

    @objc private func testAudioFile() {
        guard !diagnosticsBusy, recordingWith == 0, pendingDictations == 0, let engine else { return }
        let panel = NSOpenPanel()
        panel.message = "Choose an existing audio recording, at most 30 seconds. No audio is generated or uploaded."
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        // Prevent hotkey recording while the modal file picker is open.
        diagnosticsBusy = true
        guard panel.runModal() == .OK, let url = panel.url else {
            diagnosticsBusy = false
            refreshDiagnostics()
            return
        }
        testID += 1
        let id = testID
        result.string = "Reading and transcribing locally…"
        refreshDiagnostics()
        work.async { [weak self] in
            let value: Result<String, Error> = Result {
                let samples = try readDiagnosticAudio(url)
                let text = try engine.transcribe(samples, mode: mode, language: language).text
                guard !text.isEmpty else { throw DictationError("Audio decoded successfully, but no speech was heard.") }
                return text
            }
            DispatchQueue.main.async { self?.finishTest(value, id: id) }
        }
    }

    private func finishTest(_ value: Result<String, Error>, id: Int) {
        diagnosticsBusy = false
        guard id == testID else { refreshMenu(); return }
        switch value {
        case .success(let text): result.string = "Local transcription passed:\n\n" + text
        case .failure(let error): result.string = "Test failed:\n\n" + error.localizedDescription
        }
        refreshDiagnostics()
    }

    @objc private func testClipboard() {
        let board = NSPasteboard.general
        let saved = (board.pasteboardItems ?? []).map { item in
            item.types.reduce(into: [NSPasteboard.PasteboardType: Data]()) { $0[$1] = item.data(forType: $1) }
        }
        defer {
            board.clearContents()
            board.writeObjects(saved.map { types in
                let item = NSPasteboardItem()
                for (type, data) in types { item.setData(data, forType: type) }
                return item
            })
        }
        let phrase = "CohereDictate clipboard test."
        board.clearContents()
        board.setString(phrase, forType: .string)
        pasteField.selectAll(nil)
        pasteField.paste(nil)  // Direct target: never sends ⌘V to whichever app happens to be focused.
        result.string = pasteField.string == phrase
            ? "Clipboard insertion passed. Global ⌘V delivery was NOT tested; check Accessibility and try dictation in your target app."
            : "Clipboard insertion failed."
    }

    func windowWillClose(_ notification: Notification) {
        testID += 1  // Ignore late test results; never reopen the window or redirect them to normal paste.
        if recordingWith == 3 {
            recordingWith = 0
            stopRecording(useLLM: false)
        }
    }
}
