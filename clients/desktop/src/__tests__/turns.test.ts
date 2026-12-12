import { describe, expect, it } from "vitest";
import { addCite, citeOfDiff, citeOfFile, composeMessage } from "../lib/cites";
import { assignCheckpoints, foldTurns } from "../lib/turns";
import type { Checkpoint } from "../lib/types";
import { call, result, text, user } from "./fixtures";

const NONE = new Set<string>();
const checkpoint = (n: number): Checkpoint => ({ turn_id: `u${n}`, ref_name: `refs/helyx/checkpoints/s1/turn-${n}`, sha: `abc000${n}`, created_at: n * 1000 });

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

describe("assignCheckpoints", () => {
  it("gives each finished turn its checkpoint and the one before", () => {
    const turns = foldTurns(MESSAGES, NONE, false);
    const map = assignCheckpoints(turns, [checkpoint(2), checkpoint(1)]);
    expect(map.get("u1")).toEqual({ checkpoint: checkpoint(1), previous: null });
    expect(map.get("u2")).toEqual({ checkpoint: checkpoint(2), previous: checkpoint(1) });
  });

  it("gives an open turn no checkpoint", () => {
    const turns = foldTurns(MESSAGES, NONE, true);
    const map = assignCheckpoints(turns, [checkpoint(1)]);
    expect(map.get("u1")?.checkpoint.turn_id).toBe("u1");
    expect(map.has("u2")).toBe(false);
  });

  it("does not attach an unrelated checkpoint to a failed turn", () => {
    const turns = foldTurns(MESSAGES, NONE, false);
    const map = assignCheckpoints(turns, [checkpoint(7)]);
    expect(map.has("u1")).toBe(false);
    expect(map.has("u2")).toBe(false);
  });

  it("shows no Restore for a thread with no checkpoint", () => {
    expect(assignCheckpoints(foldTurns(MESSAGES, NONE, false), []).size).toBe(0);
  });

  it("preserves the previous checkpoint across a pre-steer prompt with no checkpoint", () => {
    const steered = [
      user("u1", "First"),
      text("a1", "Done."),
      user("u2", "Second"),
      text("a2", "Halfway"),
      user("u3", "Steer"),
      text("a3", "Finished steered turn."),
    ];
    const turns = foldTurns(steered, NONE, false);
    const map = assignCheckpoints(turns, [checkpoint(3), checkpoint(1)]);
    expect(map.get("u1")).toEqual({ checkpoint: checkpoint(1), previous: null });
    expect(map.has("u2")).toBe(false);
    expect(map.get("u3")).toEqual({ checkpoint: checkpoint(3), previous: checkpoint(1) });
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
