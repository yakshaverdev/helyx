// The triage undo stack: an action stays undoable for 5 seconds.

export const UNDO_WINDOW_MS = 5_000;

export interface Undoable {
  label: string;
  undo: () => void | Promise<void>;
}

export class UndoStack {
  private entries: { at: number; item: Undoable }[] = [];

  constructor(private readonly windowMs = UNDO_WINDOW_MS) {}

  push(item: Undoable, now = Date.now()): void {
    this.prune(now);
    this.entries.push({ at: now, item });
  }

  /** The newest action still in its window, removed from the stack. */
  pop(now = Date.now()): Undoable | undefined {
    this.prune(now);
    return this.entries.pop()?.item;
  }

  peek(now = Date.now()): Undoable | undefined {
    this.prune(now);
    return this.entries[this.entries.length - 1]?.item;
  }

  /** Removes one action, as when its toast is undone; false when it expired. */
  remove(item: Undoable, now = Date.now()): boolean {
    this.prune(now);
    const before = this.entries.length;
    this.entries = this.entries.filter((e) => e.item !== item);
    return this.entries.length < before;
  }

  private prune(now: number): void {
    this.entries = this.entries.filter((e) => now - e.at < this.windowMs);
  }
}
