import { describe, expect, it } from "vitest";
import { PromptStash } from "../lib/stash";

describe("PromptStash", () => {
  it("stashes a draft and restores it into an empty composer", () => {
    const stash = new PromptStash();
    expect(stash.toggle("t1", "half a thought")).toEqual({ draft: "", action: "stashed" });
    expect(stash.has("t1")).toBe(true);
    expect(stash.toggle("t1", "")).toEqual({ draft: "half a thought", action: "restored" });
    expect(stash.has("t1")).toBe(false);
  });

  it("swaps a new draft with the stashed one", () => {
    const stash = new PromptStash();
    stash.toggle("t1", "first");
    expect(stash.toggle("t1", "second")).toEqual({ draft: "first", action: "swapped" });
    expect(stash.toggle("t1", "")).toEqual({ draft: "second", action: "restored" });
  });

  it("keeps one stash per thread", () => {
    const stash = new PromptStash();
    stash.toggle("t1", "for t1");
    expect(stash.toggle("t2", "")).toEqual({ draft: "", action: "empty" });
    expect(stash.toggle("t1", "  ")).toEqual({ draft: "for t1", action: "restored" });
  });
});
