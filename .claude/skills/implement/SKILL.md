---
name: implement
description: Implement a ticket cleanly with targeted regression tests, then ship it. Use this instead of mattpocock-skills:implement in this repo.
---

# Implement

Implement the ticket the user names. Fetch it with `gh issue view <n> --comments`.

Follow the testing discipline in `AGENTS.md`: each new test must name a regression that no existing test catches (this overrides global "test every property" rules). Run single test files as you go, and let `/ship` run the scoped `mix precommit` once at the end.

When the ticket's acceptance criteria are met, invoke `/ship`. Do not run a review or commit any other way.

Before you make code crash on a state, or remove a check for a state, find every input path that can make that state (the disk, the terminal, a provider, a client) and probe each one. A ticket that calls a state unreachable or bug-only states a claim, not a fact. A probe that reaches the state stops the change: report it.
