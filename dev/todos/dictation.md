# Dictation: hotkey → mic → cohere-metal → text into the focused field

## Findings

- The engine already fits dictation: `Engine.transcribe(samples)` takes 16 kHz mono floats, ~15–25 ms per sentence,
  and `engine.keepWarm()` exists specifically for dictation (call every ~200 ms while recording so the GPU clocks stay up).
- No streaming: we record while the key is held, transcribe once on release. At these speeds that feels instant.
- macOS built-in Dictation can't use a custom model, and third-party dictation apps can't load this engine,
  so we build a tiny helper ourselves.
- Shell glue (Hammerspoon + sox + CLI) would work but reloads the model on every press (~1 s+). Rejected.
- Model lives on T5 (`~/.cache/cohere-metal` → T5 symlink). If T5 is unmounted, dictation can't start.

## Approach: one new executable target, `cohere-dictate` (single file, ~150 lines)

1. **Hotkey** — Carbon `RegisterEventHotKey` (gives press *and* release, needs no Input Monitoring permission).
   Push-to-talk: hold to record, release to transcribe. Combo: ⌃⌥Space by default; configurable via the `hotkey` setting (see below).
2. **Mic** — `AVAudioEngine` input tap → `AVAudioConverter` to 16 kHz mono Float32, append to a buffer.
   While recording, a 200 ms timer calls `engine.keepWarm()`.
3. **Transcribe** on release: `engine.transcribe(buffer)` (clean mode, `--language` flag, default `en`).
4. **Insert text** into the active app: save clipboard → put text → post ⌘V via `CGEvent` → restore clipboard.
   (Most reliable across apps; needs Accessibility permission.)
5. **Packaging** — wrap the binary in a minimal `.app` (Info.plist with `LSUIElement`, `NSMicrophoneUsageDescription`,
   ad-hoc codesign) installed to `~/Applications` on the Mac SSD, so macOS attributes Mic/Accessibility permissions
   to it; optional LaunchAgent / Login Item to start at login. A small script `tools/make-dictate-app.sh` does this.

## Todo

- [x] Add `cohere-dictate` executable target to `Package.swift`
- [x] `Sources/cohere-dictate/main.swift`: hotkey, mic capture + resample, keepWarm timer, transcribe, paste
- [x] `tools/make-dictate-app.sh`: build release, assemble `.app`, codesign ad-hoc, copy to `~/Applications`
- [x] Build + smoke test (model loads from the .app, hotkey registers)
- [ ] USER: grant Mic + Accessibility, test in TextEdit / browser / terminal
- [ ] USER: check key-release → text latency (logged to stderr per clip)
- [x] Short README section

## Review

- `Package.swift`: one new executable target. Engine untouched.
- `Sources/cohere-dictate/main.swift` (~130 lines): menu-bar app; Carbon hotkey (press/release) → AVAudioEngine tap
  resampled to 16 kHz → `keepWarm()` every 200 ms on the engine's serial queue → `transcribe` on release →
  clipboard + ⌘V, old clipboard restored after 0.5 s. Clips under 0.25 s are ignored.
- `tools/make-dictate-app.sh`: builds, assembles `~/Applications/CohereDictate.app` (kernels bundle in
  Contents/Resources, where `Bundle.module` looks; exFAT `._*` files excluded), ad-hoc codesign. Signature verifies.
- Verified: release build is clean; app starts, loads the model, registers ⌃⌥Space.
- Not verified yet: real speech → paste (needs the user at the mic and the permission prompts).
- Caveats: model lives on T5, so the app can't start without it mounted; ad-hoc signing means Accessibility may
  need re-granting after a rebuild; the mic starts on key press, so the first ~50 ms might be clipped.

## Follow-up: configurable hotkey (2026-12-09)

- [x] `hotkey` setting read through UserDefaults: `defaults write local.cohere-dictate hotkey "cmd+shift+d"`,
      or `-hotkey cmd+shift+d` on the command line (UserDefaults' argument domain, no extra parsing code)
- [x] Parser: modifiers ctrl/opt(alt)/shift/cmd + key a-z, 0-9, f1-f12, space, return, tab, esc; label like ⇧⌘D
      shown in the menu and logs; an invalid value exits with a message listing what's allowed
- [x] Verified: default ⌃⌥Space, `cmd+shift+d` → ⇧⌘D, `ctrl+f5` → ⌃F5, `Alt + Space` → ⌥Space, `hyper+x` → error;
      `defaults write` read by the packaged .app (⇧⌘9), test setting removed afterwards
- [x] README line
