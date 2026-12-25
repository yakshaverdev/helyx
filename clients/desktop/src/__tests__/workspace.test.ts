import { describe, expect, it } from "vitest";
import { filesOfGitDiff, turnFiles } from "../products/coding_agent/workspace";
import type { TurnView } from "../lib/turns";

describe("commit paths", () => {
  it("shows untracked and binary paths and preserves null server counts even with a binary patch header", () => {
    const files = filesOfGitDiff({
      diff: "diff --git a/icon.png b/icon.png\nBinary files a/icon.png and b/icon.png differ\n",
      truncated: false,
      files: [
        { path: "private.txt", status: "untracked", added: null, removed: null },
        { path: "icon.png", status: "modified", added: null, removed: null },
      ],
    });
    expect(files.map((file) => [file.path, file.added, file.removed, file.hunks.length])).toEqual([
      ["private.txt", null, null, 0],
      ["icon.png", null, null, 0],
    ]);
  });

  it("preserves cut flag and unknown counts in turnFiles", () => {
    const turn: TurnView = {
      index: 1,
      key: "u1",
      open: false,
      tools: 1,
      rows: [
        {
          kind: "tools",
          id: "t1",
          calls: [
            {
              id: "c1",
              name: "write",
              arguments: {},
              state: "ok",
              output: "ok",
              ui_blocks: [
                {
                  kind: "diff",
                  text: "big.txt: 2500 lines written, the diff is not shown over 2000 lines",
                  path: "big.txt",
                  hunks: [],
                  cut: true,
                },
              ],
            },
          ],
        },
      ],
    };
    expect(turnFiles(turn)).toEqual([
      { path: "big.txt", hunks: [], added: null, removed: null, status: "modified", cut: true },
    ]);
  });
});
