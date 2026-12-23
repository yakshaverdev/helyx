import { describe, expect, it } from "vitest";
import {
  BUILTIN_SLASH_COMMANDS,
  LARGE_PASTE_BYTES,
  applySlashCommand,
  filterSlashCommands,
  isLargePaste,
  mergeSlashCommands,
  parseComposerCommand,
  parseSlashCommands,
  slashQuery,
} from "../lib/commands";

describe("parseComposerCommand", () => {
  it("reads /btw with its question", () => {
    expect(parseComposerCommand("/btw what does fold.rs do?")).toEqual({ kind: "btw", question: "what does fold.rs do?" });
  });

  it("keeps a multiline /btw question", () => {
    expect(parseComposerCommand("/btw first\nsecond")).toEqual({ kind: "btw", question: "first\nsecond" });
  });

  it("treats a bare /btw as a message", () => {
    expect(parseComposerCommand("/btw")).toEqual({ kind: "message", text: "/btw" });
  });

  it("reads /handoff with and without a goal", () => {
    expect(parseComposerCommand("/handoff")).toEqual({ kind: "handoff", goal: "" });
    expect(parseComposerCommand("  /handoff ship the PR ")).toEqual({ kind: "handoff", goal: "ship the PR" });
  });

  it("does not read a command inside a word or mid-text", () => {
    expect(parseComposerCommand("/btwx hi")).toEqual({ kind: "message", text: "/btwx hi" });
    expect(parseComposerCommand("see /btw later")).toEqual({ kind: "message", text: "see /btw later" });
  });
});

describe("isLargePaste", () => {
  it("is true at 32 KiB and over, counted in bytes", () => {
    expect(isLargePaste("a".repeat(LARGE_PASTE_BYTES - 1))).toBe(false);
    expect(isLargePaste("a".repeat(LARGE_PASTE_BYTES))).toBe(true);
    // A 3-byte code point: 10,923 of them pass the limit.
    expect(isLargePaste("€".repeat(10_923))).toBe(true);
  });
});

describe("slash command autocomplete helpers", () => {
  it("extracts leading slash queries and closes on whitespace", () => {
    expect(slashQuery("/")).toBe("");
    expect(slashQuery("/git:com")).toBe("git:com");
    expect(slashQuery("/commit ")).toBeNull();
    expect(slashQuery("/commit msg")).toBeNull();
    expect(slashQuery("hello /commit")).toBeNull();
    expect(slashQuery(" /commit")).toBeNull();
  });

  it("merges, parses, filters (prefix before substring), and applies commands", () => {
    const parsed = parseSlashCommands([
      { name: "/commit", description: "Create commit", hint: "[msg]", source: "command" },
      { name: "btw", description: "Remote duplicate", source: "harness" },
      { name: "git:commit", description: "Git helper", source: "skill" },
      { name: "bad name", description: "ignored" },
      null,
    ]);
    expect(parsed.map((c) => c.name)).toEqual(["commit", "btw", "git:commit"]);

    const merged = mergeSlashCommands(BUILTIN_SLASH_COMMANDS, parsed);
    expect(merged.map((c) => `${c.name}:${c.source}`)).toEqual([
      "btw:builtin",
      "handoff:builtin",
      "commit:command",
      "git:commit:skill",
    ]);

    expect(filterSlashCommands(merged, "com").map((c) => c.name)).toEqual(["commit", "git:commit"]);
    // Exact matches rank ahead of earlier prefix matches (e.g. /hand ahead of built-in /handoff).
    expect(filterSlashCommands([...merged, { name: "hand", description: "Exact", source: "command" }], "hand").map((c) => c.name)).toEqual(["hand", "handoff"]);
    // Matches names only, not descriptions (avoid hijacking unrelated commands on Enter).
    expect(filterSlashCommands(merged, "helper")).toEqual([]);
    expect(applySlashCommand(parsed[0])).toBe("/commit ");
  });
});
