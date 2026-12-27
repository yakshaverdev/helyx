defmodule Helyx.ModelContext.Default do
  @moduledoc """
  Builds the system prompt from the base prompt, optional docs map, session
  metadata, available skills, and project context files in order, re-reading
  files on each build.

  Set `:base_prompt` to replace the default assistant prompt. Pass
  `:docs_root` (with a regular `README.md`) and `:docs_map` (ordered
  `{topic, paths}` pairs) to include a docs index; `:docs_heading`,
  `:docs_root_label`, and `:docs_rule` customize that section. `user_text/2`
  expands `/skill` user commands and `opts[:summary]` carries loaded skills
  across compaction.
  """

  @behaviour Helyx.ModelContext

  alias Helyx.ModelContext.Builder

  @impl true
  def build(context, opts), do: Builder.build(context, opts)

  @impl true
  def user_text(text, opts), do: Builder.user_text(text, opts)
end
