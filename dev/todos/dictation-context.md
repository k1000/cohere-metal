# Dictation: fix misheard words with a local LLM, using the context of the focused field

## Findings (2026-12-09)

- Splash runs `AtomicChat/Qwen4-35B-A3B-Pi-LoRA` at `localhost:8000`, OpenAI-compatible `/v1/chat/completions`.
  It's a thinking model: without `"reasoning_effort": "none"` the thinking eats the token budget and `content` is null.
  With it: "keep worm every two hundred milliseconds" after `engine.` in Xcode → "keep warm ...", 0.18–0.32 s.
- Context is available through Accessibility (already granted): frontmost app, window/page title, focused field's
  text and cursor position. Chromium/Electron apps need `AXManualAccessibility = true` set on the app first.
  Secure (password) fields are skipped.

## Design

Triggered by a second hotkey, `llmHotkey` (default ⌃⌥⇧Space); ⌃⌥Space stays raw and instant.
On release of the LLM hotkey, in parallel with transcription (~20 ms), read the context on the main thread:
app name, window title, ~1,000 chars before the cursor and ~200 after (none for secure fields).
Then send transcript + context to the LLM, with a system prompt: fix only clearly misheard words (names, terms,
code identifiers), match the surrounding casing/style (no capital after `engine.`), output only the text.

Safety nets — the raw transcript is pasted when:
- the LLM is unreachable, or slower than 1.5 s;
- its answer is empty or its length is outside 0.5×–2× of the transcript (it answered instead of correcting).

Settings (same `defaults` mechanism as `hotkey`):
- `llmHotkey` — default `ctrl+opt+shift+space`.
- `llmURL` — default `http://localhost:8000/v1/chat/completions`.
- `llmModel` — default `AtomicChat/Qwen4-35B-A3B-Pi-LoRA`.

The log shows raw → corrected text, the app, and the LLM's time, so it's easy to judge whether it helps.

## Todo

- [ ] Read context via Accessibility (app, window title, text around cursor; skip secure fields; Electron flag)
- [ ] Second hotkey (`llmHotkey`), registered next to the first
- [ ] LLM call with timeout + fallbacks; settings `llmURL`, `llmModel`
- [ ] Test context reading in TextEdit, Notes, Safari, Chrome, VS Code/Cursor, Slack, Terminal
- [ ] Test corrections on a few misheard-word cases; measure release → paste latency
- [ ] README section; commit, push to fork

## Review

(to be filled in after implementation)
