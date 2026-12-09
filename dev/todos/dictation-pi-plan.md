# Dictation into pi — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** With the LLM hotkey (⌃⌥⇧Space) in a pi pane, Splash corrects dictation using the project's README opening, the recent pi conversation and the files pi touched — all gathered at key press, in parallel with recording.

**Architecture:** A pi extension keeps a snapshot file per herdr pane (`~/.cache/cohere-dictate/pi/<pane>.json`). At key press CohereDictate asks `herdr agent list` for the focused pane; if it's pi it builds the prompt (minus the dictated text) from that snapshot, otherwise from the focused field via Accessibility, and sends it to Splash once to warm its prompt cache. At release it appends the transcript and sends the real request.

**Tech Stack:** Swift 6.4 / AppKit / Carbon (CohereDictate), TypeScript pi extension (Node 22, `node:test` with `--experimental-strip-types`), herdr CLI, Splash (OpenAI-style chat completions).

Spec: `dev/todos/dictation-pi.md`. Repo: `/Volumes/T5 EVO/offloaded-from-macbook/Users/kamil/Development/_VENDOR/cohere-metal`, branch `pi-context`.

## Facts the code relies on

- `herdr agent list` prints `{"result":{"agents":[{"agent":"pi","focused":true,"pane_id":"w4Q:pW","cwd":…},…]}}`.
- Every herdr pane has `HERDR_PANE_ID` in its environment. herdr is at `~/.local/bin/herdr`.
- pi session entries: `{type:"message", message:{role, content}}`; `content` is a string or blocks
  `{type:"text",text}`, `{type:"thinking",…}`, `{type:"toolCall",name,arguments}`.
- File paths in tool calls appear as `arguments.path` (read, edit) **and** inside codemode's `arguments.code` as
  `path:"…"` (codemode is this machine's most common tool call). Many are pi's own skill files — keep only project paths.
- Warp's bundle id is `dev.warp.Warp-Stable`.
- Splash: `reasoning_effort: "none"` is required; `usage.prompt_tokens_details.cached_tokens` reports cache reuse.

## Files

- Create `tools/pi/dictation-context.ts` — the pi extension (only code that knows pi's session format).
- Create `tools/pi/dictation-context.test.ts` — unit tests for its two pure functions.
- Modify `Sources/cohere-dictate/main.swift` — detection, prompt prefix at key press, warm-up, correction from prefix.
- Modify `README.md` — Dictation section.

---

### Task 1: Extension — pure functions, test first

**Files:** Create `tools/pi/dictation-context.test.ts`, `tools/pi/dictation-context.ts`

- [ ] **Step 1: Write the failing tests** — `tools/pi/dictation-context.test.ts`:

```ts
import { test } from "node:test";
import assert from "node:assert/strict";
import { recentMessages, recentFiles } from "./dictation-context.ts";

const msg = (role: string, content: unknown) => ({ type: "message", message: { role, content } });
const call = (args: Record<string, unknown>) => msg("assistant", [{ type: "toolCall", name: "x", arguments: args }]);

test("recentMessages keeps user/assistant text, drops tools and thinking, trims, keeps the last 10", () => {
  const branch = [
    msg("user", "first"),
    msg("assistant", [{ type: "thinking", thinking: "hmm" }, { type: "text", text: "reply" }, { type: "toolCall", name: "bash", arguments: {} }]),
    msg("toolResult", [{ type: "text", text: "tool output" }]),
    msg("user", [{ type: "text", text: "x".repeat(500) }]),
    { type: "compaction" },
  ];
  assert.deepEqual(recentMessages(branch), [
    { role: "user", text: "first" },
    { role: "assistant", text: "reply" },
    { role: "user", text: "x".repeat(400) },
  ]);
  const many = Array.from({ length: 12 }, (_, i) => msg("user", `m${i}`));
  assert.deepEqual(recentMessages(many).map((m) => m.text), ["m2", "m3", "m4", "m5", "m6", "m7", "m8", "m9", "m10", "m11"]);
});

test("recentFiles takes path args and codemode path:, project files only, newest first, distinct, max 10", () => {
  const cwd = "/p/proj";
  const branch = [
    call({ path: "/p/proj/a.swift" }),
    call({ code: 'await tools.read({path:"/p/proj/b.ts"}); tools.read({path: "src/c.ts"})' }),
    call({ path: "/Users/k/.pi/agent/skills/cr/SKILL.md" }),
    call({ path: "/p/proj/a.swift" }),
    msg("user", "path:\"/p/proj/not-a-tool.ts\""),
  ];
  assert.deepEqual(recentFiles(branch, cwd), ["a.swift", "src/c.ts", "b.ts"]);
  const many = Array.from({ length: 12 }, (_, i) => call({ path: `/p/proj/f${i}` }));
  assert.equal(recentFiles(many, cwd).length, 10);
  assert.equal(recentFiles(many, cwd)[0], "f11");
});
```

- [ ] **Step 2: Run it, expect failure**

Run: `node --experimental-strip-types --test tools/pi/dictation-context.test.ts`
Expected: FAIL — cannot find module `./dictation-context.ts`.

- [ ] **Step 3: Write the extension** — `tools/pi/dictation-context.ts`:

```ts
// Keeps a snapshot of this pi session's context for CohereDictate (cohere-metal, Sources/cohere-dictate): the
// project, its README opening, the recent conversation and the files pi touched. CohereDictate reads it when the
// dictation hotkey is pressed in this herdr pane, so it never waits on pi. Does nothing outside herdr.
// Install: ln -s <repo>/tools/pi/dictation-context.ts ~/.pi/agent/extensions/dictation-context.ts
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

const DIR = path.join(os.homedir(), ".cache", "cohere-dictate", "pi");

type Message = { role: string; text: string };

/** The last 10 user/assistant text messages of the branch, 400 characters each. */
export function recentMessages(branch: any[]): Message[] {
  const messages: Message[] = [];
  for (const entry of branch) {
    if (entry.type !== "message") continue;
    const { role, content } = entry.message;
    if (role !== "user" && role !== "assistant") continue;
    const text = typeof content === "string" ? content
      : content.filter((block: any) => block.type === "text").map((block: any) => block.text).join("\n");
    if (text.trim()) messages.push({ role, text: text.trim().slice(0, 400) });
  }
  return messages.slice(-10);
}

/** Up to 10 project files pi's tool calls named, newest first: `path` arguments, and `path:"…"` in codemode code. */
export function recentFiles(branch: any[], cwd: string): string[] {
  const named: string[] = [];
  for (const entry of branch) {
    if (entry.type !== "message" || entry.message.role !== "assistant" || !Array.isArray(entry.message.content)) continue;
    for (const block of entry.message.content) {
      if (block.type !== "toolCall") continue;
      const args = block.arguments ?? {};
      if (typeof args.path === "string") named.push(args.path);
      if (typeof args.code === "string") {
        for (const match of args.code.matchAll(/path\s*:\s*["'`]([^"'`]+)["'`]/g)) named.push(match[1]);
      }
    }
  }
  const files: string[] = [];
  for (const name of named.reverse()) {
    const relative = path.relative(cwd, path.resolve(cwd, name));
    if (!relative || relative.startsWith("..") || path.isAbsolute(relative) || files.includes(relative)) continue;
    files.push(relative);
    if (files.length === 10) break;
  }
  return files;
}

/** The first 1,500 characters of the project's README.md (any case), or "". */
function readmeOpening(cwd: string): string {
  try {
    const name = fs.readdirSync(cwd).find((file) => /^readme\.md$/i.test(file));
    return name ? fs.readFileSync(path.join(cwd, name), "utf8").slice(0, 1500) : "";
  } catch {
    return "";
  }
}

export default function (pi: ExtensionAPI) {
  const pane = process.env.HERDR_PANE_ID;
  if (!pane) return;
  const file = path.join(DIR, `${pane.replaceAll(":", "_")}.json`);
  let readme = "";
  const write = (ctx: ExtensionContext) => {
    try {
      const branch = ctx.sessionManager.getBranch();
      const snapshot = { pid: process.pid, cwd: ctx.cwd, project: path.basename(ctx.cwd), readme,
                         recent: recentMessages(branch), files: recentFiles(branch, ctx.cwd) };
      fs.mkdirSync(DIR, { recursive: true });
      fs.writeFileSync(`${file}.tmp`, JSON.stringify(snapshot));
      fs.renameSync(`${file}.tmp`, file);  // a reader never sees half a file
    } catch {
      // Context for dictation is a nicety: never disturb pi.
    }
  };
  pi.on("session_start", async (_event, ctx) => { readme = readmeOpening(ctx.cwd); write(ctx); });
  pi.on("agent_end", async (_event, ctx) => write(ctx));
  pi.on("session_shutdown", async () => { try { fs.unlinkSync(file); } catch {} });
}
```

- [ ] **Step 4: Run the tests, expect pass**

Run: `node --experimental-strip-types --test tools/pi/dictation-context.test.ts`
Expected: `# pass 2`, `# fail 0` (an ExperimentalWarning about type stripping is fine).

- [ ] **Step 5: Commit**

```bash
git add tools/pi/dictation-context.ts tools/pi/dictation-context.test.ts
git commit -m "tools/pi/dictation-context.ts: pi extension keeping a context snapshot per herdr pane"
```

### Task 2: Install the extension and check live snapshots

**Files:** none in the repo (a symlink in `~/.pi/agent/extensions/`)

- [ ] **Step 1: Symlink**

```bash
ln -s "$PWD/tools/pi/dictation-context.ts" ~/.pi/agent/extensions/dictation-context.ts
```

- [ ] **Step 2: Load it** — the user runs `/reload` in two pi panes with different projects (e.g. ClearStack and
  xplain.me), and lets each finish one turn (or just reloads: `session_start` writes the file too).

- [ ] **Step 3: Check the files**

Run: `for f in ~/.cache/cohere-dictate/pi/*.json; do python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(sys.argv[1].rsplit("/",1)[1], d["project"], d["pid"], len(d["readme"]), len(d["recent"]), d["files"][:3])' "$f"; done`
Expected: one line per reloaded pane, its project name, a live pid, README length ≤ 1500, up to 10 messages, project-relative files.

### Task 3: CohereDictate — the prompt is built at key press

**Files:** Modify `Sources/cohere-dictate/main.swift` (lines 133–233 and the hotkey handler at 265–277)

- [ ] **Step 1: Replace `stopRecording`, `Context` and `correct`** (lines 133–233, from `func stopRecording(useLLM: Bool) {`
  through the end of `correct`), keeping `enableAccessibilityTree` and `readContext` exactly as they are, with:

```swift
func stopRecording(useLLM: Bool) {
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
        // The prompt was built at key press; this waits only if that is still running.
        guard useLLM, let prompt = contextQueue.sync(execute: { pendingPrompt }) else {
            DispatchQueue.main.async { paste(text) }
            return
        }
        DispatchQueue.main.async { if recordingWith == 0 { showIcon(recording: false, correcting: true) } }
        correct(text, prompt: prompt) { fixed in
            DispatchQueue.main.async {
                if recordingWith == 0 { showIcon(recording: false) }
                paste(fixed)
            }
        }
    }
}

/// Where the text is going: the app, its window (a browser's page title) and the text around the cursor.
struct Context { var app = "", window = "", before = "", after = "" }

/// Everything sent to the LLM except the dictated text, most stable first so the LLM's prompt cache covers it.
struct Prompt { var system: String; var prefix: String; var label: String }

let contextQueue = DispatchQueue(label: "context")  // builds the prompt at key press; owns pendingPrompt
var pendingPrompt: Prompt?

/// The prompt for wherever the text is going: the focused pi pane's snapshot, or else the focused field's text.
func buildPrompt() -> Prompt {
    if let pi = focusedPiSnapshot() {
        let recent = pi.recent.map { "\($0.role): \($0.text)" }.joined(separator: "\n")
        return Prompt(system: """
            You correct speech-recognition errors. The user dictated a prompt for the pi coding agent, which works on \
            the project below. Using the project description, the recent conversation and the files, fix only words \
            that were clearly misheard (names, technical terms, code identifiers, file names). Do not rephrase, answer, \
            explain or add anything. Output only the corrected dictated text.
            """,
            prefix: "Project: \(pi.project)\n\(pi.readme)\n\nRecent conversation:\n\(recent)\n\nFiles: \(pi.files.joined(separator: ", "))\n\n",
            label: "pi: \(pi.project)")
    }
    let context = readContext()
    return Prompt(system: """
        You correct speech-recognition errors. The user dictated text that will be inserted at the cursor in \(context.app). \
        Using the window title and the text around the cursor, fix only words that were clearly misheard (names, technical \
        terms, code identifiers), and match the casing and style of the surrounding text. Do not rephrase, answer, explain \
        or add anything. Output only the corrected dictated text.
        """,
        prefix: "Window: \(context.window)\nText before the cursor: \(context.before)\nText after the cursor: \(context.after)\n",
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
    guard (try? herdr.run()) != nil else { return nil }
    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(300)) { if herdr.isRunning { herdr.terminate() } }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    herdr.waitUntilExit()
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

/// Sends the prompt, with the dictated text appended when there is one, to the LLM.
func ask(_ prompt: Prompt, dictated: String?, maxTokens: Int, done: @escaping (Data?, Error?, Double) -> Void) {
    let user = prompt.prefix + (dictated.map { "Dictated: \($0)" } ?? "")
    let body: [String: Any] = ["model": llmModel, "temperature": 0, "max_tokens": maxTokens,
                               "reasoning_effort": "none",  // thinking models would spend the whole budget thinking
                               "messages": [["role": "system", "content": prompt.system], ["role": "user", "content": user]]]
    var request = URLRequest(url: llmURL, timeoutInterval: 5)  // a busy local server can take a few seconds
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try? JSONSerialization.data(withJSONObject: body)
    let t0 = Date()
    URLSession.shared.dataTask(with: request) { data, _, error in done(data, error, Date().timeIntervalSince(t0) * 1000) }.resume()
}

/// Has the LLM process the prompt while the person is still speaking, so it is cached when the real request comes.
func warmUp(_ prompt: Prompt) {
    ask(prompt, dictated: nil, maxTokens: 1) { _, error, ms in
        if let error { log(String(format: "LLM warm-up failed after %.0f ms: %@", ms, error.localizedDescription)) }
    }
}

/// Asks the local LLM to fix misheard words from the context. Falls back to the transcript as it is when the LLM is
/// down, slower than 5 s, or answers with something that isn't a correction (empty, or half or twice as long).
func correct(_ text: String, prompt: Prompt, done: @escaping (String) -> Void) {
    ask(prompt, dictated: text, maxTokens: text.utf8.count + 64) { data, error, ms in
        guard let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]], let message = choices.first?["message"] as? [String: Any],
              let fixed = (message["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            log(String(format: "LLM failed after %.0f ms (%@); pasting the transcript", ms, error?.localizedDescription ?? "bad answer"))
            return done(text)
        }
        let ratio = Double(fixed.count) / Double(text.count)
        guard !fixed.isEmpty, ratio >= 0.5, ratio <= 2 else {
            log(String(format: "LLM answer ignored after %.0f ms (not a correction): %@", ms, fixed))
            return done(text)
        }
        let usage = json["usage"] as? [String: Any]
        let cached = (usage?["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int ?? 0
        log(String(format: "LLM %.0f ms, %d of %d prompt tokens cached (%@): %@", ms, cached,
                   usage?["prompt_tokens"] as? Int ?? 0, prompt.label, fixed == text ? "unchanged" : "→ " + fixed))
        done(fixed)
    }
}
```

- [ ] **Step 2: Build the prompt at key press** — in the hotkey handler replace

```swift
    if pressed && recordingWith == 0 {
        recordingWith = id.id
        if id.id == 2 { enableAccessibilityTree() }
        startRecording()
    }
```

with

```swift
    if pressed && recordingWith == 0 {
        recordingWith = id.id
        if id.id == 2 { enableAccessibilityTree() }
        startRecording()
        if id.id == 2 {
            // In parallel with recording: find where the text goes, build the prompt, and warm the LLM's cache with it.
            contextQueue.async {
                let prompt = buildPrompt()
                pendingPrompt = prompt
                warmUp(prompt)
            }
        }
    }
```

- [ ] **Step 3: Build**

Run: `swift build -c release --product cohere-dictate 2>&1 | grep -E 'error:|Build complete'`
Expected: `Build complete!`

- [ ] **Step 4: Commit**

```bash
git add Sources/cohere-dictate/main.swift
git commit -m "cohere-dictate: build the LLM prompt at key press, from the focused pi pane or field, and warm the cache"
```

### Task 4: Test end to end

- [ ] **Step 1: Package and launch with a log**

```bash
pkill -f CohereDictate.app/Contents/MacOS/cohere-dictate; tools/make-dictate-app.sh
tccutil reset Accessibility local.cohere-dictate
open --stdout "$LOG" --stderr "$LOG" ~/Applications/CohereDictate.app   # LOG = a file in the scratchpad
```

The user grants Accessibility again (rebuild = new app to macOS).

- [ ] **Step 2: Dictate in two pi panes** — the user holds ⌃⌥⇧Space in the ClearStack pi pane and in the xplain.me pi
  pane and says a sentence with a project term in each. Expected log lines: `(pi: ClearStack)` and `(pi: xplain.me)`.

- [ ] **Step 3: Check the cache** — dictate twice in the same pane. Expected: `cached_tokens` close to the prompt size
  on the real requests; compare LLM ms with the 2–5 s seen before the warm-up.

- [ ] **Step 4: Fallbacks** — ⌃⌥⇧Space in TextEdit logs `(TextEdit)`; ⌃⌥Space still pastes raw and instantly.

### Task 5: Docs, review, push

**Files:** Modify `README.md` (Dictation section), `dev/todos/dictation-pi.md` (Review)

- [ ] **Step 1: README** — after the paragraph about the hotkey setting, add:

```markdown
Hold **⌃⌥⇧Space** instead to have a local LLM fix misheard words before pasting (default: [Splash](https://github.com/incoai) on `localhost:8000`; set `llmURL` and `llmModel` for another OpenAI-style server). It reads the focused field's text around the cursor, or, in a [herdr](https://herdr.dev) pane running pi, the project's README opening, the recent conversation and the files pi touched: install `tools/pi/dictation-context.ts` with `ln -s "$PWD/tools/pi/dictation-context.ts" ~/.pi/agent/extensions/`. All of it is gathered while you speak, and the LLM pre-processes it before you let go.
```

- [ ] **Step 2: Fill the spec's Review section and tick its Todo** with what was verified (Task 4 results).

- [ ] **Step 3: Commit and push**

```bash
git add README.md dev/todos/dictation-pi.md
git commit -m "README and review: project-aware dictation into pi"
git push fork pi-context
```
