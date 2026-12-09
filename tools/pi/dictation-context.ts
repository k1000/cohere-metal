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

/** Up to 10 project files pi's tool calls named, newest first: `path` arguments of tool calls, and of the calls codemode made (`nestedCalls` on tool results). */
export function recentFiles(branch: any[], cwd: string): string[] {
  const named: string[] = [];
  for (const entry of branch) {
    if (entry.type !== "message") continue;
    const message = entry.message;
    if (message.role === "assistant" && Array.isArray(message.content))
      for (const block of message.content)
        if (block.type === "toolCall" && typeof block.arguments?.path === "string") named.push(block.arguments.path);
    for (const call of message.nestedCalls?.calls ?? [])
      if (typeof call.arguments?.path === "string") named.push(call.arguments.path);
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
