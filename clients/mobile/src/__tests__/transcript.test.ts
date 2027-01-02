import { describe, expect, it } from "vitest";
import { formatDuration } from "../lib/attention";
import { cutPath, formatCounts, formatSummary, lineNumber, parseUnifiedDiff, totalsOfFiles } from "../lib/diff";
import { argumentOf, foldTranscript, footerLabel, pathOfCall, tailProgressLines, workLabel } from "../lib/transcript";
import type { Message, Row, SessionState } from "../lib/types";

let n = 0;
const msg = (role: Message["role"], text: string, uiBlocks: Message["uiBlocks"] = []): Message => ({
  id: `${role}-${++n}`,
  role,
  content: text ? [{ type: "text", text }] : [],
  model: null,
  stopReason: null,
  toolCallId: null,
  toolName: null,
  isError: false,
  uiBlocks,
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
    expect(first.kind === "work" && first.tools.map((t) => [t.name, t.argument])).toEqual([["read", "a.ts"], ["grep", "x"]]);
    expect(turns[0]).toMatchObject({ index: 1, tools: 3, paths: ["a.ts"], open: false });
  });

  it("marks running tools, open turns without footers, and streaming partials", () => {
    const rows = [say("user", "Test it"), call("bash", { command: "npm test" }, false)];
    const active = foldTranscript({ session: session(rows, { running: true }) });
    const work = active.items.find((i) => i.kind === "work");
    expect(work?.kind === "work" && work.running).toBe(true);
    expect(work?.kind === "work" && work.tools[0].running).toBe(true);
    expect(active.items.some((i) => i.kind === "footer")).toBe(false);
    expect(active.turns[0].open).toBe(true);

    const streaming = foldTranscript({ session: session([say("user", "Hi")], { running: true, partial: msg("assistant", "Hel") }) });
    expect(streaming.items[streaming.items.length - 1]).toMatchObject({ kind: "prose", text: "Hel", streaming: true });

    // Live progress keeps the newest 6 lines instead of truncating at the first 6.
    const tenLines = Array.from({ length: 10 }, (_, i) => `line-${i + 1}`).join("\n") + "\n";
    expect(tailProgressLines(tenLines)).toBe("line-5\nline-6\nline-7\nline-8\nline-9\nline-10");
    const liveCall: Row = {
      type: "call",
      call: { type: "toolCall", id: "c-live", name: "bash", arguments: JSON.stringify({ command: "make" }) },
      result: null,
      progress: { callId: "c-live", tool: "bash", parentCallId: null, text: tenLines, uiBlocks: [] },
    };
    const withProgress = foldTranscript({ session: session([say("user", "Build"), liveCall], { running: true }) });
    const liveWork = withProgress.items.find((i) => i.kind === "work");
    expect(liveWork?.kind === "work" ? liveWork.tools[0].progressText : null).toBe("line-5\nline-6\nline-7\nline-8\nline-9\nline-10");
  });

  it("gives each finished turn a footer with known duration and preserves UI blocks and notices", () => {
    const first = say("user", "One");
    const rows = [first, say("assistant", "a"), say("user", "Two"), say("assistant", "b")];
    const durations = new Map([[first.type === "message" ? first.message.id : "", 42_000]]);
    const { turns, items } = foldTranscript({ session: session(rows), durations });
    expect(Object.keys(turns[0]).sort()).toEqual(["index", "key", "ms", "open", "paths", "tools"]);
    expect(footerLabel(turns[0], formatDuration)).toBe("Turn 1 · 42s");
    expect(footerLabel(turns[1], formatDuration)).toBe("Turn 2");
    expect(items.filter((i) => i.kind === "footer")).toHaveLength(2);

    const result = msg("toolResult", "", [{ type: "text", kind: "todo", text: "1. Ship" }]);
    const blockRows: Row[] = [say("user", "Go"), { type: "call", call: { type: "toolCall", id: "c", name: "todo", arguments: "{}" }, result }];
    expect(foldTranscript({ session: session(blockRows, { notices: ["Compacted"] }) }).items.map((i) => i.kind)).toEqual(["prompt", "work", "block", "footer", "notice"]);
  });
});

describe("labels", () => {
  it("formats work labels, call arguments, and changed file paths", () => {
    expect(workLabel(false, 7, 42_000, formatDuration)).toBe("Worked 42s · 7 tools");
    expect(workLabel(true, 1, 18_000, formatDuration)).toBe("Working 18s · 1 tool");
    expect(workLabel(false, 2, null, formatDuration)).toBe("Worked · 2 tools");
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
    expect(lines.map((l) => [l.kind, l.old, l.new])).toEqual([["context", 10, 10], ["removed", 11, null], ["added", null, 11], ["added", null, 12]]);
    expect(lines.map(lineNumber)).toEqual([10, 11, 11, 12]);
  });

  it("formats counts with a true minus, totals, and start-truncated paths", () => {
    expect(formatCounts(42, 11)).toBe("+42 −11");
    expect(formatSummary(totalsOfFiles([{ added: 40, removed: 10 }, { added: 2, removed: 1 }, { added: null, removed: null }]))).toBe("3 files · +42 −11");
    expect(cutPath("clients/mobile/src/products/coding_agent/ChangesSheet.tsx", 32)).toBe("…/coding_agent/ChangesSheet.tsx");
  });
});
