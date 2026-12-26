import { describe, expect, it, vi } from "vitest";
import type { Bridge } from "../../../../../clients/desktop/src/lib/bridge";
import type { TurnView } from "../../../../../clients/desktop/src/lib/turns";
import {
  CODING_OP_TIMEOUT_MS,
  checkpointsDiff,
  checkpointsList,
  checkpointsRestore,
  gitCommit,
  gitDiff,
  gitPush,
  worktreesList,
} from "../ops";
import { filesOfGitDiff, turnFiles } from "../workspace";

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

describe("coding wire ops", () => {
  it("invokes worktrees, git, and checkpoint ops with wire-matching params and product timeouts", async () => {
    const calls: [string, Record<string, unknown> | undefined, { timeoutMs?: number } | undefined][] = [];
    const invoke = vi.fn(async (op: string, params?: Record<string, unknown>, opts?: { timeoutMs?: number }) => {
      calls.push([op, params, opts]);
      switch (op) {
        case "worktrees.list":
          return {
            worktrees: [
              { path: "/repo", branch: "main", head: "a1", dirty: 1, ahead: 0, behind: 0 },
              { path: "/unborn", branch: "main", head: null, dirty: 0, ahead: 0, behind: 0 },
            ],
          };
        case "git.diff":
          return { diff: "d", truncated: false, files: [{ path: "a.ex", status: "modified", added: 1, removed: 0 }] };
        case "git.commit":
          return { sha: "4be1d07" };
        case "git.push":
          return { output: "pushed" };
        case "checkpoints.list":
          return { checkpoints: [{ turn_id: "t1", ref: "refs/helyx/checkpoints/s1/t1", sha: "9f2c41a", created_at: 5 }] };
        case "checkpoints.diff":
          return { diff: "cd", truncated: false };
        case "checkpoints.restore":
          return { restored: true, turn_id: "t1" };
        default:
          return {};
      }
    });
    const bridge = { invoke } as unknown as Bridge;

    await expect(worktreesList(bridge, "/repo")).resolves.toEqual([
      { path: "/repo", branch: "main", head: "a1", dirty: 1, ahead: 0, behind: 0 },
      { path: "/unborn", branch: "main", head: null, dirty: 0, ahead: 0, behind: 0 },
    ]);
    await expect(gitDiff(bridge, "/repo", "branch")).resolves.toEqual({
      diff: "d",
      truncated: false,
      files: [{ path: "a.ex", status: "modified", added: 1, removed: 0 }],
    });
    await expect(gitCommit(bridge, "/repo", "feat: x", [])).rejects.toThrow(/at least one file/);
    await expect(gitCommit(bridge, "/repo", "feat: x", ["a.ex"])).resolves.toBe("4be1d07");
    await expect(gitPush(bridge, "/repo")).resolves.toBe("pushed");
    await expect(checkpointsList(bridge, "s1")).resolves.toEqual([
      { turn_id: "t1", ref_name: "refs/helyx/checkpoints/s1/t1", sha: "9f2c41a", created_at: 5 },
    ]);
    await expect(checkpointsDiff(bridge, "s1", "t1")).resolves.toEqual({ diff: "cd", truncated: false });
    await expect(checkpointsRestore(bridge, "s1", "t1")).resolves.toBeUndefined();

    expect(calls).toEqual([
      ["worktrees.list", { cwd: "/repo" }, { timeoutMs: CODING_OP_TIMEOUT_MS["worktrees.list"] }],
      ["git.diff", { cwd: "/repo", scope: "branch" }, { timeoutMs: CODING_OP_TIMEOUT_MS["git.diff"] }],
      ["git.commit", { cwd: "/repo", message: "feat: x", paths: ["a.ex"] }, { timeoutMs: CODING_OP_TIMEOUT_MS["git.commit"] }],
      ["git.push", { cwd: "/repo" }, { timeoutMs: CODING_OP_TIMEOUT_MS["git.push"] }],
      ["checkpoints.list", { session: "s1" }, { timeoutMs: CODING_OP_TIMEOUT_MS["checkpoints.list"] }],
      ["checkpoints.diff", { session: "s1", from: "t1" }, { timeoutMs: CODING_OP_TIMEOUT_MS["checkpoints.diff"] }],
      ["checkpoints.restore", { session: "s1", turn_id: "t1" }, { timeoutMs: CODING_OP_TIMEOUT_MS["checkpoints.restore"] }],
    ]);
  });
});
