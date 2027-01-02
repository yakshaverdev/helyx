defmodule Helyx.Context do
  @moduledoc """
  What a provider sees on one call, structured from most stable to most volatile
  so prompt prefixes stay cacheable across turns and sessions:

    * `system` — ordered list of stable system instruction blocks (most static
      first, session-specific last). Direct HTTP providers join or emit these
      ahead of `messages`, placing explicit cache breakpoints between blocks
      when supported.
    * `messages` — append-only conversation history (plus any compaction summary
      or synthetic context messages inserted before kept turns).
    * `ephemeral` — ordered list of per-turn volatile reminders (runtime mode
      notices, live workspace state, etc.) that providers emit *after* the
      stable prefix without persisting them to the transcript or mutating
      `system`.
    * `tools` — tool specs available to run, ordered with fixed tools first,
      direct source tools next, and dynamically activated tools appended at the
      tail so activation does not shift the fixed tool prefix.
  """

  defstruct system: [], ephemeral: [], messages: [], tools: []

  @type t :: %__MODULE__{
          system: [String.t()],
          ephemeral: [String.t()],
          messages: [Helyx.Message.t()],
          tools: [Helyx.Tool.spec()]
        }

  @doc """
  Joins `context.system` blocks with blank lines, returning `nil` when empty.
  """
  @spec system_text(t()) :: String.t() | nil
  def system_text(%__MODULE__{system: []}), do: nil

  def system_text(%__MODULE__{system: blocks}) when is_list(blocks) do
    case Enum.reject(blocks, &(&1 == "")) do
      [] -> nil
      non_empty -> Enum.join(non_empty, "\n\n")
    end
  end

  @doc """
  Formats `context.ephemeral` entries inside `<system-reminder>` tags for
  delivery after the cached prefix, returning `nil` when empty.
  """
  @spec render_ephemeral(t() | [String.t()]) :: String.t() | nil
  def render_ephemeral(%__MODULE__{ephemeral: entries}), do: render_ephemeral(entries)
  def render_ephemeral([]), do: nil

  def render_ephemeral(entries) when is_list(entries) do
    case Enum.reject(entries, &(&1 == "")) do
      [] -> nil
      non_empty -> "<system-reminder>\n" <> Enum.join(non_empty, "\n\n") <> "\n</system-reminder>"
    end
  end
end
