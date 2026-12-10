// cohere-dictate: hold the hotkey (⌃⌥Space by default), speak, release; the transcript is pasted into the focused text field.
// Runs as a menu-bar app (a microphone, red while recording). Needs Microphone and Accessibility permission (for pasting).
// The second hotkey (⌃⌥⇧Space) first has an LLM (local Splash, or Qwen's cloud fallback) fix misheard words, using
// the text around the cursor or, in a herdr pane running pi, the project's context.
// Usage: cohere-dictate [--language <code>|auto] [--verbatim] [-hotkey cmd+shift+d]
// Edit shortcuts immediately from the menu, or set defaults and restart: defaults write local.cohere-dictate <name> <value>.
// Setting names: hotkey, llmHotkey,
// llmURL (an OpenAI-style chat completions URL, default Splash's on localhost:8000) and llmModel, and the fallback
// when Splash isn't ready: fallbackURL (default Qwen's Token Plan; "" turns it off) and fallbackModel.
import AppKit
import AVFoundation
import Carbon.HIToolbox
import CoreAudio
import CohereMetal

let args = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
let language = (option("--language") ?? "en").lowercased()
let mode: Engine.Mode = args.contains("--verbatim") ? .verbatim : .clean

func log(_ message: String) { FileHandle.standardError.write((message + "\n").data(using: .utf8)!) }

var hotkeySettingsErrors: [String] = []

// UserDefaults reads both `defaults write local.cohere-dictate hotkey ...` and a `-hotkey ...` command-line argument.
func hotkeySetting(_ name: String, default fallback: String) -> Hotkey {
    let spec = UserDefaults.standard.string(forKey: name) ?? fallback
    guard let hotkey = parseHotkey(spec) else {
        let error = "Cannot read \(name) ‘\(spec)’; using \(fallback). Open Configure Shortcuts to fix it."
        hotkeySettingsErrors.append(error)
        log("cohere-dictate: \(error)")
        return parseHotkey(fallback)!
    }
    return hotkey
}
let bindings = HotkeyBindings(keys: [hotkeySetting("hotkey", default: "ctrl+opt+space"),
                                   hotkeySetting("llmHotkey", default: "ctrl+opt+shift+space")])
// A plain global, not a top-level `guard let`: the hotkey callback reaches it and can't capture locals.
let llmURL: URL = {
    let spec = UserDefaults.standard.string(forKey: "llmURL") ?? "http://localhost:8000/v1/chat/completions"
    guard let url = URL(string: spec) else { log("cohere-dictate: can't read llmURL \"\(spec)\""); exit(2) }
    return url
}()
let llmModel = UserDefaults.standard.string(forKey: "llmModel") ?? "AtomicChat/Qwen4-35B-A3B-Pi-LoRA"
let fallbackURLSpec = UserDefaults.standard.string(forKey: "fallbackURL")
    ?? "https://token-plan.ap-southeast-1.maas.aliyuncs.com/compatible-mode/v1/chat/completions"
let fallbackModel = UserDefaults.standard.string(forKey: "fallbackModel") ?? "qwen3.8-flash"
// The person's own terms (names, tools, projects), sent with every LLM correction, e.g. "pi (the coding agent), herdr".
let vocabulary = UserDefaults.standard.string(forKey: "vocabulary") ?? ""

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let engine: Engine?
let modelLoadError: String?
do { engine = try Engine(); modelLoadError = nil } catch {
    engine = nil
    modelLoadError = "Cannot load the model: \(error). Check that its disk is mounted, then restart the app."
    log("cohere-dictate: \(modelLoadError!)")
}
let work = DispatchQueue(label: "engine")  // every Engine call runs here, one at a time

// Menu-bar item: shows the state and offers Quit.
let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
showIcon(recording: false)

/// The menu-bar icon: SF Symbols' microphone, drawn in the menu bar's own color, filled and red while recording,
/// and a wand while the LLM corrects the text.
func showIcon(recording: Bool, correcting: Bool = false) {
    status.button?.image = NSImage(systemSymbolName: correcting ? "wand.and.stars" : recording ? "mic.fill" : "mic",
                                   accessibilityDescription: correcting ? "Correcting" : recording ? "Dictating" : "Dictation")
    status.button?.contentTintColor = recording ? .systemRed : nil
}

// Quitting mid-dictation must not leave the sound muted.
NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in unmuteOutput() }

// Permissions: the system prompts once for each.
AVCaptureDevice.requestAccess(for: .audio) { ok in if !ok { log("cohere-dictate: microphone access denied") } }
if !AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) {
    log("cohere-dictate: grant Accessibility permission so the text can be pasted")
}

// Microphone → 16 kHz mono Float32 samples.
var microphone: AVAudioEngine?
let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
let samplesLock = NSLock()
var samples: [Float] = []
var warmTimer: DispatchSourceTimer?
var recordingDestination = DictationDestination.focusedApp
var diagnosticsBusy = false
var pendingDictations = 0

/// Returns a user-facing error without installing a tap if recording is unavailable.
func startRecording(destination: DictationDestination = .focusedApp) -> String? {
    guard engine != nil else { return modelLoadError ?? "Model unavailable." }
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
        return "Microphone permission is not granted. Allow CohereDictate in System Settings → Privacy & Security → Microphone."
    }
    samplesLock.withLock { samples.removeAll() }
    let audio = AVAudioEngine()
    let input = audio.inputNode
    let format = input.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0,
          let converter = AVAudioConverter(from: format, to: target) else { return "No usable microphone input." }
    converter.downmix = true
    recordingDestination = destination
    var live = false
    input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
        if !live {
            // The microphone takes ~0.25 s to start after the key press; only now is it really listening, so say so.
            live = true
            DispatchQueue.main.async {
                guard recordingWith != 0 else { return }
                showIcon(recording: true)
                let tink = NSSound(named: "Tink")
                tink?.play()
                // Then silence music and videos until the key is released (after the Tink, so it is heard).
                DispatchQueue.main.asyncAfter(deadline: .now() + (tink?.duration ?? 0)) { if recordingWith != 0 { muteOutput() } }
            }
        }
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
    do { try audio.start() } catch {
        input.removeTap(onBus: 0)
        return "Cannot start the microphone: \(error.localizedDescription)"
    }
    microphone = audio
    // Keep the GPU's clocks up while the person speaks, so the transcription on release is fast (README, "Latency after idle").
    let timer = DispatchSource.makeTimerSource(queue: work)
    timer.schedule(deadline: .now(), repeating: .milliseconds(200))
    timer.setEventHandler { try? engine?.keepWarm() }
    timer.resume()
    warmTimer = timer
    return nil
}

/// Stop capture before releasing the engine; a retained input graph can keep Bluetooth in headset mode.
func releaseMicrophone(_ recorder: inout AVAudioEngine?) {
    recorder?.stop()
    recorder = nil
}

func stopRecording(useLLM: Bool) {
    unmuteOutput()
    warmTimer?.cancel()
    warmTimer = nil
    microphone?.inputNode.removeTap(onBus: 0)
    releaseMicrophone(&microphone)
    showIcon(recording: false)
    let clip = samplesLock.withLock { samples }
    let destination = recordingDestination
    pendingDictations += 1
    func finish(_ result: Result<String, Error>) {
        DispatchQueue.main.async {
            pendingDictations -= 1
            destination.deliver(result, paste: paste)
        }
    }
    guard clip.count > 16000 / 4 else {
        log("ignored: held under a quarter second")
        return finish(.failure(DictationError("Less than a quarter second of audio captured. Try speaking for a few seconds.")))
    }
    contextQueue.async {
        // Queued after this dictation's own press (which builds the prompt) and before any later one, so it gets its own prompt.
        let prompt = useLLM && !destination.isDiagnostic ? pendingPrompt : nil
        let press = pressCount
        work.async {
            let t0 = Date()
            let text: String
            do {
                guard let engine else { throw DictationError(modelLoadError ?? "Model unavailable.") }
                text = try engine.transcribe(clip, mode: mode, language: language).text
            } catch {
                log("cohere-dictate: transcription failed: \(error)")
                return finish(.failure(error))
            }
            guard !text.isEmpty else {
                let message = String(format: "%.1f s of audio, no speech heard (check the microphone if you spoke)", Double(clip.count) / 16000)
                log(message)
                return finish(.failure(DictationError(message)))
            }
            log(String(format: "%.1f s of audio in %.0f ms: %@", Double(clip.count) / 16000, Date().timeIntervalSince(t0) * 1000, text))
            guard let prompt else { return finish(.success(text)) }
            DispatchQueue.main.async { if recordingWith == 0 { showIcon(recording: false, correcting: true) } }
            // Splash answered the warm-up: its model is loaded and fast. Otherwise it's cold, busy or down: ask the fallback first.
            let warm = warmLock.withLock { warmPress == press }
            let endpoints = (warm ? [splash, fallback] : [fallback, splash]).compactMap { $0 }
            correct(text, prompt: prompt, using: endpoints) { fixed in
                DispatchQueue.main.async {
                    if recordingWith == 0 { showIcon(recording: false) }
                    pendingDictations -= 1
                    destination.deliver(.success(fixed), paste: paste)
                }
            }
        }
    }
}

/// The output device CohereDictate muted, to put back on release; nil when it didn't (nothing to undo).
var mutedOutput: AudioDeviceID?
var muteAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioObjectPropertyScopeOutput,
                                             mElement: kAudioObjectPropertyElementMain)

/// Mutes the default output device, unless it is muted already or has no mute switch.
func muteOutput() {
    var device = AudioDeviceID(0), muted = UInt32(0)
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                             mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    guard mutedOutput == nil,
          AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr else { return }
    size = UInt32(MemoryLayout<UInt32>.size)
    guard AudioObjectGetPropertyData(device, &muteAddress, 0, nil, &size, &muted) == noErr, muted == 0 else { return }
    var on = UInt32(1)
    if AudioObjectSetPropertyData(device, &muteAddress, 0, nil, size, &on) == noErr { mutedOutput = device }
}

/// Unmutes the output device if CohereDictate muted it.
func unmuteOutput() {
    guard let device = mutedOutput else { return }
    var off = UInt32(0)
    AudioObjectSetPropertyData(device, &muteAddress, 0, nil, UInt32(MemoryLayout<UInt32>.size), &off)
    mutedOutput = nil
}

/// Where the text is going: the app, its window (a browser's page title) and the text around the cursor.
struct Context { var app = "", window = "", before = "", after = "" }

/// Chromium and Electron apps build their accessibility tree only once a client asks, so ask when recording starts.
func enableAccessibilityTree() {
    guard let front = NSWorkspace.shared.frontmostApplication else { return }
    AXUIElementSetAttributeValue(AXUIElementCreateApplication(front.processIdentifier), "AXManualAccessibility" as CFString, kCFBooleanTrue)
}

/// Reads the context of the focused text field through Accessibility. Password fields are never read.
func readContext() -> Context {
    var context = Context()
    guard let front = NSWorkspace.shared.frontmostApplication else { return context }
    context.app = front.localizedName ?? ""
    func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
    let appElement = AXUIElementCreateApplication(front.processIdentifier)
    if let window = attribute(appElement, "AXFocusedWindow") {
        context.window = attribute(window as! AXUIElement, "AXTitle") as? String ?? ""
    }
    guard let focused = attribute(appElement, "AXFocusedUIElement") else { return context }
    let field = focused as! AXUIElement
    guard attribute(field, "AXSubrole") as? String != "AXSecureTextField",
          let value = attribute(field, "AXValue") as? String else { return context }
    let text = value as NSString
    var selection = CFRange(location: text.length, length: 0)
    if let range = attribute(field, "AXSelectedTextRange") { AXValueGetValue(range as! AXValue, .cfRange, &selection) }
    let start = min(max(selection.location, 0), text.length)
    let end = min(start + max(selection.length, 0), text.length)
    let from = max(0, start - 1000), to = min(text.length, end + 200)
    context.before = text.substring(with: NSRange(location: from, length: start - from))
    context.after = text.substring(with: NSRange(location: end, length: to - end))
    return context
}

/// Everything sent to the LLM except the dictated text, most stable first so the LLM's prompt cache covers it.
struct Prompt { var system: String; var prefix: String; var label: String }

let contextQueue = DispatchQueue(label: "context")  // builds the prompt at key press; owns pendingPrompt
var pendingPrompt: Prompt?

/// The prompt for wherever the text is going: the focused pi pane's snapshot, or else the focused field's text.
func buildPrompt() -> Prompt {
    // First, as it never changes: it stays in the LLM's prompt cache.
    let terms = vocabulary.isEmpty ? "" : "Vocabulary (the user's own terms; prefer them for words that sound alike): \(vocabulary)\n\n"
    if let pi = focusedPiSnapshot() {
        let recent = pi.recent.map { "\($0.role): \($0.text)" }.joined(separator: "\n")
        return Prompt(system: """
            You correct speech-recognition errors. The user dictated a prompt for the pi coding agent, which works on \
            the project below. Using the project description, the recent conversation and the files, fix only words \
            that were clearly misheard (names, technical terms, code identifiers, file names). Do not rephrase, answer, \
            explain or add anything. Output only the corrected dictated text.
            """,
            prefix: terms + "Project: \(pi.project)\n\(pi.readme)\n\nRecent conversation:\n\(recent)\n\nFiles: \(pi.files.joined(separator: ", "))\n\n",
            label: "pi: \(pi.project)")
    }
    let context = readContext()
    return Prompt(system: """
        You correct speech-recognition errors. The user dictated text that will be inserted at the cursor in \(context.app). \
        Using the window title and the text around the cursor, fix only words that were clearly misheard (names, technical \
        terms, code identifiers), and match the casing and style of the surrounding text. Do not rephrase, answer, explain \
        or add anything. Output only the corrected dictated text.
        """,
        prefix: terms + "Window: \(context.window)\nText before the cursor: \(context.before)\nText after the cursor: \(context.after)\n",
        label: context.app)
}

/// What the pi extension (tools/pi/dictation-context.ts) writes for its herdr pane.
struct PiSnapshot: Decodable {
    struct Message: Decodable { let role: String; let text: String }
    let pid: Int32, cwd: String, project: String, readme: String, recent: [Message], files: [String]
}

let terminals: Set<String> = ["dev.warp.Warp-Stable", "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty"]

/// When a terminal is in front, asks herdr which agent pane is focused; if it's pi, loads that pane's snapshot.
func focusedPiSnapshot() -> PiSnapshot? {
    guard let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, terminals.contains(app) else { return nil }
    let home = FileManager.default.homeDirectoryForCurrentUser
    let herdr = Process()
    herdr.executableURL = home.appendingPathComponent(".local/bin/herdr")
    herdr.arguments = ["agent", "list"]
    let output = Pipe()
    herdr.standardOutput = output
    herdr.standardError = FileHandle.nullDevice
    let exited = DispatchSemaphore(value: 0)
    herdr.terminationHandler = { _ in exited.signal() }
    guard (try? herdr.run()) != nil else { return nil }
    guard exited.wait(timeout: .now() + .milliseconds(300)) == .success else {
        kill(herdr.processIdentifier, SIGKILL)  // stuck: go without pi context rather than block dictation
        return nil
    }
    let data = output.fileHandleForReading.readDataToEndOfFile()  // herdr's few KB fit the pipe, so it exited with them in it
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let agents = (json["result"] as? [String: Any])?["agents"] as? [[String: Any]],
          let focused = agents.first(where: { $0["focused"] as? Bool == true }),
          focused["agent"] as? String == "pi", let pane = focused["pane_id"] as? String else { return nil }
    let file = home.appendingPathComponent(".cache/cohere-dictate/pi/\(pane.replacingOccurrences(of: ":", with: "_")).json")
    guard let snapshotData = try? Data(contentsOf: file),
          let snapshot = try? JSONDecoder().decode(PiSnapshot.self, from: snapshotData),
          kill(snapshot.pid, 0) == 0 else { return nil }  // a snapshot left by a pi that died
    return snapshot
}

/// An OpenAI-style chat completions server, and the request field that turns its model's thinking off
/// (thinking models would spend the whole token budget thinking).
struct Endpoint { let name: String; let url: URL; let model: String; let key: String?; let noThinking: [String: Any] }

let splash = Endpoint(name: "Splash", url: llmURL, model: llmModel, key: nil, noThinking: ["reasoning_effort": "none"])

/// Qwen's Token Plan, with the key pi keeps in the Keychain. Read once at startup (globals in main.swift are
/// initialized in order); nil when turned off or there's no key.
let fallback: Endpoint? = {
    guard !fallbackURLSpec.isEmpty, let url = URL(string: fallbackURLSpec) else { return nil }
    let security = Process()
    security.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    security.arguments = ["find-generic-password", "-a", "pi", "-s", "pi-qwencloud-token-plan-api-key", "-w"]
    let output = Pipe()
    security.standardOutput = output
    security.standardError = FileHandle.nullDevice
    guard (try? security.run()) != nil else { return nil }
    let key = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    security.waitUntilExit()
    guard security.terminationStatus == 0, !key.isEmpty else { log("cohere-dictate: no fallback LLM key in the Keychain"); return nil }
    return Endpoint(name: "Qwen", url: url, model: fallbackModel, key: key, noThinking: ["enable_thinking": false])
}()

var pressCount = 0  // LLM hotkey presses so far; only touched on contextQueue
let warmLock = NSLock()
var warmPress = 0  // the press whose warm-up Splash answered, i.e. Splash was loaded and fast for that dictation

/// Sends the prompt, with the dictated text appended when there is one, to an LLM.
func ask(_ endpoint: Endpoint, _ prompt: Prompt, dictated: String?, maxTokens: Int,
         done: @escaping (Data?, Error?, Double) -> Void) {
    let user = prompt.prefix + (dictated.map { "Dictated: \($0)" } ?? "")
    var body: [String: Any] = ["model": endpoint.model, "temperature": 0, "max_tokens": maxTokens,
                               "messages": [["role": "system", "content": prompt.system], ["role": "user", "content": user]]]
    body.merge(endpoint.noThinking) { $1 }
    var request = URLRequest(url: endpoint.url, timeoutInterval: 5)  // a busy server can take a few seconds
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if let key = endpoint.key { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
    request.httpBody = try? JSONSerialization.data(withJSONObject: body)
    let t0 = Date()
    URLSession.shared.dataTask(with: request) { data, _, error in done(data, error, Date().timeIntervalSince(t0) * 1000) }.resume()
}

/// Has Splash process the prompt while the person is still speaking, so it is cached when the real request comes;
/// its answer also tells whether Splash is ready.
func warmUp(_ prompt: Prompt, press: Int) {
    ask(splash, prompt, dictated: nil, maxTokens: 1) { data, error, ms in
        if let error { return log(String(format: "Splash warm-up failed after %.0f ms: %@", ms, error.localizedDescription)) }
        // Only a real answer counts: an error reply (e.g. still loading the model) means not ready.
        guard let data, (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["choices"] != nil else { return }
        warmLock.withLock { warmPress = press }
    }
}

/// Asks the LLMs in turn to fix misheard words from the context, moving on when one is down, slower than 5 s, or
/// refuses (e.g. out of quota). Pastes the transcript as it is when none answers, or when the answer isn't a correction
/// (empty, or half or twice as long).
func correct(_ text: String, prompt: Prompt, using endpoints: [Endpoint], done: @escaping (String) -> Void) {
    guard let endpoint = endpoints.first else { log("no LLM answered; pasting the transcript"); return done(text) }
    ask(endpoint, prompt, dictated: text, maxTokens: text.utf8.count + 64) { data, error, ms in
        guard let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]], let message = choices.first?["message"] as? [String: Any],
              let fixed = (message["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            let reason = error?.localizedDescription ?? data.map { String(decoding: $0.prefix(200), as: UTF8.self) } ?? "no answer"
            log(String(format: "%@ failed after %.0f ms: %@", endpoint.name, ms, reason))
            return correct(text, prompt: prompt, using: Array(endpoints.dropFirst()), done: done)
        }
        let ratio = Double(fixed.count) / Double(text.count)
        guard !fixed.isEmpty, ratio >= 0.5, ratio <= 2 else {
            log(String(format: "%@ answer ignored after %.0f ms (not a correction): %@", endpoint.name, ms, fixed))
            return done(text)
        }
        let usage = json["usage"] as? [String: Any]
        let cached = (usage?["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int ?? 0
        log(String(format: "%@ %.0f ms, %d of %d prompt tokens cached (%@): %@", endpoint.name, ms, cached,
                   usage?["prompt_tokens"] as? Int ?? 0, prompt.label, fixed == text ? "unchanged" : "→ " + fixed))
        done(fixed)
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

// The global hotkeys through Carbon: they report both press and release, and need no Input Monitoring permission.
// Hotkey 1 pastes the transcript as it is; hotkey 2 has the LLM fix it first.
var recordingWith: UInt32 = 0  // the id of the hotkey being held, 0 when not recording
var handlerSpecs = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                    EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
    var id = EventHotKeyID()
    GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                      MemoryLayout<EventHotKeyID>.size, nil, &id)
    let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
    if pressed && recordingWith == 0 && !diagnosticsBusy && !menuActions.isEditing {
        guard engine != nil else { log("cohere-dictate: model unavailable; open Diagnostics from the menu"); return noErr }
        recordingWith = id.id
        if let error = startRecording() {
            recordingWith = 0
            log("cohere-dictate: \(error)")
            return noErr
        }
        if id.id == 2 {
            enableAccessibilityTree()
            // In parallel with recording: find where the text goes, build the prompt, and warm the LLM's cache with it.
            contextQueue.async {
                let t0 = Date()
                let prompt = buildPrompt()
                log(String(format: "context for the LLM: %@ (%.0f ms)", prompt.label, Date().timeIntervalSince(t0) * 1000))
                pendingPrompt = prompt
                pressCount += 1
                warmUp(prompt, press: pressCount)
            }
        }
    }
    if !pressed && recordingWith == id.id { recordingWith = 0; stopRecording(useLLM: id.id == 2) }
    return noErr
}, 2, &handlerSpecs, nil, nil)
bindings.install()
let menuActions = MenuActions()
status.menu = menuActions.menu
menuActions.refreshMenu()
for error in bindings.registrationErrors { log("cohere-dictate: \(error)") }
log("cohere-dictate: menu ready; shortcuts \(bindings.keys.map(\.label).joined(separator: ", ")); open Diagnostics to check readiness")
app.run()
