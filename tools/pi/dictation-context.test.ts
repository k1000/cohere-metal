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

test("recentFiles takes path args and nestedCalls, project files only, newest first, distinct, max 10", () => {
  const cwd = "/p/proj";
  const branch = [
    call({ path: "/p/proj/a.swift" }),
    { type: "message", message: { role: "toolResult", content: [], nestedCalls: { calls: [{ name: "read", arguments: { path: "/p/proj/b.ts" } }, { name: "read", arguments: { path: "src/c.ts" } }], complete: true } } },
    call({ path: "/Users/k/.pi/agent/skills/cr/SKILL.md" }),
    call({ path: "/p/proj/a.swift" }),
    msg("user", "path:\"/p/proj/not-a-tool.ts\""),
  ];
  assert.deepEqual(recentFiles(branch, cwd), ["a.swift", "src/c.ts", "b.ts"]);
  const many = Array.from({ length: 12 }, (_, i) => call({ path: `/p/proj/f${i}` }));
  assert.equal(recentFiles(many, cwd).length, 10);
  assert.equal(recentFiles(many, cwd)[0], "f11");
});
