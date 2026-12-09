import { describe, expect, it } from "vitest";
import { LARGE_PASTE_BYTES, isLargePaste, parseComposerCommand } from "../lib/commands";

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
