# Dictation into pi: project-aware correction, gathered while you speak

Spec, agreed 2026-12-09. Builds on the LLM hotkey (⌃⌥⇧Space, `dev/todos/dictation-context.md`).

## Goal

When the LLM hotkey is used in a pi pane, the local LLM (Splash) fixes misheard words using what the project is and
what pi is working on right now. All context is gathered **at key press, in parallel with audio capture**, so it is
ready the moment speech recognition finishes; the slow part of the LLM call (the prompt) is pre-processed while the
person is still speaking.

Out of scope: the plain hotkey (⌃⌥Space stays raw and instant), Claude panes, pi's unsent editor draft.

## Findings this rests on

- pi runs in **herdr** panes inside Warp. `herdr agent list` (socket API, <10 ms) reports every agent pane with
  `agent` ("pi"), `focused`, `cwd`, `pane_id`. Each pane's environment has `HERDR_PANE_ID`.
- Warp's own Accessibility text is unusable for this (whole window, split panes interleaved line by line).
- pi extensions load from `~/.pi/agent/extensions/*.ts`; events `session_start`, `agent_end`, `session_shutdown`;
  `ctx.cwd`, `ctx.sessionManager.getBranch()`.
- Splash reuses cached prompt prefixes (`usage.prompt_tokens_details.cached_tokens`); prompt processing dominates the
  current 2–5 s per call under load.

## Context

| Part | Source | Changes |
|---|---|---|
| Project | folder name + first 1,500 chars of the README (`README.md`, any case; empty if none) | per project |
| Recent conversation | last 10 user/assistant text messages of the current branch, 400 chars each; no tool calls or output | per pi turn |
| Files | up to 10 most recent distinct project files named by pi's tool calls (`path` arguments, and `path:"…"` inside codemode code), relative to the project | per pi turn |

## Components

### pi extension — `tools/pi/dictation-context.ts`

Installed by symlink: `~/.pi/agent/extensions/dictation-context.ts` → this repo's file.

- Does nothing unless `HERDR_PANE_ID` is set.
- Writes `~/.cache/cohere-dictate/pi/<pane id, ':' replaced by '_'>.json` on `session_start` and `agent_end`:
  `{ "pid", "cwd", "project", "readme", "recent": [{ "role", "text" }], "files": [...] }`
  (written to a temp file, then renamed, so a reader never sees half a file).
- Deletes it on `session_shutdown`.
- The only code that knows pi's session format.

### CohereDictate — `Sources/cohere-dictate/main.swift`

On **LLM hotkey press**, alongside starting the microphone, on a background queue:
1. **Detect**: if the frontmost app is a terminal (Warp, Terminal, iTerm2, Ghostty), run `~/.local/bin/herdr agent
   list` (300 ms timeout) and take the `focused` agent. If it is `pi`, load its snapshot; ignore it if its `pid` is dead.
2. **Context**: pi snapshot when found; otherwise the existing Accessibility context (app, window, text around the
   cursor) — moved from key release to key press.
3. **Prompt prefix**: system message (instructions) + user message parts in order, most stable first:
   project (name + README) → recent conversation → files (pi), or app/window/before/after-cursor text (non-pi).
4. **Warm-up**: send the prefix to Splash with `max_tokens: 1`, result ignored, so Splash caches it.

On **release**: transcribe (~20 ms), append `Dictated: <text>` to the prefix, send the real request, paste the answer.
Unchanged: the 5 s timeout, the length sanity check, raw-transcript fallback, the wand icon.

## Prompt layout

```
system: You correct speech-recognition errors … (fixed text; for pi it names "a prompt dictated to the pi coding agent")
user:   Project: <name>\n<readme>\n\n                     ← stable per project: stays cached
        Recent conversation:\n<role>: <text>\n…\n\n       ← per pi turn: warmed at key press
        Files: <path>, <path>, …\n\n
        Dictated: <transcript>                             ← the only new text at release
```

## Failure behaviour — the person always gets their text

| Situation | Result |
|---|---|
| herdr missing / not running / slow (>300 ms) | Accessibility context, as today |
| focused agent isn't pi, or no snapshot, or its pid is dead | Accessibility context, as today |
| warm-up not finished or failed | real request runs uncached (as slow as today) |
| Splash down, >5 s, or answers instead of correcting | raw transcript pasted, as today |

The log line per dictation says which context was used (`pi: ClearStack` or the app name), the LLM time, and
`cached_tokens` from Splash's answer.

## Testing

1. Install the extension, `/reload` two pi panes in different projects; check both snapshot files.
2. Dictate a project term into each pane; the log names the right project and the correction uses its vocabulary.
3. Compare key-release → paste time and `cached_tokens` with and without the warm-up on the same sentences.
4. Non-pi apps (TextEdit, Safari) still work as before; with herdr stopped, pi panes fall back cleanly.

## Todo

- [x] pi extension `tools/pi/dictation-context.ts` + symlink; snapshot verified in the xplain.me pane (other panes: after `/reload`)
- [x] CohereDictate: detection + context at key press (herdr → snapshot, else Accessibility)
- [x] Prompt prefix builder + warm-up request; `cached_tokens` in the log
- [x] Tests 2–4 by spoken self-test (`say` + synthetic hotkey); test 1 in one pane
- [x] README; commit, push to fork

## Review

What was built (branch `pi-context`):
- `tools/pi/dictation-context.ts` (+ tests): snapshot per herdr pane. Code review caught that file paths built in
  codemode code were missed by a `path:"…"` regex; it now reads pi's own record of nested calls (`nestedCalls`) —
  on a real session it lists exactly the 10 files pi last read.
- `main.swift`: prompt built at key press in parallel with recording (herdr → pi snapshot, else Accessibility),
  warm-up request, prompt taken at release through the same serial queue (no cross-dictation mix-ups), herdr bounded
  to 300 ms (a stuck herdr can no longer freeze dictation — found in code review). Logs the context chosen and clips
  with no speech (they used to vanish silently).
- Found in testing: after idle, Splash's first answer takes ~9 s (35B model paged out; 4.6 GB swap in use), so the
  5 s timeout gave raw text. Added a fallback to Qwen's Token Plan, chosen by the warm-up: Splash answered it → Splash
  first; otherwise Qwen first. The Token Plan quota is exhausted until 2026-12-22 16:00 UTC, so Qwen is verified only
  up to its quota error.

Measured (spoken self-test, `say` into the mic, pi pane xplain.me): context in 12–22 ms; Splash warm → **234 ms,
1120 of 1155 prompt tokens cached**, "keep worm" → "keep warm"; Splash down → Qwen (quota error, 1.3 s) → Splash →
raw transcript pasted.

Open: verify Qwen after the quota resets; `/reload` the other pi panes; Chromium/Electron fields may give empty
context on their first dictation (context is now read at key press, before their accessibility tree is built).
