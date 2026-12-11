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

This file is the design system of the Helyx native clients. It covers the bare shell and the Helyx Code composition. The words come from `CONTEXT.md`. The interactive comp is `docs/features/helyx-design-comp.html`: when this file and the comp disagree, correct the one that is wrong and keep them equal.

## Overview

**Creative North Star: "The Quiet Board"**

A thread is a game with two players: the person and the agent. At each moment, one of them has the move. The interface is the board. A board takes no side, so the ground has no hue. Two inks show whose move it is. Marigold is your move. Ultramarine is the agent's move. All other things are ink on the ground.

The surface is an Operate surface. A person comes to it to give work, to answer, and to check results. The design uses known controls in known places, and it puts its character into four things only: the type, the palette, the density, and the whose-move signal. The reference theme is light. The dark theme has the same roles and the same care. The default follows the system.

The shell is one product-neutral frame with six named regions. A product fills a region with contributions. A region with no contribution draws nothing: no header, no empty box, no disabled control. Thus the bare shell is calm, and Helyx Code and a personal CRM are the same shell with different contributions.

**Key Characteristics:**

- A neutral ground with two signal inks. Marigold: your move. Ultramarine: the agent's move.
- Tonal ground steps divide the docked regions. A border is only on a surface that floats.
- One-line rows. A second line shows only a fact that differs from the default of its group.
- One refined grotesque with tabular figures. One monospace for code, paths, and diffs only.
- Motion shows a change of state in 120 to 180 ms. No motion decorates.
- One mark for Helyx: Twin Turn. A provider shows its official logo in three places only: the provider rail, the Model chip, and Settings → Providers.

## Colors

The palette is Restrained: a neutral ground, a neutral ink, and two signal hues that have one job each. Two more hues, green and red, exist only for added and removed lines and for destructive results.

The frontmatter holds the normative hex values. The tables give each token with its OKLCH source and its role. Dark values have the suffix `-dark` in the frontmatter.

### Primary

- **Marigold** (`you`, `you-ink`, `you-soft`, `you-line`): your move. It shows a thread that needs you, an open ask, and the focus of the composer and of each text field. The fill `you` carries the primary button of an ask only. `you-ink` is the text form. `you-line` is the focus edge and the edge of the ask card.
- **Ultramarine** (`agent`, `agent-soft`, `agent-line`): the agent's move. It shows a turn in work: the ring, the timer, the stream caret, the row of a tool that runs, the Stop button, and a record that the agent writes now.

### Neutral

- **Ground** (`stage`, `shell`, `block`, `float`): `stage` is the sheet that holds the work. `shell` is the frame around it: titlebar, sidebar, docked pane. `block` is a tonal block on the stage: a prompt, a code block. `float` is each surface that floats.
- **Ground states** (`hover`, `selected` on the shell and the stage; `hover-f`, `selected-f` on a floating surface).
- **Ink** (`ink`, `ink-2`, `ink-3`): primary text, secondary text, and quiet text. `ink` is also the fill of the primary action (Send, Commit) with `on-ink` text.
- **Lines** (`line`, `rule`): `line` is the border of a floating surface. `rule` divides rows of data inside one surface.

### Tertiary

- **Added green** (`add-ink`, `add-bg`) and **Removed red** (`del-ink`, `del-bg`): diff lines and diff counts. `del-ink` is also the text of a destructive result. These hues never show state of a thread.

### Light tokens

| Token | Hex | OKLCH | Role |
|---|---|---|---|
| `stage` | `#fdfcfc` | `oklch(0.992 0.001 85)` | The sheet that holds the work: transcript, Stage view, settings page |
| `shell` | `#f4f4f2` | `oklch(0.966 0.002 85)` | The frame: titlebar, sidebar, docked pane, docked thread |
| `block` | `#f4f4f2` | `oklch(0.966 0.002 85)` | A tonal block on the stage: prompt, code block, field |
| `float` | `#ffffff` | `oklch(1 0 0)` | Each floating surface: composer, popover, menu, cards, palette |
| `hover` | `#ecebea` | `oklch(0.94 0.002 85)` | Hover on the shell and the stage |
| `selected` | `#e3e3e1` | `oklch(0.915 0.002 85)` | Selected row on the shell and the stage |
| `hover-f` | `#f1f0ef` | `oklch(0.955 0.002 85)` | Hover on a floating surface |
| `selected-f` | `#e7e6e5` | `oklch(0.925 0.002 85)` | Selected or open control on a floating surface |
| `desk` | `#e7e6e5` | `oklch(0.925 0.002 85)` | The ground behind the window, in the comp only |
| `line` | `#d5d4d3` | `oklch(0.87 0.002 85)` | The border of a floating surface |
| `rule` | `#e2e1e0` | `oklch(0.91 0.002 85)` | A line between rows of data inside one surface |
| `ink` | `#191817` | `oklch(0.21 0.003 85)` | Primary text. The fill of the primary action |
| `ink-2` | `#484746` | `oklch(0.4 0.003 85)` | Secondary text |
| `ink-3` | `#646361` | `oklch(0.5 0.003 85)` | Quiet text: times, counts, hints, placeholders |
| `on-ink` | `#fcfcfb` | `oklch(0.99 0.001 85)` | Text on an `ink` fill |
| `you` | `#faab35` | `oklch(0.8 0.155 72)` | Your move, fill: the dot, the primary answer of an ask |
| `you-ink` | `#944f04` | `oklch(0.5 0.118 58)` | Your move, text: `Needs you`, `Your move`, an elevated permission |
| `you-soft` | `#fdefd1` | `oklch(0.955 0.042 85)` | Text selection. A soft tint for your move |
| `you-line` | `#d27908` | `oklch(0.66 0.15 62)` | Your move, edge: composer and field focus, the ask card border |
| `on-you` | `#25170c` | `oklch(0.22 0.03 60)` | Text on a `you` fill |
| `agent` | `#2c3ac3` | `oklch(0.44 0.21 270)` | Agent's move, text and fill: ring, timer, caret, Stop |
| `agent-soft` | `#ebf0fe` | `oklch(0.955 0.02 270)` | A soft tint for the agent's move |
| `agent-line` | `#647ee0` | `oklch(0.62 0.15 270)` | Agent's move, edge: the composer while a turn runs, the ring track |
| `on-agent` | `#f9fafd` | `oklch(0.985 0.004 270)` | Text on an `agent` fill |
| `add-ink` | `#15632f` | `oklch(0.44 0.11 150)` | Added lines: sign and count |
| `add-bg` | `#daf8df` | `oklch(0.95 0.045 150)` | Added line ground |
| `del-ink` | `#ac2724` | `oklch(0.49 0.17 27)` | Removed lines: sign and count. Destructive result text |
| `del-bg` | `#fee9e6` | `oklch(0.95 0.024 25)` | Removed line ground |

### Dark tokens

| Token | Hex | OKLCH | Role |
|---|---|---|---|
| `stage` | `#181817` | `oklch(0.208 0.002 85)` | The sheet that holds the work: transcript, Stage view, settings page |
| `shell` | `#11100f` | `oklch(0.174 0.002 85)` | The frame: titlebar, sidebar, docked pane, docked thread |
| `block` | `#21201f` | `oklch(0.245 0.002 85)` | A tonal block on the stage: prompt, code block, field |
| `float` | `#222121` | `oklch(0.25 0.002 85)` | Each floating surface: composer, popover, menu, cards, palette |
| `hover` | `#222121` | `oklch(0.25 0.002 85)` | Hover on the shell and the stage |
| `selected` | `#2c2b2a` | `oklch(0.29 0.002 85)` | Selected row on the shell and the stage |
| `hover-f` | `#2c2b2a` | `oklch(0.29 0.002 85)` | Hover on a floating surface |
| `selected-f` | `#323130` | `oklch(0.315 0.002 85)` | Selected or open control on a floating surface |
| `desk` | `#080707` | `oklch(0.13 0.002 85)` | The ground behind the window, in the comp only |
| `line` | `#3e3d3b` | `oklch(0.36 0.003 85)` | The border of a floating surface |
| `rule` | `#31302f` | `oklch(0.31 0.002 85)` | A line between rows of data inside one surface |
| `ink` | `#ecebea` | `oklch(0.94 0.002 85)` | Primary text. The fill of the primary action |
| `ink-2` | `#bbbab8` | `oklch(0.79 0.003 85)` | Secondary text |
| `ink-3` | `#9c9b99` | `oklch(0.69 0.003 85)` | Quiet text: times, counts, hints, placeholders |
| `on-ink` | `#161615` | `oklch(0.2 0.002 85)` | Text on an `ink` fill |
| `you` | `#faab35` | `oklch(0.8 0.155 72)` | Your move, fill: the dot, the primary answer of an ask |
| `you-ink` | `#f9bb51` | `oklch(0.83 0.14 78)` | Your move, text: `Needs you`, `Your move`, an elevated permission |
| `you-soft` | `#3d290e` | `oklch(0.3 0.05 72)` | Text selection. A soft tint for your move |
| `you-line` | `#ac731a` | `oklch(0.6 0.12 72)` | Your move, edge: composer and field focus, the ask card border |
| `on-you` | `#25170c` | `oklch(0.22 0.03 60)` | Text on a `you` fill |
| `agent` | `#96aef7` | `oklch(0.76 0.11 270)` | Agent's move, text and fill: ring, timer, caret, Stop |
| `agent-soft` | `#1e284e` | `oklch(0.29 0.07 270)` | A soft tint for the agent's move |
| `agent-line` | `#5069c8` | `oklch(0.55 0.15 270)` | Agent's move, edge: the composer while a turn runs, the ring track |
| `on-agent` | `#0f1528` | `oklch(0.2 0.04 270)` | Text on an `agent` fill |
| `add-ink` | `#75d78d` | `oklch(0.8 0.14 150)` | Added lines: sign and count |
| `add-bg` | `#122d19` | `oklch(0.27 0.05 150)` | Added line ground |
| `del-ink` | `#fc928a` | `oklch(0.77 0.13 25)` | Removed lines: sign and count. Destructive result text |
| `del-bg` | `#3f1917` | `oklch(0.27 0.06 25)` | Removed line ground |

### Contrast

Each text pair is 4.5:1 or more in the two themes (WCAG 2.2 AA, sRGB relative luminance). The script that made the tables computed 50 text pairs for each theme. The lowest pair is 4.67:1 (`ink-3` on `selected`) in light and 4.67:1 (`ink-3` on `selected-f`) in dark.

| Text | Ground | Light | Dark |
|---|---|---|---|
| `ink` | `stage` | 17.31 | 14.92 |
| `ink` | `shell` | 16.10 | 15.96 |
| `ink-2` | `stage` | 9.05 | 9.16 |
| `ink-2` | `shell` | 8.42 | 9.80 |
| `ink-3` | `stage` | 5.86 | 6.40 |
| `ink-3` | `shell` | 5.45 | 6.84 |
| `ink-3` | `hover` | 5.04 | 5.78 |
| `ink-3` | `selected` | 4.67 | 5.09 |
| `ink-3` | `float` | 6.00 | 5.78 |
| `ink-3` | `selected-f` | 4.81 | 4.67 |
| `ink-3` | `block` | 5.45 | 5.86 |
| `on-ink` | `ink` | 17.27 | 15.21 |
| `you-ink` | `shell` | 5.64 | 11.09 |
| `you-ink` | `selected` | 4.84 | 8.25 |
| `you-ink` | `float` | 6.21 | 9.37 |
| `on-you` | `you` | 9.07 | 9.07 |
| `agent` | `stage` | 8.20 | 8.20 |
| `agent` | `shell` | 7.63 | 8.77 |
| `agent` | `selected` | 6.54 | 6.52 |
| `agent` | `float` | 8.40 | 7.41 |
| `on-agent` | `agent` | 8.05 | 8.37 |
| `add-ink` | `add-bg` | 6.46 | 8.38 |
| `del-ink` | `del-bg` | 5.87 | 7.06 |
| `ink` | `add-bg` | 15.60 | 12.46 |
| `ink` | `del-bg` | 15.21 | 12.94 |
| `ink-3` | `add-bg` | 5.28 | 5.34 |
| `ink-3` | `del-bg` | 5.15 | 5.55 |
| `del-ink` | `float` | 6.84 | 7.36 |

Edges that carry state are 3:1 or more against the ground behind them: `you-line` and `agent-line` on `float` and on `stage`. The fill `you` is weak against a light ground (1.7:1), so it never stands alone there: the dot and the button have a 1 px `you-line` edge.

### Named Rules

**The Whose-Move Rule.** Marigold means that the move is yours. Ultramarine means that the move is the agent's. A hue never has a second meaning. If a thing is not a move, it is ink.

**The Neutral Ground Rule.** The ground has a chroma of 0.002 or less. It has no blue-grey tint, no teal, and no cream. The ground does not take a side.

**The Idle Rule.** An idle thread has no dot, no badge, and no color. Absence of a signal is the signal.

**The Elevated Permission Rule.** A permission mode at its default is quiet `ink-3` text. An elevated mode is `you-ink` text with a filled shield, because the risk is yours. It has no fill and no banner.

## Typography

**UI and body font:** Hanken Grotesk (variable, weights 400, 500, 600), with `ui-sans-serif, system-ui, sans-serif`.
**Mono font:** Commit Mono (weight 400), with `ui-monospace, SF Mono, Menlo, monospace`.

**Character:** Hanken Grotesk is a compact grotesque with open shapes and true tabular figures. It keeps a 248 px sidebar full of text without noise. Commit Mono is a neutral monospace with even rhythm and clear `0 O 1 l I`. One weight of it is sufficient.

**License and bundle:** The two families have the SIL Open Font License 1.1. Bundle them in `clients/desktop/` from `@fontsource-variable/hanken-grotesk` and `@fontsource/commit-mono`. Load the Latin subset first. Do not load a font from a network host. The iOS client bundles the same files.

### Hierarchy

- **Heading** (600, 20 px, 1.25, -0.01em): the title of a Stage view and of a settings page. One for each view.
- **Title** (600, 14.5 px, 1.35): the question of an ask card. The title of a pane is 13 px at 600.
- **Body** (400, 14.5 px, 1.6): transcript prose, at a measure of 70ch or less. The composer uses 14.5 px at 1.45.
- **UI** (400, 13 px, 1.4): rows, menus, settings. The selected row and each button label use 500.
- **Label** (500, 12 px): section labels, group names, chips, tabs, the context strip (400).
- **Meta** (400, 11.5 px, tabular figures): times, counts, diff counts, the context meter. Key hints are 11 px at 500.
- **Code** (Commit Mono 400, 12 px, 1.55): code blocks and inline code.
- **Diff** (Commit Mono 400, 11.5 px, 20 px line): diff lines, file paths, tool arguments, branch names.

The scale is fixed. It does not change with the width of the window. The setting `Text size` moves Body and Code only.

### Named Rules

**The Tabular Rule.** Each number that can change or that is in a column uses tabular figures: times, counts, diff counts, percentages, money.

**The Mono Rule.** Monospace is for code, paths, branches, commands, and identifiers. It is never a style for labels.

**The Sentence Case Rule.** Labels are sentence case at their normal tracking. There are no uppercase tracked labels.

## Layout

The window is a shell frame with one inset sheet. The titlebar and the sidebar make an L-shaped frame in `shell`. The stage is a sheet in `stage` with a 10 px corner at the top left, and at the top right when a column is docked on the right. No line divides the regions. The step in tone divides them.

**Fixed dimensions:** titlebar 38 px. Sidebar 248 px. Transcript and composer measure 680 px. Inspector card 240 px. Inspector pane 400 px. Docked thread 340 px. Settings nav 232 px. Model popover 570 by 372 px at most. Palette 520 px. Row 30 px. Menu item 30 px. Controls 22, 24, 26, 28, and 30 px.

**Spacing:** the scale is 2, 4, 6, 8, 12, 16, 24, 32 px. A list has 0 px between its rows and 10 px between its sections. The transcript has 16 px after a prompt, 10 px between paragraphs, and 22 px after a turn footer. Related things are tight. Groups have clear room between them.

**Responsive rules:**

- At 900 px or less, the window shows at most two columns. The sidebar gives way first: when a pane or a docked thread is open, the sidebar hides, and its toggle opens it as a floating overlay. The sidebar is 204 px, the pane is 372 px, and the docked thread is 300 px.
- The stage is a size container. When the stage is 1210 px or less, the transcript column moves left so that the Inspector card does not cover text. When the stage is 780 px or less, the card rests as its first row with an `N more` control.
- A data table in a Stage view drops its lowest-ranked column when the stage is 700 px or less, and the next when it is 540 px or less. The table does not scroll sideways.
- Type sizes do not change with the width.

### The six regions

The shell owns six named regions. A product fills a region with contributions. The shell draws each contribution, so each product looks like Helyx. Prefer a data schema to code: only a Stage view and an Inspector detail can carry a product component.

| Region | Where it is | A contribution is | The shell draws | With zero contributions |
|---|---|---|---|---|
| **Stage view** | The stage. Its entry is in the sidebar, above the threads. | `id`, `title`, `icon`, `count`, and one component | The sidebar entry, the 20 px heading, the docked thread on the right | No entry. The stage shows a thread. |
| **Thread facets** | The second line of a thread row. The facts in the context strip. | `key`, `label`, `icon`, a value for each thread, a default for each group | The second line, only when the value differs from the default of the group | Each row has one line. |
| **Context strip** | The row under the composer. | `key`, a kind (`pick`, `toggle`, `mode`), options, `elevated` | Pickers before the first prompt. Facts and mode triggers after it. | No row. The composer is the last thing on the stage. |
| **Inspector** | The right side of a thread. | `id`, `label`, `icon`, a summary value, and a detail (a schema or a component) | The floating card as index, the push pane as detail, the titlebar toggle | No card, no pane, no toggle. |
| **Settings** | The settings view. | One group with the name of the product: pages of rows, each with a title, a sentence, and a control | The nav group, the pages, the search | The shell groups only: General, Agent, Server. |
| **Commands** | The palette and the native menu. | `id`, `title`, `shortcut`, `when`, and an action | A group with the name of the product in the palette | The shell commands only. |

**The Zero Rule.** A region with no contribution draws nothing. Test each region with an empty registry.

**The Stage view contract.** A Stage view owns the center of the window. It gets the full stage: a heading row, then its content. It does not draw its own sidebar, titlebar, or composer. While a Stage view is open, the current thread docks to its right as a column in `shell`: a 40 px head with the title and the whose-move signal, the transcript, and the same composer with its context strip. The Stage view can contribute its selection to the context strip (`Contacts · 2 selected`), so the next prompt has that context. A record that the agent writes shows the ultramarine ring in its cell until the write ends. The proof is the Personal CRM view of the comp.

**Compositions:**

- **Bare shell:** zero contributions. The thread list is flat in attention sections: `Needs you`, `Working`, `Idle`. The composer has the model chip and the effort chip. There is no context strip, no Inspector, no Git, no worktree, no diff, and no permission control.
- **Helyx Code:** contributes the Workspace facets (branch, worktree), the context strip (project, branch, worktree policy, permission mode), the Inspector rows (Changes, Plan, Runs, Subagents), a settings group, and commands.
- **Personal CRM (fixture):** contributes two Stage views (Contacts, Pipeline), one context strip fact (the selection), and commands. It declares no permission mode.

## Elevation & Depth

Depth has two levels. A docked region is flat, and tone divides it from its neighbor. A floating surface has a 1 px border in `line` and one soft shadow. Nothing has a backdrop blur.

### Shadow Vocabulary

- **Float** (`0 1px 2px rgba(25,24,23,0.06), 0 10px 28px -8px rgba(25,24,23,0.18)`; dark: `0 1px 2px rgba(0,0,0,0.4), 0 12px 30px -8px rgba(0,0,0,0.65)`): popovers, menus, the ask card, the Inspector card, the palette, the toast, the sidebar overlay.
- **Composer** (`0 1px 2px rgba(0,0,0,0.05)`): the composer rests on the stage. It has the border and almost no shadow.
- **Window** (`0 1px 2px rgba(25,24,23,0.08), 0 24px 60px -20px rgba(25,24,23,0.28)`): the comp only. The real window uses the shadow of the system.

### Named Rules

**The Floating Border Rule.** A border encloses a surface that floats: the composer, a popover, a menu, the ask card, the Inspector card, the palette. A docked region never has a border.

**The Rule Line.** A `rule` line divides rows of data inside one surface: settings rows, table rows of prose, the head and foot of a popover. It never encloses a thing.

**The No Blur Rule.** No backdrop blur and no glass. A floating surface is opaque.

## Shapes

Corners are soft and small. The radius grows with the size of the thing: 6 px for a small control and a menu item, 7 px for a row, a chip, and a field, 8 px for a button and a file sheet, 10 px for a tonal block, a popover, the card, and the corner of the stage, 12 px for the composer, the ask card, and the palette. A mark inside a control (inline code, a cite button) uses 4 px. The switch and each dot are full rounds.

The whose-move marks are shapes and colors together, so the signal does not depend on color: your move is a solid 7 px dot. The agent's move is a 10 px open ring that turns. Idle has no mark. With reduced motion, the ring is a still dotted ring.

Icons are 16 px line icons with a 1.5 px stroke and round ends. A 12 px size sits in chips and labels. There are no filled icons, except a mark that is on (a pinned pin, an elevated shield). A pill shape is only for the switch.

## Brand

### The mark: Twin Turn

Twin Turn is the official mark of Helyx and of Helyx Code. Two stems change sides in one crossing: one turn of a helix. The stems at the top and at the bottom are an H. The crossing is an X. The front strand is the person. The back strand is the agent. The front strand cuts the back strand at the crossing, and this cut is the part that Helyx owns.

- **Drawings:** two. The full mark is on a 24 unit box: 3 unit stems with round ends, and a 6.6 unit cut. The micro mark is on the 16 px grid: 2 px stems on whole pixels, and a 4.3 px cut. Below 20 px, use the micro mark.
- **One ink, in the chrome:** the mark is `ink` (`currentColor`). It shows at 24 px on the gate, above `Starting the server`. The Whose-Move Rule holds: no hue gets a second meaning in the window.
- **Two inks, on a brand surface:** the front strand is marigold `#faab35`. The back strand is ultramarine `#2c3ac3` (`#96aef7` on a dark ground). These are the fixed brand inks. They do not follow the Accent setting. The brand surfaces are the app icon and the head of the Settings nav.
- **Wordmark:** `Helyx` in weight 600. A product adds its word in weight 400: `Helyx` `Code`.
- **App icon:** the two-ink mark on the light tile `#fdfcfc`, a macOS superellipse. The tile is 824 px on a 1024 px canvas. The mark takes 50 of the 72 units of the tile. The source is `clients/desktop/src-tauri/icons/icon.svg`. The PNG files and `icon.icns` in the same folder are drawn from it.
- **Component:** `BrandMark` in `clients/desktop/src/shell/BrandMark.tsx`, with `tone="ink"` or `tone="brand"`.
- **Don't** turn, stretch, outline, or recolor the mark. **Don't** use the two inks in the chrome.

### Provider logos

A provider shows the official logo of its vendor. Helyx does not draw its own glyph for a vendor.

- **Where:** three places only: the provider rail of the model popover, the Model chip of the composer, and the rows of Settings → Providers. A thread row, the titlebar, and the transcript show no provider logo, so the sidebar stays calm.
- **Size:** 14 px, before the name.
- **Color:** a logo with a brand color keeps it: Claude is `#D97757`, and Antigravity keeps its gradient. A logo with no color of its own (OpenAI, Grok, OpenCode, OpenRouter) takes the ink of the text, so it reads in the two themes.
- **Map:** `claude-code` and `anthropic` show Claude. `codex` and `openai` show OpenAI. `antigravity` shows Antigravity. `grok-build` and `grok` show Grok. `opencode` shows OpenCode. `openrouter` shows OpenRouter.
- **No logo:** a provider with no known logo (a custom endpoint, a local server) shows a plug: a 16 unit line icon with a 1.5 px stroke.
- **Source:** the paths are inline in `clients/desktop/src/shell/providerIcons.tsx`. No icon pack is a dependency. A logo is always next to the name of the provider or of the model, so it never is the only label.

## Components

### Titlebar

- **Shape:** 38 px, ground `shell`, no border. It is the top of the frame.
- **Left:** the window controls of the system, then the sidebar toggle and New thread as 28 px icon buttons.
- **Center:** the title of the thread at 13 px and 500. After it, the whose-move signal: `Your move` in `you-ink` with the dot, or `Working 18s` in `agent` with the ring and a tabular timer. An idle thread shows the title only.
- **Right:** icon buttons only: the Inspector toggle (only when the thread has an Inspector contribution) and Settings. There are no labeled toggles, no tabs, and no status text.
- There is no status bar at the bottom of the window.

### Sidebar

One calm list. There is no mode toggle between an inbox and projects.

- **Head:** a search trigger (28 px, `hover` fill, `Search` and `⌘K`) and, in Helyx Code, one Add project icon button.
- **Stage view entries:** only when a product contributes them. 30 px rows with an icon, a name, and a count.
- **Needs you:** a short queue at the top, across all projects. The label is `you-ink` with a count. Each row shows the dot, the title, and the project name on the right. A thread is in one place only: it leaves its project group while it needs you.
- **Project groups (Helyx Code):** a 26 px header with a chevron and the name. A `+` button shows on hover and starts a thread in that project. Groups collapse.
- **Attention sections (bare shell):** `Working` and `Idle` labels with counts. Group headers show only when two or more groups exist.
- **Thread row:** 30 px, one line: a 14 px mark column, the title, then the time in tabular figures (and a pin when pinned). Hover: `hover` fill, and Pin, Snooze, and Settle icon buttons take the place of the time. Selected: `selected` fill, `ink`, weight 500.
- **Second line:** only for a facet that differs from the default of the group (`main checkout` in a project whose default is a new worktree). 11.5 px, `ink-3`.
- **Foot:** `Snoozed` and `Settled` as collapsed groups with counts. `Archived` threads are in search only.
- The sidebar has no welcome box, no recent chips, no projects button, and no provider strip.

### Stage and transcript

- **New thread:** a quiet stage. The composer sits low on the stage with the context strip under it and one line of key hints. There is no welcome heading, no project box, and no card.
- **Prompt:** a tonal block (`block`, 10 px radius, 9 by 12 px padding), aligned right, at most 86% of the measure.
- **Answer:** plain prose on the stage. Inline code is 12 px mono on `block`. A code block is `block` with a 10 px radius. A table uses `rule` lines between rows.
- **Work group:** tool calls of one stretch fold into one line: `Worked 42s · 7 tools`. It opens to rows of name, argument, and time in mono. While the turn runs, the line is ultramarine (`Working 18s · 4 tools`) and the row that runs shows the ring.
- **Stream:** text comes in place. An ultramarine block caret marks the end. The transcript follows the end only while the person is at the bottom.
- **Path:** a file path in prose is a mono link. A click opens the file in the Inspector pane. Helyx has no file tree in version 1.

### Turn footer and checkpoints

Each finished turn ends with one quiet line at 12 px in `ink-3`: `Turn 1 · 42s · 3 files changed · Restore 9f2c41a`.

- `3 files changed` opens Changes in the pane, with the scope `This turn`.
- **Restore** is a text button with the short checkpoint id in mono. It opens a small menu with two rows: `Files and conversation` and `Conversation only`. Each row has one sentence that says what goes back.
- After a restore, the button reads `Restored` and a toast offers `Undo ⌘Z` for 5 seconds.
- A turn with no checkpoint shows no Restore. A product with no checkpoint contribution shows what changed in its own words (`4 records changed`).
- Checkpoints have no tab and no timeline. The transcript is the timeline.

### Composer and context strip

- **Composer:** a floating surface: `float`, 1 px `line`, 12 px radius. A text area that grows from 1 to 6 lines, then a bar.
- **Bar, left:** the Model chip, then the Effort chip. A chip is text with a 12 px chevron: no outline, no fill at rest, `hover-f` on hover. The Model chip starts with the 14 px logo of the provider of the model.
- **Bar, right:** the context meter (`38% of 400k`, tabular, `ink-3`), then Send: a 28 px `ink` square with an up arrow. With no text, Send is `hover-f` and disabled.
- **Your move:** when the composer has focus, its border is `you-line` and its caret is marigold. Text selection is `you-soft`.
- **Agent's move:** while a turn runs, the border is `agent-line` when the composer has no focus, the placeholder reads `Steer this turn, or queue a follow-up`, and Send becomes Stop: the same square in `agent`.
- **Cites:** a cite from the pane shows as a mono chip above the text area, with a remove button.
- **Context strip:** one row under the composer, outside its border, 12 px, `ink-3`. It shows what the next prompt runs with. Before the first prompt, each fact is a picker: project, branch, worktree policy. In a thread, the facts are plain text.
- **Permission trigger:** the last item of the strip, at the right, with a shield icon. One click opens the modes. At the default mode it is quiet. An elevated mode is `you-ink` with a filled shield. A session that declares no permission mode shows no trigger.

### Model popover and effort chip

- **Open:** a click on the Model chip opens a popover above the composer, 570 by 372 px at most. The search field has focus at once.
- **Default view:** `Recent and pinned`. Pinned models first, then recent models. The server stores the list, so each client shows the same list.
- **Search:** it filters as the person types. It matches model names and provider names. `⌘1` to `⌘9` pick a row. Enter picks the first row.
- **Provider rail:** a rail on the left of 30 px one-line rows: the 14 px logo of the provider, its name, and the model count. `Recent and pinned` has a clock in the logo column. With two providers or fewer, the rail hides and the list shows all models under `Pinned`, `Recent`, and `All models`.
- **List head:** when a provider is open, one line above its models: the provider name, the billing kind, and the limit state, 12 px, `ink-3`.
- **Row:** 32 px: a check for the current model, the name, the provider and the context size in `ink-3`, a pin button on hover, and the key hint. A model of a provider at its limit is `ink-3` and reads `Limit reached`.
- **Logos:** the rail shows the official logo of each provider (see Provider logos). A model row shows no logo: the provider is text there.
- **Effort chip:** its own chip, next to the Model chip. Its menu lists the levels that `providers.list` gives for the current model. A model with no levels shows no chip.
- **Permissions are not here.** They are in the context strip.

### Ask card

- An open ask is your move. The card sits above the composer: `float`, a 1 px `you-line` border, 12 px radius, the float shadow.
- **Top:** the dot and `Your move` in `you-ink`.
- **Body:** a 14.5 px title at 600 that asks one question. Then the subject (a command in a mono block, a masked field, or radio rows), and one sentence of reason in `ink-2`.
- **Actions:** the primary answer is the one marigold button in the window (`Approve ⏎`). Then a quiet button for the durable answer (`Always allow mix test`), then a ghost button for the refusal (`Deny esc`).
- The composer stays below the card with the placeholder `Tell Helyx what to do instead`.
- After the answer, the card goes, the thread leaves `Needs you`, and the signal changes to ultramarine.

### Inspector: card, then pane

The right side has one model: an index, then a detail. The two are never open together.

- **Card (index):** a floating card at the top right of the stage, 240 px wide. One 30 px row for each contribution: icon, label, and a summary value on the right (`+42 −11`, `3 of 5`, a ring with `npm test`). It holds 8 rows at most and never scrolls. A contribution with no value draws no row.
- **Pane (detail):** a click on a row pushes a 400 px pane in from the right, in `shell`, and the card hides. The pane has a 40 px head (title, summary, close). Close, or Esc, goes back to the card.
- **Changes pane:** scope tabs (`This turn`, `Uncommitted`, `Branch`). Each file is a sheet in `stage` with a head row (status letter, path, counts) and a diff with old and new line numbers. A `+` button on a line and `Cite hunk` on a hunk put a cite in the composer. The foot has the commit message, Commit (`ink`), and Push (quiet, off until a commit exists).
- **Other details:** Plan (a checklist: done, current with the ring, open), Runs (a log in mono with a stop button), Subagents (one sheet for each child session), and File (a preview with line numbers and cite buttons).
- **Subagents** are here and not in the sidebar.

### Settings

- Settings takes the body of the window. The titlebar reads `Settings`.
- **Nav:** the two-ink Twin Turn mark at 16 px with the wordmark and the version, then a search field (the `/` key gives it focus), then groups with plain labels: `General`, `Agent`, `Server`, then one group for each product, with the name of the product (`Helyx Code`). `Close settings` is at the foot.
- **Page:** a 20 px heading, one sentence under it, then rows.
- **Row:** one title (13.5 px, 500), one sentence (12.5 px, `ink-2`), one control on the right. A `rule` line divides rows. A provider row has the 14 px logo of the provider before its title.
- **Controls:** a switch, a select (opens a menu), a segmented control, a text field (mono), a key cap, a quiet button.
- **Search:** results are rows from all pages, each with its `Group · Page` above the title.
- There is no `More`, `Advanced`, or `Other` page. A setting that has no clear group does not ship.

### Buttons, menus, and fields

- **Primary:** `ink` fill with `on-ink` text, 8 px radius, 30 px high. One for each surface.
- **Your move:** `you` fill with `on-you` text and a 1 px `you-line` edge. Only the primary answer of an ask.
- **Quiet:** `hover-f` fill. **Ghost:** no fill, `ink-2` text.
- **Icon button:** 28 px (22 px in a row), 7 px radius, `hover` on hover, `selected` when on.
- **Menu:** `float`, 1 px `line`, 10 px radius, 4 px padding. An item is 30 px with a 16 px check column. An item can have one small sentence under its name.
- **Field:** `block` fill, 7 or 8 px radius, no border. Focus: a 1 px inner edge in `you-line`.
- **Keyboard focus:** a 2 px `ink` outline with a 1 px offset on each control. Text fields use the marigold edge.
- **Press:** a scale of 0.96 to 0.98 for 120 ms on Send and on buttons.

### Motion

- Hover and press: 120 ms. Popover, menu, switch, toast: 160 ms. Pane: 180 ms.
- Easing: `cubic-bezier(0.2, 0.8, 0.2, 1)`.
- A thing that opens fades in and moves 4 px (a pane: 12 px). Nothing moves when the page loads.
- Only two things move without end, and each one means that the agent works: the ring (0.9 s for a turn) and the stream caret.
- With reduced motion, durations are zero, the ring is still, and the caret does not blink.

## Do's and Don'ts

### Do:

- **Do** use marigold only for your move and ultramarine only for the agent's move.
- **Do** keep an idle thread free of marks and color.
- **Do** divide docked regions by tone: `shell` around `stage`.
- **Do** give a border and the float shadow to a surface that floats, and to no other thing.
- **Do** keep a thread row to one line, and add a second line only for a facet that differs from the default of its group.
- **Do** draw each contribution with the shell components, so each product looks like Helyx.
- **Do** make a region with no contribution draw nothing.
- **Do** use tabular figures for each number that changes or that is in a column.
- **Do** pair each color signal with a shape or a word: dot and `Your move`, ring and `Working`.
- **Do** check each new text pair for 4.5:1 in the two themes.

### Don't:

- **Don't** tint the ground blue-grey, teal, or cream.
- **Don't** put a provider logo in a sidebar row, the titlebar, or the transcript, and do not draw a glyph in place of the official logo of a vendor.
- **Don't** use a backdrop blur or a glass surface.
- **Don't** put a border between docked regions or around a tonal block.
- **Don't** make a row of outlined pills. A chip is text with a chevron.
- **Don't** add a mode toggle, a welcome box, recent chips, a footer button, or a provider strip to the sidebar.
- **Don't** add a status bar or labeled toggles to the titlebar.
- **Don't** open the Inspector card and the pane together.
- **Don't** put permissions in the model popover.
- **Don't** add a `More` or `Advanced` page to Settings.
- **Don't** use monospace or uppercase tracking as a style for labels.
- **Don't** animate a thing that did not change state.
- **Don't** copy the look of another product. The signal of Helyx is whose move it is.
