---
name: Helyx
description: A quiet board for agent work. Two inks show whose move it is.
colors:
  stage: "#fdfcfc"
  shell: "#f4f4f2"
  block: "#f4f4f2"
  float: "#ffffff"
  hover: "#ecebea"
  selected: "#e3e3e1"
  hover-f: "#f1f0ef"
  selected-f: "#e7e6e5"
  desk: "#e7e6e5"
  line: "#d5d4d3"
  rule: "#e2e1e0"
  ink: "#191817"
  ink-2: "#484746"
  ink-3: "#646361"
  on-ink: "#fcfcfb"
  brand-body: "#0c2520"
  brand-eyes: "#83e4c4"
  you: "#faab35"
  you-ink: "#944f04"
  you-soft: "#fdefd1"
  you-line: "#d27908"
  on-you: "#25170c"
  agent: "#2c3ac3"
  agent-soft: "#ebf0fe"
  agent-line: "#647ee0"
  on-agent: "#f9fafd"
  add-ink: "#15632f"
  add-bg: "#daf8df"
  del-ink: "#ac2724"
  del-bg: "#fee9e6"
  stage-dark: "#181817"
  shell-dark: "#11100f"
  block-dark: "#21201f"
  float-dark: "#222121"
  hover-dark: "#222121"
  selected-dark: "#2c2b2a"
  hover-f-dark: "#2c2b2a"
  selected-f-dark: "#323130"
  desk-dark: "#080707"
  line-dark: "#3e3d3b"
  rule-dark: "#31302f"
  ink-dark: "#ecebea"
  ink-2-dark: "#bbbab8"
  ink-3-dark: "#9c9b99"
  on-ink-dark: "#161615"
  brand-body-dark: "#83e4c4"
  brand-eyes-dark: "#0c3934"
  you-dark: "#faab35"
  you-ink-dark: "#f9bb51"
  you-soft-dark: "#3d290e"
  you-line-dark: "#ac731a"
  on-you-dark: "#25170c"
  agent-dark: "#96aef7"
  agent-soft-dark: "#1e284e"
  agent-line-dark: "#5069c8"
  on-agent-dark: "#0f1528"
  add-ink-dark: "#75d78d"
  add-bg-dark: "#122d19"
  del-ink-dark: "#fc928a"
  del-bg-dark: "#3f1917"
typography:
  heading:
    fontFamily: "Hanken Grotesk, ui-sans-serif, system-ui, sans-serif"
    fontSize: "20px"
    fontWeight: 600
    lineHeight: 1.25
    letterSpacing: "-0.01em"
  title:
    fontFamily: "Hanken Grotesk, ui-sans-serif, system-ui, sans-serif"
    fontSize: "14.5px"
    fontWeight: 600
    lineHeight: 1.35
  body:
    fontFamily: "Hanken Grotesk, ui-sans-serif, system-ui, sans-serif"
    fontSize: "14.5px"
    fontWeight: 400
    lineHeight: 1.6
  ui:
    fontFamily: "Hanken Grotesk, ui-sans-serif, system-ui, sans-serif"
    fontSize: "13px"
    fontWeight: 400
    lineHeight: 1.4
  label:
    fontFamily: "Hanken Grotesk, ui-sans-serif, system-ui, sans-serif"
    fontSize: "12px"
    fontWeight: 500
    lineHeight: 1.35
  meta:
    fontFamily: "Hanken Grotesk, ui-sans-serif, system-ui, sans-serif"
    fontSize: "11.5px"
    fontWeight: 400
    lineHeight: 1.3
    fontFeature: "tnum"
  code:
    fontFamily: "Commit Mono, ui-monospace, SF Mono, Menlo, monospace"
    fontSize: "12px"
    fontWeight: 400
    lineHeight: 1.55
  diff:
    fontFamily: "Commit Mono, ui-monospace, SF Mono, Menlo, monospace"
    fontSize: "11.5px"
    fontWeight: 400
    lineHeight: "20px"
rounded:
  mark: "4px"
  control: "6px"
  row: "7px"
  button: "8px"
  surface: "10px"
  float: "12px"
spacing:
  "1": "2px"
  "2": "4px"
  "3": "6px"
  "4": "8px"
  "5": "12px"
  "6": "16px"
  "7": "24px"
  "8": "32px"
components:
  thread-row:
    textColor: "{colors.ink-2}"
    typography: "{typography.ui}"
    rounded: "{rounded.row}"
    padding: "0 8px"
    height: "30px"
  thread-row-selected:
    backgroundColor: "{colors.selected}"
    textColor: "{colors.ink}"
  composer:
    backgroundColor: "{colors.float}"
    textColor: "{colors.ink}"
    typography: "{typography.body}"
    rounded: "{rounded.float}"
  button-send:
    backgroundColor: "{colors.ink}"
    textColor: "{colors.on-ink}"
    rounded: "{rounded.button}"
    size: "28px"
  button-stop:
    backgroundColor: "{colors.agent}"
    textColor: "{colors.on-agent}"
    rounded: "{rounded.button}"
    size: "28px"
  button-your-move:
    backgroundColor: "{colors.you}"
    textColor: "{colors.on-you}"
    rounded: "{rounded.button}"
    padding: "0 12px"
    height: "30px"
  button-quiet:
    backgroundColor: "{colors.hover-f}"
    textColor: "{colors.ink}"
    rounded: "{rounded.button}"
    padding: "0 12px"
    height: "30px"
  chip:
    textColor: "{colors.ink}"
    typography: "{typography.label}"
    rounded: "{rounded.row}"
    padding: "0 7px"
    height: "26px"
  popover:
    backgroundColor: "{colors.float}"
    textColor: "{colors.ink}"
    rounded: "{rounded.surface}"
    padding: "4px"
  ask-card:
    backgroundColor: "{colors.float}"
    textColor: "{colors.ink}"
    rounded: "{rounded.float}"
    padding: "12px 14px"
  inspector-card:
    backgroundColor: "{colors.float}"
    textColor: "{colors.ink-2}"
    rounded: "{rounded.surface}"
    padding: "4px"
    width: "240px"
  inspector-pane:
    backgroundColor: "{colors.shell}"
    textColor: "{colors.ink}"
    width: "400px"
---

# Design System: Helyx

<!-- impeccable:design-map -->
Name: Helyx
Colors: primary: you #faab35; neutral: stage #fdfcfc; primary: you-dark #faab35; primary: you-ink #944f04; primary: you-ink-dark #f9bb51; primary: you-line #d27908; primary: you-line-dark #ac731a (+53 more in the sidecar)
Fonts: Hanken Grotesk (heading, title, body, ui, label, meta); Commit Mono (code, diff)
Spacing: 1 2px, 2 4px, 3 6px, 4 8px, 5 12px, 6 16px, 7 24px, 8 32px
Radius: mark 4px, control 6px, row 7px, button 8px, surface 10px, float 12px
North Star: "The Quiet Board"
Brand: Inky in dark ink on Seafoam. In dark mode, use a Seafoam body and deep teal eyes. Keep the attention colors independent.
Rules:
- The Whose-Move Rule. Marigold means that the move is yours.
- The Neutral Ground Rule. The ground has a chroma of 0.002 or less.
- The Idle Rule. An idle thread has no dot, no badge, and no color.
- The Elevated Permission Rule. A permission mode at its default is quiet `ink-3` text.
- The Tabular Rule. Each number that can change or that is in a column uses tabular figures: times, counts, diff counts, percentages, money.
- (+5 more)
Elevation:
- Float: 0 1px 2px rgba(25,24,23,0.06), 0 10px 28px -8px rgba(25,24,23,0.18)
- Composer: 0 1px 2px rgba(0,0,0,0.05)
- Window: 0 1px 2px rgba(25,24,23,0.08), 0 24px 60px -20px rgba(25,24,23,0.28)
Don't:
- Don't turn, stretch, outline, or recolor the mark.
- Don't tint the ground blue-grey, teal, or cream.
- Don't put a provider logo in a sidebar row, the titlebar, or the transcript, and do not draw a glyph in place of the official logo of a vendor.
- Don't use a backdrop blur or a glass surface.
- Don't put a border between docked regions or around a tonal block.
- Don't make a row of outlined pills.
- Don't add a mode toggle, a welcome box, recent chips, a footer button, or a provider strip to the sidebar.
- Don't add a status bar or labeled toggles to the titlebar.
- Don't open the Inspector card and the pane together.
- Don't put permissions in the model popover.
- Don't add a `More` or `Advanced` page to Settings.
- Don't use monospace or uppercase tracking as a style for labels.
- Don't animate a thing that did not change state.
- Don't copy the look of another product.
Map: CONTEXT.md
Map: docs/features/helyx-design-comp.html
Map: clients/desktop/
Map: clients/desktop/src-tauri/icons/icon.svg
Map: clients/desktop/src/shell/BrandMark.tsx
Map: clients/desktop/src/shell/providerIcons.tsx
Full: .impeccable/design-full.md (read a section when you need its detail)
