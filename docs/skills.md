# Skills

`Helyx.Skills` (`plugins/bundled/lib/helyx/skills.ex`) discovers reusable `SKILL.md` instruction packages and exposes them both as slash commands and via the `skill` tool (`Helyx.Tool.Skill`).

## Discovery

Skills are scanned from `.agents/skills/<name>/SKILL.md`, walking up from the session working directory to the git root and falling back to `~/.agents/skills/<name>/SKILL.md` (project-local entries take precedence).

Each `SKILL.md` starts with YAML frontmatter containing `name` and `description`, followed by the skill body.

## Prompt & invocation

- When `Helyx.Tool.Skill` is registered, `Helyx.ModelContext.Builder` appends a bounded catalog of discovered skill names and descriptions to the system prompt.
- Users can invoke a skill directly with `/<name> [args]`; `ModelContext.user_text/2` expands it inline with the skill body.
- Models can load a skill on demand by calling the `skill` tool.
