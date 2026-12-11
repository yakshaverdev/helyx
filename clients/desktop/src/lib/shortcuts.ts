// One text form for a shortcut, as `⇧⌘N`: the palette shows it, the key
// handler matches it, and Settings lists it.

export interface Shortcut {
  mod: boolean;
  shift: boolean;
  alt: boolean;
  /** The key in lower case, as `n`, `,`, `tab`, `escape`, `enter`. */
  key: string;
}

const NAMED: Record<string, string> = { esc: "escape", "⏎": "enter", tab: "tab" };

export function parseShortcut(text: string): Shortcut {
  let rest = text;
  const take = (sign: string) => {
    const has = rest.includes(sign);
    rest = rest.replace(sign, "");
    return has;
  };
  const mod = take("⌘");
  const shift = take("⇧");
  const alt = take("⌥");
  const key = rest.trim().toLowerCase();
  return { mod, shift, alt, key: NAMED[key] ?? key };
}

export interface KeyLike {
  key: string;
  metaKey: boolean;
  ctrlKey: boolean;
  shiftKey: boolean;
  altKey: boolean;
}

/** `mod` is ⌘ on macOS and Ctrl on other systems. */
export function matchesShortcut(shortcut: Shortcut, e: KeyLike, mac: boolean): boolean {
  const mod = mac ? e.metaKey : e.ctrlKey;
  return mod === shortcut.mod && e.shiftKey === shortcut.shift && e.altKey === shortcut.alt && e.key.toLowerCase() === shortcut.key;
}

/** The text of a shortcut for this system: `⌘K` on macOS, `Ctrl K` elsewhere. */
export function displayShortcut(text: string, mac: boolean): string {
  if (mac) return text;
  return text.replace("⌘", "Ctrl ").replace("⇧", "Shift ").replace("⌥", "Alt ").replace(/\s+$/, "");
}
