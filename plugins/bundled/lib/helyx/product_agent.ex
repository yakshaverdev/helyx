defmodule Helyx.ProductAgent do
  @moduledoc """
  The default agent of a product (ADR 0015, §1 and §8): the agent that
  changes the product repo when its developer asks.

  `mode/1` returns its mode: a named list of plugins and the options of its
  model context. A mode is data that a product passes to `Helyx.Core`, not
  an interface. The product picks bundled plugins by short name
  (`plugin_names/0`), and the mode maps each name to its plugin modules.

  The product manifest, `#{".helyx/product.json"}` in the product repo,
  records the name, the platforms, and the picked plugins of the product,
  and the version of the bare layer. `helyx new` writes it
  (`Helyx.Product.Scaffold`), and `Helyx.ModelContext.ProductAgent` reads
  it on each build (`read_manifest/1`).
  """

  @manifest ".helyx/product.json"
  @platforms ["server", "desktop", "mobile"]

  @domain_base_plugins [
    Helyx.Compaction.Summary,
    Helyx.Tool.Question,
    Helyx.Tool.Todo
  ]

  @developer_tools [
    Helyx.Tool.Read,
    Helyx.Tool.Grep,
    Helyx.Tool.Find,
    Helyx.Tool.Bash,
    Helyx.Tool.Edit,
    Helyx.Tool.Write
  ]

  @base_plugins [
    Helyx.ModelContext.ProductAgent,
    Helyx.Compaction.Summary,
    Helyx.Tool.Read,
    Helyx.Tool.Grep,
    Helyx.Tool.Find,
    Helyx.Tool.Bash,
    Helyx.Tool.Edit,
    Helyx.Tool.Write,
    Helyx.Tool.Question,
    Helyx.Tool.Todo
  ]

  # Each short name maps to the Core plugins that it adds. A name with no
  # module is a library that the product calls from its own code.
  @catalog %{
    "memory" => [Helyx.Memory.Markdown],
    "skills" => [Helyx.Tool.Skill],
    "push" => [Helyx.Hook.Notify],
    "voice" => [],
    "web_fetch" => [Helyx.Tool.WebFetch],
    "mcp" => [Helyx.Tool.MCP, Helyx.Tool.ToolSearch],
    "subagents" => [Helyx.Tool.Agent],
    "checkpoint" => [Helyx.Hook.Checkpoint]
  }

  @max_names 32
  @max_name_bytes 64

  @typedoc "A named mode: its plugins and the options of its model context."
  @type mode :: %{
          name: String.t(),
          plugins: [module()],
          model_context: module() | nil,
          model_context_opts: keyword()
        }

  @typedoc "The decoded product manifest."
  @type manifest :: %{
          name: String.t(),
          platforms: [String.t()],
          plugins: [String.t()],
          helyx_version: String.t() | nil
        }

  @doc "The path of the product manifest, relative to the product root."
  @spec manifest_path() :: String.t()
  def manifest_path, do: @manifest

  @doc "The platforms a product can opt into."
  @spec platforms() :: [String.t()]
  def platforms, do: @platforms

  @doc "The short names of the bundled plugins a product can pick, sorted."
  @spec plugin_names() :: [String.t()]
  def plugin_names, do: @catalog |> Map.keys() |> Enum.sort()

  @doc "The base plugins of an ordinary domain product Core, without developer tools."
  @spec domain_base_plugins() :: [module()]
  def domain_base_plugins, do: @domain_base_plugins

  @doc "The developer and repair tools excluded from ordinary domain product Cores."
  @spec developer_tools() :: [module()]
  def developer_tools, do: @developer_tools

  @doc "The base plugins of the developer/repair product agent mode, before the picked ones."
  @spec base_plugins() :: [module()]
  def base_plugins, do: @base_plugins

  @doc """
  The ordinary domain mode of a product: picked bundled plugins without
  developer/repair shell or file-edit tools (`Bash`, `Edit`, `Write`, `Read`,
  `Grep`, `Find`). An unknown short name raises `ArgumentError`.
  """
  @spec domain_mode(keyword()) :: mode()
  def domain_mode(opts \\ []) do
    picked = pick_plugins(opts)

    %{
      name: "product_domain",
      plugins: Enum.uniq(@domain_base_plugins ++ picked),
      model_context: nil,
      model_context_opts: []
    }
  end

  @doc """
  The mode of the developer/repair product agent. `opts`: `:plugins`, the
  picked short names (default none), and `:root`, the product root that the
  model context reads the manifest from (default: the working directory of
  each session). An unknown short name raises `ArgumentError`: the product's
  own code names it.
  """
  @spec mode(keyword()) :: mode()
  def mode(opts \\ []) do
    picked = pick_plugins(opts)
    context_opts = if root = opts[:root], do: [product_root: Path.expand(root)], else: []

    %{
      name: "product_agent",
      plugins: Enum.uniq(@base_plugins ++ picked),
      model_context: Helyx.ModelContext.ProductAgent,
      model_context_opts: context_opts
    }
  end

  @doc """
  Repository edit-guard configuration for `Helyx.Hook.Approval` in a
  developer/repair composition rooted at `root`.
  """
  @spec approval_config(Path.t(), keyword()) :: keyword()
  def approval_config(root, opts \\ []) do
    [
      default: Keyword.get(opts, :default, :ask),
      repo_root: Path.expand(root),
      bash_outside_repo: Keyword.get(opts, :bash_outside_repo, :deny)
    ]
  end

  defp pick_plugins(opts) do
    Enum.flat_map(Keyword.get(opts, :plugins, []), fn name ->
      case Map.fetch(@catalog, name) do
        {:ok, modules} -> modules
        :error -> raise ArgumentError, "unknown plugin #{inspect(name)}"
      end
    end)
  end

  @doc """
  Reads and checks the manifest of the product at `root`. The file is user
  data, so a bad shape is `{:error, text}`.
  """
  @spec read_manifest(Path.t()) :: {:ok, manifest()} | {:error, String.t()}
  def read_manifest(root) do
    path = Path.join(root, @manifest)

    with {:ok, text} <- read(path),
         {:ok, data} <- decode(text, path) do
      check(data, path)
    end
  end

  @doc """
  The nearest folder at or above `dir` that holds a product manifest, or
  nil.
  """
  @spec find_root(Path.t()) :: Path.t() | nil
  def find_root(dir) do
    dir = Path.expand(dir)

    cond do
      File.regular?(Path.join(dir, @manifest)) -> dir
      Path.dirname(dir) == dir -> nil
      true -> find_root(Path.dirname(dir))
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, text} -> {:ok, text}
      {:error, reason} -> {:error, "cannot read #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp decode(text, path) do
    case Helyx.JSON.decode(text) do
      {:ok, %{} = data} -> {:ok, data}
      _ -> {:error, "#{path} is not a JSON object"}
    end
  end

  defp check(%{"name" => name, "platforms" => platforms, "plugins" => plugins} = data, path) do
    if name?(name) and names?(platforms) and names?(plugins) do
      {:ok,
       %{
         name: name,
         platforms: platforms,
         plugins: plugins,
         helyx_version: version(data["helyx"])
       }}
    else
      {:error, "#{path} has a bad name, platforms, or plugins"}
    end
  end

  defp check(_data, path), do: {:error, "#{path} needs name, platforms, and plugins"}

  defp version(%{"version" => version}) when is_binary(version), do: version
  defp version(_helyx), do: nil

  defp name?(name), do: is_binary(name) and byte_size(name) in 1..@max_name_bytes

  defp names?(names),
    do: is_list(names) and length(names) <= @max_names and Enum.all?(names, &name?/1)
end
