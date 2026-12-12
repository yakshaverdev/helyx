import { describe, expect, it } from "vitest";
import { formatCounts, formatSummary, lineNumber, parseUnifiedDiff, totalsOfFiles, cutPath } from "../lib/diff";
import { argumentOf, foldTranscript, footerLabel, pathOfCall, workLabel } from "../lib/transcript";
import { formatDuration } from "../lib/attention";
import type { Message, Row, SessionState } from "../lib/types";

let n = 0;
const msg = (role: Message["role"], text: string): Message => ({
  id: `${role}-${++n}`,
  role,
  content: text ? [{ type: "text", text }] : [],
  model: null,
  stopReason: null,
  toolCallId: null,
  toolName: null,
  isError: false,
  uiBlocks: [],
});
const say = (role: Message["role"], text: string): Row => ({ type: "message", message: msg(role, text) });
const call = (name: string, args: object, done = true): Row => ({
  type: "call",
  call: { type: "toolCall", id: `c-${++n}`, name, arguments: JSON.stringify(args) },
  result: done ? msg("toolResult", "ok") : null,
});

function session(rows: Row[], extra: Partial<SessionState> = {}): Pick<SessionState, "rows" | "partial" | "running" | "notices"> {
  return { rows, partial: null, running: false, notices: [], ...extra };
}

describe("foldTranscript", () => {
  it("folds consecutive tool calls into one work group per stretch", () => {
    const rows = [say("user", "Fix it"), call("read", { path: "a.ts" }), call("grep", { pattern: "x" }), say("assistant", "Found it."), call("edit", { path: "a.ts" }), say("assistant", "Done.")];
    const { items, turns } = foldTranscript({ session: session(rows) });
    expect(items.map((i) => i.kind)).toEqual(["prompt", "work", "prose", "work", "prose", "footer"]);
    const first = items[1];
    expect(first.kind === "work" && first.tools.map((t) => [t.name, t.argument])).toEqual([
      ["read", "a.ts"],
      ["grep", "x"],
    ]);
    expect(turns[0]).toMatchObject({ index: 1, tools: 3, paths: ["a.ts"], open: false });
  });

  it("marks the running tool and the open turn, with no footer while it runs", () => {
    const rows = [say("user", "Test it"), call("bash", { command: "npm test" }, false)];
    const { items, turns } = foldTranscript({ session: session(rows, { running: true }) });
    const work = items.find((i) => i.kind === "work");
    expect(work?.kind === "work" && work.running).toBe(true);
    expect(work?.kind === "work" && work.tools[0].running).toBe(true);
    expect(items.some((i) => i.kind === "footer")).toBe(false);
    expect(turns[0].open).toBe(true);
  });

  it("adds the streaming partial as prose with a caret", () => {
    const { items } = foldTranscript({ session: session([say("user", "Hi")], { running: true, partial: msg("assistant", "Hel") }) });
    expect(items[items.length - 1]).toMatchObject({ kind: "prose", text: "Hel", streaming: true });
  });

  it("matches the prompt and skips an unrelated checkpoint, and the turn time when known", () => {
    const first = say("user", "One");
    const rows = [first, say("assistant", "a"), say("user", "Two"), say("assistant", "b")];
    const checkpoints = [
      { turnId: "unknown", refName: "r2", sha: "9f2c41a7", createdAt: 2 },
      { turnId: first.type === "message" ? first.message.id : "", refName: "r1", sha: "4be01c2d", createdAt: 1 },
    ];
    const durations = new Map([[first.type === "message" ? first.message.id : "", 42_000]]);
    const { turns, items } = foldTranscript({ session: session(rows), checkpoints, durations });
    expect(turns.map((t) => t.checkpoint?.turnId)).toEqual([checkpoints[1].turnId, undefined]);
    expect(footerLabel(turns[0], formatDuration)).toBe("Turn 1 · 42s");
    expect(footerLabel(turns[1], formatDuration)).toBe("Turn 2");
    expect(items.filter((i) => i.kind === "footer")).toHaveLength(2);
  });

  it("keeps the UI blocks of results and the notices", () => {
    const result = msg("toolResult", "");
    result.uiBlocks = [{ type: "text", kind: "todo", text: "1. Ship" }];
    const rows: Row[] = [say("user", "Go"), { type: "call", call: { type: "toolCall", id: "c", name: "todo", arguments: "{}" }, result }];
    const { items } = foldTranscript({ session: session(rows, { notices: ["Compacted"] }) });
    expect(items.map((i) => i.kind)).toEqual(["prompt", "work", "block", "footer", "notice"]);
  });
});

describe("labels", () => {
  it("says the work of a group", () => {
    expect(workLabel(false, 7, 42_000, formatDuration)).toBe("Worked 42s · 7 tools");
    expect(workLabel(true, 1, 18_000, formatDuration)).toBe("Working 18s · 1 tool");
    expect(workLabel(false, 2, null, formatDuration)).toBe("Worked · 2 tools");
  });

  it("finds the main argument and the changed file of a call", () => {
    expect(argumentOf(JSON.stringify({ command: "npm test\n--watch" }))).toBe("npm test");
    expect(argumentOf("not json")).toBe("");
    expect(pathOfCall("edit", JSON.stringify({ file_path: "src/a.ts" }))).toBe("src/a.ts");
    expect(pathOfCall("read", JSON.stringify({ path: "src/a.ts" }))).toBeNull();
  });
});

describe("unified diffs", () => {
  const TEXT = `diff --git a/src/a.ts b/src/a.ts
--- a/src/a.ts
+++ b/src/a.ts
@@ -10,3 +10,4 @@ fn
 keep
-old
+new
+more
`;

  it("numbers each line from its hunk", () => {
    const [file] = parseUnifiedDiff(TEXT);
    expect(file).toMatchObject({ path: "src/a.ts", added: 2, removed: 1 });
    const lines = file.hunks[0].lines;
    expect(lines.map((l) => [l.kind, l.old, l.new])).toEqual([
      ["context", 10, 10],
      ["removed", 11, null],
      ["added", null, 11],
      ["added", null, 12],
    ]);
    expect(lines.map(lineNumber)).toEqual([10, 11, 11, 12]);
  });

  it("formats the counts with a true minus", () => {
    expect(formatCounts(42, 11)).toBe("+42 −11");
    expect(formatSummary(totalsOfFiles([{ added: 40, removed: 10 }, { added: 2, removed: 1 }, { added: null, removed: null }]))).toBe("3 files · +42 −11");
  });

  it("cuts a long path at the start", () => {
    expect(cutPath("clients/mobile/src/products/coding_agent/ChangesSheet.tsx", 32)).toBe("…/coding_agent/ChangesSheet.tsx");
  });
});
