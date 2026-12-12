# Helyx Code Desktop v2: design

This document is the companion of the interactive comp `docs/features/helyx-desktop-v2-comp.html`. The comp is a design proposal, not product code. The tokens and the rules are those of `DESIGN.md` (The Quiet Board). The words are those of `CONTEXT.md`. All data in the comp is demo data.

## Status

Version 2 is in `clients/desktop/src/`. One part is deferred: **Plugins & Skills**. The app has no sidebar item and no Settings page for it. The comp still shows that part. Do not build it from the comp until it is approved again.

The section `What the app does differently` gives each difference between the comp and the app.

## Goal

The empty state of the desktop app looked bare: a blank stage, a composer at the bottom edge, an empty sidebar, raw model ids, and a flat model list. Version 2 gives each of these a clear place and a clear job. It adds no decoration.

## How to read the comp

Open the file in a browser. The bar above the window is not part of the app.

- **State:** `Empty stage · 0 threads`, `Active workspace`, `Model picker open`, `Settings modal open`. Each control in the app also changes the state: `New thread`, a thread row, the Model chip, the Settings gear.
- **Theme:** `Light` and `Dark`. The comp starts in dark.
- **Product slots:** draws a dashed outline around each part that the Helyx Code product contributes. Each part with no outline is the neutral shell.

The window has a fixed height of 760 px. The page sets no height on `html` or `body`.

## Who owns what

| Part | Neutral shell (`src/shell/`) | Helyx Code (`src/products/coding_agent/`) |
|---|---|---|
| Stage | The centered hero: mark, heading, composer, quick links | None |
| Sidebar | `New thread`, `Search`, `Scheduled`, the foot with the server switcher and Settings | The `Projects` section: groups, thread facets, the Activity filter, `Add project` |
| Composer | The text area, `+`, the Model chip with the thinking level, Send or Stop, and `Runs on` in the target strip | Project, branch and worktree, and the `Build` / `Plan` mode in the target strip |
| Model popover | The rail, the model list, the thinking levels, the foot | The access selector in the foot: `Ask before edits`, `Accept edits`, `Auto`, `Full access` |
| Inspector | `Server` and `Usage` | `Workspace`, `Changes`, `Plan`, `Runs`, `Subagents` |
| Settings | `Usage`, `Scheduled`, `Appearance`, `Notifications`, `Desktop app`, `Providers`, `Servers & Devices` | The `Code` page |

The Zero Rule holds. With no product, the `Projects` section, the product chips, the access selector, the product sheets, and the `Code` page draw nothing.

## Surfaces

### 1. Hero: the new-thread stage

- The composition is in the center of the stage: the two-ink Twin Turn mark at 40 px, the heading (600, 26 px, -0.02em), the composer card, then the quick links. The product gives the heading `What should we build?`. With no product, the shell says `What should we work on?`.
- The composer card is 680 px at most, `float` with a 1 px `line` border, a 14 px radius, and the hero shadow. In a thread, the same card docks at the bottom with the rest shadow.
- **Bar:** `+` (attach or cite) on the left. On the right: the Model chip (`logo`, name, `· level`), then Send. Send becomes Stop while a turn runs.
- **Target strip:** the lower part of the card, in `tray` tone, under a `rule` line.
  - `Runs on`: `Local`, `terminator-silver` (with the live dot), `Pair server…`.
  - Project: the projects, the recent folders, `Add project…`, `No project`. A recent folder becomes a project in the sidebar when the person picks it.
  - Branch and worktree: `Current branch` is the default. It follows the checkout of the folder, and no branch name is fixed in code. The second choice is `New worktree` or `Main checkout`. With `No project`, the chip is off and its tooltip gives the reason.
  - Mode: a segmented control, `Build` and `Plan`.
- In a thread, the strip shows the same facts as plain text, the context meter, and the mode.
- **Quick links:** `Add a project folder` (from the product), `Pair a remote server`, `Schedule a recurring task`. They are quiet text links. There are no cards.
- A faint dot grid sits behind the composition and fades to the edges. It does not move.

### 2. Sidebar

- 260 px. From the top: `New thread` (a floating button with `⌘N`), then `Search` (`⌘K`) and `Scheduled`.
- **Projects:** a label with the Activity filter and `+`. The Activity filter keeps only the threads that are unread, running, or waiting for you.
- **With zero projects:** a dashed `Add project` row and the line `Open a folder to start a thread.`
- **With projects:** groups that collapse. A thread row has two lines. Line 1: the whose-move mark, the title, and the status word (`Running`, `Waiting`, `Done`). Line 2: the provider logo, the facets of the product (the branch and the count of changed files), and the time. `Snoozed` and `Settled` are below the groups.
- **Foot:** the server pill (live dot, name, state) opens the server switcher. The Settings gear (`⌘,`) is next to it. The foot is always there.
- The titlebar has the window controls, the sidebar toggle, the name of the thread, and the Inspector toggle.

### 3. Model popover

- 462 by 348 px at most, above the Model chip. Three panes and a foot.
- **Rail (44 px):** Favorites (a filled star), then one tab for each provider with its official logo: OpenAI, Anthropic, OpenCode, Google. The current tab has a vertical bar and a tooltip. `+` at the foot opens Settings → Providers.
- **Models (250 px):** a search field, then the list. A provider tab shows only its current models. `Show more` opens the earlier generations in place. Search goes through all models of all providers and all generations.
- **Favorites:** the pinned models of all providers, each with `⌘1` to `⌘9`. The star of a row adds the model to Favorites or removes it.
- **Thinking level (166 px):** the head shows the short name of the model. The list shows only the levels that the model supports, with a check on the current level. A click changes the Model chip at once. A model with no levels says so.
- **Foot:** the key hint on the left. The access selector of the product on the right.
- The popover opens on Favorites when the current model is a favorite. Otherwise it opens on the provider of the model.

### 4. Settings modal

- 820 by 560 px, in the center of the window, over a dim layer with no blur. Esc, the close button, or a click on the dim layer closes it.
- **Nav (216 px):** the mark, the wordmark, the version, `Search settings`, then the groups `Workspace`, `App`, `Products`, `Connections`.
- **Search** filters the nav by page name and by the words of the rows. It opens the first match.
- **Usage:** two meters, `Context of this thread` and `This week`, then the threads by model for the last 7 days. The page shows no cost, because the server does not send token totals or cost to the app yet.
- **Appearance:** `Light`, `Dark`, `System`, and two live diff previews side by side, one in each theme. A click on a preview picks its theme. Code font and code font size change the two previews at once.
- **Notifications:** `A thread needs you` and `A turn ends`. Each row is a switch when the web view can show a system notification. If not, the row says so.
- **Desktop app:** the version, the Send key, and the keyboard shortcuts.
- **Providers:** the default model, the default thinking level, then one row for each provider.
- **Code:** worktree policy, base branch (`Auto — current branch`), default access, review scope, push after commit.
- **Servers & Devices:** the active server, the paired servers, a pairing link for a remote server, and a QR code that pairs a phone.

### 5. Inspector rail

A docked column of 264 px in `shell` tone, with sheets in `stage` tone: `Server`, `Workspace`, `Changes` (`+14 −3`), `Plan`, `Runs`, `Subagents`, `Usage`. A sheet with no value draws nothing. The head of a product sheet opens its detail pane in the place of the rail. The rail hides when the window is 1100 px or less.

## New tokens

| Token | Light | Dark | Role |
|---|---|---|---|
| `tray` | `#f9f8f7` | `#1c1b1b` | The target strip of the composer. The rail of the model popover |
| `live` | `#1c8a4a` | `#4fcf86` | The dot of a server that is connected |
| `seg-on` | `#ffffff` | `#3a3938` | The selected part of a segmented control |
| `scrim` | `rgba(25,24,23,0.28)` | `rgba(0,0,0,0.44)` | The dim layer behind the Settings modal |

## Differences from `DESIGN.md`

Version 2 changes these rules. Accept each one and update `DESIGN.md`, or reject it and correct the comp.

1. **New thread.** A centered hero with a heading replaces the quiet stage with a low composer. The hero is a third brand surface for the two-ink mark.
2. **Sidebar.** It gets `New thread`, three nav rows, and a foot. Settings moves from the titlebar to the foot. The width is 260 px, not 248 px. The Activity filter replaces the `Needs you` queue.
3. **Thread row.** Two lines for each row, with a provider logo and a status word. `DESIGN.md` allows one line and no logo in a row.
4. **Target strip.** The context strip moves into the composer card. Mode is a segmented control.
5. **Model chip.** It moves to the right of the bar and holds the thinking level. The separate Effort chip goes.
6. **Model popover.** An icon rail, Favorites, `Show more`, and logos on the rows. The access selector is in its foot, where `DESIGN.md` forbids it. An elevated mode also shows on the composer bar in `you-ink` with a filled shield, so it is never hidden.
7. **Settings.** A floating modal replaces the full-window view. The groups have new names.
8. **Inspector.** A docked rail replaces the floating card and the pane.
9. **Green.** `live` gives green a second job: a connected server. The Whose-Move Rule is not affected.

## What the app does differently

The comp is a proposal with demo data. The app shows only the facts that it has. These are the differences.

| Part | Comp | App | Reason |
|---|---|---|---|
| Plugins & Skills | A sidebar item and a Settings page | Not there | Deferred by decision |
| Access selector | Three modes | Four modes, with `Auto` | The server has four modes |
| Dictation | A button on the composer bar | Not there | Dictation is not connected to the desktop app |
| Titlebar | Back and Forward | Not there | The app keeps no thread history |
| `Scheduled` | A count, and a list of tasks | No count. The item opens Settings → Scheduled, which drafts a task in the composer | The client has no schedule call |
| Usage | Cost by day and by model, and a weekly budget | The context of the thread, and the threads by model for 7 days | The server sends no token totals or cost |
| Server switcher | A list of servers with a live dot | The local server and the paired servers of the client | The client keeps the list of paired servers |
| Notifications | Not specified | The notification of the web view, when it is there | The app has no system notification plugin |
| Earlier models | A flag on each model | `ModelInfo.legacy` when the server sends it. If not, a classifier in `src/lib/models.ts` decides | The server does not send the flag yet |

## Open points

- The label is `Thinking level`, in sentence case, because of the Sentence Case Rule.
- Cost and token totals on the Usage page need a value from the server. `Helyx.Ledger` has the totals. The weekly budget stays a later setting.
- `DESIGN.md` is not updated yet. The section `Differences from DESIGN.md` is the list of rules to change there.
- The comp does not show the palette (`⌘K`), the Changes pane, or Restore. The app keeps them as they were.
