# Helyx Code — Desktop UX & Design System Specification

Product name: **Helyx Code** (`clients/rust/app`, launched via `helyx --app code` and future macOS `.app` / `.dmg`).
Surface mode: **Operate** — earned familiarity, precision, and restraint. Zed / T3 Code native macOS craft: crisp layered surfaces, zero debug noise, keyboard-first flow, and clear visual hierarchy.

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
| `text_muted` | `#6B7280` | `#6B7280` | Placeholders, shortcut hints, dim metadata |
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

### A. First-Run Onboarding & Welcome View (Empty State)
- Shown whenever no thread is selected (or on first launch).
- **Zero-terminal startup:** `helyx --app code` (and the app launcher) automatically ensures `helyx serve` is running for `~/.helyx/sessions` before connecting — never asks the user to start a server in a terminal.
- **Centered, calm layout (`max-width: 600px`):**
  - Clean `Helyx Code` title + subtle one-line subtitle.
  - **Quick Start bar:** Project folder picker (shows recent folders + native macOS folder picker) + Worktree toggle (`branch` / `base`) + centered Composer ready to type immediately.
  - **Provider Readiness Strip:** Compact row showing auto-detected providers from `providers.list` (e.g., `Claude Code ●`, `Codex ●`, `OpenCode ●`, `Antigravity ○`, `OpenAI ○`) — clicking any unconfigured provider jumps straight to Settings → Providers.

### B. Inbox Sidebar (`260px` default, collapsible via `Cmd+B`)
- **Top bar:** Search trigger (`Search…  ⌘K`) + `+` New Thread button.
- **Sections:**
  1. **Pinned** (only shown when non-empty)
  2. **Inbox** (Active, Waiting, Working — Waiting rows surface with amber indicator; Working rows show subtle animated indicator)
  3. **Settled** (collapsed by default with count badge; expands cleanly)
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
  - **Tool calls:** Compact single-line collapsible rows (`Read lib/helyx/session.ex · 42 lines`, `Bash mix test · 0.8s ✓`) — click to expand full args/output. Never dump raw JSON inline.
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
  2. Locates and spawns the `helyx-desktop` binary (checking installed `~/.helyx/bin/helyx-desktop`, adjacent `clients/rust/target/release/helyx-desktop`, or `clients/rust/target/debug/helyx-desktop`, printing a clear build hint if missing).
- Prepares cleanly for a future signed `Helyx Code.app` + `.dmg` bundle that embeds both the server release and the desktop binary.
