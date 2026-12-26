defmodule Helyx.ModelContext.Default do
  @moduledoc """
  Builds the base prompt, optional docs, session, skills, and context files
  in that order. Each build reads the files again.

  Set `:base_prompt` to replace the assistant prompt. To include docs, pass
  `:docs_root` with a regular README.md and `:docs_map` with ordered
  `{topic, paths}` pairs. The options `:docs_heading`, `:docs_root_label`,
  and `:docs_rule` customize the section.

  The skills section and the skills carried after a summary
  (`opts[:summary]`): `docs/features/skills.md`. The context files and
  their caps: `docs/features/context-files.md`. `user_text/2` expands the
  user command of a skill: `docs/features/skills.md`.
  """

  @behaviour Helyx.ModelContext

  alias Helyx.ModelContext.Builder

  @impl true
  def build(context, opts), do: Builder.build(context, opts)

  @impl true
  def user_text(text, opts), do: Builder.user_text(text, opts)
end
