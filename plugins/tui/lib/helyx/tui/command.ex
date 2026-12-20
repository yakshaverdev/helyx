defmodule Helyx.TUI.Command do
  @moduledoc false

  alias Helyx.TUI.Link
  require Link

  @type name :: :model | :compact | :new | :resume | :help
  @type t :: {name(), String.t()} | {:usage, name()}

  @commands [
    model: "/model provider/model",
    compact: "/compact [instructions]",
    new: "/new",
    resume: "/resume",
    help: "/help"
  ]
  @names Enum.map_join(@commands, "|", fn {name, _usage} -> name end)
  @bare for {name, usage} <- @commands, usage == "/#{name}", do: name

  # Require a separator after the command name so unknown words like `/models` pass through (e.g. to skills).
  @spec parse(String.t()) :: t() | {:message, String.t()}
  def parse(text) do
    case Regex.run(~r/\A\s*\/(#{@names})([\s\p{C}]*)/u, text, return: :index) do
      nil ->
        {:message, text}

      [{0, head}, {at, len}, {_, separator}] ->
        name = String.to_existing_atom(binary_part(text, at, len))
        arg = String.trim(binary_part(text, head, byte_size(text) - head))

        cond do
          separator == 0 and head < byte_size(text) -> {:message, text}
          name in @bare and arg != "" -> {:usage, name}
          true -> {name, arg}
        end
    end
  end

  @spec run(t(), Link.t()) :: :ok | {:notice, String.t()}
  def run({:usage, name}, _session), do: {:notice, "usage: " <> usage(name)}
  def run({:model, ""}, session), do: run({:usage, :model}, session)
  def run({:model, ref}, session), do: answer(Link.set_model(session, ref))
  def run({:compact, text}, session), do: answer(Link.compact(session, text))

  defp answer(:ok), do: :ok
  defp answer({:error, reason}), do: {:notice, error(reason)}

  defp usage(name), do: Keyword.fetch!(@commands, name)

  @spec help([{String.t(), String.t()}]) :: String.t()
  def help(keys) do
    commands = Enum.map_join(@commands, ", ", fn {_name, usage} -> usage end)

    Enum.join(
      ["commands: " <> commands, "keys:" | for({key, text} <- keys, do: "#{key}: #{text}")],
      "\n"
    )
  end

  defp error({:unknown_provider, id}), do: "unknown provider: #{id}"
  defp error({:invalid_model_ref, _ref}), do: "invalid model ref: use provider/model"
  defp error(:turn_running), do: "not sent: a compaction already runs"
  defp error(:text_too_large), do: "not sent: over 4 MiB"
  defp error(:session_not_found), do: "the session ended"
  defp error(reason) when Link.wire_error?(reason), do: Link.error_text(reason)
end
