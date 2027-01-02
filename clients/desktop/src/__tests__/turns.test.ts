import { describe, expect, it } from "vitest";
import { addCite, citeOfDiff, citeOfFile, composeMessage } from "../lib/cites";
import { foldTurns } from "../lib/turns";
import { call, result, text, user } from "./fixtures";

const NONE = new Set<string>();
const MESSAGES = [
  user("u1", "First"),
  call("a1", "read", { path: "a.ex" }),
  result("r1", "a1-c", "read", "ok"),
  call("a2", "bash", { command: "mix test" }),
  result("r2", "a2-c", "bash", "ok"),
  text("a3", "Done."),
  user("u2", "Second"),
  text("a4", "Working on it"),
];

describe("turns and cites", () => {
  it("folds turns at prompts with tool counts, open tail state, and promptless prefixes", () => {
    expect(foldTurns(MESSAGES, NONE, false).map((t) => [t.index, t.key, t.tools, t.open])).toEqual([
      [1, "u1", 2, false],
      [2, "u2", 0, false],
    ]);
    expect(foldTurns(MESSAGES, NONE, true).map((t) => t.open)).toEqual([false, true]);
    expect(foldTurns([text("a0", "A provider turn"), user("u1", "Next")], NONE, false).map((t) => t.key)).toEqual(["a0:0", "u1"]);

    // Live ephemeral tool_progress populates running call output/ui_blocks without altering final tool results.
    const liveBlock = { kind: "code_trace" as const, text: "1 call", duration_ms: 12, total: 1, failed: 0, calls: [] };
    const liveProgress = {
      "a2-c": { call_id: "a2-c", tool: "bash", text: "running test 1/3", ui_blocks: [liveBlock] },
    };
    const runningTurn = foldTurns([user("u1", "Run"), call("a2", "bash", { command: "mix test" })], NONE, true, liveProgress)[0];
    const runningTools = runningTurn.rows.find((r) => r.kind === "tools");
    expect(runningTools && runningTools.kind === "tools" ? runningTools.calls[0] : null).toMatchObject({
      state: "running",
      output: "running test 1/3",
      ui_blocks: [liveBlock],
    });
    // Live non-diff UI blocks (e.g. Codemode code_trace) surface as a live blocks row while running.
    const liveBlocksRow = runningTurn.rows.find((r) => r.kind === "blocks");
    expect(liveBlocksRow && liveBlocksRow.kind === "blocks" ? liveBlocksRow.blocks : null).toEqual([liveBlock]);

    // Nested child progress (e.g. Bash inside Codemode) surfaces live output on its parent call row.
    const nestedProgress = {
      "a2-c": { call_id: "a2-c", tool: "codemode", ui_blocks: [liveBlock] },
      "nested-1": { call_id: "nested-1", tool: "bash", parent_call_id: "a2-c", text: "nested step 1" },
      "nested-2": { call_id: "nested-2", tool: "bash", parent_call_id: "a2-c", text: "nested step 2" },
    };
    const nestedTurn = foldTurns([user("u1", "Run"), call("a2", "codemode", { code: "..." })], NONE, true, nestedProgress)[0];
    const nestedTools = nestedTurn.rows.find((r) => r.kind === "tools");
    expect(nestedTools && nestedTools.kind === "tools" ? nestedTools.calls[0] : null).toMatchObject({
      state: "running",
      output: "nested step 2",
      ui_blocks: [liveBlock],
    });

    const finishedTurn = foldTurns(
      [user("u1", "Run"), call("a2", "bash", { command: "mix test" }), result("r2", "a2-c", "bash", "all passed")],
      NONE,
      false,
      liveProgress,
    )[0];
    const finishedTools = finishedTurn.rows.find((r) => r.kind === "tools");
    expect(finishedTools && finishedTools.kind === "tools" ? finishedTools.calls[0] : null).toMatchObject({
      state: "ok",
      output: "all passed",
      ui_blocks: [],
    });
    expect(finishedTurn.rows.find((r) => r.kind === "blocks")).toBeUndefined();
  });

  it("formats diff and file cites, deduplicates them, and composes messages", () => {
    const lines = [
      { kind: "removed" as const, text: "old", old: 17, new: null },
      { kind: "added" as const, text: "new", old: null, new: 17 },
      { kind: "added" as const, text: "more", old: null, new: 18 },
    ];
    const diffCite = citeOfDiff("lib/helyx/auth/token.ex", lines);
    expect(diffCite.ref).toBe("token.ex:17-18");
    expect(diffCite.text).toContain("lib/helyx/auth/token.ex:17-18");
    expect(diffCite.text).toContain("-old\n+new\n+more");
    expect(citeOfDiff("a/b.ex", [lines[1]]).ref).toBe("b.ex:17");

    expect(citeOfFile("src/shell/regions.ts", 12, "export const x = 1;")).toEqual({
      ref: "regions.ts:12",
      text: "src/shell/regions.ts:12\n```\nexport const x = 1;\n```\n",
    });

    const single = citeOfDiff("a.ex", lines);
    expect(addCite(addCite([], single), single)).toHaveLength(1);

    const composed = composeMessage("  Why this change?  ", [citeOfFile("a.ts", 1, "x"), citeOfFile("b.ts", 2, "y")]);
    expect(composed).toBe("a.ts:1\n```\nx\n```\n\nb.ts:2\n```\ny\n```\n\nWhy this change?");
    expect(composeMessage("Only text", [])).toBe("Only text");
    expect(composeMessage("", [citeOfFile("a.ts", 1, "x")])).toBe("a.ts:1\n```\nx\n```");
  });
});
