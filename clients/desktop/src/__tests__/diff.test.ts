import { describe, expect, it } from "vitest";
import { decodeWireDiffHunks, normalizeDiffBlock } from "../../../shared/diff";
import { citeLines, parseUnifiedDiff } from "../lib/diff";

const TEXT = `diff --git a/lib/a.ex b/lib/a.ex
index 1..2 100644
--- a/lib/a.ex
+++ b/lib/a.ex
@@ -10,3 +10,4 @@ defmodule A do
 keep
-old
+new
+added
 tail
diff --git a/new.txt b/new.txt
new file mode 100644
--- /dev/null
+++ b/new.txt
@@ -0,0 +1 @@
+hello
`;

describe("parseUnifiedDiff", () => {
  it("reads files, hunks, counts, and line numbers", () => {
    const [a, b] = parseUnifiedDiff(TEXT);
    expect(a).toMatchObject({ path: "lib/a.ex", added: 2, removed: 1 });
    expect(a.hunks[0].lines).toEqual([
      { kind: "context", text: "keep", old: 10, new: 10 },
      { kind: "removed", text: "old", old: 11, new: null },
      { kind: "added", text: "new", old: null, new: 11 },
      { kind: "added", text: "added", old: null, new: 12 },
      { kind: "context", text: "tail", old: 12, new: 13 },
    ]);
    expect(b).toMatchObject({ path: "new.txt", added: 1, removed: 0 });
  });

  it("cites lines with their path and range", () => {
    const [a] = parseUnifiedDiff(TEXT);
    expect(citeLines(a.path, a.hunks[0].lines.slice(1, 3))).toBe("lib/a.ex:11\n```diff\n-old\n+new\n```\n");
    expect(citeLines(a.path, a.hunks[0].lines)).toMatch(/^lib\/a\.ex:10-13\n/);
  });

  it("preserves trailing blank context lines and hunk lines starting with -- or ++", () => {
    const sql = [
      "diff --git a/q.sql b/q.sql",
      "--- a/q.sql",
      "+++ b/q.sql",
      "@@ -1,2 +1,2 @@",
      "--- old comment",
      "+++ new comment",
      " ",
      "",
    ].join("\n");
    const [file] = parseUnifiedDiff(sql);
    expect(file).toMatchObject({ path: "q.sql", added: 1, removed: 1 });
    expect(file.hunks[0].lines).toEqual([
      { kind: "removed", text: "-- old comment", old: 1, new: null },
      { kind: "added", text: "++ new comment", old: null, new: 1 },
      { kind: "context", text: "", old: 2, new: 2 },
    ]);
  });
});

describe("decodeWireDiffHunks / normalizeDiffBlock", () => {
  it("decodes Helyx.Diff signed-string wire hunks into numbered DiffLine rows and @@ headers", () => {
    const raw = {
      kind: "diff",
      text: "--- a/lib/a.ex\n+++ b/lib/a.ex\n@@ -10,3 +10,4 @@\n keep\n-old\n+new\n+added\n tail\n",
      path: "lib/a.ex",
      added: 2,
      removed: 1,
      hunks: [
        {
          old_start: 10,
          old_lines: 3,
          new_start: 10,
          new_lines: 4,
          lines: [" keep", "-old", "+new", "+added", " tail"],
        },
      ],
    };
    const block = normalizeDiffBlock(raw);
    expect(block).toEqual({
      kind: "diff",
      text: raw.text,
      path: "lib/a.ex",
      added: 2,
      removed: 1,
      hunks: [
        {
          header: "@@ -10,3 +10,4 @@",
          old_start: 10,
          new_start: 10,
          lines: [
            { kind: "context", text: "keep", old: 10, new: 10 },
            { kind: "removed", text: "old", old: 11, new: null },
            { kind: "added", text: "new", old: null, new: 11 },
            { kind: "added", text: "added", old: null, new: 12 },
            { kind: "context", text: "tail", old: 12, new: 13 },
          ],
        },
      ],
    });
  });

  it("handles cut/unreadable wire diff blocks without counts and enforces maxLines cap", () => {
    const unreadable = normalizeDiffBlock({
      kind: "diff",
      text: "lib/a.ex: written; the old file is not shown (eacces)",
      path: "lib/a.ex",
      hunks: [],
      cut: true,
    });
    expect(unreadable).toEqual({
      kind: "diff",
      text: "lib/a.ex: written; the old file is not shown (eacces)",
      path: "lib/a.ex",
      hunks: [],
      cut: true,
    });

    const overLimit = decodeWireDiffHunks([
      {
        old_start: 0,
        old_lines: 0,
        new_start: 1,
        new_lines: 2_200,
        lines: Array.from({ length: 2_200 }, () => "+x"),
      },
    ]);
    expect(overLimit).toEqual({ hunks: [], valid: false });

    // Malformed hunks (missing old_lines/new_lines, missing lines, unsigned string line, negative start)
    // fall back to empty hunks -> block.text.
    for (const bad of [
      [{ old_start: 1, new_start: 1, lines: ["+ok"] }],
      [{ old_start: 1, old_lines: 1, new_start: 1, new_lines: 1 }],
      [{ old_start: 1, old_lines: 1, new_start: 1, new_lines: 1, lines: ["unsigned", "+ok"] }],
      [{ old_start: -1, old_lines: 0, new_start: 1, new_lines: 1, lines: ["+ok"] }],
    ]) {
      const normalized = normalizeDiffBlock({
        kind: "diff",
        text: "fallback text",
        path: "a.ex",
        added: 1,
        removed: 0,
        hunks: bad,
      });
      expect(normalized.hunks).toEqual([]);
      expect(normalized.added).toBeUndefined();
      expect(normalized.removed).toBeUndefined();
      expect(normalized.text).toBe("fallback text");
    }

    // Missing or invalid required top-level fields (path, added, removed) clear hunks
    // while preserving text and cut for fallback rendering.
    const validHunks = [{ old_start: 1, old_lines: 0, new_start: 1, new_lines: 1, lines: ["+ok"] }];
    for (const badTop of [
      { kind: "diff", text: "fallback", added: 1, removed: 0, cut: true, hunks: validHunks },
      { kind: "diff", text: "fallback", path: "", added: 1, removed: 0, cut: true, hunks: validHunks },
      { kind: "diff", text: "fallback", path: "a.ex", removed: 0, cut: true, hunks: validHunks },
      { kind: "diff", text: "fallback", path: "a.ex", added: 1, cut: true, hunks: validHunks },
      { kind: "diff", text: "fallback", path: "a.ex", added: -1, removed: 0, cut: true, hunks: validHunks },
      { kind: "diff", text: "fallback", path: "a.ex", added: 1, removed: 1.5, cut: true, hunks: validHunks },
    ]) {
      const normalized = normalizeDiffBlock(badTop);
      expect(normalized.hunks).toEqual([]);
      expect(normalized.added).toBeUndefined();
      expect(normalized.removed).toBeUndefined();
      expect(normalized.text).toBe("fallback");
      expect(normalized.cut).toBe(true);
    }
  });
});
