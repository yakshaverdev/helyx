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

describe("foldTurns", () => {
  it("opens a turn at each prompt and counts its tool calls", () => {
    const turns = foldTurns(MESSAGES, NONE, false);
    expect(turns.map((t) => [t.index, t.key, t.tools, t.open])).toEqual([
      [1, "u1", 2, false],
      [2, "u2", 0, false],
    ]);
  });

  it("marks the last turn as open while it runs", () => {
    const turns = foldTurns(MESSAGES, NONE, true);
    expect(turns.map((t) => t.open)).toEqual([false, true]);
  });

  it("makes a turn for a transcript that starts with no prompt", () => {
    const turns = foldTurns([text("a0", "A provider turn"), user("u1", "Next")], NONE, false);
    expect(turns.map((t) => t.key)).toEqual(["a0:0", "u1"]);
  });
});

describe("cites", () => {
  const lines = [
    { kind: "removed" as const, text: "old", old: 17, new: null },
    { kind: "added" as const, text: "new", old: null, new: 17 },
    { kind: "added" as const, text: "more", old: null, new: 18 },
  ];

  it("names a cite of diff lines by its file and its line range", () => {
    const cite = citeOfDiff("lib/helyx/auth/token.ex", lines);
    expect(cite.ref).toBe("token.ex:17-18");
    expect(cite.text).toContain("lib/helyx/auth/token.ex:17-18");
    expect(cite.text).toContain("-old\n+new\n+more");
    expect(citeOfDiff("a/b.ex", [lines[1]]).ref).toBe("b.ex:17");
  });

  it("names a cite of one line of a file", () => {
    expect(citeOfFile("src/shell/regions.ts", 12, "export const x = 1;")).toEqual({ ref: "regions.ts:12", text: "src/shell/regions.ts:12\n```\nexport const x = 1;\n```\n" });
  });

  it("adds a cite once", () => {
    const cite = citeOfDiff("a.ex", lines);
    expect(addCite(addCite([], cite), cite)).toHaveLength(1);
  });

  it("puts each cite before the text of the message", () => {
    const message = composeMessage("  Why this change?  ", [citeOfFile("a.ts", 1, "x"), citeOfFile("b.ts", 2, "y")]);
    expect(message).toBe("a.ts:1\n```\nx\n```\n\nb.ts:2\n```\ny\n```\n\nWhy this change?");
    expect(composeMessage("Only text", [])).toBe("Only text");
    expect(composeMessage("", [citeOfFile("a.ts", 1, "x")])).toBe("a.ts:1\n```\nx\n```");
  });
});
