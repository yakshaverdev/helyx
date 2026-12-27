defmodule HelyxCLI.Wizard do
  @moduledoc """
  Three-step interactive wizard for `helyx new` (#933):
  1. App name (skipped if supplied as a positional argument)
  2. Platforms (`desktop,mobile` default)
  3. Optional one-sentence intent (Enter to skip)

  Auto-detects local provider login/API key and reports what Inky will use
  without ever blocking generation when no provider is configured.
  """

  alias HelyxCLI.Catalog

  @type prompt_result ::
          {:ok, %{name: String.t(), platforms: [String.t()], intent: String.t()}}
          | {:error, String.t()}

  @doc "Runs the 3-step prompt using injectable `:read` and `:write` IO callbacks."
  @spec collect(String.t() | nil, keyword()) :: prompt_result()
  def collect(given_name, opts \\ []) do
    read = Keyword.get(opts, :read, &default_read/1)
    write = Keyword.get(opts, :write, &IO.puts/1)
    given_platforms = Keyword.get(opts, :platforms)
    given_intent = Keyword.get(opts, :intent)

    with {:ok, name} <- ask_name(given_name, read),
         {:ok, platforms} <- ask_platforms(given_platforms, read),
         {:ok, intent} <- ask_intent(given_intent, read) do
      report_provider(opts, write)
      {:ok, %{name: name, platforms: platforms, intent: intent}}
    end
  end

  defp ask_name(name, _read) when is_binary(name) and name != "", do: {:ok, name}

  defp ask_name(_nil, read) do
    case read.("1. What is your app called? (e.g. fieldnotes): ") do
      :eof -> {:error, "aborted: no app name provided"}
      raw -> {:ok, String.trim(raw)}
    end
  end

  defp ask_platforms(platforms, _read) when is_binary(platforms) and platforms != "" do
    Catalog.parse_platforms(platforms)
  end

  defp ask_platforms(_nil, read) do
    case read.(
           "2. Where will you use it? [desktop,mobile | desktop | mobile | server] (default: desktop,mobile): "
         ) do
      :eof ->
        {:ok, Catalog.supported_platforms()}

      raw ->
        trimmed = String.trim(raw)

        if trimmed == "",
          do: {:ok, Catalog.supported_platforms()},
          else: Catalog.parse_platforms(trimmed)
    end
  end

  defp ask_intent(intent, _read) when is_binary(intent), do: {:ok, String.trim(intent)}

  defp ask_intent(_nil, read) do
    case read.("3. What is it for? (optional, one sentence — press Enter to skip): ") do
      :eof -> {:ok, ""}
      raw -> {:ok, String.trim(raw)}
    end
  end

  defp report_provider(opts, write) do
    case Catalog.detect_provider(opts) do
      %{label: label} ->
        write.("Provider: Inky will use #{label} on this machine.")

      nil ->
        write.(
          "Provider: none detected yet (using fake/echo until you sign into a CLI provider or set an API key)."
        )
    end
  end

  defp default_read(prompt) do
    case IO.gets(prompt) do
      :eof -> :eof
      {:error, _} -> :eof
      line -> line
    end
  end
end
