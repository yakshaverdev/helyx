# Helyx Code for iOS: the Quiet Board on the iPhone

**Status:** design for alignment. No Swift code changes with this doc.

This doc is the design of the iPhone client in `clients/ios/`. It moves the Quiet Board of `DESIGN.md` to a 390 pt screen. The words come from `CONTEXT.md`. The interactive comp is `docs/features/helyx-ios-comp.html`. When this doc and the comp disagree, correct the one that is wrong.

The client of today is a first slice (`docs/features/ios-app.md`): a system `List` of live and saved sessions, a transcript, an ask, and a server form. This design keeps its architecture and replaces its views.

## 1. Principles

1. **`DESIGN.md` rules the look.** Each named rule holds: Whose-Move, Neutral Ground, Idle, Floating Border, No Blur, Tabular, Mono, Sentence Case. This doc adds only what a phone needs.
2. **The server owns state.** SwiftUI draws the snapshot of one `Connection` and calls its methods. Each rule that the desktop client also makes is in `clients/rust` (ADR 0015, ADR 0017). The views hold no copy of thread state.
3. **The thumb does the work.** Each action that a person does often is in the lower half of the screen: the search field, New thread, the composer, the answer of an ask, the effort control, Commit, and Push.
4. **A phone is for your move.** The person opens the app to answer, to check, and to steer. `Needs you` is first on the first screen.
5. **Zero clutter.** A region with no contribution draws nothing. There is no tab bar, no welcome card, and no provider strip.

### What changes from the desktop, and why

| `DESIGN.md` on the desktop | On the iPhone | Reason |
|---|---|---|
| Row 30 px, controls 22 to 30 px | Row 48 pt. Each control has a touch area of 44 by 44 pt or more. The drawn shape can be smaller (a 32 pt Send square). | iOS touch target |
| A fixed type scale | The same roles, mapped to Dynamic Type (section 3) | iOS text size setting |
| Sidebar, stage, Inspector in one window | One `NavigationStack`. The sidebar is the root screen. The Inspector pane is a sheet. | One column |
| Hover shows Pin, Snooze, Settle | Swipe actions and a long-press menu | No hover |
| Model popover with a provider rail on the left | A bottom sheet with the rail as one row that scrolls sideways | Width |
| `⌘K` palette | A search field at the foot of the thread list | No keyboard |
| Keyboard hints (`⏎`, `esc`) | No hints | No keyboard |
| Motion 120 to 180 ms | The same for each change that Helyx owns. A push and a sheet keep the motion of the system. | Native feel |

## 2. Screen map and navigation

```text
RootView
├─ PairingView                     no paired server (the gate)
│  └─ fullScreenCover  ScanView    the camera
└─ NavigationStack
   ├─ ThreadListView               root: "Threads"
   │  ├─ sheet  NewThreadSheet     detents [.medium, .large]
   │  └─ sheet  SettingsSheet      detent  [.large]
   └─ ThreadView                   push, one value: the thread id
      ├─ sheet  ModelSheet         detents [.large], opens at .large
      ├─ sheet  ChangesSheet       detent  [.large]        (Helyx Code)
      ├─ sheet  AsideSheet         detents [.medium, .large]
      ├─ Menu   thread actions     the ··· button
      ├─ Menu   permission modes   the context strip       (Helyx Code)
      └─ Menu   restore            the turn footer
```

- **Stack:** `NavigationStack(path:)` with a path of thread ids. A notification or a `helyx://thread/<id>` link sets the path. The system back swipe from the left edge works on each pushed screen.
- **Sheets:** one sheet at a time, from one `@State var sheet: SheetKind?` for each screen. Each sheet has `presentationDragIndicator(.visible)`, an opaque ground, and `presentationBackground` set to a Helyx token. No sheet uses a material.
- **Menus:** the system `Menu`. A row is 44 pt high. A row can have one small sentence under its name.
- **Search:** it is not a separate screen. The field is in the foot of the thread list (section 5.1).
- **No tab bar.** The app has one root list. Settings is a sheet.

## 3. Tokens, fonts, and icon

### Colors

One asset catalog, `Helyx/Assets.xcassets/Colors/`, holds one color set for each token of `DESIGN.md`, with an `Any` value (light) and a `Dark` value. The hex values are the frontmatter of `DESIGN.md`: do not write them a second time in Swift. `Theme.swift` gives the names:

```swift
enum Theme {
    enum Ground { static let stage = Color("stage"), shell = Color("shell"), block = Color("block"),
                             float = Color("float"), hover = Color("hover"), selected = Color("selected"),
                             hoverF = Color("hover-f"), selectedF = Color("selected-f") }
    enum Ink    { static let primary = Color("ink"), secondary = Color("ink-2"), quiet = Color("ink-3"),
                             onInk = Color("on-ink") }
    enum Line   { static let line = Color("line"), rule = Color("rule") }
    enum You    { static let fill = Color("you"), ink = Color("you-ink"), soft = Color("you-soft"),
                             line = Color("you-line"), onFill = Color("on-you") }
    enum Agent  { static let fill = Color("agent"), soft = Color("agent-soft"),
                             line = Color("agent-line"), onFill = Color("on-agent") }
    enum Diff   { static let addInk = Color("add-ink"), addBg = Color("add-bg"),
                             delInk = Color("del-ink"), delBg = Color("del-bg") }
}
```

| Role | Light | Dark | Where on the iPhone |
|---|---|---|---|
| `stage` | `#fdfcfc` | `#181817` | The transcript sheet, the pairing gate, the settings sheet |
| `shell` | `#f4f4f2` | `#11100f` | The thread list, the bar of a thread, the Changes sheet |
| `float` | `#ffffff` | `#222121` | The composer, the ask card, menus, the toast, the Model sheet |
| `you` / `you-ink` | `#faab35` / `#944f04` | `#faab35` / `#f9bb51` | Your move: the dot, `Needs you`, the ask card, the answer button |
| `agent` | `#2c3ac3` | `#96aef7` | The agent's move: the ring, the timer, the caret, Stop |

- `tint` of the app is `Theme.Ink.primary`. The app never uses the system blue.
- The text cursor and the focus edge of each field are marigold (`Theme.You.fill`, `Theme.You.line`).
- **Appearance:** `System`, `Light`, or `Dark`, stored in `UserDefaults`, applied with `preferredColorScheme` at the root. The default is `System`.
- **Idle has no color.** A view that shows a thread state must have a branch that draws nothing.

### Type

The fonts are bundled: `HankenGrotesk-VariableFont_wght.ttf` and `CommitMono-400-Regular.otf` (SIL Open Font License 1.1), in `Helyx/Fonts/`, named in `UIAppFonts` in `project.yml`. The app loads no font from a network. Each style uses `Font.custom(_:size:relativeTo:)`, so Dynamic Type moves it. Each number that changes uses `.monospacedDigit()`.

| Role | Font | Size, weight | Relative to | Use |
|---|---|---|---|---|
| Heading | Hanken Grotesk | 22, 600 | `.title2` | `Threads`, the title of the gate |
| Title | Hanken Grotesk | 16, 600 | `.headline` | The question of an ask, the title of a sheet |
| Body | Hanken Grotesk | 16, 400, line 1.55 | `.body` | Transcript prose, the composer, each text field |
| UI | Hanken Grotesk | 15.5, 400 | `.callout` | Thread rows, menu rows, settings rows |
| Label | Hanken Grotesk | 13, 500 | `.footnote` | Section labels, chips, the whose-move signal |
| Meta | Hanken Grotesk | 12.5, 400, tabular | `.caption` | Times, counts, the turn footer, the context strip |
| Code | Commit Mono | 13, 400 | `.footnote` | Code blocks, inline code, commands |
| Diff | Commit Mono | 11.5, 400, line 20 | `.caption2` | Diff lines, paths, branches, tool rows |

A text field is never below 16 pt. Layout holds at the largest accessibility size: a thread row grows to two lines, and the composer bar wraps the meter under the chips.

### Shape, depth, and marks

- Radius: 8 for a field and a file card, 10 for a button and a tonal block, 12 for the composer and the ask card, 16 for the top corners of a sheet. The stage sheet of a thread has 12 pt top corners.
- A floating surface has a 1 pt `line` border and the float shadow of `DESIGN.md`. A docked region has no border. Nothing has a blur: do not use `Material`, `.glassEffect`, or a translucent bar. Set `toolbarBackground(Theme.Ground.shell, for: .navigationBar)` and make it visible.
- Your move is a solid 7 pt dot with a 1 pt `you-line` edge. The agent's move is a 10 pt open ring that turns in 0.9 s. With Reduce Motion, the ring is a still dotted ring and the caret does not blink.
- Icons are SF Symbols at weight `.regular`, outline form. A filled form is only for a mark that is on (a pinned pin, an elevated shield).

### Twin Turn and the app icon

- `TwinTurn.swift` draws the mark as a SwiftUI `Shape` pair from the two drawings of `clients/desktop/src/shell/BrandMark.tsx` (the 24 unit mark and the 16 px micro mark). The paths and the cut are the same numbers.
- One ink in the chrome: the gate shows the mark at 40 pt in `ink`. Two inks on a brand surface: the head of Settings (16 pt) and the app icon.
- `Helyx/Assets.xcassets/AppIcon.appiconset` holds one 1024 by 1024 PNG. It is the two-ink mark on the light tile `#fdfcfc`, full-bleed and square: iOS cuts the corners, so the PNG has no superellipse, no shadow, and no alpha. The mark takes the same share of the tile as the desktop icon (50 of 72 units). Draw it from `clients/desktop/src-tauri/icons/icon.svg`. Add a dark variant on `#181817` with the back strand in `#96aef7`.

### Provider logos

`ProviderLogo.swift` holds the official vendor paths of `clients/desktop/src/shell/providerIcons.tsx` as SVG assets, one for each: Claude (`#D97757`), OpenAI, Antigravity (its gradient), Grok, OpenCode, OpenRouter. A logo with no color of its own is a template image in `ink`. A provider with no known logo shows the plug. Helyx never draws its own glyph for a vendor. A logo shows in three places only: the provider row of the Model sheet, the Model chip, and Settings, Providers. It is 14 pt, before the name.

## 4. Touch and gestures

| Gesture | Where | Result | Haptic |
|---|---|---|---|
| Tap | A thread row | Opens the thread | None |
| Swipe right | A thread row | Pin or unpin. The row goes back. | `.impact(.light)` at the threshold |
| Swipe left | A thread row | Shows `Snooze` and `Settle`. A full swipe settles. | `.impact(.light)` at each threshold |
| Long press | A thread row | Menu: Pin, Snooze (1 hour, Tomorrow, Next week), Settle, Archive, Rename | System |
| Pull down | The thread list | Asks the server for the list again (`refreshable`) | System |
| Swipe from the left edge | A thread | Back to the list | None |
| Drag down | The grabber of a sheet | Closes the sheet | None |
| Drag down | The transcript | Hides the keyboard (`scrollDismissesKeyboard(.interactively)`) | None |
| Tap | Approve, Submit, Answer | Sends the answer | `.notification(.success)` |
| Tap | Deny, Stop | Refuses, or aborts the turn | `.impact(.rigid)` |
| Tap | Send | Sends the prompt, the steer, or the follow-up | `.impact(.light)` |
| Tap | Commit, Push, Restore | Runs the command | `.notification(.success)` at the result |

- **Swipe actions have no hue.** Their ground is `selected` and their content is `ink`. Marigold and ultramarine show a move and no other thing.
- **Each triage action shows the Undo toast for 5 seconds:** `Thread settled`, with `Undo` and a count in tabular figures. The toast is a floating surface above the foot of the screen. When a sheet is open, it is under the status bar, so it does not cover Commit and Push. Undo sends the opposite mark. A new triage action replaces the toast.
- **Snooze by swipe** uses `Tomorrow, 9:00`. The long-press menu gives the other times.
- **Keyboard:** the composer is in `safeAreaInset(edge: .bottom)` of the transcript, so it rises with the keyboard. The transcript keeps its bottom in view only when the person was at the bottom. The ask card rises with the composer.
- **Safe areas:** the bar of a thread starts under the status bar and the Dynamic Island. The composer and each sheet foot keep the home indicator inset.
- **Use the views of the system** for swipe actions (`swipeActions`), menus, sheets, and refresh. They give VoiceOver actions, Reduce Motion, and the right physics with no custom code.

## 5. Workflows

### 5.1 Threads (the inbox)

The root screen. Ground: `shell`.

- **Head:** the heading `Threads`. On the right: the route badge (`studio · LAN`, in `ink-3`) and the Settings gear. A tap on the badge opens Settings, Server and pairing.
- **Needs you:** first, across all projects. The label is `you-ink` with a count. Each row has the dot, the title at weight 500, and the project name on the right. A thread is in one place only: it leaves its project group while it needs you. With no open ask, the section does not draw.
- **Project groups (Helyx Code):** a 44 pt header with a chevron, the name, and a `+` button that starts a thread in that project. A group collapses. A pinned thread is first in its group and shows a filled pin before the time.
- **Thread row:** 48 pt, one line: a 14 pt mark column (the ring while a turn runs, nothing when idle), the title, then the time in tabular figures. A second line shows only a facet that differs from the default of the group (`main checkout`).
- **Foot of the list:** `Snoozed` and `Settled`, collapsed, each with a count. Archived threads are in search only.
- **Foot of the screen:** a docked row in `shell`: the search field (44 pt, `hover` fill) and New thread (a 44 pt `ink` square with a plus).
- **Search:** the field filters titles at once. After 250 ms with no key, it calls `sessions.search` (FTS5), and each hit shows one line of the transcript under its title. An empty result is one sentence.
- **No provider logo** is in a row. There is no connection banner: a lost connection changes the route badge to `Connecting`, in `ink-3`.

**New thread sheet:** the prompt field has focus. Under it: Project, Base branch, and the `New worktree` switch (Helyx Code). The foot has the model and effort as text and one `ink` button, `Start thread`. The app pushes the new thread at once.

### 5.2 Thread

A bar in `shell`, then the stage as a sheet in `stage` with 12 pt top corners. The step in tone divides them.

- **Bar:** Back. The title at 15 pt, 600. Under the title, the whose-move signal: `Your move` with the dot, or `Working 18s` with the ring and a tabular timer. An idle thread shows the title only. On the right: the Changes pill (`+42 −11`, a quiet button, Helyx Code) and `···`.
- **`···` menu:** Aside, Hand off to a new thread, Compact, then Pin, Snooze, Settle.
- **Prompt:** a tonal block, right, at most 86% of the width.
- **Answer:** plain prose on the stage. Inline code is mono on `block`. A code block is `block` with a 10 pt radius and scrolls sideways. It does not wrap.
- **Work group:** one line, `Worked 42s · 7 tools`. A tap opens rows of name, argument, and time in mono. While the turn runs, the line is ultramarine with the ring.
- **Stream:** text comes in place with an ultramarine block caret.
- **Turn footer:** `Turn 1 · 42s · 3 files changed · Restore 9f2c41a`, in `ink-3`. `3 files changed` opens Changes with the scope `This turn`. `Restore` opens a menu with two rows, `Files and conversation` and `Conversation only`, each with one sentence. After a restore, the Undo toast shows for 5 seconds.

**Ask card.** An open ask is your move. The card floats above the composer: `float`, a 1 pt `you-line` border, the float shadow.

| Kind | Subject | Actions |
|---|---|---|
| `approval` | The command in a mono block, and one sentence of reason | `Approve` (marigold, full width), `Always allow <tool>` (quiet), `Deny` (ghost) |
| `form` | Radio rows of 44 pt. `Other` opens a text field. | `Answer` (marigold) |
| `secret` | A masked field with a show button, and the delivery fact (`file 0600`) | `Submit` (marigold), `Cancel` (ghost) |

- The marigold button is the only marigold fill on the screen. It is 44 pt high and in reach of the thumb.
- While an ask is open, the composer is one line: the text field (`Tell Helyx what to do instead`), the mic, and Send. The chips and the meter hide.
- A secret field has `textContentType(.password)`, no autocorrection, and no capitals. The value goes to `Connection.answer` and to no log.
- After the answer, the card goes, the thread leaves `Needs you`, and the signal changes to ultramarine.
- A long form has its own scroll in the card, at most 50% of the screen height.

**Composer.** A floating surface: `float`, 1 pt `line`, 12 pt radius.

- A text area that grows from 1 to 6 lines.
- **Bar, left:** the Model chip (the 14 pt logo, the name, a chevron) and the Effort chip. A chip is text with a chevron: no outline, no fill at rest. A model with no effort levels shows no Effort chip.
- **Bar, right:** the context meter (`38%`, tabular), the mic, and Send: a 32 pt `ink` square with a 44 pt touch area. With no text, Send is `hover-f` and off.
- **Voice:** a tap on the mic starts dictation. The mic takes the `selected-f` fill, and the meter becomes a timer. A second tap stops, and the text is in the composer for the person to check. Send while the mic is on stops it and sends.
- **Your move:** with focus, the border is `you-line` and the cursor is marigold.
- **Agent's move:** while a turn runs, the border is `agent-line` when the field has no focus. The placeholder reads `Steer this turn, or queue a follow-up`. Send becomes Stop: the same square in `agent`. With text in the field, the square is Send again: a tap steers, and a long press gives `Queue as a follow-up`.
- **Context strip (Helyx Code):** one quiet row under the composer: `helyx · wt/pairing-race · worktree`, then the permission trigger with a shield on the right. At the default mode the trigger is `ink-3`. An elevated mode is `you-ink` with a filled shield. A session that declares no permission mode shows no trigger.

**Aside sheet:** one sentence that says what an aside is, the answer, and a field at the foot. The transcript does not change.

### 5.3 Model and effort sheet

A bottom sheet in `float`. It opens from the Model chip and from the Effort chip.

- **Search field** at the top. It matches model names and provider names. While it has text, the provider row hides and the list shows all hits with the provider as text.
- **Provider row:** one row that scrolls sideways. First `Recent and pinned` with a clock, then each provider: the official logo, the name, the model count. The open provider has the `selected-f` fill. No item has an outline. With two providers or fewer, the row hides.
- **Default view:** `Recent and pinned`. Pinned models first, then recent ones. The server stores the list, so each client shows the same list.
- **List head:** when a provider is open, one line: the name, the billing kind, and the limit state (`Claude Code · Subscription · 62% of weekly limit`).
- **Row:** 48 pt: a check for the current model, the name, the context size (and the provider, in a mixed list) in `ink-3`, and a pin button of 44 pt. A model of a provider at its limit is `ink-3` and reads `Limit reached`. A model row shows no logo.
- **Effort:** a segmented bar at the foot of the sheet, with the levels that `providers.list` gives for the current model. A model with no levels shows no bar.
- **A tap on a model selects it and keeps the sheet open,** so the person can set the effort in the same visit. `Done`, the grabber, and the dimmed ground close it.
- **Permissions are not here.** They are in the context strip.

### 5.4 Changes and Git sheet (Helyx Code)

The Inspector pane of the desktop, as a sheet in `shell`.

- **Head:** `Changes`, the summary (`3 files · +42 −11`), and Close. Under it, the Worktree badge: the branch icon, `Worktree`, the branch in mono, and the base branch. A thread in the main checkout reads `Main checkout`.
- **Scope:** a segmented control: `This turn`, `Uncommitted`, `Branch`.
- **File card:** a card in `stage` with an 8 pt radius. Its head row has the status letter, the path in mono (cut at the start, so the file name stays), and the counts. A tap opens the diff.
- **Diff:** unified, in Commit Mono. Each line has one number column: the new number, or the old number on a removed line. The hunk scrolls sideways, and the number column stays. Added and removed lines use the diff tokens. A long press on a line gives `Cite in composer`.
- **Foot:** the commit message field, then two buttons of equal width: `Commit` (`ink`) and `Push` (quiet, off until a commit exists). After a commit, Push is the `ink` button and reads `Push 1 commit`.
- **Empty:** `Nothing to commit. The worktree is clean.`

### 5.5 Onboarding and pairing

The gate. It shows when the Keychain holds no paired server. Ground: `stage`.

- **Top:** the Twin Turn mark at 40 pt in `ink`, the wordmark `Helyx` `Code`, the heading `Pair with your server`, and one sentence with the command `helyx pair --client iphone`. A quiet badge says that one link carries each route: `LAN · Tailscale`.
- **Primary:** `Scan QR code`, an `ink` button of 50 pt at the foot. It opens the camera as a full-screen cover: a viewfinder with four corner marks, one caption, and `Cancel`. The camera ground is black in the two themes. The app asks for the camera only at this tap. When iOS refuses the camera, the cover shows one sentence and a button that opens the Settings app.
- **Paste:** a mono field for a `helyx://pair` link, with `Paste`. A `helyx://pair` link that iOS opens goes to the same path (`Store.openURL`).
- **Fallback:** `Use a local server address` opens two fields, the address and the server token, and `Connect`. This is the form of the first slice.
- **Routes:** after the scan, the gate lists each route of the link with its address in mono and its state: `Trying`, `In use · 4 ms`, `Standby`, `No answer`. The app tries each route in order and keeps the first that answers (`clients/rust/net`, `Server` fallbacks). The state is text and a check. It has no hue and no spinner.
- **Failover:** when the route in use does not answer, the app moves to the next one and the thread does not stop. The route badge of the thread list changes (`studio · Tailscale`), and one toast says so.
- **Done:** `Open threads`. The app keeps its key in the Keychain and connects again with no code.

### 5.6 Settings

A sheet in `stage`. The head has the two-ink Twin Turn mark at 16 pt, the wordmark, and the version.

| Group | Rows |
|---|---|
| General | `Notify when a thread needs you` (switch). `Text size` (it follows iOS). |
| Appearance | A segmented control: `System`, `Light`, `Dark` |
| Providers | One row for each provider: the official logo, the name, and its state as one sentence (`Ready · Subscription`, `Limit reached, resets 14:00`, `No key. Add one on the server.`). The phone shows the state and changes nothing. |
| Server and pairing | The server name, the routes with the one in use at weight 500, the time of pairing, and `Pair again` |
| Helyx Code | Default permission mode, the worktree default of a new thread |

A row has one title, one sentence, and one control. A `rule` line divides rows. The switch is `ink` when on: it has no hue. There is no `More` or `Advanced` page.

## 6. Shell and product

The iOS shell is product-neutral, as on the desktop. Helyx Code fills regions with contributions. With an empty registry, each row of the second table draws nothing.

**The neutral Helyx iOS shell (the bare layer):**

| Part | Notes |
|---|---|
| Thread list | `Needs you` first, then `Working` and `Idle` as flat attention sections, then `Snoozed` and `Settled`. Swipe triage and the Undo toast. Search. |
| Thread | The bar with the title and the whose-move signal. The `···` menu with Aside, Hand off, Compact, and the marks. |
| Transcript | Prompt, prose, code, the work group, the stream, the turn footer |
| Ask card | `approval`, `form`, `secret` |
| Composer | Text, voice, Send and Stop, the Model chip, the Effort chip, the context meter |
| Model and effort sheet | Search, the provider row, pin, effort |
| Pairing and server | The gate, the scan, the routes, failover |
| Settings | General, Appearance, Providers, Server and pairing |

**Helyx Code contributions:**

| Contribution | Region | Where it shows |
|---|---|---|
| Project groups with `+` | Thread list grouping | In place of `Working` and `Idle` in the thread list |
| Workspace facets (branch, worktree) | Thread facets | The second line of a row. The facts of the context strip. |
| Worktree toggle and base branch | Context strip, as pickers | The New thread sheet |
| Permission mode trigger | Context strip, kind `mode` | The right end of the context strip |
| Changes and Git sheet | Inspector | The `+42 −11` pill of the bar. `3 files changed` of the turn footer. |
| Restore of a checkpoint | Turn footer | `Restore 9f2c41a`. A product with no checkpoints shows none. |
| Settings group `Helyx Code` | Settings | The last group of the Settings sheet |

The Inspector has at most one pill in the bar for each contribution. With more than two contributions, the pills fold into one Inspector button that opens a menu of the rows.

## 7. Build order

1. `Theme.swift`, the color sets, the fonts, `TwinTurn`, `ProviderLogo`, and the app icon.
2. `ThreadListView` in place of `SessionsView`: sections, rows, swipe triage, the toast, search.
3. `ThreadView` in place of `SessionView`: the bar, the transcript styles, the composer, the ask card.
4. `ModelSheet`, then `PairingView` with the scan and the routes.
5. The Helyx Code contributions: project groups, the context strip, `ChangesSheet`, restore.
6. `SettingsSheet`.

Each step keeps `./test.sh` green. A step that needs a new field of the snapshot adds it in `clients/rust/ffi` first, with its test.

## 8. The comp

`docs/features/helyx-ios-comp.html` is one file with no network request. It shows one 390 pt iPhone canvas, and it fits a 360 pt screen. The switcher above the canvas opens `Inbox`, `Thread`, `Ask`, `Models`, `Changes`, and `Pair`, and changes between light and dark. On the `Ask` screen, the hint line changes the kind of the ask. On the `Pair` screen, it drops the LAN route to show failover. Rows swipe, sheets drag down, and each triage action shows the Undo toast. The fixture names of models are examples: the server gives the real list.
