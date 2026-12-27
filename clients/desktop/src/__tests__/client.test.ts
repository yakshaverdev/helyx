import { describe, expect, it } from "vitest";
import { bootParams } from "../lib/boot";
import { readPref, resolveTheme } from "../lib/prefs";
import { SAFE_AFTER, beginLaunch, enterSafeMode, isManualSafeMode, leaveSafeMode, markHealthy } from "../lib/safeMode";
import { displayShortcut, matchesShortcut, parseShortcut } from "../lib/shortcuts";

const key = (k: string, mods: Partial<{ metaKey: boolean; ctrlKey: boolean; shiftKey: boolean; altKey: boolean }> = {}) => ({
  key: k, metaKey: false, ctrlKey: false, shiftKey: false, altKey: false, ...mods,
});

describe("client utilities", () => {
  it("parses, matches across platforms and modifiers, and formats shortcuts", () => {
    const parsed = [
      ["⌘K", { mod: true, shift: false, alt: false, key: "k" }],
      ["⇧⌘N", { mod: true, shift: true, alt: false, key: "n" }],
      ["⌥⌘A", { mod: true, shift: false, alt: true, key: "a" }],
      ["esc", { mod: false, shift: false, alt: false, key: "escape" }],
    ] as const;
    for (const [text, want] of parsed) expect(parseShortcut(text), `parse(${text})`).toEqual(want);
    expect(parseShortcut("⌘,").key).toBe(",");

    const matches: [string, string, ReturnType<typeof key>, boolean, boolean][] = [
      ["mac meta", "⌘K", key("k", { metaKey: true }), true, true],
      ["mac rejects ctrl", "⌘K", key("k", { ctrlKey: true }), true, false],
      ["non-mac ctrl", "⌘K", key("k", { ctrlKey: true }), false, true],
      ["rejects extra shift", "⌘N", key("N", { metaKey: true, shiftKey: true }), true, false],
      ["matches shift+meta", "⇧⌘N", key("N", { metaKey: true, shiftKey: true }), true, true],
    ];
    for (const [label, shortcut, ev, mac, want] of matches) expect(matchesShortcut(parseShortcut(shortcut), ev, mac), label).toBe(want);

    for (const [shortcut, mac, want] of [["⇧⌘N", true, "⇧⌘N"], ["⌘K", false, "Ctrl K"], ["esc", false, "esc"]] as const) {
      expect(displayShortcut(shortcut, mac), `display(${shortcut}, mac=${mac})`).toBe(want);
    }
  });

  it("resolves theme preference and falls back on missing or mistyped prefs", () => {
    for (const [pref, dark, want] of [["system", true, "dark"], ["system", false, "light"], ["light", true, "light"], ["dark", false, "dark"]] as const) {
      expect(resolveTheme(pref, dark), `theme(${pref}, dark=${dark})`).toBe(want);
    }
    const defaults = { "appearance.motion": true, "appearance.accent": "marigold" };
    const prefCases: [string, Record<string, unknown>, string, unknown][] = [
      ["missing accent", {}, "appearance.accent", "marigold"],
      ["stored accent", { "appearance.accent": "violet" }, "appearance.accent", "violet"],
      ["wrong type motion", { "appearance.motion": "no" }, "appearance.motion", true],
      ["false motion", { "appearance.motion": false }, "appearance.motion", false],
    ];
    for (const [label, stored, k, want] of prefCases) expect(readPref(stored, defaults, k), label).toBe(want);
  });

  it("enters safe mode after 2 unhealthy launches and recovers after markHealthy", () => {
    const data = new Map<string, string>();
    const s = { getItem: (k: string) => data.get(k) ?? null, setItem: (k: string, v: string) => void data.set(k, v) };
    expect(SAFE_AFTER).toBe(2);
    expect(beginLaunch(s)).toBe(false);
    markHealthy(s);
    expect(beginLaunch(s)).toBe(false);
    expect(beginLaunch(s)).toBe(false);
    expect(beginLaunch(s)).toBe(true);
    markHealthy(s);
    expect(beginLaunch(s)).toBe(false);

    // Manual offline safe mode persists across launches until leaveSafeMode clears it.
    enterSafeMode(s);
    expect(isManualSafeMode(s)).toBe(true);
    expect(beginLaunch(s)).toBe(true);
    leaveSafeMode(s);
    expect(isManualSafeMode(s)).toBe(false);
    expect(beginLaunch(s)).toBe(false);
  });

  it("reads Browser Preview Mode boot params from the hash", () => {
    expect(bootParams("#thread=s-regions&theme=dark&pane=changes")).toEqual({ thread: "s-regions", theme: "dark", pane: "changes" });
    expect(bootParams("")).toEqual({});
  });
});
