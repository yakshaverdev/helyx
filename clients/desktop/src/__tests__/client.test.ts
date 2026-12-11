import { describe, expect, it } from "vitest";
import { bootParams } from "../lib/boot";
import { readPref, resolveTheme } from "../lib/prefs";
import { SAFE_AFTER, beginLaunch, markHealthy } from "../lib/safeMode";
import { displayShortcut, matchesShortcut, parseShortcut } from "../lib/shortcuts";

const key = (key: string, mods: Partial<{ metaKey: boolean; ctrlKey: boolean; shiftKey: boolean; altKey: boolean }> = {}) => ({ key, metaKey: false, ctrlKey: false, shiftKey: false, altKey: false, ...mods });

describe("shortcuts", () => {
  it("reads the text form of a shortcut", () => {
    expect(parseShortcut("⌘K")).toEqual({ mod: true, shift: false, alt: false, key: "k" });
    expect(parseShortcut("⇧⌘N")).toEqual({ mod: true, shift: true, alt: false, key: "n" });
    expect(parseShortcut("⌥⌘A")).toEqual({ mod: true, shift: false, alt: true, key: "a" });
    expect(parseShortcut("⌘,").key).toBe(",");
    expect(parseShortcut("esc")).toEqual({ mod: false, shift: false, alt: false, key: "escape" });
  });

  it("matches ⌘ on macOS and Ctrl on other systems", () => {
    const palette = parseShortcut("⌘K");
    expect(matchesShortcut(palette, key("k", { metaKey: true }), true)).toBe(true);
    expect(matchesShortcut(palette, key("k", { ctrlKey: true }), true)).toBe(false);
    expect(matchesShortcut(palette, key("k", { ctrlKey: true }), false)).toBe(true);
  });

  it("does not match with one more modifier", () => {
    expect(matchesShortcut(parseShortcut("⌘N"), key("N", { metaKey: true, shiftKey: true }), true)).toBe(false);
    expect(matchesShortcut(parseShortcut("⇧⌘N"), key("N", { metaKey: true, shiftKey: true }), true)).toBe(true);
  });

  it("shows a shortcut in the words of the system", () => {
    expect(displayShortcut("⇧⌘N", true)).toBe("⇧⌘N");
    expect(displayShortcut("⌘K", false)).toBe("Ctrl K");
    expect(displayShortcut("esc", false)).toBe("esc");
  });
});

describe("preferences", () => {
  it("follows the system for the theme by default", () => {
    expect(resolveTheme("system", true)).toBe("dark");
    expect(resolveTheme("system", false)).toBe("light");
    expect(resolveTheme("light", true)).toBe("light");
    expect(resolveTheme("dark", false)).toBe("dark");
  });

  it("gives the default for a key that is not stored or has the wrong type", () => {
    const defaults = { "appearance.motion": true, "appearance.accent": "marigold" };
    expect(readPref({}, defaults, "appearance.accent")).toBe("marigold");
    expect(readPref({ "appearance.accent": "violet" }, defaults, "appearance.accent")).toBe("violet");
    expect(readPref({ "appearance.motion": "no" }, defaults, "appearance.motion")).toBe(true);
    expect(readPref({ "appearance.motion": false }, defaults, "appearance.motion")).toBe(false);
  });
});

describe("safe mode", () => {
  const store = () => {
    const data = new Map<string, string>();
    return { getItem: (k: string) => data.get(k) ?? null, setItem: (k: string, v: string) => void data.set(k, v) };
  };

  it("starts the bare shell after 2 launches that did not get healthy", () => {
    const s = store();
    expect(SAFE_AFTER).toBe(2);
    expect(beginLaunch(s)).toBe(false);
    expect(beginLaunch(s)).toBe(false);
    expect(beginLaunch(s)).toBe(true);
  });

  it("starts with the products again after a healthy launch", () => {
    const s = store();
    beginLaunch(s);
    beginLaunch(s);
    markHealthy(s);
    expect(beginLaunch(s)).toBe(false);
  });
});

describe("the boot state of Browser Preview Mode", () => {
  it("reads the state from the hash", () => {
    expect(bootParams("#thread=s-regions&theme=dark&pane=changes")).toEqual({ thread: "s-regions", theme: "dark", pane: "changes" });
    expect(bootParams("")).toEqual({});
  });
});
