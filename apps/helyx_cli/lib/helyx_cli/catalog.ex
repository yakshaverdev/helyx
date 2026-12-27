defmodule HelyxCLI.Catalog do
  @moduledoc """
  Single source of truth for supported platforms, starter bundled plugins,
  framework dependency requirements, and local provider auto-detection (#933).
  """

  @generator_version Mix.Project.config()[:version] || "0.1.0"
  @framework_requirement "~> 0.1.0"

  @supported_platforms ~w(server desktop mobile)
  @platform_aliases %{
    "server" => "server",
    "desktop" => "desktop",
    "macos" => "desktop",
    "linux" => "desktop",
    "windows" => "desktop",
    "mobile" => "mobile",
    "ios" => "mobile",
    "android" => "mobile"
  }

  @type plugin_entry :: %{
          id: String.t(),
          module: String.t(),
          description: String.t(),
          default: boolean()
        }

  @plugins [
    %{
      id: "read",
      module: "Helyx.Tool.Read",
      description: "Read files in the workspace",
      default: true
    },
    %{
      id: "write",
      module: "Helyx.Tool.Write",
      description: "Write files in the workspace",
      default: true
    },
    %{
      id: "edit",
      module: "Helyx.Tool.Edit",
      description: "Edit files cleanly by exact match",
      default: true
    },
    %{
      id: "find",
      module: "Helyx.Tool.Find",
      description: "Find files by glob pattern",
      default: true
    },
    %{
      id: "grep",
      module: "Helyx.Tool.Grep",
      description: "Search file contents",
      default: true
    },
    %{
      id: "bash",
      module: "Helyx.Tool.Bash",
      description: "Run shell commands",
      default: false
    },
    %{
      id: "todo",
      module: "Helyx.Tool.Todo",
      description: "Track structured task lists",
      default: true
    },
    %{
      id: "question",
      module: "Helyx.Tool.Question",
      description: "Ask the user clarifying questions",
      default: true
    },
    %{
      id: "schedule",
      module: "Helyx.Tool.Schedule",
      description: "Create and manage recurring schedules",
      default: true
    },
    %{
      id: "web_fetch",
      module: "Helyx.Tool.WebFetch",
      description: "Fetch web pages and APIs",
      default: false
    },
    %{
      id: "skills",
      module: "Helyx.Tool.Skill",
      description: "Load reusable markdown skills",
      default: false
    },
    %{
      id: "mcp",
      module: "Helyx.Tool.MCP",
      description: "Connect Model Context Protocol servers",
      default: false
    },
    %{
      id: "render_html",
      module: "Helyx.Tool.RenderHtml",
      description: "Render interactive HTML cards",
      default: false
    },
    %{
      id: "request_secret",
      module: "Helyx.Tool.RequestSecret",
      description: "Request secrets out-of-band without chat leaks",
      default: false
    },
    %{
      id: "memory",
      module: "Helyx.Tool.Read",
      description: "Workspace notes and persistent memory files",
      default: false
    },
    %{
      id: "approval",
      module: "Helyx.Hook.Approval",
      description: "Gate sensitive tool calls with user approval",
      default: false
    },
    %{
      id: "notify",
      module: "Helyx.Hook.Notify",
      description: "Push alerts when a turn asks or finishes",
      default: false
    },
    %{
      id: "path_boundary",
      module: "Helyx.Hook.PathBoundary",
      description: "Restrict file tools to allowed directories",
      default: false
    },
    %{
      id: "compaction",
      module: "Helyx.Compaction.Summary",
      description: "Summarize long sessions automatically",
      default: true
    }
  ]

  @doc "Version of the `helyx_cli` generator."
  @spec generator_version() :: String.t()
  def generator_version, do: @generator_version

  @doc "Default Hex requirement written for `:helyx` and `:helyx_plugins`."
  @spec framework_requirement() :: String.t()
  def framework_requirement, do: @framework_requirement

  @doc "Canonical platform names supported by `helyx new`."
  @spec supported_platforms() :: [String.t()]
  def supported_platforms, do: @supported_platforms

  @doc "Starter plugin catalog."
  @spec plugins() :: [plugin_entry()]
  def plugins, do: @plugins

  @doc "Supported starter plugin ids."
  @spec supported_plugins() :: [String.t()]
  def supported_plugins, do: Enum.map(@plugins, & &1.id)

  @doc "Default starter plugin ids used when `--plugins` is omitted."
  @spec default_plugins() :: [String.t()]
  def default_plugins, do: for(p <- @plugins, p.default, do: p.id)

  @doc "Resolves a list of platform names (accepting OS aliases like `macos`, `ios`, `android`). Always includes `server`."
  @spec parse_platforms([String.t()] | String.t()) :: {:ok, [String.t()]} | {:error, String.t()}
  def parse_platforms(raw) when is_binary(raw) do
    raw
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> parse_platforms()
  end

  def parse_platforms([]),
    do: {:error, "at least one platform is required (#{Enum.join(@supported_platforms, ", ")})"}

  def parse_platforms(list) when is_list(list) do
    with {:ok, mapped} <- map_platforms(list) do
      normalized =
        ["server" | mapped]
        |> Enum.uniq()
        |> Enum.sort_by(&Enum.find_index(@supported_platforms, fn p -> p == &1 end))

      {:ok, normalized}
    end
  end

  defp map_platforms(list) do
    list
    |> Enum.reduce_while({:ok, []}, &resolve_platform_item/2)
    |> case do
      {:ok, mapped} -> {:ok, Enum.reverse(mapped)}
      error -> error
    end
  end

  defp resolve_platform_item(item, {:ok, acc}) do
    case Map.fetch(@platform_aliases, String.downcase(String.trim(item))) do
      {:ok, canonical} ->
        {:cont, {:ok, [canonical | acc]}}

      :error ->
        {:halt,
         {:error,
          "unknown platform #{inspect(item)} (supported: #{Enum.join(@supported_platforms, ", ")})"}}
    end
  end

  @doc "Validates plugin ids against the catalog."
  @spec parse_plugins([String.t()] | String.t()) :: {:ok, [String.t()]} | {:error, String.t()}
  def parse_plugins(raw) when is_binary(raw) do
    raw
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> parse_plugins()
  end

  def parse_plugins([]), do: {:ok, []}

  def parse_plugins(list) when is_list(list) do
    known = MapSet.new(supported_plugins())

    case Enum.find(list, fn id -> not MapSet.member?(known, String.downcase(String.trim(id))) end) do
      nil ->
        {:ok, list |> Enum.map(&String.downcase(String.trim(&1))) |> Enum.uniq()}

      bad ->
        {:error,
         "unknown plugin #{inspect(bad)} (supported: #{Enum.join(supported_plugins(), ", ")})"}
    end
  end

  @doc "Returns the unique Elixir module names for the given plugin ids."
  @spec plugin_modules([String.t()]) :: [String.t()]
  def plugin_modules(ids) do
    by_id = Map.new(@plugins, &{&1.id, &1.module})

    ids
    |> Enum.flat_map(fn id ->
      case Map.fetch(by_id, id) do
        {:ok, mod} -> [mod]
        :error -> []
      end
    end)
    |> Enum.uniq()
  end

  @doc """
  Detects an available local LLM provider CLI or API key so `helyx new` can
  report what Inky will use on first launch. Returns `nil` when none is found.
  """
  @spec detect_provider(keyword()) ::
          %{label: String.t(), model: String.t(), provider_module: String.t()} | nil
  def detect_provider(opts \\ []) do
    find_exe = Keyword.get(opts, :find_executable, &System.find_executable/1)
    get_env = Keyword.get(opts, :get_env, &System.get_env/1)

    cond do
      is_binary(find_exe.("claude")) ->
        %{
          label: "Claude Code",
          model: "claude-code/sonnet",
          provider_module: "Helyx.Provider.ClaudeCode"
        }

      is_binary(find_exe.("codex")) ->
        %{label: "Codex", model: "codex/gpt-5.4", provider_module: "Helyx.Provider.Codex"}

      present?(get_env.("OPENAI_API_KEY")) ->
        %{label: "OpenAI API", model: "openai/gpt-5.1", provider_module: "Helyx.Provider.OpenAI"}

      true ->
        nil
    end
  end

  defp present?(val) when is_binary(val), do: String.trim(val) != ""
  defp present?(_), do: false
end
