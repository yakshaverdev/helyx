# Helyx Code — Product UX & Information Architecture Scope

**Status:** Draft for alignment (technology-agnostic — applies regardless of desktop shell choice).

**Goal:** Define the complete user experience of **Helyx Code** (desktop macOS control plane for `apps/coding_agent`) before committing to implementation or shell architecture. Every menu, surface, control, and user flow is specified here so we never build blind again.

---

## 1. Window Anatomy (What Goes Where)

```text
┌─────────────────────────────────────────────────────────────────────────────────────┐
│ macOS Menu Bar:  Helyx Code | File | Edit | View | Thread | Git | Window | Help     │
├─────────────────────────────────────────────────────────────────────────────────────┤
│ [● ● ●]  [Sidebar]  [Project / Branch ▾]       Thread Title      [Diff][Term][Files]│  Titlebar (38px)
├────────────────────────┬───────────────────────────────────────┬────────────────────┤
│ [ Search / ⌘K      ] + │                                       │ Diff | Files | Ckpt│
│                        │  Transcript / Welcome Stage           │ ────────────────── │
│ ▾ WAITING (1)          │  • Grouped tool calls ("Worked 1m")   │ M lib/foo.ex +12-3 │
│   ● Fix auth race      │  • Streaming markdown + code blocks   │ A lib/bar.ex +48   │
│ ▾ PINNED (1)           │  • Typed UI blocks (diff/plan/media)  │                    │
│   ★ Release checklist  │  • Ephemeral /btw side-chat card      │ @@ -14,6 +14,10 @@ │
│ ▾ ACTIVE (3)           │                                       │  syntax-hl diff    │
│   ▸ helyx-v3 (main)    │ ┌───────────────────────────────────┐ │  [Cite lines]      │
│     • Redesign UX      │ │ [Ask / Approval / Secret Card]    │ │                    │
│     • Wire checkpoints │ └───────────────────────────────────┘ │ ────────────────── │
│   ▸ api-server (wt)    │ ┌───────────────────────────────────┐ │ [Commit] [Push]    │
│     • OAuth callback   │ │ Message / /btw / /handoff...      │ ├────────────────────┤
│ ▸ SETTLED (12)         │ │ [Model ▾][Mode ▾][Plan][Mic][+] ↵ │ │ $ Embedded PTY     │
│                        │ └───────────────────────────────────┘ │   (bottom or tab)  │
├────────────────────────┴───────────────────────────────────────┴────────────────────┤
│ ● Connected (local) · claude-code/sonnet · 2 running · ⌘K Palette · ⌘, Settings     │  Status Bar (24px)
└─────────────────────────────────────────────────────────────────────────────────────┘
```

### Surface Responsibilities
1. **Top Titlebar (38px, integrated traffic lights):**
   - **Left:** Sidebar toggle (`⌘B`), New Thread (`⌘N`), current **Project + Branch/Worktree breadcrumb** (clickable to switch project or inspect worktree).
   - **Center:** Active thread title (click to rename) + subtle status pill (`Working`, `Waiting for approval`, `Idle`, `Settled`).
   - **Right:** Segmented drawer toggles with labels/tooltips: **Diff** (`⌘D`, with `+N -M` badge when dirty), **Files** (`⌘E`), **Checkpoints** (`⌘⇧H`), **Terminal** (`⌘J`, toggles bottom PTY pane).
2. **Left Sidebar (260px resizable, collapsible with `⌘B`):**
   - **Top:** Search trigger (`Search threads… ⌘K`) + `+` New Thread button.
   - **Projects & Inbox View** (toggleable between **By Inbox Status** and **By Project**):
     - **Waiting** (always pinned to top whenever any thread needs an approval, question answer, or secret — amber dot + count).
     - **Pinned** (star icon).
     - **Active** (grouped by project folder, showing branch/worktree badge, live spinner when working, unread dot when finished since last read).
     - **Settled / Archived** (collapsed by default, expandable).
   - **Hover / Right-Click Context Menu on every thread row:** Pin/Unpin, Mark Read, Snooze (1h / Tomorrow / Next Week), Settle (with optional worktree cleanup), Archive, Rename, Open Folder in Finder, Copy Session ID, Delete.
   - **Bottom Sidebar Footer:** `+ Open Project…`, connection indicator (`● Local` / `● Remote: <host>` / `○ Reconnecting…`), and `Settings` (`⌘,`).
3. **Main Stage (fluid center, readable prose measure ~760px):**
   - **When no thread is selected (or `+ New Thread`):** **New Thread / Welcome Stage** (see Flow 2).
   - **When a thread is active:**
     - **Transcript:** User turns, assistant markdown + syntax-highlighted code blocks (with Copy button), collapsible thinking blocks, **grouped tool-call summaries** (`Worked 42s · 9 tools` expandable to individual calls with running/ok/error states), and typed UI blocks (`diff`, `plan`, `diagram`, `media`, `todo`).
     - **Ephemeral `/btw` Side-Chat Drawer/Card:** Floats above the composer without polluting or interrupting the main turn; dismissible (`Esc` or `×`).
     - **Focused Ask Card (replaces composer focus when active):**
       - `approval`: Tool name, provider, formatted arguments, `Allow (↵)` / `Deny (Esc)` / `Allow for session`.
       - `form` (`question`): Multi-step radio/checkbox options + "Other" text input.
       - `secret` (`request_secret`): Masked password input, delivery badge (`file 0600` vs `inline`), `Submit (↵)` / `Cancel (Esc)`.
     - **Rich Composer:**
       - Multiline editor (`↵` sends, `⇧↵` newline, `⌘V` auto-converts pastes ≥ 32 KiB into file attachments, drag-and-drop images/files).
       - **Inline Controls Bar inside composer:**
         - **Provider / Model picker** (grouped by configured provider; never shows internal `fake` provider; shows billing label: Managed by provider, Subscription, or Pay per token).
         - **Permission Mode picker** (`Supervised`, `Auto-accept edits` [default], `Auto`, `Full access`).
         - **Interaction Mode toggle** (`Build` / `Plan`, `⇧Tab`).
         - **Worktree / Branch badge** (on New Thread: toggle `Local` vs `New worktree` + base branch picker).
         - **Right side:** Attach file (`📎`), Voice Dictation mic (`⌘⇧D` — live waveform/timer, click or `↵` while recording auto-submits), Prompt Stash indicator (`⌘S` when draft stashed), and Send / Steer / Stop button.
4. **Right Inspector Drawer (380–460px resizable; overlays main stage below 1200px width):**
   - **Tab 1: Diff & Git (`⌘D`)**
     - Scope switcher: `Uncommitted` | `Branch vs base` | `Last Turn`.
     - File list with `+added / -removed` stats and status (`M`, `A`, `D`, `?`).
     - Unified/split syntax-highlighted diff with line numbers and **"Cite in composer"** button on hunks/lines.
     - Footer Git bar: Commit message input (with ✨ *Generate with fast model* button), `Commit`, `Push` (shows upstream + ahead/behind count, confirmation for first push/force), and `Open PR`.
   - **Tab 2: Files (`⌘E`)**
     - `.gitignore`-aware file tree (`CodingAgent.Files.tree`), quick filter input, click to preview file with syntax highlighting + "Cite file/lines" button.
   - **Tab 3: Checkpoints (`⌘⇧H`)**
     - Timeline of per-turn hidden git checkpoints (`checkpoints.list`), click any turn to preview `checkpoints.diff` vs current working tree, and `Restore files` / `Restore files + rewind` button with confirmation.
5. **Bottom Terminal Pane (`⌘J`, collapsible, 220–360px height):**
   - Per-thread interactive PTY bound to the thread's `cwd` / worktree.
   - Multiple terminal tabs (`+`), clear, copy output, "Send selection to composer".
6. **Overlays / Modals:**
   - **Command Palette (`⌘K`):** Unified fuzzy launcher for:
     - Full-text search across all saved sessions (`sessions.search` FTS5).
     - Switch threads / projects.
     - Run commands (`New Worktree Thread`, `Switch Model`, `Toggle Plan Mode`, `Restore Checkpoint`, `Handoff Thread`, `Open Settings`, `Pair Mobile Device`, etc.).
   - **Settings Window/Sheet (`⌘,`):** Dedicated multi-tab modal (see §4).
   - **Toast Bar (bottom-right):** 5-second undoable triage toasts (`Thread settled · Undo ⌘Z`), stash confirmation, copy confirmation.

---

## 2. Complete macOS Menu Bar & Submenus

Every menu item is reachable from the native macOS menu bar, Command Palette (`⌘K`), and keyboard shortcuts.

### `Helyx Code` (App Menu)
- `About Helyx Code`
- `Check for Updates…` *(v1.1)*
- ---
- `Settings…` (`⌘,`)
- `Manage Providers & Models…` *(opens Settings → Providers)*
- `Pair Mobile / Remote Device…` *(opens Settings → Pairing)*
- ---
- `Services ▸` *(macOS system submenu)*
- ---
- `Hide Helyx Code` (`⌘H`)
- `Hide Others` (`⌥⌘H`)
- `Show All`
- ---
- `Quit Helyx Code` (`⌘Q`)

### `File`
- `New Thread` (`⌘N`)
- `New Worktree Thread…` (`⇧⌘N`)
- `Open Project Folder…` (`⌘O`)
- `Open Recent ▸` *(list of recent project folders + Clear Menu)*
- ---
- `Attach File to Composer…` (`⌥⌘A`)
- `Export Transcript ▸`
  - `Markdown (.md)…`
  - `JSON…`
- ---
- `Close Window` (`⌘W`)

### `Edit`
- `Undo` (`⌘Z`) *(text field undo when editing; triage undo when composer empty)*
- `Redo` (`⇧⌘Z`)
- ---
- `Cut` (`⌘X`)
- `Copy` (`⌘C`)
- `Paste` (`⌘V`)
- `Select All` (`⌘A`)
- ---
- `Stash / Restore Draft` (`⌘S`)
- `Start / Stop Voice Dictation` (`⇧⌘D`)
- ---
- `Find in Thread…` (`⌘F`)
- `Search All Threads…` (`⌘K`)

### `View`
- `Toggle Sidebar` (`⌘B`)
- `Sidebar Grouping ▸`
  - `By Inbox Status`
  - `By Project`
- `Show Settled Threads`
- ---
- `Diff & Git Drawer` (`⌘D`)
- `Files Drawer` (`⌘E`)
- `Checkpoints Drawer` (`⇧⌘H`)
- `Embedded Terminal` (`⌘J`)
- ---
- `Appearance ▸`
  - `System`
  - `Dark`
  - `Light`
- `Zoom In` (`⌘+`) / `Zoom Out` (`⌘-`) / `Actual Size` (`⌘0`)
- `Enter Full Screen` (`⌃⌘F`)

### `Thread`
- `Interrupt / Stop Turn` (`Esc` or `⌘.`)
- `Side Chat (/btw)…` (`⌘/`)
- `Handoff to Fresh Thread…` (`⇧⌘O`)
- `Compact Conversation`
- ---
- `Model ▸` *(dynamic submenu grouped by available providers)*
- `Permission Mode ▸`
  - `Supervised (Ask before every tool)`
  - `Auto-accept Edits (Default)`
  - `Auto`
  - `Full Access`
- `Interaction Mode ▸`
  - `Build`
  - `Plan` (`⇧Tab`)
- ---
- `Pin / Unpin Thread` (`⌘P`)
- `Snooze ▸` (`1 Hour`, `Tomorrow Morning`, `Next Week`)
- `Settle Thread` (`⌘⇧E`)
- `Archive Thread`
- `Mark as Read`

### `Git`
- `Refresh Diff` (`⌘R`)
- `Diff Scope ▸`
  - `Uncommitted Changes`
  - `Branch vs Base`
  - `Last Turn`
- ---
- `Commit Changes…` (`⇧⌘C`)
- `Push Branch…` (`⇧⌘P`)
- `Create Pull Request…`
- ---
- `Worktrees ▸`
  - `New Worktree for Current Project…`
  - `List / Clean Up Worktrees…`
- `Checkpoints ▸`
  - `View Turn Checkpoints` (`⇧⌘H`)
  - `Restore Last Checkpoint…`

### `Window`
- `Minimize` (`⌘M`)
- `Zoom`
- `Bring All to Front`
- ---
- *(open windows list)*

### `Help`
- `Keyboard Shortcuts` (`⌘?`)
- `Helyx Documentation`
- `View Server Logs` *(opens `~/.helyx/logs/` in Finder/Console)*
- `Copy Diagnostics Info`

---

## 3. Core User Flows

### Flow 1: First-Run Onboarding
1. **Server Boot Check:**
   - App connects to local Helyx server (or auto-starts `helyx serve` if not running).
   - **Starting state:** Clean centered splash (`Starting Helyx server…`).
   - **Failure state:** Actionable error card showing exact reason (e.g., port conflict, missing binary, version mismatch), `Retry` button, and `Open Server Log` button.
   - **Login-shell PATH:** On Finder-launched `.app`, resolve the user's login shell `PATH` before probing provider CLIs so `claude`, `codex`, `opencode`, `grok`, `antigravity` are found.
2. **Provider Setup (when 0 providers are available):**
   - Composer is disabled; onboarding shows clean provider cards:
     - **CLI Subscriptions:** Claude Code, Codex, Antigravity, Grok Build, OpenCode Go — each shows detected status (`✓ Ready` or install/login command with `Copy` button + `Re-check`).
     - **API Keys / OpenAI-Compatible:** Add OpenAI, Anthropic, OpenRouter, or custom endpoint (stored securely, never in plaintext logs).
   - Once ≥ 1 provider is ready, user clicks `Continue` (or app advances automatically).
3. **Default Project & Safety Confirmation:**
   - If launched via `helyx code [dir]`, that directory is **pre-selected immediately** as the active project.
   - Otherwise, user clicks `Open Project Folder…` (native macOS folder picker).
   - Permission default starts at **`Auto-accept edits`** (never `Full access` by default).

### Flow 2: Starting a New Thread
1. User clicks `+` / `⌘N` (or is on the Welcome stage).
2. Active project is pre-filled (with a dropdown to switch recent projects or `Open Folder…`).
3. If the project is a git repo, user can toggle **`New worktree`** (optional branch name & base branch; disabled with explanation if not a git repo).
4. In the composer pill bar, user sees and can adjust:
   - **Model** (defaults to last-used or configured default, e.g. `claude-code/sonnet`).
   - **Permission Mode** (defaults to `Auto-accept edits`).
   - **Build / Plan** toggle (`⇧Tab`).
5. User types or dictates (`⌘⇧D`) a prompt, optionally drops images/files or pastes large logs (auto-saved to file if ≥ 32 KiB), and hits `↵`.
6. Thread is created (with worktree if selected), appears in Sidebar under `ACTIVE`, and immediately transitions to the live transcript view.

### Flow 3: Active Thread & Human-in-the-Loop
1. **Streaming:** Assistant text renders live Markdown with syntax-highlighted code blocks; thinking collapses into a subtle disclosure; consecutive tool calls group into one scannable row (`Worked 18s · 6 tools`) that expands on click.
2. **Asks take priority:** When the agent requests an **approval**, **question form**, or **secret (`request_secret`)**:
   - The thread jumps to the top of `WAITING` in the sidebar (and triggers a macOS notification if window is unfocused).
   - The Ask card mounts directly over the composer and takes keyboard focus (`↵` to allow/submit, `Esc` to deny/cancel).
3. **Steering & Side-Chats while running:**
   - Typing in the composer while a turn is running sends a **Steer** (`↵`) or **Follow-up** (`⌥↵`).
   - Typing `/btw <question>` (or `⌘/`) opens an ephemeral side-chat answer card using the fast utility model without interrupting the turn.
   - `⌘S` stashes/restores the current draft per thread.
   - `/handoff [goal]` drafts a fresh handoff prompt and offers one-click `Start Handoff Thread`.

### Flow 4: Review, Rewind & Ship
1. Titlebar `Diff` button shows `+N -M` live badge. Clicking (`⌘D`) opens the **Diff & Git** drawer.
2. User switches between `Uncommitted`, `Branch vs base`, and `Last Turn`.
3. Clicking any hunk/line lets the user **Cite in composer** with a review comment.
4. If the agent went down a wrong path, user opens **Checkpoints (`⇧⌘H`)**, previews the diff from an earlier turn's hidden git ref, and clicks **Restore**.
5. When satisfied, user clicks ✨ to draft a commit message with the utility model, clicks `Commit`, then `Push` (with upstream/ahead-behind preview), and finally **Settles (`⌘⇧E`)** the thread (offering to clean up the worktree if clean).

### Flow 5: Triage & Search
1. `⌘K` opens the Command Palette — typing immediately searches both commands/open threads and SQLite FTS5 saved transcripts (`sessions.search`).
2. Settling, archiving, pinning, or snoozing any thread updates the Hub record immediately and shows a 5-second toast with `Undo (⌘Z)`.

---

## 4. Settings Surface (`⌘,`) — Tab Breakdown

| Tab | Contents |
|---|---|
| **General** | Appearance (`System` / `Dark` / `Light`), default project folder, notification preferences (on approval needed / on turn finished), default sidebar grouping, update channel. |
| **Providers & Models** | Status list of all CLI harnesses (Claude Code, Codex, Antigravity, Grok Build, OpenCode) + **Add/Edit OpenAI-compatible & API-key endpoints**; pick **Default coding model** and **Fast utility model** (used for auto-titles, commit messages, voice cleanup, `/btw`, handoff). |
| **Permissions & Safety** | Default permission mode (`Supervised` / `Auto-accept edits` / `Auto` / `Full access`), default worktree base branch & branch prefix, worktree cleanup on settle. |
| **Voice & Audio** | Dictation mode (`Auto` / `Hold` / `Toggle`), STT backend (Local GGUF / Cloud), language override, personal technical dictionary (up to 100 terms), fast-model transcript cleanup toggle, TTS voice for Read Aloud. |
| **Server & Pairing** | Local server status/port/logs, **Pair Mobile Device** (displays QR code + `helyx://pair` link + PIN + list of paired devices with Revoke), **Linked Remote Servers / Device Nodes** status. |
| **Shortcuts** | Searchable reference table of all keyboard shortcuts. |

---

## 5. Phasing: v1 (True Daily-Driver MVP) vs v1.1

### v1 — Daily-Driver Parity (Everything needed to live in Helyx Code all day)
- Real macOS `.app` bundle + working native menu bar (`Helyx Code`, `File`, `Edit`, `View`, `Thread`, `Git`, `Window`, `Help`).
- Pre-filled project folder from `helyx code [dir]` + recent projects + native folder picker.
- Full **Welcome & Active Composer** with Provider/Model picker (hiding `fake`), Permission Mode picker, `Build`/`Plan` toggle, multiline editing, file/image drop, `≥ 32 KiB` paste-to-file, `⌘S` stash, `/btw` & `/handoff` UI.
- **Inbox & Project Sidebar** (Waiting / Pinned / Active / Settled, hover/context triage actions, 5s `⌘Z` undo, footer with server status & Settings).
- **Transcript** with real Markdown, syntax-highlighted code blocks, grouped tool calls, and native `approval` / `form` / `secret` / `diff` / `plan` UI blocks.
- **Diff & Git Drawer** (file list, syntax diff with line numbers, cite-to-composer, Commit + Push + utility-model commit message).
- **Command Palette (`⌘K`)** with FTS5 transcript search + command dispatch.
- **Settings (`⌘,`)** with General, Providers & Models (including utility model), Permissions, and Server & Pairing (QR + `helyx://pair`).

### v1.1 — Power Surfaces
- **Embedded PTY Terminal pane (`⌘J`)**.
- **Files Drawer (`⌘E`)** wired to `CodingAgent.Files`.
- **Checkpoints Drawer (`⇧⌘H`)** wired to `checkpoints.list`/`diff`/`restore`.
- **Voice Dictation (`⌘⇧D`)** & **TTS Read Aloud** wired to `Helyx.Voice`.
- **Diagram (Mermaid) & Media (Device/Preview screenshots)** rich renderers + Linked Device Nodes panel.
