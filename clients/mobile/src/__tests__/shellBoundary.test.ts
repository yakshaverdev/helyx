// The bare shell stays free of coding-agent words. Helyx Code contributes
// them from `src/products/coding_agent/` through the regions of
// `src/shell/contributions.ts`. A word in an identifier counts too:
// `gitDiff` holds `git`, `useWorktree` holds `worktree`.

import { readdirSync, readFileSync, statSync } from "node:fs";
import { join, relative } from "node:path";
import { describe, expect, it } from "vitest";

const ROOT = join(__dirname, "..");
const SHELL = join(ROOT, "shell");
/** The pure TypeScript that the desktop and the phone share (`clients/shared`). */
const SHARED = join(ROOT, "..", "..", "shared");
/** `clients/shared/diff.ts` reads the unified diff format, whose file header is `diff --git`. No other shared file has these words. */
const DIFF_FORMAT = new Set(["diff", "diffs", "git"]);
const BANNED = ["git", "worktree", "worktrees", "branch", "branches", "diff", "diffs", "checkout", "checkouts", "commit", "commits", "push", "pushed", "permission", "permissions", "checkpoint", "checkpoints"];

function files(dir: string): string[] {
  return readdirSync(dir).flatMap((name) => {
    const path = join(dir, name);
    return statSync(path).isDirectory() ? files(path) : /\.(ts|tsx)$/.test(name) ? [path] : [];
  });
}

/** The words of a text, with camelCase and snake_case split: `gitDiff` gives `git` and `diff`. */
export function words(text: string): string[] {
  return text
    .replace(/([a-z0-9])([A-Z])/g, "$1 $2")
    .replace(/([A-Z]+)([A-Z][a-z])/g, "$1 $2")
    .toLowerCase()
    .split(/[^a-z]+/)
    .filter(Boolean);
}

/** The banned words of a text. `list.push(x)` is the array method, not a word of the product. */
function hits(text: string): string[] {
  const banned = new Set(BANNED);
  return [...new Set(words(text.replace(/\.push\(/g, ".append(")).filter((w) => banned.has(w)))];
}

describe("the shell boundary", () => {
  it("splits identifiers into words", () => {
    expect(words("gitDiff useWorktree new_worktree PushButton digit")).toEqual(["git", "diff", "use", "worktree", "new", "worktree", "push", "button", "digit"]);
    expect(hits("const digits = pushy; parts.push(x);")).toEqual([]);
    expect(hits("store.pushCommits(cwd)")).toEqual(["push", "commits"]);
    expect(hits("await push(cwd)")).toEqual(["push"]);
  });

  it("finds the shell files", () => {
    expect(files(SHELL).length).toBeGreaterThan(10);
  });

  it.each(files(SHELL).map((f) => [relative(ROOT, f), f]))("keeps %s free of coding-agent words", (_, path) => {
    expect(hits(readFileSync(path, "utf8"))).toEqual([]);
  });

  it("keeps the fold of the transcript free of coding-agent words", () => {
    expect(hits(readFileSync(join(ROOT, "lib", "transcript.ts"), "utf8"))).toEqual([]);
  });

  it("keeps the store free of coding-agent words", () => {
    // `push` is here the word of a push notification, so the store may use it.
    const found = hits(readFileSync(join(ROOT, "lib", "store.ts"), "utf8")).filter((w) => w !== "push" && w !== "pushed");
    expect(found).toEqual([]);
    expect(readFileSync(join(ROOT, "lib", "store.ts"), "utf8")).not.toMatch(/from "\.\.\/products\//);
  });

  it("finds the shared files", () => {
    expect(files(SHARED).length).toBeGreaterThan(4);
  });

  it.each(files(SHARED).map((f) => [relative(SHARED, f), f]))("keeps the shared %s free of product words", (_, path) => {
    const found = hits(readFileSync(path, "utf8"));
    expect(path.endsWith("diff.ts") ? found.filter((w) => !DIFF_FORMAT.has(w)) : found).toEqual([]);
  });

  it("keeps the shell from importing a product", () => {
    for (const path of files(SHELL)) {
      expect(readFileSync(path, "utf8"), relative(ROOT, path)).not.toMatch(/from "\.\.\/products\//);
    }
  });

  it("gives Helyx Code its words in the product folder", () => {
    const product = files(join(ROOT, "products", "coding_agent"))
      .map((f) => readFileSync(f, "utf8"))
      .join("\n");
    expect(hits(product)).toEqual(expect.arrayContaining(["worktree", "commit", "push", "branch", "permission", "checkpoint"]));
  });
});
