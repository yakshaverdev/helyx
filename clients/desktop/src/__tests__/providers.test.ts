import { describe, expect, it } from "vitest";
import { defaultModel, modelGroups, readyProviders, visibleProviders } from "../lib/providers";
import type { Provider } from "../lib/types";

const providers: Provider[] = [
  { id: "fake", harness: false, available: true, models: ["echo"] },
  { id: "claude-code", harness: true, available: true, models: ["sonnet", "opus"] },
  { id: "codex", harness: true, available: true, models: ["gpt-5.5-codex"] },
  { id: "opencode", harness: true, available: false, models: [] },
];

describe("provider filtering", () => {
  it("never shows the internal fake provider", () => {
    expect(visibleProviders(providers).map((p) => p.id)).toEqual(["claude-code", "codex", "opencode"]);
    expect(modelGroups(providers).flatMap((g) => g.refs)).not.toContain("fake/echo");
  });

  it("offers only available providers with models", () => {
    expect(readyProviders(providers).map((p) => p.id)).toEqual(["claude-code", "codex"]);
    expect(modelGroups(providers).flatMap((g) => g.refs)).toEqual(["claude-code/sonnet", "claude-code/opus", "codex/gpt-5.5-codex"]);
  });

  it("picks the preferred model when ready, else the first ready one", () => {
    expect(defaultModel(providers, "codex/gpt-5.5-codex")).toBe("codex/gpt-5.5-codex");
    expect(defaultModel(providers, "fake/echo")).toBe("claude-code/sonnet");
    expect(defaultModel(providers)).toBe("claude-code/sonnet");
    expect(defaultModel([providers[0]])).toBeNull();
  });
});
