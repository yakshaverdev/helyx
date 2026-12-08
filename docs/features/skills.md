# Skills

Status: the current contract since #471.

## Goal

A skill is a folder with a `SKILL.md` file in the Agent Skills format. The model sees a short catalog of the skills (name and description) in its system prompt, and it loads the text of a skill only when a task needs it. With skills, direct API providers (`Helyx.Provider.Loop` + `Helyx.Tool.Skill`) run the workflows of a repository such as `/implement` and `/ship`; external CLI harnesses (Claude Code, Codex) run their own native skills and settings (ADR 0016 §3). The facts about the format and about other programs are in `docs/research/agent-skills.md`; the decisions below stand on Helyx reasons.

User stories:

- I clone a repository that has `.agents/skills/ship/SKILL.md` and start Helyx with any model. I type `/ship`, and the agent follows the ship skill.
- The model sees in its catalog that a skill fits the task, loads it with the skill tool, and the TUI shows a `skill: ship` cell, not a plain file read.
- My home folder and the repository both have a skill named `ship`. The repository's one runs, and I see one notice line that my own one is hidden.
- A skill with a broken frontmatter does not load, I see why in one notice line, and the other skills load.

### Decisions

Decisions 1 to 3 are the owner's (2026-10-17). Decisions 4 to 8 are the orchestrator's, with the owner away.

1. **Folders.** Only `.agents/skills`. In the project: every `.agents/skills` from the working directory up to the git root, the nearest first. The git root is the first folder that holds a `.git` entry of any type, so a worktree, whose `.git` is a file, is a root. With no git root, the walk goes up to `/`. Then the user folder `~/.agents/skills`. Reason: one folder name that installers already write (`npx skills` installs into it), and no vendor folder, so a skill means the same thing on every provider. A project folder that is the user folder (the same device and inode, as when the working directory is under the home folder with no git root) loads once, as the user folder; a folder reached twice loads once, at its first place.
2. **Loading.** The bundled tool `Helyx.Tool.Skill`, named `skill`. It takes a skill name and returns the text of its `SKILL.md` with the absolute folder path, so that relative paths in it resolve. A second load of a skill that the session already loaded gives a short note, not the text again: the text is in the context once. Reason: a dedicated tool is a cell that the TUI can name, and the note keeps a repeated load from filling the context.
3. **Name clash.** The project skill wins over the user skill, and the nearer project folder wins over a farther one. Each hidden skill gives one notice line. Reason: the repository decides its own workflows.
4. **Format.** The Agent Skills specification is the contract. The file starts with a YAML frontmatter between two `---` lines. `name` has 1 to 64 characters of `a-z0-9-`, no hyphen at the start or the end, no `--`, and equals the folder name. `description` is a string of 1 to 1,024 characters (Unicode code points). Other keys are ignored with no notice. A skill that breaks a rule is dropped with a notice, and the other skills load: the smallest unit is rejected. `Helyx.Skills.Frontmatter` parses frontmatter via `yaml_elixir` after guarding against YAML anchors, aliases, and explicit tags. See "The frontmatter reader" below.
5. **Catalog.** `Helyx.ModelContext.Default` adds a `## Skills` section to the system prompt of every provider, from the helper module `Helyx.Skills` in `plugins/bundled`, with no Core change to the catalog. It holds one line that tells the model to load a skill with the skill tool when a task matches, then one line per skill: `- name: description`, with each line break of the description as a space. The section is there only when the context's tools hold a tool named `skill` and the scan found a skill, so a product without the tool gets no instruction it cannot follow.
6. **User command.** `/name args` in the TUI and in print mode (`-p "/implement 730"`). The server expands a known skill name to the text that the skill tool gives on a first load, then, when the arguments are not empty, a blank line and the arguments as plain text (`Helyx.ModelContext.user_text/2`). There are no placeholders. The expanded text is the user message, so the load counts as a load for the note of decision 2. A TUI command (`/model`, `/compact`, `/new`, `/resume`, `/help`) wins over a skill of the same name, because the client sends it before the server expands anything. A command name with no separator after it, such as `/models` or `/newsletter`, is sent as typed: the client cannot know the skills of the server, and the server expands the word when it is a skill. Any other `/word` is sent as plain text. Print mode has no TUI commands, so every known skill name expands there.
7. **Nested skills.** A skill text can tell the model to load another skill. There is no call stack and no depth count.
8. **No installer.** `npx skills` installs into `.agents/skills`, with its own `skills-lock.json`. Helyx only reads the folders.
9. **Child sessions.** A child session of the agent tool has the skill tool and the skill list when its parent has the skill tool. By `docs/features/agent-tool.md`, a child gets the tools of its parent but `agent`, the working folder of its parent, and the system prompt that the same ModelContext plugin builds, and decision 5 puts the list there when the tools hold `skill`. The child has a fresh context, so its transcript is its own: a skill that the parent loaded gives the full text on the first load in the child, and the note of decision 2 counts only the loads of the child. A child has no user command, because no client drives it. Reason: the agent tool gives a child what the parent has, and a skill that the task of the child needs must load there.

The decision of 2026-11-11 moves the expansion from the clients to the server. The server expands, through `Helyx.ModelContext.user_text/2`, so a client on another machine needs no skills folder. The scan notices stay in the clients.

## Interface changes

### `Helyx.Tool.transcript/0` (Core)

The skill tool must know what the session loaded, and only the session holds it. A harness provider keeps its own history, so a rewrite of the context cannot give the note; the tool itself must. A store in the plugin cannot see the user command of decision 6. So the note is derived from the transcript, with no state of its own: it survives a resume, and after a summary compaction drops the earlier load, the next load gives the text again.

`Helyx.Tool.transcript/0`, called from a Task of the hands, returns the session's transcript when the session answers, the messages that `Helyx.Summary.kept/2` keeps after its stored summary: the messages that its next context build starts from. The hands put the session pid in the process dictionary of each Task, next to the hands pid. The call goes to the session process with no deadline. The session never waits for a tool Task, so the call cannot deadlock; it exits when the session ends, and the Task fails as any tool does. Outside a Task of the hands it exits, as `Helyx.Tool.hold/1` does. A tool result reaches the transcript through the provider's own events, so the result of an earlier call of the same assistant message can be missing from it. `Helyx.Summary.kept/2`, public Core API on the summary struct, is the one rule of which messages a summary keeps; `Helyx.Compaction.Summary` and the `:transcript` call both use it.

### `Helyx.Skills` (helper, `plugins/bundled`)

- `scan(cwd, home)`: the skills of the folders of decision 1, the catalog text, and the notices. The ModelContext calls it at each context build and at each user text for a skill command, the tool at each call, the TUI at mount, and print mode once for the notices.
- `text(skill)`: the load text:

  ```text
  <skill name="ship">
  Folder: /abs/repo/.agents/skills/ship (relative paths in this skill resolve against it)

  <the SKILL.md text, frontmatter included, cut by Helyx.Text.truncate/2>
  </skill>
  ```

  The frontmatter stays, so a line number in the cut notice is a line of `SKILL.md`, and the read tool continues at that offset.
- `loaded?(messages, name)`: true when a user message starts with the first line `<skill name="NAME">`, or a tool result of the tool `skill` that is not an error starts with it.
- `expand(text, cwd, home)`: the text of decision 6, or nil when the text is not `/name` of a known skill. `Helyx.ModelContext.Default.user_text/2` calls it for the server.

### `Helyx.ModelContext.user_text/2` (Core interface)

An optional callback of `Helyx.ModelContext`. `Helyx.Session.prompt/3`, `steer/3`, and `follow_up/3` call it for each text of the user origin, after the text checks, and send the returned text in its place; the returned text takes the checks again. `opts` has `:core`, `:session_id`, and `:cwd`. The call runs in the process of the caller of the session API, not in the session process, so the deadline of the caller bounds it. A text of another origin, such as one of product code or a hook, is not passed. `Helyx.ModelContext.Default.user_text/2` returns `Helyx.Skills.expand(text, cwd, home) || text`.

### The frontmatter reader

`Helyx.Skills.Frontmatter.read/1` extracts the YAML block between the first two `---` lines (`\n` or `\r\n`, stripping an optional leading UTF-8 BOM), rejects YAML anchors (`&name`), aliases (`*name`), and explicit tags (`!`) before parsing (`@unsafe_yaml`) to prevent billion-laughs expansion or unsafe tag construction, and parses the mapping with `YamlElixir.read_from_string/1`. It requires a YAML mapping with non-empty string `name` and `description` keys; any other key is ignored, and invalid or missing frontmatter drops the skill with a concise notice.

### After a summary compaction

Ticket #745. The model loads a skill, works for a long time, and the session compacts with a summary (`summary-compaction.md`). The skill text stays in the context after the cut, so the model goes on following it.

Decisions (the orchestrator's, with the owner away):

1. **Derive, not store.** The skills loaded in a session come from the transcript: the loads that `loaded?/2` finds, results of the skill tool and `/name` expansions. The session stores no new list.
2. **Where.** `Helyx.ModelContext.Default` adds the texts of the skills loaded before the cut as one user message after the summary, newest first. The ModelContext runs before the Compaction plugin, which puts the summary in front of the first kept message. So the ModelContext puts its message in front of the first kept message, with no id, and `Helyx.Compaction.Summary` keeps a message with no id before the cut after its summary: every message of the transcript has an id (`message-identity.md`), so a message with no id is one that the ModelContext added. The summary input does not hold it.
3. **Bounds.** At most 5 skill texts and 32,768 bytes for the whole message, newest first. A skill that does not fit gets one line that tells the model to load it again if it needs it.
4. **The file changes.** The text is the one in the transcript, the text that the model saw, not the file read again, so the context holds the same text as before the cut.
5. **Harness providers.** A provider that keeps its own history (Claude Code, Codex) runs its own compaction (`harness-compaction.md`) and never gets the Helyx summary in a normal turn: the program's summary decides if a loaded skill stays. A load of the skill tool after it gives the note, because the Helyx transcript still holds the earlier load, and the note tells the model to read `SKILL.md` (see "Accepted"). The skills message reaches a harness only in the replay after a model switch or a lost thread, the same as the Helyx summary.

The rule, at each context build with a summary (`opts[:summary]`): the messages before the first kept message (`Helyx.Summary.kept/2`) are the summarized part. A skill counts when a load of it is in the summarized part and no load of it is in the kept part: a load in the kept part is in the context already. Its text is the text of its newest load in the summarized part: the whole result of the skill tool, or a user message up to its last `\n</skill>`, so the arguments of `/name args` stay out. With no summary, or with a first kept id that is not in the messages, nothing is cut and no message is added.

`Helyx.Skills.carried(before, kept)` gives the text of the message, or nil:

```text
These skills were loaded before the summary above, newest first. Follow each one as before.

<skill name="ship">
...
</skill>

The skill tdd was loaded too, and its text is not here: load it again if you need it.
```

The texts come first, newest first, then the lines, newest first. A skill gets its text when fewer than 5 have one and its text fits what is left of the bound, else its line when that fits; from the first skill whose line does not fit, it and every older one are left out.

`Helyx.Tool.Skill` does not change: its transcript is the kept part, so a load of a carried skill after the cut gives the text again. The next build then finds the load in the kept part and leaves that skill out of the message, so the text is in the context once from then on.

### `Helyx.Tool.Skill`

`skill` with the one required string argument `name`. A name that the scan does not know is an error result that names the catalog. A known skill that `loaded?/2` finds in `Helyx.Tool.transcript/0` gives the note: the skill is loaded, follow the earlier text, and read `<folder>/SKILL.md` if that text is no longer in the context. Else the result is `text/1`.

### TUI and print mode

- `Helyx.TUI.Command.parse/1` sends a command name with no separator after it, as in `/models`, as a message typed, and leaves the expansion to the server.
- The TUI shows each notice of the scan as a notice cell at mount.
- The call line of a `skill` call with a string `name` is `⚙ skill: <name>`, cut as every call line (`Helyx.TUI.CallLine.line/2`).
- Print mode writes each notice of the scan on stderr before the session id, and sends the prompt as given; the server expands a skill command.
- `CodingAgent` registers `Helyx.Tool.Skill`.

## Replaced mechanism

The clients expanded the `/name` command from their own disk: the TUI in `Helyx.TUI.Composer.submit/2` and print mode in `CodingAgent.Print.skills/3`. Now the server expands the text that a client sends, in `Helyx.ModelContext.user_text/2`. The TUI command rule changed with it: a command name with no separator after it, as in `/models`, gave the usage of the command, or, when the whole word was a skill name, the skill. Now it is a message as typed, because the client cannot know the skills of the server. The tests of the old rule are updated.

## Bounds

| What | Bound | Over the bound |
| --- | --- | --- |
| folders walked | the components of the working directory path, up to the git root | none; a path is short |
| entries of one skills folder | unbounded: `File.ls/1` lists every name, and each name gets one `File.stat/1` of `<name>/SKILL.md` | accepted: the folders are the user's own; the stat is cheap and nothing is read |
| skill folders in one scan | 200 entries that have a `SKILL.md` entry (`@max_skills`), in precedence order: nearest project folder first, names sorted in a folder, the user folder last. A hidden one counts and is not read | the rest are not read, one notice with their count; so the user skills are cut first, then the farthest project folders |
| one `SKILL.md` | 65,536 bytes (`@max_file_bytes`), a regular file, valid UTF-8, checked by one `Helyx.Text.read_file/2` that reads at most 65,537 bytes | dropped with a notice that gives the reason of `read_file/2` |
| frontmatter read | `YamlElixir.read_from_string/1` on frontmatter bounded by the 65,536-byte `SKILL.md` file cap, after rejecting anchors, aliases, and explicit tags (`@unsafe_yaml`) | dropped with a notice |
| catalog text | 16,384 bytes (`@max_catalog_bytes`), the whole section, heading and rule line included | filled in precedence order; from the first skill that does not fit, that skill and every later one are left out of the catalog, the tool, and the command, with one notice |
| catalog skills | at most 200, from the read bound | as above |
| notices of one scan | one per skill folder of the scan, plus one for the folder bound and one for the catalog cut: at most 202 lines | none |
| one notice line | at most 1,024 bytes (`@max_notice_bytes`, `Helyx.Text.cap/3`); the TUI and print mode cut it again as every notice | cut on a character boundary |
| load text | `Helyx.Text.truncate/2` of the file (2,000 lines or 51,200 bytes, with its notice), the header, and the folder line capped at 4,096 bytes: at most about 56 KiB, under `Helyx.Message.max_result_bytes/0` (65,536), so the hands never cut it and its first line stays first | cut by `truncate/2` with a notice that names the next offset |
| skill name from the model | a string, else an error; a name that the scan does not hold is an error that echoes at most 64 bytes of it | error result |
| user command | the composer text or the print prompt; the expanded text is under 64 KiB plus the arguments, and `Helyx.Session` checks the 4 MiB bound of the text that `user_text/2` returns | the session refuses it |
| `Helyx.Tool.transcript/0` | the messages that `Helyx.Summary.kept/2` keeps, all of them with no summary, one copy per call; the call has no deadline, because the session never waits for a tool Task | none; the session holds it already. The call exits when the session ends |
| skills after a summary | at most 5 texts (`@max_carried`) and 32,768 bytes for the whole message (`@max_carried_bytes`), checked where the message text is joined; each part counts its bytes and the two bytes before it | the skill gets its line; from the first line that does not fit, the rest are left out |
| the scan for loads after a summary | one pass over the transcript at each build with a summary, one `\A` match of the first text of each message, and one search for `\n</skill>` in each user message that is a candidate for one of the 5 texts | none: the session holds the transcript already |

When the scan runs and what it costs: at each context build (the start of each turn, and before each model call of `Helyx.Provider.Loop`), at each skill tool call, at each user text of a session whose ModelContext expands it (`Helyx.ModelContext.Default.user_text/2`), at TUI mount, and once in print mode for the notices, so edits to a skill take effect at the next scan. The worst case reads 200 files of 64 KiB (12.5 MiB).

Accepted:

- A file can change between the stat and the read of `Helyx.Text.read_file/2`; the read itself reads at most 65,537 bytes, so a file that grew after the stat is still dropped.
- Folder identity by inode assumes a POSIX filesystem.
- The scan, the tool, and the server read the skills of the machine that runs them. With a remote client, the TUI notices and the print notices read the client's disk; the `/name` command, the catalog, and the tool read the server's disk.
- `Helyx.ModelContext.Default` takes the home folder from its `:home` option, for the catalog and for the user command; the tool and the clients use `System.user_home!/0`. No product sets `:home`; a product that does gets a catalog and a user command that the tool does not match.
- A parent folder that other users can write (such as `/tmp`) can add project skills when the walk reaches it with no git root.
- After a native compaction of a harness, the harness can have dropped a loaded skill while the Helyx transcript still holds it; the note then tells the model to read `SKILL.md`.
- A user command always expands to the full text, also when the session loaded the skill already: `user_text/2` holds no transcript, and the user asked for the skill again.
- The TUI user cell and the recall of an earlier prompt show the expanded text of the session, not `/name args`.
- After a summary, a user message that starts with a `<skill name="...">` line that the user typed counts as a load, as it does for the note of decision 2.
- After a summary, the arguments of a `/name args` that hold a `\n</skill>` line go into the carried text up to that line.
- With the five texts at the bound, the lines of older skills can be left out: then the summary is the only trace of them.
- In a product with no Compaction plugin resuming a session that has a stored summary, the whole transcript is sent, and the carried message repeats skill texts that are in it.

## Ownership

None: each `SKILL.md` is opened and closed inside `Helyx.Text.read_file/2`, and `File.ls/1` and `File.stat/1` hold no handle after they return. The frontmatter reader starts no process.

## Out of scope

- Agent definitions (a separate ticket).
- Trust prompts for project skills: Helyx has no approval gate (#503).
- The `.well-known/agent-skills` index.
- Moving this repository's `.claude/skills` to `.agents/skills`: the old worker build still reads them there.
