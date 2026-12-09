// The prompt stash (`⌘S`): one stashed draft per thread.

export type StashAction = "stashed" | "restored" | "swapped" | "empty";

export class PromptStash {
  private drafts = new Map<string, string>();

  has(thread: string): boolean {
    return this.drafts.has(thread);
  }

  /**
   * Stashes a draft that has text, giving back the draft stashed before (or
   * nothing); with an empty draft, restores the stashed one.
   */
  toggle(thread: string, draft: string): { draft: string; action: StashAction } {
    const stashed = this.drafts.get(thread);
    if (draft.trim()) {
      this.drafts.set(thread, draft);
      return stashed === undefined ? { draft: "", action: "stashed" } : { draft: stashed, action: "swapped" };
    }
    if (stashed === undefined) return { draft, action: "empty" };
    this.drafts.delete(thread);
    return { draft: stashed, action: "restored" };
  }
}
