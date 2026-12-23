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
