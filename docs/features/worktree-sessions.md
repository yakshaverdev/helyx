# Worktree sessions

## Goal

The user asks a coordinator session to run three tasks in one repository. The coordinator calls `session_create` three times with a `worktree` argument. Each new session runs in its own git worktree on its own new branch. If the repository has a setup script, the script runs in each new worktree before the session starts. The sessions never edit the same files. The coordinator gets the worktree path and the branch name in the tool result, and the user sees them in the transcript.

A client of the wire does the same: a `start` with a `worktree` param makes the worktree and starts the session in it, `worktrees.list` shows the worktrees of a repository with their branch and changes, and `worktrees.remove` removes one that Helyx made.

Many sessions in one checkout overwrite each other's files and share one build state. A worktree gives each session its own files and branch for the cost of one `git worktree add`, with no container. The worktree belongs to the user, not to the call: it stays after the call and after a failure, because its files and its output are the evidence of the failure.

## Interface changes

- `Helyx.Tool.SessionCreate` takes the optional `worktree` argument: an object of `branch` (required) and `base` (optional), with no other key. Without it, the tool behaves as before. With it, the session starts in the new worktree, in the same subfolder of the repository when the base commit has that subfolder, else at the worktree root. The result text names the worktree path and the branch `helyx/<branch>`, and says that the setup script ran when it did. A failure after the add names the path, and the worktree stays.
- `Helyx.Worktree.create/4` (helper, `@moduledoc false`): checks the repository, the branch name, the base, the path, and the cap, makes the worktree, and runs the setup script. It returns the worktree `path`, its `branch`, the `setup` output (`nil` when no script ran), and `rel`, the folder of the source folder in the new worktree. The option `:setup_ms` replaces the setup deadline, for tests only, as `:watchdog_exe` does for `Helyx.Watchdog.start/4`. With `start_from_origin: true` and no base, the base is the remote default branch that `origin/HEAD` names (`git symbolic-ref`), after one `git fetch` of that branch with no terminal prompt; a failed fetch keeps the local `origin/<branch>`, and a repository with no `origin/HEAD` starts at `HEAD`. A base wins over it. A worktree on a remote branch gets it as its upstream (git `branch.autoSetupMerge`).
- `Helyx.Worktree.list/2`: the worktrees of the repository of a folder from `git worktree list --porcelain`, the main checkout first, with no bare or prunable entry, each with its `path` and its `status/2`.
- `Helyx.Worktree.status/2`: one `git --no-optional-locks status --porcelain=v2 --branch` of a worktree: the `branch` (nil when detached), the `head` (nil before the first commit), `dirty`, the count of changed and untracked files, and `ahead` and `behind` against the upstream (nil with none).
- `Helyx.Worktree.remove/2`: removes a linked worktree under the worktree root with `git worktree remove`, then `git worktree prune`. It refuses the main checkout, a subfolder of a worktree, and a path outside the root, so a client cannot remove a checkout that Helyx did not make. A worktree with a changed or untracked file gives `{:error, :dirty_worktree}` unless `force: true`, which passes `--force` once: a locked worktree stays. The branch stays.
- `Helyx.Worktree.cwd/1`: the folder of a session in a new worktree, shared by the tool and the wire.
- The option `hold: false` of each function and of `Helyx.Watchdog.start/4` is for a caller with no tool hands, the worker of a wire request: the watchdog does not hold the handles with the hands, and `Helyx.Worktree` releases the groups of each command with `:deliver` when it ends, as the hands would.
- The wire (protocol 17, `docs/features/wire-protocol.md`): `start` takes `worktree: {branch, base?, start_from_origin?}` and answers `{session, worktree: {path, branch}}`; a worktree that was not made answers `start_failed` with the reason. `worktrees.list {cwd}` answers `{worktrees: [worktree]}`. `worktrees.remove {path, force?}` answers `{}`, or `dirty_worktree`. Under a Hub, any user may call them, as `start` takes any folder, and the record of a worktree start holds the folder of the session in the worktree. The Rust client core has `Operation::start_worktree`, `worktrees_list`, and `worktrees_remove`, and the replies `Reply::WorktreeSession` and `Reply::Worktrees`.
- The application env `:worktree_root` of `helyx_plugins` names the root folder of the worktrees; it defaults to `~/.helyx/worktrees`. The worktree path is `<root>/<repo name>-<8 hex of the SHA-256 of the top-level path>/<branch with "/" as "-">`, so two checkouts of one repository name do not mix.
- The setup script is `<worktree>/.helyx/worktree-setup`. It runs with `bash` in the new worktree when it is a regular file, with the env `HELYX_SOURCE_REPO` set to the top level of the source checkout, so it can copy files that git ignores. It is the version of the base commit: an untracked file of the source checkout never runs code. The deadline allows a dependency install, which takes minutes, and keeps a tool call from holding a coordinator turn for longer.
- The project config `<worktree>/.helyx/project.json` (`Helyx.ProjectConfig`, at most 64 KiB of UTF-8 JSON and 50 scripts) lists scripts `{id, name, command, runOnWorktreeCreate?, runOnSettle?, stopOnSettle?, previewUrl?}`. When it has a script with `runOnWorktreeCreate`, those scripts run in order with `bash -c` in place of `.helyx/worktree-setup`, under the same deadline, output cap, env, and process-group release; the first failure stops the run. An invalid config is an error result and the worktree stays. `Helyx.ProjectConfig.run_settle_hooks/2` runs the scripts with `runOnSettle` the same way with `hold: false`, under `Helyx.ProjectConfig.settle_ms/0`.
- `Helyx.Tool.SessionCreate.release/3` releases the process groups of the git commands and of the setup script at the delivery of the call, at a crash, and at an abort, as the bash tool does (ADR 0004).
- A branch that exists is never reset, and a path that exists is never reused: each names the branch or the path in an error result. The cap error tells the model to remove a worktree with `git worktree remove`.

## Replaced mechanism

None. The session start, the Hub checks, the prompt, and the tool result are unchanged without the `worktree` argument.

## Bounds

| What | Bound | Over the bound | Where enforced |
| ---- | ----- | -------------- | -------------- |
| the branch name | `@name` in `Helyx.Worktree`: lowercase letters, digits, `.`, `_`, `/`, and `-`, with a letter or a digit first and no `..`, short enough for a path segment; `git check-ref-format --branch` accepts it | an error result | `Helyx.Worktree.create/3` |
| the base | `@max_base_bytes` in `Helyx.Worktree`, no leading `-`, no NUL byte, and it resolves with `git rev-parse --verify --quiet <base>^{commit}` | an error result | `Helyx.Worktree.create/3` |
| the worktrees of one repository | `Helyx.Worktree.max_worktrees/0`, counted as the entries of the repository folder under the root | an error result that names `git worktree remove` | `Helyx.Worktree.create/3` |
| one git command | `Helyx.Worktree.git_ms/0` | the group is released with `:cancel`, and an error result holds the output tail. A released `worktree add` can leave a part of the checkout and its branch: nothing ran in it, so the helper removes both, and a retry with the same name works. The error result says when a part can remain | `Helyx.Worktree` |
| the setup script | `Helyx.Worktree.setup_ms/0` | the group is released with `:cancel`, the worktree stays, and an error result holds the output tail and names the path and the branch | `Helyx.Worktree` |
| the output tail of a git command, and the `setup` text | `Helyx.Worktree.setup_output_bytes/0`, cut from the end, valid UTF-8 | the start is left out | `Helyx.Worktree` |
| the git processes of one call | one `rev-parse` of the repository, one `check-ref-format`, one branch read, one base read when a base is given, and one `worktree add`; after a released add, one `worktree remove`, one `worktree prune`, one `branch -D`, and one branch read; one setup script; with `start_from_origin` and no base, one `symbolic-ref` and one `fetch` | n/a | `Helyx.Worktree.create/3` |
| the worktree folder | one folder of a full checkout; a path that exists is an error | an error result | `Helyx.Worktree.create/3` |
| the fetch of `start_from_origin` | one `git fetch` of one branch within `git_ms/0`, with `GIT_TERMINAL_PROMPT=0` | the group is released, and the worktree starts at the local `origin/<branch>` | `Helyx.Worktree.create/4` |
| the worktrees of one list | 64, and 262,144 bytes of `git worktree list --porcelain` | an error result | `Helyx.Worktree.list/2` |
| the output of one `git status` | the first 1,048,576 bytes | `dirty` counts the files of those bytes only | `Helyx.Worktree.status/2` |
| a wire `worktrees.list` | 30,000 ms | `timeout`; the worker ends, and the watchdog of its command releases the group | transport |
| a wire `worktrees.remove` | 95,000 ms: a `git status`, a `git worktree remove`, and a `git worktree prune` of `git_ms/0` each | as above | transport |
| a wire `start` with a worktree | none, as `start`: the setup script has its own bound | the close of the connection ends the worker | transport |

Two calls that pass the cap check together can each add a worktree, so the count can pass the cap by the number of calls in flight; accepted, because the tool is concurrent and the check holds no lock.

## Ownership

| Resource | Created by | Held by | Released on normal end | Released when the holder crashes | Released on abort |
| -------- | ---------- | ------- | ---------------------- | -------------------------------- | ----------------- |
| each git process group and its watchdog | `Helyx.Worktree` through `Helyx.Watchdog.start/4` | the hands of the call, two handles for each command | the hands call `Helyx.Tool.SessionCreate.release/3` with `:deliver`; a command past `git_ms/0` the caller releases with `:cancel` first | the hands release the handles at the delivery of the crash result | the hands call `release/3` with `:cancel`: TERM, a grace, KILL, then a wait |
| the setup process group and its watchdog | `Helyx.Worktree` through `Helyx.Watchdog.start/4` | the hands of the call | as a git process; a script past `setup_ms/0` the caller releases with `:cancel` first | as a git process | as a git process |
| the release Task of a deadline | `Helyx.Worktree.stop/3`, in the call Task | the call Task, by the link; it holds no handle | it returns the handles that stay held | it dies with the call Task | it dies with the call Task, and the hands release the handles |
| each git process group and its watchdog of a wire request | `Helyx.Worktree` through `Helyx.Watchdog.start/4` with `hold: false` | the worker of the request, the owner of the port | `Helyx.Worktree` releases the handles with `:deliver` at the end of each command, after a `:cancel` release past `git_ms/0` | the port closes with the worker, and the watchdog releases the group (ADR 0004) | the close of the connection kills the worker: as a crash |
| the worktree folder and the branch `helyx/<branch>` | `git worktree add` | the user | kept; released by `git worktree remove` or the wire `worktrees.remove` of the user, which keeps the branch; automatic cleanup is out of scope | kept | kept |

## Out of scope

Removing worktrees automatically, at archive or at merge. Deleting the branch of a removed worktree. The desktop and iOS views of worktrees (#982). Worktrees for the sub-agents of the agent tool. A port for each worktree. Containers.
