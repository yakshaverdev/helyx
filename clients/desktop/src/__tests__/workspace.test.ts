import { describe, expect, it } from "vitest";
import { filesOfGitDiff } from "../products/coding_agent/workspace";

describe("commit paths", () => {
  it("shows untracked and binary paths even without patch text", () => {
    const files = filesOfGitDiff({
      diff: "",
      truncated: false,
      files: [
        { path: "private.txt", status: "untracked", added: null, removed: null },
        { path: "icon.png", status: "modified", added: null, removed: null },
      ],
    });
    expect(files.map((file) => file.path)).toEqual(["private.txt", "icon.png"]);
  });
});
