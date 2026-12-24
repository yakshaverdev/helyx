# Local release

## Goal

The user installs the coding agent once from the repository. After that, `helyx` starts the agent in any folder from a frozen build, and edits to the source do not change that build until the next install (#506).

```sh
for d in . plugins/* apps/*; do (cd "$d" && mix deps.get --check-locked); done
mix helyx.audit                         # requires Hex >= 2.8.0 and network access to hex.pm
cd apps/coding_agent && mix helyx.install
helyx                                   # the current folder
helyx ~/Code/x --model claude-code/sonnet
helyx . --resume
helyx --version                         # helyx 0.1.0+<commit>
```

## Pre-release dependency audit

Before building a release or publishing Hex packages, fetch locked dependencies across each project and run `mix helyx.audit` from the repository root (#1012):

- **Requirements:** Hex `>= 2.8.0` (`mix local.hex`), locked dependencies fetched in each project (`mix deps.get --check-locked`), and network access to `hex.pm` (`HEX_OFFLINE=0` is set explicitly so saved offline Hex config cannot mask advisories). Routine local `mix test` and `mix precommit` stay offline and do not invoke the audit.
- **Scope:** Discovers every shipped Mix project (`.`, `plugins/*`, and `apps/*`) using root `mix.exs` project discovery and runs `mix hex.audit --check-unused-ignores` against each project's locked `mix.lock` without modifying manifests or lockfiles. Every project is checked and reported even if an earlier one fails.
- **Outcomes:** Exits 0 only when every project reports clean. Any unresolved advisory/retirement (`findings`), missing lockfile, outdated Hex, unchecked dependencies, or registry/network failure (`error`) exits non-zero.
- **Exceptions:** Avoid blanket ignores; unapproved `mix.exs` or global Hex ignores are overridden. If a temporary exception is unavoidable, record it in `.helyx/hex-audit-exceptions.json` scoped to one `project`, one `advisory` (or pinned `package@version` `retirement`), a written `reason`, and an ISO-8601 `expires` date (`YYYY-MM-DD`, at most 90 days ahead). Expired, malformed, or unused entries fail the audit.

## Interface changes

- `CodingAgent.CLI.main/1` takes the argument list and returns the exit status, 0 or 1. It has the argument checks and the error texts that `Mix.Tasks.Helyx` had. An error is one line on stderr, `helyx: <text>`. `--version` prints `helyx <version>` and skips the other checks; only the parse must pass. In a release the version is the release version, `<app version>+<commit>`. From the source tree it is `<app version> (source)`.
- `--help` and `-h` print the help on stdout and return 0 before any application starts (#696): the usage lines, one line for each switch, and the exit statuses. As for `--version`, only the parse must pass; the help wins over every other switch and argument, `--version` included. As the value of `-p` or `--session`, `--help` is that value, not a switch. `@switches` in `CodingAgent.CLI` names each switch once, with its type, its form, and its help line. The parse, the option list of the unknown option error, and the help read that one list, so a new switch cannot be left out of the help. The usage lines are one module attribute, which the moduledoc and the help both show.
- `mix helyx` compiles and loads the applications (`app.config`) and calls `CodingAgent.CLI.main/1`. A non-zero status stops Mix with that status. The error line changes from `** (Mix) <text>` to `helyx: <text>`; the text stays the same.
- `apps/coding_agent/mix.exs` has a release named `helyx`. Its version is `<app version>+<commit>`, where the commit is `git describe --always --abbrev=7 --dirty=-dirty --exclude=*` when the release builds. A build from a tree with changes to tracked files ends in `-dirty`. A build outside a git checkout stops with an error.
- `mix helyx.install [--prefix DIR] [--bin-dir DIR]` runs in `prod`. It builds the release into a new folder under `<prefix>/releases`, then:
  1. renames that folder to `<prefix>/releases/<commit>`, or `<commit>-<k>` with the smallest free `k` from 2 when that name is in use. An existing folder is never replaced.
  2. writes the launcher `<bin-dir>/helyx`: it writes `<bin-dir>/.helyx-install`, then renames it. The launcher names `current`, not the build, so it comes before the swap.
  3. points `<prefix>/current` at the new build with a new symlink and a `rename(2)`, so a start sees the old link or the new link, never no link.
  4. deletes every entry of `<prefix>/releases` except the new build, the build that `current` pointed at before, and every build that a running VM holds.

  Step 3 is the commit point. A failure before it leaves `current` and the kept builds as they were. The install then stops with an error. The next successful install deletes the build folder that the failed install left. A deletion that fails in step 4 is a warning on stderr, and the install succeeds. The next successful install tries the deletion again. A listing of `<prefix>/releases` that fails in step 4 raises `File.Error`: the new build stays installed, and nothing is deleted. Before step 1, a `current` that does not exist is the first install; a `current` that is not a symlink raises a `CaseClauseError` with the OS reason, before any change. The launcher names the `--prefix` of the last install that completed step 2. If an install with a new `--prefix` completes step 2 and fails in step 3, the launcher names a `current` that does not exist, and `helyx` does not start until an install succeeds.
- **The build lease.** A release VM records its build in `<build>/.helyx-lease-<os pid>`, with its OS pid and the build name, at the start of `CodingAgent.CLI.main/1`, before any work, and removes the marker at a clean end: after `main/1` returns, and before the halt of print mode. The install keeps a build with a marker whose pid is live (`kill -0`) and prints `keeping <build>: a VM runs from it`. It deletes a build whose markers are gone, so the modules of a running session stay (`docs/adr/0014-hole-proofing-invariants.md`). A marker that cannot be written stops the VM with one line on stderr and status 1: a VM without its lease could lose its build. `mix helyx` runs from the source tree, sets neither `RELEASE_ROOT` nor `RELEASE_VSN`, and takes no lease.
- Defaults: `--prefix ~/.helyx`, `--bin-dir ~/.local/bin`. The sessions stay in `~/.helyx/sessions`; the install touches only `releases`, `current`, and the launcher.
- The launcher is a `sh` script: `exec '<prefix>/current/bin/helyx' eval 'System.halt(CodingAgent.CLI.main(System.argv()))' "$@"`. It passes every argument unchanged and does not change the folder. For every command but `serve` it exports `HELYX_LAUNCHER`, its own absolute path, which the install writes into it: `helyx` starts `helyx serve` with it when no server runs (`docs/features/tui-attach.md`, decision 10, #808). For a first argument `serve` it `exec`s a perl supervisor, which forks the VM into a process group of its own, catches every signal whose default ends a process but the fault signals and a signal that was ignored at its start, ends the VM with SIGTERM at each one (again each second while the VM lives, at most 20 ticks), and exits with the status of the VM (`docs/features/serve.md`, decision 3, #661). The release script resolves `current` to the physical build folder once, at start (`pwd -P`), so a later install does not move a running session to another build.
- The release script exports `RELEASE_*` variables to the VM. `CodingAgent.CLI.main/1` reads `RELEASE_VSN` and `HELYX_LAUNCHER`, then deletes `HELYX_LAUNCHER` and every variable whose name starts with `RELEASE_`, so a command that the agent runs (the bash tool, a harness) does not inherit them: a `mix helyx` that a command runs keeps the path of the node. Without this, a `helyx` of another build, started from the bash tool, boots with the version folder of this build and fails.
- `erlexec` (OTP `erts/etc/common/erlexec.c`) puts `<root>/erts-<v>/bin` at the start of `PATH` and removes its later copies. When `PATH` does not contain the root, it also puts `<root>/bin` second. Its `erl` script exports `ROOTDIR`, `BINDIR`, `EMU`, and `PROGNAME`. A release includes erts, so `<root>` is the release root. A child `mix` then runs the `erl` of the release, which looks for `bin/start.boot` in the release and fails at boot (#597). `main/1` also deletes those four variables, and in a release (`RELEASE_ROOT` is set) it drops the entries at the start of `PATH` that are `RELEASE_ROOT` or a folder in it. A command then finds the user's `erl` and `elixir`, as in the user's shell. Outside a release, the `erl` in front is the one the user started, so `PATH` stays. `CodingAgent.CLI.command_env/1` computes the changes.

## Replaced mechanism

1. `Mix.Tasks.Helyx.run/1` parsed the arguments and raised `Mix.Error` with the text. The parse and the checks move unchanged to `CodingAgent.CLI`: the UTF-8 check, the contained `ArgumentError` of `OptionParser.parse/2`, the unknown option text, `--model` with `--resume`, at most one directory, and the folder check. `Mix.raise/1` becomes one line on stderr and status 1. The option list in the text adds `--version`.
2. `Mix.Tasks.Helyx` started the applications after the checks with `app.start`. It now runs `app.config`, which compiles and loads, and `main/1` starts the applications after the checks with `Application.ensure_all_started/1`, as the release needs. A bad argument starts no application.
3. The tests of the argument checks move to `apps/coding_agent/test/coding_agent/cli_test.exs` and assert status 1 and the stderr line. The resume error tests in `apps/coding_agent/test/mix/tasks/helyx_test.exs` run through the Mix task and assert the exit `{:shutdown, 1}` and one stderr line.

## Bounds

| What | Bound | Over the bound | Where |
| ---- | ----- | -------------- | ----- |
| command line arguments | valid UTF-8, the options of `OptionParser` strict mode, at most one directory, an existing folder | one line on stderr, status 1 | `CodingAgent.CLI` |
| error line | one line; the line of a failed start or an ended session has at most 4,000 bytes after `helyx: ` (`CodingAgent.error_text/1`); an argument error has no length cap | control characters and invalid bytes become `?` (`CodingAgent.error_text/1`); an argument shows through `inspect/1` with its default limits | `CodingAgent.CLI` |
| `mix helyx.install` arguments | `--prefix DIR` and `--bin-dir DIR` only; `OptionParser` strict mode | the usage line, and nothing changes | `parse/1` in `Mix.Tasks.Helyx.Install` |
| installed builds | the new build, the build before it, and each build that a running VM holds, after a successful install | the install deletes the other entries of `<prefix>/releases`; a live lease keeps a build, and a deletion error is a warning | `Mix.Tasks.Helyx.Install.install/3` |
| builds of failed installs, and builds that step 4 could not delete | one per failed install or failed deletion, unbounded, accepted: each failure needs a person, and each failure prints an error | the next successful install deletes them | `Mix.Tasks.Helyx.Install.install/3` |
| build folder name | `<commit>`, then `-2`, `-3`, ... | the first free name; the kept builds limit the tries | `Mix.Tasks.Helyx.Install.install/3` |
| launcher | no retry; for `serve`, one SIGTERM for each new signal and at most 20 ticks that send one each second, then a wait for the VM with no bound, which a signal does not end | not applicable | the launcher |

## Ownership

| Resource | Created by | Held by | Released on normal end | Released when the holder crashes | Released on abort |
| -------- | ---------- | ------- | ---------------------- | -------------------------------- | ----------------- |
| build folder `<prefix>/releases/.build-<os pid>` | `mix release` in the install | the install task | renamed to the build name | `after` deletes it on a raise before step 1; after step 1 it is `releases/<commit>`. A killed VM leaves it. The next successful install deletes both | as a crash |
| lease marker `<build>/.helyx-lease-<os pid>` | `CodingAgent.CLI.main/1` of a release | the VM | removed at a clean end, before the halt of print mode | stays; its pid is dead, and the next install deletes it with the build | as a crash |
| link `<prefix>/releases/.current-<os pid>` | the install | the install task | renamed to `current` | the next successful install deletes it | as a crash |
| launcher `<bin-dir>/.helyx-install` | the install | the install task | renamed to `helyx` | stays after a raise or a killed VM; the next install writes over it | as a crash |
| two installs at once | a person | the two install tasks | not applicable | not applicable | accepted: one person runs the install by hand. One install can delete the build folder of the other, or point `current` at a build that the other deletes |

## Accepted holes

- A build that a VM holds stays, so the two-build bound of #506 is a floor, not a cap: a machine with long sessions keeps one build for each of them. The lease is a marker file and a `kill -0`, not a lock: a SIGKILL or a crash leaves a marker, which the next install reads as stale, and a pid that the OS reused keeps the build until that process ends. A marker that cannot be written stops the VM before it starts.
- Two installs at the same time are not supported (the ownership row above).
- The command line checks the syntax, the combination of options, and the folder before any application starts. The model ref is checked when the session starts, after the applications start, as `mix helyx` did before (`Helyx.ModelRef.parse/1` through `Helyx.Session.start/2`).
- The deletion also deletes a `RELEASE_*` variable that the user set before the start, and a `ROOTDIR`, `BINDIR`, `EMU`, or `PROGNAME` of the user. A `PATH` of the user that starts with a folder of the release loses that folder too, and erlexec has already removed a later copy of the erts folder of the release; with no `PATH` before the start, the commands get none. `mix helyx` with a `RELEASE_ROOT` of the user runs as a release: the leading `PATH` entries in that folder are dropped, and with an empty value every leading absolute entry.

## Manual checks

These require a real terminal. Install with `(cd apps/coding_agent && mix helyx.install)`, then run:

1. Run `helyx` in a project folder. Type text, use the arrows, Ctrl+J, Escape, PgUp, and PgDn. Every key must reach the TUI; the Erlang VM must not read stdin.
2. Quit with Ctrl+C twice. The terminal must be restored: the cursor shows, typed text echoes, and the shell prompt is normal.
3. Run `helyx /tmp --model nope`. The exit status (`echo $?`) must be non-zero, the error must be one line on stderr, and the terminal must be restored.
4. While the TUI runs, stop the VM from another terminal with `kill <pid of beam.smp>` (SIGTERM, a graceful stop). The terminal must be restored. Then start it again and send `kill -USR1 <pid of beam.smp>` (which writes `erl_crash.dump` and halts with no cleanup). Verify and record whether the terminal is restored after each.
5. After a quit, move and click the mouse in the terminal. No escape sequences must appear; mouse capture must be off.
6. Run `helyx --version` and compare the commit with `git rev-parse --short HEAD`.

## Out of scope

A single-file binary, a Homebrew tap, Hex packages, builds for other platforms, an update check, a self-update, and the rename of the project (#506).
