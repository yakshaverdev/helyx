defmodule CodingAgent.ModelContext do
  @moduledoc """
  Adds the coding prompt and the Helyx documentation map to the default context.
  Tests can override the source checkout with `:docs_root`.
  """

  @behaviour Helyx.ModelContext

  @base_prompt "You are a coding agent. You work in the user's repository with the tools provided."

  @impl true
  def build(context, opts) do
    coding_opts =
      Keyword.put(Helyx.ModelContext.HelyxDocs.opts(opts), :base_prompt, @base_prompt)

    Helyx.ModelContext.Default.build(context, Keyword.merge(opts, coding_opts))
  end

  @impl true
  defdelegate user_text(text, opts), to: Helyx.ModelContext.Default
end
