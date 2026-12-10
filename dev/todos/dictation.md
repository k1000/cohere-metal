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
- [x] USER: grant Mic + Accessibility, test (works, 2026-12-09)
- [x] Latency: 4.4 s of audio in 40 ms, 2.6 s in 28 ms (first real use)
- [x] Short README section

## Review

- `Package.swift`: one new executable target. Engine untouched.
- `Sources/cohere-dictate/main.swift` (~130 lines): menu-bar app; Carbon hotkey (press/release) → AVAudioEngine tap
  resampled to 16 kHz → `keepWarm()` every 200 ms on the engine's serial queue → `transcribe` on release →
  clipboard + ⌘V, old clipboard restored after 0.5 s. Clips under 0.25 s are ignored.
- `tools/make-dictate-app.sh`: builds, assembles `~/Applications/CohereDictate.app` (kernels bundle in
  Contents/Resources, where `Bundle.module` looks; exFAT `._*` files excluded), ad-hoc codesign. Signature verifies.
- Verified: release build is clean; app starts, loads the model, registers ⌃⌥Space.
- Verified end to end by the user: speech → pasted text; 28–40 ms from release to text.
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

## Follow-up: shortcut menu and local diagnostics (2026-12-10)

- [x] Configure both shortcuts from the menu, applying changes immediately; reject malformed/duplicate bindings and known enabled macOS conflicts.
- [x] On registration failure, do not save settings; attempt to restore previous bindings and report any failed restoration.
- [x] Keep the menu available for invalid shortcut settings, registration failures and missing models; show readiness/conflicts in Diagnostics.
- [x] Local microphone test (manual stop or 10-second limit) and existing-audio-file test (30-second limit), with results confined to the diagnostics window and no LLM/cloud calls.
- [x] Clipboard insertion test targets its own field, restores the clipboard and explicitly does not claim to verify global ⌘V delivery.
- [x] Focused model-free Swift tests: 15 passed, covering parsing/conflicts, binding updates/rollback, diagnostic destination isolation and bounded audio decoding.
- [x] Release build; isolated app packaging and strict signature verification. Build output uses an internal-SSD cache to avoid exFAT metadata/signing errors.
- [x] Install/relaunch the new app at `~/Applications/CohereDictate.app`; strict signature verification passes and the new menu starts. Existing shortcut/vocabulary preferences preserved.
- [x] Verify the native Diagnostics menu and live microphone start/stop, including closing the window during capture (see Bluetooth follow-up below).
- [ ] Re-enable Accessibility for the rebuilt app (startup reports it is not granted), then verify shortcut editing and global paste in target apps. Accessibility settings opened for the user.

Verification: `swift test --scratch-path "$HOME/Library/Caches/cohere-metal-build" --filter CohereDictateTests` and `swift build --scratch-path "$HOME/Library/Caches/cohere-metal-build" -c release --product cohere-dictate`. No AuK was used.

## Follow-up: muffled Bluetooth playback after release (2026-12-10)

- Cause confirmed: output was not muted, but Nothing Ear (a) stayed at 16 kHz mono after recording. Quitting CohereDictate restored 44.1 kHz stereo. The retained AVAudioEngine/input graph kept the Bluetooth headset profile active after `stop()`.
- [x] Create a fresh capture engine per recording; remove its tap, stop it and release the owning reference on completion. Failed starts also leave no retained engine.
- [x] Regression test reproduces stop-without-release retaining the engine, then passes with release; repeated release is safe. All 17 focused tests pass without opening the microphone.
- [x] Build, sign, install and relaunch the patch.
- [x] Live native Diagnostics test with the actual headset: 44.1 kHz stereo before, 16 kHz mono during capture, 44.1 kHz stereo after Stop. Repeated with window close during capture: stereo restored again; output unmuted.
- Muting behavior left unchanged: lowering volume would not fix a retained Bluetooth microphone profile. Using the built-in microphone avoids the quality change during capture itself. No AuK, LLM or external paste was used in the live test.
