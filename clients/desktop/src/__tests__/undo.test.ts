import { describe, expect, it } from "vitest";
import { UNDO_WINDOW_MS, UndoStack } from "../lib/undo";

const entry = (label: string) => ({ label, undo: () => {} });

describe("UndoStack", () => {
  it("pops the newest action first", () => {
    const stack = new UndoStack();
    const a = entry("a");
    const b = entry("b");
    stack.push(a, 0);
    stack.push(b, 100);
    expect(stack.pop(200)).toBe(b);
    expect(stack.pop(200)).toBe(a);
    expect(stack.pop(200)).toBeUndefined();
  });

  it("forgets an action after 5 seconds", () => {
    const stack = new UndoStack();
    const a = entry("a");
    stack.push(a, 1_000);
    expect(stack.peek(1_000 + UNDO_WINDOW_MS - 1)).toBe(a);
    expect(stack.pop(1_000 + UNDO_WINDOW_MS)).toBeUndefined();
  });

  it("removes one action, as an undone toast does", () => {
    const stack = new UndoStack();
    const a = entry("a");
    const b = entry("b");
    stack.push(a, 0);
    stack.push(b, 0);
    expect(stack.remove(a, 10)).toBe(true);
    expect(stack.remove(a, 10)).toBe(false);
    expect(stack.pop(10)).toBe(b);
    expect(stack.pop(10)).toBeUndefined();
  });
});
