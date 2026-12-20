import { describe, expect, it } from "vitest";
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
