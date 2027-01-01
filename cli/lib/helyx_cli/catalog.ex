defmodule HelyxCLI.Catalog do
  @moduledoc """
  Single source of truth for supported platforms, starter bundled plugins,
  framework dependency requirements, and local provider auto-detection.
  """

  @generator_version Mix.Project.config()[:version] || "0.1.0"
  @github_repo "yakshaverdev/helyx"
  @default_branch "master"
  @erlang_version "28.5.0.6"
  @elixir_version "1.20.5-otp-28"

  @ui_catalog_path Path.expand("../../priv/ui/catalog.json", __DIR__)
  @external_resource @ui_catalog_path
  @ui_catalog @ui_catalog_path |> File.read!() |> JSON.decode!()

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
          modules: [String.t()],
          description: String.t(),
          default: boolean()
        }

  @plugins [
    %{
      id: "read",
      modules: ["Helyx.Tool.Read"],
      description: "Read files in the workspace",
      default: true
    },
    %{
      id: "write",
      modules: ["Helyx.Tool.Write"],
      description: "Write files in the workspace",
      default: true
    },
    %{
      id: "edit",
      modules: ["Helyx.Tool.Edit"],
      description: "Edit files cleanly by exact match",
      default: true
    },
    %{
      id: "find",
      modules: ["Helyx.Tool.Find"],
      description: "Find files by glob pattern",
      default: true
    },
    %{
      id: "grep",
      modules: ["Helyx.Tool.Grep"],
      description: "Search file contents",
      default: true
    },
    %{
      id: "bash",
      modules: ["Helyx.Tool.Bash"],
      description: "Run shell commands",
      default: false
    },
    %{
      id: "todo",
      modules: ["Helyx.Tool.Todo"],
      description: "Track structured task lists",
      default: true
    },
    %{
      id: "question",
      modules: ["Helyx.Tool.Question"],
      description: "Ask the user clarifying questions",
      default: true
    },
    %{
      id: "schedule",
      modules: ["Helyx.Tool.Schedule", "Helyx.Tool.ScheduleList", "Helyx.Tool.ScheduleDelete"],
      description: "Create and manage recurring schedules",
      default: true
    },
    %{
      id: "web_fetch",
      modules: ["Helyx.Tool.WebFetch"],
      description: "Fetch web pages and APIs",
      default: false
    },
    %{
      id: "skills",
      modules: ["Helyx.Tool.Skill"],
      description: "Load reusable markdown skills",
      default: false
    },
    %{
      id: "mcp",
      modules: ["Helyx.Tool.MCP", "Helyx.Tool.ToolSearch"],
      description: "Connect Model Context Protocol servers with deferred tool search",
      default: false
    },
    %{
      id: "render_html",
      modules: ["Helyx.Tool.RenderHTML"],
      description: "Render interactive HTML cards",
      default: false
    },
    %{
      id: "request_secret",
      modules: ["Helyx.Tool.RequestSecret"],
      description: "Request secrets out-of-band without chat leaks",
      default: false
    },
    %{
      id: "approval",
      modules: ["Helyx.Hook.Approval"],
      description: "Gate sensitive tool calls with user approval",
      default: false
    },
    %{
      id: "notify",
      modules: ["Helyx.Hook.Notify"],
      description: "Push alerts when a turn asks or finishes",
      default: false
    },
    %{
      id: "path_boundary",
      modules: ["Helyx.Hook.PathBoundary"],
      description: "Restrict file tools to allowed directories",
      default: true
    },
    %{
      id: "product_db",
      modules: ["Helyx.Tool.DataQuery", "Helyx.Tool.DataWrite"],
      description: "Query and mutate product SQLite data with snapshots and live UI refresh",
      default: true
    },
    %{
      id: "compaction",
      modules: ["Helyx.Compaction.Summary"],
      description: "Summarize long sessions automatically",
      default: true
    }
  ]

  @doc "Version of the `helyx_cli` generator."
  @spec generator_version() :: String.t()
  def generator_version, do: @generator_version

  @doc "Default GitHub repository (`owner/repo`) used for framework dependencies."
  @spec github_repo() :: String.t()
  def github_repo, do: @github_repo

  @doc "Default Git branch used when no `--helyx-ref` or `--helyx-path` is specified."
  @spec default_branch() :: String.t()
  def default_branch, do: @default_branch

  @doc "Pinned Erlang/OTP version written to generated `.tool-versions`."
  @spec erlang_version() :: String.t()
  def erlang_version, do: @erlang_version

  @doc "Pinned Elixir version written to generated `.tool-versions`."
  @spec elixir_version() :: String.t()
  def elixir_version, do: @elixir_version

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

  @doc "Machine-readable `Helyx.UI` catalog (node types, chat blocks, fields, actions, tones, icons, and bounds)."
  @spec ui_catalog() :: map()
  def ui_catalog, do: @ui_catalog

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
    by_id = Map.new(@plugins, &{&1.id, &1.modules})

    ids
    |> Enum.flat_map(fn id -> Map.get(by_id, id, []) end)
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
