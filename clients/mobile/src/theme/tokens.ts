// The tokens of The Quiet Board (`DESIGN.md`), for the phone. The hex values
// are the frontmatter of `DESIGN.md`. Marigold is your move. Ultramarine is
// the agent's move. Idle has no color. Nothing has a blur.

import { Platform } from "react-native";

export interface Palette {
  stage: string;
  shell: string;
  block: string;
  float: string;
  hover: string;
  selected: string;
  hoverF: string;
  selectedF: string;
  desk: string;
  line: string;
  rule: string;
  ink: string;
  ink2: string;
  ink3: string;
  onInk: string;
  you: string;
  youInk: string;
  youSoft: string;
  youLine: string;
  onYou: string;
  agent: string;
  agentSoft: string;
  agentLine: string;
  onAgent: string;
  addInk: string;
  addBg: string;
  delInk: string;
  delBg: string;
  /** The front and back strands of the two-ink Twin Turn on a brand surface. */
  brandFront: string;
  brandBack: string;
}

export const light: Palette = {
  stage: "#fdfcfc",
  shell: "#f4f4f2",
  block: "#f4f4f2",
  float: "#ffffff",
  hover: "#ecebea",
  selected: "#e3e3e1",
  hoverF: "#f1f0ef",
  selectedF: "#e7e6e5",
  desk: "#e7e6e5",
  line: "#d5d4d3",
  rule: "#e2e1e0",
  ink: "#191817",
  ink2: "#484746",
  ink3: "#646361",
  onInk: "#fcfcfb",
  you: "#faab35",
  youInk: "#944f04",
  youSoft: "#fdefd1",
  youLine: "#d27908",
  onYou: "#25170c",
  agent: "#2c3ac3",
  agentSoft: "#ebf0fe",
  agentLine: "#647ee0",
  onAgent: "#f9fafd",
  addInk: "#15632f",
  addBg: "#daf8df",
  delInk: "#ac2724",
  delBg: "#fee9e6",
  brandFront: "#faab35",
  brandBack: "#2c3ac3",
};

export const dark: Palette = {
  stage: "#181817",
  shell: "#11100f",
  block: "#21201f",
  float: "#222121",
  hover: "#222121",
  selected: "#2c2b2a",
  hoverF: "#2c2b2a",
  selectedF: "#323130",
  desk: "#080707",
  line: "#3e3d3b",
  rule: "#31302f",
  ink: "#ecebea",
  ink2: "#bbbab8",
  ink3: "#9c9b99",
  onInk: "#161615",
  you: "#faab35",
  youInk: "#f9bb51",
  youSoft: "#3d290e",
  youLine: "#ac731a",
  onYou: "#25170c",
  agent: "#96aef7",
  agentSoft: "#1e284e",
  agentLine: "#5069c8",
  onAgent: "#0f1528",
  addInk: "#75d78d",
  addBg: "#122d19",
  delInk: "#fc928a",
  delBg: "#3f1917",
  brandFront: "#faab35",
  brandBack: "#96aef7",
};

/** The spacing steps of `DESIGN.md`. */
export const space = { 1: 2, 2: 4, 3: 6, 4: 8, 5: 12, 6: 16, 7: 24, 8: 32 } as const;

/** The radii of the phone (`helyx-ios-design.md`, section 3). */
export const radius = { mark: 4, field: 8, card: 8, button: 10, block: 10, float: 12, sheet: 16, stage: 12 } as const;

/** The touch target of each control. */
export const TOUCH = 44;
export const ROW = 48;

export const fonts = {
  regular: "HankenGrotesk_400Regular",
  medium: "HankenGrotesk_500Medium",
  semibold: "HankenGrotesk_600SemiBold",
  mono: Platform.select({ ios: "Menlo", default: "monospace" }),
} as const;

/** The type roles of the phone, in pt. */
export const type = {
  heading: { fontFamily: fonts.semibold, fontSize: 22, lineHeight: 28, letterSpacing: -0.2 },
  title: { fontFamily: fonts.semibold, fontSize: 16, lineHeight: 22 },
  body: { fontFamily: fonts.regular, fontSize: 16, lineHeight: 24.8 },
  ui: { fontFamily: fonts.regular, fontSize: 15.5, lineHeight: 21 },
  label: { fontFamily: fonts.medium, fontSize: 13, lineHeight: 17.5 },
  meta: { fontFamily: fonts.regular, fontSize: 12.5, lineHeight: 16, fontVariant: ["tabular-nums"] as ["tabular-nums"] },
  code: { fontFamily: fonts.mono, fontSize: 13, lineHeight: 20 },
  /** Commit Mono at 11.5: diff lines, paths, tool rows (the `diff` role of `DESIGN.md`). */
  mono: { fontFamily: fonts.mono, fontSize: 11.5, lineHeight: 20 },
} as const;

/** The motion of `DESIGN.md`: 160 ms for a toast, 0.9 s for a turn of the ring. */
export const motion = { press: 120, toast: 160, pane: 180, ring: 900 } as const;
