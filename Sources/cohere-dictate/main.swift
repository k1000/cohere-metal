// cohere-dictate: hold the hotkey (⌃⌥Space by default), speak, release; the transcript is pasted into the focused text field.
// Runs as a menu-bar app (a microphone, red while recording). Needs Microphone and Accessibility permission (for pasting).
// Usage: cohere-dictate [--language <code>|auto] [--verbatim] [-hotkey cmd+shift+d]
// The hotkey is a setting: defaults write local.cohere-dictate hotkey "cmd+shift+d" (then restart the app).
import AppKit
import AVFoundation
import Carbon.HIToolbox
import CohereMetal

let args = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
let language = (option("--language") ?? "en").lowercased()
let mode: Engine.Mode = args.contains("--verbatim") ? .verbatim : .clean

func log(_ message: String) { FileHandle.standardError.write((message + "\n").data(using: .utf8)!) }

/// Parses a hotkey like "ctrl+opt+space" or "cmd+shift+d" into a Carbon key code, modifiers and a label like ⌘⇧D.
func parseHotkey(_ spec: String) -> (key: Int, modifiers: Int, label: String)? {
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
    let modifierKeys: [String: (Int, String)] = ["ctrl": (controlKey, "⌃"), "control": (controlKey, "⌃"),
                                                  "opt": (optionKey, "⌥"), "option": (optionKey, "⌥"), "alt": (optionKey, "⌥"),
                                                  "shift": (shiftKey, "⇧"), "cmd": (cmdKey, "⌘"), "command": (cmdKey, "⌘")]
    var parts = spec.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
    guard let last = parts.popLast(), let key = keys[last] else { return nil }
    var modifiers = 0
    for part in parts {
        guard let (flag, _) = modifierKeys[part] else { return nil }
        modifiers |= flag
    }
    let symbols = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]  // Apple's order
    let label = symbols.filter { modifiers & $0.0 != 0 }.map(\.1).joined() + (last.count == 1 ? last.uppercased() : last.capitalized)
    return (key, modifiers, label)
}

// UserDefaults reads both `defaults write local.cohere-dictate hotkey ...` and a `-hotkey ...` command-line argument.
let hotkeySpec = UserDefaults.standard.string(forKey: "hotkey") ?? "ctrl+opt+space"
guard let hotkey = parseHotkey(hotkeySpec) else {
    log("cohere-dictate: can't read hotkey \"\(hotkeySpec)\"; use modifiers ctrl, opt, shift, cmd and a key a-z, 0-9, f1-f12, space, return, tab or esc, e.g. cmd+shift+d")
    exit(2)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let engine: Engine
do { engine = try Engine() } catch { log("cohere-dictate: can't load the model: \(error)"); exit(2) }
let work = DispatchQueue(label: "engine")  // every Engine call runs here, one at a time

// Menu-bar item: shows the state and offers Quit.
let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
showIcon(recording: false)

/// The menu-bar icon: SF Symbols' microphone, drawn in the menu bar's own color, filled and red while recording.
func showIcon(recording: Bool) {
    status.button?.image = NSImage(systemSymbolName: recording ? "mic.fill" : "mic",
                                   accessibilityDescription: recording ? "Dictating" : "Dictation")
    status.button?.contentTintColor = recording ? .systemRed : nil
}
status.menu = NSMenu()
status.menu?.addItem(NSMenuItem(title: "Hold \(hotkey.label) to dictate", action: nil, keyEquivalent: ""))
status.menu?.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

// Permissions: the system prompts once for each.
AVCaptureDevice.requestAccess(for: .audio) { ok in if !ok { log("cohere-dictate: microphone access denied") } }
if !AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) {
    log("cohere-dictate: grant Accessibility permission so the text can be pasted")
}

// Microphone → 16 kHz mono Float32 samples.
let audio = AVAudioEngine()
let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
let samplesLock = NSLock()
var samples: [Float] = []
var warmTimer: DispatchSourceTimer?

func startRecording() {
    samplesLock.withLock { samples.removeAll() }
    let input = audio.inputNode
    let format = input.outputFormat(forBus: 0)
    guard let converter = AVAudioConverter(from: format, to: target) else { log("cohere-dictate: no microphone"); return }
    input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 16000 / format.sampleRate) + 1
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var given = false
        converter.convert(to: out, error: nil) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return buffer
        }
        let chunk = UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength))
        samplesLock.withLock { samples.append(contentsOf: chunk) }
    }
    do { try audio.start() } catch { log("cohere-dictate: can't start the microphone: \(error)"); input.removeTap(onBus: 0); return }
    showIcon(recording: true)
    // Keep the GPU's clocks up while the person speaks, so the transcription on release is fast (README, "Latency after idle").
    let timer = DispatchSource.makeTimerSource(queue: work)
    timer.schedule(deadline: .now(), repeating: .milliseconds(200))
    timer.setEventHandler { try? engine.keepWarm() }
    timer.resume()
    warmTimer = timer
}

func stopRecording() {
    warmTimer?.cancel()
    warmTimer = nil
    audio.inputNode.removeTap(onBus: 0)
    audio.stop()
    showIcon(recording: false)
    let clip = samplesLock.withLock { samples }
    guard clip.count > 16000 / 4 else { return }  // under a quarter second: an accidental tap
    work.async {
        let t0 = Date()
        guard let text = try? engine.transcribe(clip, mode: mode, language: language).text, !text.isEmpty else { return }
        log(String(format: "%.1f s of audio in %.0f ms: %@", Double(clip.count) / 16000, Date().timeIntervalSince(t0) * 1000, text))
        DispatchQueue.main.async { paste(text) }
    }
}

/// Puts the text on the clipboard, presses ⌘V in the focused app, then puts the old clipboard back.
func paste(_ text: String) {
    let board = NSPasteboard.general
    let saved = (board.pasteboardItems ?? []).map { item in
        item.types.reduce(into: [NSPasteboard.PasteboardType: Data]()) { $0[$1] = item.data(forType: $1) }
    }
    board.clearContents()
    board.setString(text, forType: .string)
    // Without Accessibility permission macOS drops the ⌘V silently, so leave the text on the clipboard instead.
    guard AXIsProcessTrusted() else { log("cohere-dictate: no Accessibility permission; the text is on the clipboard"); return }
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: down)
        event?.flags = .maskCommand
        event?.post(tap: .cghidEventTap)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
        board.clearContents()
        board.writeObjects(saved.map { types in
            let item = NSPasteboardItem()
            for (type, data) in types { item.setData(data, forType: type) }
            return item
        })
    }
}

// The global hotkey through Carbon: reports both press and release, and needs no Input Monitoring permission.
var recording = false
var handlerSpecs = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                    EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
    let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
    if pressed && !recording { recording = true; startRecording() }
    if !pressed && recording { recording = false; stopRecording() }
    return noErr
}, 2, &handlerSpecs, nil, nil)
var hotKey: EventHotKeyRef?
let registered = RegisterEventHotKey(UInt32(hotkey.key), UInt32(hotkey.modifiers),
                                     EventHotKeyID(signature: OSType(0x4344_4354), id: 1),  // 'CDCT'
                                     GetApplicationEventTarget(), 0, &hotKey)
if registered != noErr { log("cohere-dictate: \(hotkey.label) is taken by another app (error \(registered))"); exit(2) }

log("cohere-dictate: ready, hold \(hotkey.label) to dictate")
app.run()
