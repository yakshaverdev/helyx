# Helyx Code — Desktop UX & Design System Specification

Product name: **Helyx Code** (`clients/desktop`, launched via `helyx --app code` / `helyx code` and macOS `Helyx Code.app` / `.dmg`; the earlier GPUI shell in `clients/rust/app` was retired per ADR 0017).
Surface mode: **Operate** — earned familiarity, precision, and restraint. Native macOS craft: crisp layered surfaces, zero debug noise, keyboard-first flow, and clear visual hierarchy.

> **Desktop v2.** The Tauri desktop app in `clients/desktop/` follows the approved v2 rules in section 6. Where section 6 and an earlier section disagree, section 6 is correct for `clients/desktop/`.

---

## 1. Anti-Reference (What We Are Replacing)

The slice-1 prototype in `clients/rust/app/src/ui.rs` was a developer test harness:
- Exposed raw transport/RPC debug strings (`connected`, `sessions.saved · ok`, `not sent`).
- Lacked window titlebar chrome, native macOS menus, onboarding, empty/welcome states, settings, command palette, icons, hover states, and visual hierarchy.
- Forced manual `mix helyx serve` in a separate terminal and manual folder path typing (`new session in [___] [start]`).

Helyx Code replaces that entire shell with a cohesive, native macOS application built on a small bespoke GPUI component system (`theme.rs` + `widgets.rs` directly on `gpui 0.2.2`, zero heavy third-party UI frameworks).

---

## 2. Design Tokens (`clients/rust/app/src/theme.rs`)

Supports **System** (follows macOS appearance), **Dark**, and **Light** themes.

### Surface & Border Palette

| Token | Dark (default) | Light | Role |
|---|---|---|---|
| `bg_canvas` | `#111214` | `#FFFFFF` | Main transcript & workspace surface |
| `bg_sidebar` | `#16171A` | `#F6F7F9` | Left inbox sidebar & right drawer |
| `bg_titlebar` | `#141518` | `#F3F4F6` | Unified 38px macOS titlebar |
| `bg_elevated` | `#1C1E22` | `#FFFFFF` | Floating composer, popovers, modals, cards |
| `bg_hover` | `#23262B` | `#ECEEF2` | Interactive row / button hover |
| `bg_selected` | `#272B33` | `#E4E8F0` | Active thread row & selected list item |
| `border_subtle` | `#262930` | `#E2E5EC` | 1px structural hairlines & dividers |
| `border_strong` | `#343842` | `#CDD2DC` | Composer & input resting border |
| `border_focus` | `#5B8DEF` | `#2563EB` | Active focus ring |

### Text & Semantic Palette (all body/secondary pairs ≥ 4.5:1)

| Token | Dark | Light | Role |
|---|---|---|---|
| `text_primary` | `#ECEEF2` | `#111318` | Primary content, headings, active labels |
| `text_secondary` | `#9CA3AF` | `#4B5563` | Branch pills, timestamps, secondary descriptions |
| `text_muted` | `#8B93A1` | `#5A6270` | Placeholders, shortcut hints, dim metadata (≥ 4.5:1) |
| `accent` | `#5B8DEF` | `#2563EB` | Primary CTA, active selection indicator, unread dot |
| `status_working` | `#60A5FA` | `#2563EB` | Active turn spinner / pulse |
| `status_waiting` | `#F59E0B` | `#D97706` | Needs approval / user question |
| `status_success` | `#34D399` | `#059669` | Ready provider, clean git, diff additions |
| `status_error` | `#F87171` | `#DC2626` | Failed turn, error banner, diff deletions |
| `diff_add_bg` | `#132B21` | `#DCFCE7` | Added diff line tint |
| `diff_del_bg` | `#31181C` | `#FEE2E2` | Deleted diff line tint |

### Typography, Spacing & Radius

- **UI Font:** System sans (`.AppleSystemUIFont` / SF Pro) — `11px` micro/badges, `12px` secondary/toolbar, `13px` sidebar & controls, `14px` transcript body (line-height `1.55`, max measure `72ch`), `16px` section headers, `20px` Welcome/Settings titles.
- **Mono Font:** `SF Mono` / `JetBrains Mono` — strictly for code blocks, diffs, file paths, git branches, and tabular token/cost counters (`tabular-nums`). Never used as costume for UI labels.
- **Spacing scale:** `4 / 8 / 12 / 16 / 24` px.
- **Radii:** `6px` buttons/inputs/rows, `8px` cards/popovers, `12px` floating composer & modals, `999px` status dots & compact pills.

---

## 2b. Canonical Dimensions, Responsive Rules & Key Precedence

- **Canonical dimensions:** Titlebar `38px`, Sidebar `260px`, Transcript & Composer max width `720px`, Welcome max width `580px`, Right Drawer `400px`, Command Palette `540px`.
- **Responsive rules:**
  - Window width `< 1200px`: Right Drawer overlays the transcript (with subtle left shadow, no backdrop blur) instead of squeezing the transcript below readable width.
  - Window width `< 900px`: Sidebar auto-collapses (toggleable via `Cmd+B`).
- **Key precedence (resolving conflicts):**
  - `Esc`: (1) close topmost overlay (Command Palette → Settings → Diff Filter) → (2) dismiss focused composer input → (3) interrupt running turn. Never silently denies an approval while closing a modal.
  - `Cmd+Z`: when any text input is focused, editor undo; otherwise sidebar triage undo (`UndoStack`, 5s window).
  - `Cmd+F`: when Diff Drawer is open and focused, focuses diff filter; otherwise focuses transcript find.
- **GPUI 0.2.2 guardrails:** No backdrop blur; static status dots (use existing turn spinner for active turns); Markdown limited to headings, lists, inline code, and plain monospace fenced code blocks (syntax highlighting, QR canvas, and inline diff comments deferred to v2).

## 3. Window Chrome & Native macOS Menus

- **Unified 38px Titlebar:**
  - Left: macOS traffic lights (`76px` clearance) + Sidebar toggle (`Cmd+B`) + New Thread button (`Cmd+N`).
  - Center: Active thread title + subtle `repo / branch` pill (or `Helyx Code` on Welcome screen).
  - Right: Connection status indicator (only visible as a quiet dot; expands to banner only when reconnecting/disconnected), Diff & Git drawer toggle (`Cmd+D` with dirty file count badge), Settings button (`Cmd+,`).
- **Native macOS Menu Bar (`cx.set_menus`):**
  - **Helyx Code:** About Helyx Code, Settings… (`Cmd+,`), Hide/Quit (`Cmd+Q`).
  - **File:** New Thread (`Cmd+N`), New Worktree Thread (`Cmd+Shift+N`), Open Project Folder… (`Cmd+O`).
  - **Edit:** Undo Sidebar Action (`Cmd+Z`), Cut/Copy/Paste, Find (`Cmd+F`).
  - **View:** Toggle Sidebar (`Cmd+B`), Diff & Git Drawer (`Cmd+D`), Command Palette (`Cmd+K`), Cycle Theme.
  - **Session:** Interrupt Turn (`Esc`), Compact Context, Settle Thread (`Cmd+E`).

---

## 4. Core Surfaces

### A. First-Run Onboarding, Server Lifecycle & Welcome View
- **Server lifecycle states:** Full-window calm state for `Starting Helyx server…`, `Server unavailable` (with Retry button + log file path), and `Protocol mismatch` (upgrade instructions). Never drop the user into an empty broken shell.
- **Zero-terminal startup:** `helyx --app code` (and the app launcher) automatically ensures `helyx serve` is running for `~/.helyx/sessions` before connecting.
- **0-Provider state:** If `providers.list` reports zero available providers, replace the Welcome composer with setup cards listing install/auth commands (`claude`, `codex`, `opencode`, `OPENAI_API_KEY`) and Copy buttons.
- **First folder & safe default mode:** Pick project folder via `cx.prompt_for_paths` (or recent folders). Disable the Worktree toggle with an inline reason when the selected folder is not a Git repository. Default permission mode for new threads is `Auto-accept edits` (user-changeable in Composer & Settings).
- **Centered layout (`max-width: 580px`):** Clean `Helyx Code` heading, project + worktree bar, composer, and Provider Readiness strip.

### B. Inbox Sidebar (`260px` default, auto-collapses `< 900px`, toggle `Cmd+B`)
- **Top bar:** Search trigger (`Search…  ⌘K`) + `+` New Thread button (compact icon buttons in titlebar, no duplicate text+shortcut chrome).
- **Sections:**
  1. **Waiting** (pinned to top of Inbox whenever any thread needs approval or input; Ask card automatically takes focus over the composer when that thread is selected)
  2. **Pinned** (shown when non-empty)
  3. **Inbox** (Active & Working)
  4. **Settled** (collapsed by default with count badge; expands cleanly)
- **Thread Row (2 compact lines, 52px height, 6px radius):**
  - Line 1: Status indicator (blue unread dot / amber waiting dot / animated working dot) + truncated title (`13px` medium) + relative time (`11px` muted, right-aligned).
  - Line 2: Repo basename + git branch pill (`11px` mono muted) + dirty count if any.
  - **Hover actions:** Compact inline icon buttons (Pin, Settle/Reopen, Archive) revealed on row hover — never cluttering resting rows.
- **Undo Toast:** Floating pill at bottom-left for 5 seconds after Pin/Settle/Archive (`Thread settled · Undo ⌘Z`).

### C. Thread Workspace & Transcript
- **No raw RPC/transport footer.** Connection errors show as a single dismissible top notice bar only when disconnected/reconnecting.
- **Message hierarchy (`max-width: 760px` centered):**
  - **User message:** Subtle right-tinted or full-width elevated card (`bg_elevated`, `1px border_subtle`, `10px` radius) with crisp typography.
  - **Assistant message:** Clean borderless prose (`14px`, `1.55` line-height) with styled headings, bullets, inline code pills, and fenced code blocks (header bar with language + Copy button).
  - **Tool calls:** Group consecutive tool calls into one collapsible summary row (e.g. `Worked · 4 tools ✓`, with explicit running spinner / `✓` / `✕` failed states) — click to expand individual calls (`Read`, `Bash`, etc.). Never dump raw JSON inline.
  - **Asks (Approval / Question):** Elevated focused card right above the composer with clear `Allow` / `Deny` or option picker buttons and keyboard hints (`Enter` / `Esc`).

### D. Elevated Floating Composer
- Anchored cleanly at bottom of workspace (`max-width: 760px` centered, `12px` radius, `bg_elevated`, `1px border_strong`, `border_focus` on focus).
- **Top:** Auto-growing multiline editor (`Enter` sends/steers, `Shift+Enter` newline, `Option+Enter` follow-up).
- **Bottom toolbar (single quiet row):**
  - Left: **Model / Provider pill** (popover picker grouped by available providers), **Permission pill** (`Full access` / `Auto` / `Auto-edits` / `Supervised`), **Plan pill** toggle.
  - Right: **Token / Context %** subtle tabular readout, **Voice mic** button (`Cmd+Shift+D`), primary **Send** (or red **Stop** while running) button.

### E. Right Slide-Over Drawer (`Cmd+D` — Diff & Git)
- `420px` collapsible right pane (`bg_sidebar`, `1px` left border).
- **Header:** Segmented control (`Uncommitted` | `Branch`), changed file count, refresh button, close (`×`).
- **Filter bar (`Cmd+F`):** Inline search across changed files & hunks.
- **File list:** Collapsible per-file headers (`M clients/rust/app/src/ui.rs  +42 -11`) with unified diff rows (`diff_add_bg` / `diff_del_bg` + monospace line numbers) and `+ Comment` button attaching inline review chips to the composer.
- **Footer:** Compact commit message input + `Commit` + `Push` buttons with inline status feedback.

### F. Settings View (`Cmd+,`) & Command Palette (`Cmd+K`)
- **Settings (`Cmd+,`):** Clean full-pane or sheet overlay with left category nav (`Providers`, `Appearance`, `Worktrees & Git`, `Voice`, `Remote & Pairing`, `Keybindings`) and right detail pane:
  - **Providers:** Live status from `providers.list` for all 5 harnesses (`Claude Code`, `Codex`, `OpenCode`, `Antigravity`, `Grok Build`) + runtime OpenAI-compatible endpoints list + default Utility Model selector.
  - **Appearance:** System / Dark / Light theme selector, font size.
  - **Worktrees & Git:** Default worktree toggle, branch prefix, base branch strategy.
  - **Voice:** Backend selector (Local GGUF / Apple Speech / Cloud), language override, cleanup model, dictionary.
  - **Remote & Pairing:** Server address/status, one-click `Pair Mobile Device` link/QR view.
- **Command Palette (`Cmd+K`):** Centered `540px` modal overlay with instant filter across threads (backed by `sessions.search`), projects, and app commands (`New Thread`, `New Worktree Thread`, `Open Diff Drawer`, `Settings`, `Toggle Theme`, `Compact Session`).

---

## 5. CLI Entrypoint (`helyx --app code`)

- Add `--app code` (and `helyx code` alias) to `apps/coding_agent/lib/coding_agent/cli.ex`:
  1. Ensures `helyx serve` is running for `~/.helyx/sessions` (starting it in the background if needed, reusing the existing `CodingAgent.Attach` / `server.json` mechanism).
  2. Locates and spawns the `helyx-code` binary (checking `$HELYX_DESKTOP_BIN`, `/Applications/Helyx Code.app/Contents/MacOS/helyx-code`, `~/.helyx/bin/helyx-code`, `clients/desktop/src-tauri/target/release/helyx-code`, `clients/desktop/src-tauri/target/debug/helyx-code`, and `PATH`, printing a clear build hint if missing).
- Prepares cleanly for a future signed `Helyx Code.app` + `.dmg` bundle that embeds both the server release and the desktop binary.

---

## 6. Desktop v2 (`clients/desktop/`)

The approved v2 design is in `docs/features/helyx-desktop-v2-design.md`, with the interactive comp `docs/features/helyx-desktop-v2-comp.html`. These rules replace the matching rules of sections 2b to 4 for the Tauri desktop app.

### Shell and product

- The neutral shell is `clients/desktop/src/shell/`. Helyx Code is `clients/desktop/src/products/coding_agent/`.
- The shell knows no word of the product: no project, no branch, no worktree, no access mode. The product gives these through the regions of `src/shell/regions.ts`.
- With no product, each product part draws nothing.

### Surfaces

- **New thread:** a centered hero on the stage. It has the Inky mark at 40 px, a heading, the composer card (680 px at most, 14 px radius), and quiet quick links. In a thread, the same card docks at the bottom.
- **Sidebar:** 260 px. `New thread`, `Search`, `Scheduled`, the thread groups of the product, then a foot with the server switcher and Settings. A thread row has two lines.
- **Composer:** `+` on the left. The Model chip with the thinking level and Send or Stop on the right. The target strip is the lower part of the card: `Runs on`, the chips of the product, the context meter, and the `Build` / `Plan` segmented control.
- **Model popover:** 462 by 348 px at most, with three panes. A 44 px rail with Favorites and one tab for each provider. A model list with search and `Show more` for the earlier models. A `Thinking level` pane. The access selector of the product is in the foot. An elevated access mode also shows as a filled shield on the composer bar.
- **Settings:** a floating modal of 820 by 560 px over a dim layer with no blur. The groups are `Workspace` (`Usage`, `Scheduled`), `App` (`Appearance`, `Notifications`, `Desktop app`), `Products` (`Code`), and `Connections` (`Providers`, `Servers & Devices`). `Appearance` has two live previews, one in each theme, and the controls for the code font and the code font size.
- **Inspector:** a docked rail of 264 px. The shell gives `Server` and `Usage`. The product gives `Workspace`, `Changes`, `Plan`, `Runs`, and `Subagents`. The rail hides when the window is 1100 px or less.

### Tokens

Version 2 adds `tray`, `live`, `seg-on`, and `scrim` to `clients/desktop/src/styles/tokens.css`, each with a light and a dark value.

### Deferred

`Plugins & Skills` is deferred. The app has no sidebar item and no Settings page for it.
