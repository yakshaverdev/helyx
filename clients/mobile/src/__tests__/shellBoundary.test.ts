// The bare shell stays free of coding-agent words. Helyx Code contributes
// them from `src/products/coding_agent/` through the regions of
// `src/shell/contributions.ts`. A word in an identifier counts too:
// `gitDiff` holds `git`, `useWorktree` holds `worktree`.

import { existsSync, readdirSync, readFileSync, statSync } from "node:fs";
import { join, relative } from "node:path";
import { describe, expect, it } from "vitest";

const ROOT = join(__dirname, "..");
const CODING_PRODUCT = join(ROOT, "..", "..", "..", "apps", "coding_agent", "clients", "mobile");
const SHELL = join(ROOT, "shell");
/** The pure TypeScript that the desktop and the phone share (`clients/shared`). */
const SHARED = join(ROOT, "..", "..", "shared");
/** `clients/shared/diff.ts` reads the unified diff format, whose file header is `diff --git`. No other shared file has these words. */
const DIFF_FORMAT = new Set(["diff", "diffs", "git"]);
const BANNED = new Set([
  "git", "worktree", "worktrees", "branch", "branches", "diff", "diffs", "checkout", "checkouts",
  "commit", "commits", "push", "pushed", "permission", "permissions", "checkpoint", "checkpoints",
]);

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
  return [...new Set(words(text.replace(/\.push\(/g, ".append(")).filter((w) => BANNED.has(w)))];
}

describe("the shell boundary", () => {
  it("splits identifiers into words", () => {
    expect(words("gitDiff useWorktree new_worktree PushButton digit")).toEqual(["git", "diff", "use", "worktree", "new", "worktree", "push", "button", "digit"]);
    expect(hits("const digits = pushy; parts.push(x);")).toEqual([]);
    expect(hits("store.pushCommits(cwd)")).toEqual(["push", "commits"]);
    expect(hits("await push(cwd)")).toEqual(["push"]);
  });

  it("keeps all shell files free of coding-agent words and product imports", () => {
    const shellFiles = files(SHELL);
    expect(shellFiles.length).toBeGreaterThan(10);
    for (const path of shellFiles) {
      const label = relative(ROOT, path);
      const source = readFileSync(path, "utf8");
      expect(hits(source), label).toEqual([]);
      expect(source, label).not.toMatch(/from "\.\.\/products\//);
    }
  });

  it("keeps transcript fold and store free of coding-agent words and product imports", () => {
    const transcript = readFileSync(join(ROOT, "lib", "transcript.ts"), "utf8");
    expect(hits(transcript), "lib/transcript.ts").toEqual([]);
    expect(transcript, "lib/transcript.ts").not.toMatch(/from "\.\.\/products\//);
    const store = readFileSync(join(ROOT, "lib", "store.ts"), "utf8");
    // `push` is here the word of a push notification, so the store may use it.
    expect(hits(store).filter((w) => w !== "push" && w !== "pushed"), "lib/store.ts").toEqual([]);
    expect(store, "lib/store.ts").not.toMatch(/from "\.\.\/products\//);
  });

  it("keeps all shared bare-shell and wire files free of coding-agent words", () => {
    const sharedFiles = files(SHARED);
    expect(sharedFiles.length).toBeGreaterThan(8);
    for (const path of sharedFiles) {
      const rel = relative(SHARED, path);
      const found = hits(readFileSync(path, "utf8"));
      const allowed = path.endsWith("diff.ts")
        ? DIFF_FORMAT
        : rel.startsWith("wire/") || rel.startsWith("wire\\")
          ? new Set(["push", "pushed", "permission"])
          : rel === "webSurface/bridge.ts" || rel === "webSurface\\bridge.ts"
            ? new Set(["push"])
            : new Set<string>();
      expect(found.filter((w) => !allowed.has(w)), rel).toEqual([]);
    }
  });

  it("gives Helyx Code its words in apps/coding_agent/clients/mobile", () => {
    if (!existsSync(CODING_PRODUCT)) return;
    const product = files(CODING_PRODUCT)
      .filter((f) => !f.includes("__tests__"))
      .map((f) => readFileSync(f, "utf8"))
      .join("\n");
    expect(hits(product)).toEqual(expect.arrayContaining(["worktree", "commit", "push", "branch", "permission", "checkpoint"]));
  });
});
