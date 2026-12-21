defmodule Helyx.Product.Scaffold do
  @moduledoc """
  Generates a product repo for `helyx new` (ADR 0015, §2, §3, §8).

  The repo owns its generated code, as with Create React App: the
  composition root, the OTP application, a starter tool, a smoke test, and,
  for each picked client platform, a typed Quiet Board contribution. The
  bare layer stays a versioned dependency (`:helyx` and `:helyx_plugins`),
  never copied source. `.helyx/product.json` records the name, the
  platforms, the plugins, and the bare layer version, for
  `Helyx.ModelContext.ProductAgent`.
  """

  alias Helyx.ProductAgent

  @name_pattern ~r/^[a-z][a-z0-9_]{0,62}$/
  # Names that would clash with the bare layer or with an OTP or Elixir app.
  @reserved ~w(helyx helyx_plugins elixir kernel stdlib logger mix ex_unit eex iex compiler crypto ssl inets public_key test)
  @default_hex "~> 0.1"

  @type helyx_dep :: {:path, Path.t()} | {:hex, String.t()}

  @doc """
  Writes a product repo into `target_dir`, which must not exist or be an
  empty folder. Returns the relative paths of the written files, sorted.

  Options: `:name` (required, `^[a-z][a-z0-9_]{0,62}$`, an OTP app name),
  `:platforms` (a subset of #{inspect(ProductAgent.platforms())}, default
  all), `:plugins` (short names of `Helyx.ProductAgent.plugin_names/0`,
  default none), and `:helyx_dep` (`{:path, absolute_path}` of a Helyx
  checkout, or `{:hex, requirement}`, default `{:hex, "#{@default_hex}"}`).
  Bad input is `{:error, text}`, before any file is written.
  """
  @spec generate(Path.t(), keyword()) :: {:ok, [String.t()]} | {:error, String.t()}
  def generate(target_dir, opts) do
    target = Path.expand(target_dir)

    with {:ok, name} <- name(opts[:name]),
         {:ok, platforms} <- platforms(Keyword.get(opts, :platforms, ProductAgent.platforms())),
         {:ok, plugins} <- plugins(Keyword.get(opts, :plugins, [])),
         {:ok, dep} <- helyx_dep(Keyword.get(opts, :helyx_dep, {:hex, @default_hex})),
         :ok <- empty_target(target) do
      files = files(%{name: name, platforms: platforms, plugins: plugins, dep: dep})
      write(target, files)
    end
  end

  @doc "Checks a product name, as `generate/2` does."
  @spec name(term()) :: {:ok, String.t()} | {:error, String.t()}
  def name(name) when is_binary(name) do
    cond do
      not Regex.match?(@name_pattern, name) ->
        {:error,
         "the name #{inspect(name)} is not a valid app name: " <>
           "a lowercase letter, then up to 62 of a-z, 0-9, and _"}

      name in @reserved ->
        {:error, "the name #{inspect(name)} is taken by Helyx, Elixir, or OTP"}

      true ->
        {:ok, name}
    end
  end

  def name(nil), do: {:error, "a product needs a name"}
  def name(name), do: {:error, "the name must be a string, got: #{inspect(name)}"}

  defp platforms(list) when is_list(list) and list != [] do
    case Enum.reject(list, &(&1 in ProductAgent.platforms())) do
      [] ->
        {:ok, Enum.filter(ProductAgent.platforms(), &(&1 in list))}

      bad ->
        {:error,
         "unknown platform #{names(bad)}; the platforms are #{names(ProductAgent.platforms())}"}
    end
  end

  defp platforms(_list),
    do: {:error, "pick at least one platform of #{names(ProductAgent.platforms())}"}

  defp plugins(list) when is_list(list) do
    case Enum.reject(list, &(&1 in ProductAgent.plugin_names())) do
      [] ->
        {:ok, Enum.uniq(list)}

      bad ->
        {:error,
         "unknown plugin #{names(bad)}; the plugins are #{names(ProductAgent.plugin_names())}"}
    end
  end

  defp plugins(list), do: {:error, "the plugins must be a list, got: #{inspect(list)}"}

  defp names(list), do: Enum.map_join(list, ", ", &inspect/1)

  defp helyx_dep({:path, path} = dep) when is_binary(path) do
    if Path.type(path) == :absolute,
      do: {:ok, dep},
      else: {:error, "the Helyx path must be absolute, got: #{inspect(path)}"}
  end

  defp helyx_dep({:hex, requirement} = dep) when is_binary(requirement) do
    case Version.parse_requirement(requirement) do
      {:ok, _} -> {:ok, dep}
      :error -> {:error, "not a version requirement: #{inspect(requirement)}"}
    end
  end

  defp helyx_dep(dep), do: {:error, "bad Helyx dependency: #{inspect(dep)}"}

  defp empty_target(target) do
    case File.ls(target) do
      {:ok, []} -> :ok
      {:ok, _entries} -> {:error, "#{inspect(target)} is not empty"}
      {:error, :enoent} -> :ok
      {:error, :enotdir} -> {:error, "#{inspect(target)} is a file"}
      {:error, reason} -> {:error, "cannot use #{inspect(target)}: #{:file.format_error(reason)}"}
    end
  end

  defp write(target, files) do
    Enum.reduce_while(files, {:ok, []}, fn {path, content}, {:ok, written} ->
      full = Path.join(target, path)

      with :ok <- File.mkdir_p(Path.dirname(full)),
           :ok <- File.write(full, content) do
        {:cont, {:ok, [path | written]}}
      else
        {:error, reason} ->
          {:halt, {:error, "cannot write #{inspect(full)}: #{:file.format_error(reason)}"}}
      end
    end)
    |> case do
      {:ok, written} -> {:ok, Enum.sort(written)}
      error -> error
    end
  end

  defp files(p) do
    app = p.name
    mod = Macro.camelize(app)
    p = Map.merge(p, %{mod: mod, title: title(app)})

    elixir = [
      {"mix.exs", mix_exs(p)},
      {".formatter.exs", formatter()},
      {"config/config.exs", config(p)},
      {"lib/#{app}.ex", root_module(p)},
      {"lib/#{app}/application.ex", application(p)},
      {"lib/#{app}/plugin.ex", plugin(p)},
      {"test/test_helper.exs", "ExUnit.start()\n"},
      {"test/#{app}_test.exs", smoke_test(p)}
    ]

    other =
      [
        {"README.md", readme(p)},
        {".gitignore", gitignore()},
        {ProductAgent.manifest_path(), manifest(p)}
      ] ++
        if("desktop" in p.platforms, do: [{"ui/desktop/product.ts", desktop(p)}], else: []) ++
        if "mobile" in p.platforms, do: [{"ui/mobile/product.ts", mobile(p)}], else: []

    Enum.map(elixir, fn {path, code} -> {path, format(code)} end) ++ other
  end

  defp format(code), do: IO.iodata_to_binary([Code.format_string!(code), "\n"])

  defp title(app),
    do: app |> String.split("_", trim: true) |> Enum.map_join(" ", &String.capitalize/1)

  defp deps({:path, path}),
    do: """
    {:helyx, path: #{inspect(path)}},
    {:helyx_plugins, path: #{inspect(Path.join(path, "plugins/bundled"))}}
    """

  defp deps({:hex, requirement}),
    do: """
    {:helyx, #{inspect(requirement)}},
    {:helyx_plugins, #{inspect(requirement)}}
    """

  defp mix_exs(p) do
    """
    defmodule #{p.mod}.MixProject do
      use Mix.Project

      def project do
        [
          app: :#{p.name},
          version: "0.1.0",
          elixir: "~> 1.19",
          start_permanent: Mix.env() == :prod,
          deps: deps()
        ]
      end

      def application do
        [extra_applications: [:logger], mod: {#{p.mod}.Application, []}]
      end

      # The bare layer: versioned Helyx dependencies, never source in this repo.
      defp deps do
        [
          #{deps(p.dep)}
        ]
      end
    end
    """
  end

  defp formatter do
    """
    [inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"]]
    """
  end

  defp config(p) do
    """
    import Config

    # Repository edit guard for the developer/repair composition (Helyx.Hook.Approval).
    config :helyx_plugins, :approval_hook,
      default: :ask,
      repo_root: Path.expand("..", __DIR__),
      bash_outside_repo: :deny

    # The model providers of the product. Tests run with the scripted fake and
    # disable the safe-mode marker file so `mix test` never collides with a live server.
    if config_env() == :test do
      config :#{p.name},
        providers: [Helyx.Provider.Fake],
        safe_mode_file: nil
    end
    """
  end

  defp root_module(p) do
    """
    defmodule #{p.mod} do
      @moduledoc \"\"\"
      The composition root of #{p.title}: separates the ordinary domain Core
      from the developer/repair composition and governs bare safe-mode startup.
      \"\"\"

      @root Path.expand("..", __DIR__)
      @plugins #{inspect(p.plugins)}

      @doc "The product repo root."
      @spec root() :: Path.t()
      def root, do: @root

      @doc "The path of the durable safe-mode marker file, or `nil` when disabled."
      @spec safe_mode_file() :: Path.t() | nil
      def safe_mode_file do
        Application.get_env(:#{p.name}, :safe_mode_file, Path.join(@root, ".helyx/safe_mode"))
      end

      @doc "Whether the product starts in bare safe mode (no product plugins or children)."
      @spec safe_mode?() :: boolean()
      def safe_mode? do
        file = safe_mode_file()

        Application.get_env(:#{p.name}, :safe_mode, false) == true or
          (is_binary(file) and file != "" and File.exists?(file))
      end

      @doc "The port of the domain WebSocket listener, or `nil` if not running."
      @spec port() :: :inet.port_number() | nil
      def port, do: listener_port(#{p.mod}.DomainSupervisor, Helyx.Transport.WebSocket)

      @doc "The port of the repair WebSocket listener, or `nil` if repair mode is not running."
      @spec repair_port() :: :inet.port_number() | nil
      def repair_port, do: listener_port(#{p.mod}.RepairSupervisor, #{p.mod}.RepairWebSocket)

      @doc "The ordinary domain mode: picked plugins without developer/repair tools."
      @spec domain_mode() :: Helyx.ProductAgent.mode()
      def domain_mode, do: Helyx.ProductAgent.domain_mode(plugins: @plugins)

      @doc "The developer/repair mode: product-agent context and repository tools."
      @spec mode() :: Helyx.ProductAgent.mode()
      def mode, do: Helyx.ProductAgent.mode(plugins: @plugins, root: @root)

      @doc "The repository edit-guard config for `Helyx.Hook.Approval` in repair sessions."
      @spec approval_config() :: keyword()
      def approval_config, do: Helyx.ProductAgent.approval_config(@root)

      @doc "The model providers."
      @spec providers() :: [module()]
      def providers do
        Application.get_env(:#{p.name}, :providers, [
          Helyx.Provider.ClaudeCode,
          Helyx.Provider.Codex,
          Helyx.Provider.OpenAI
        ])
      end

      @doc "The bare domain plugins before product additions or ejected replacements."
      @spec base_plugins() :: [module()]
      def base_plugins, do: Enum.uniq(providers() ++ domain_mode().plugins ++ [Helyx.Hook.Approval])

      @doc "The product's own plugins, omitted on bare start and disabled in safe mode."
      @spec product_plugins() :: [module()]
      def product_plugins, do: [#{p.mod}.Plugin]

      @doc "Compiled ejected `{original, replacement}` pairs active in the domain Core."
      @spec plugin_replacements() :: [{module(), module()}]
      def plugin_replacements, do: Helyx.Eject.replacements(@root, base_plugins())

      @doc \"\"\"
      The plugins of the ordinary domain Core. Developer tools (`Bash`, `Edit`,
      `Write`, `Read`) are excluded; in safe mode, product plugins are omitted too.
      Compiled ejected replacements recorded in `.helyx/ejected.json` replace
      only matching base plugins for non-repair runs.
      \"\"\"
      @spec plugins(boolean()) :: [module()]
      def plugins(safe_mode? \\\\ safe_mode?()) do
        base = base_plugins()

        if safe_mode? do
          base
        else
          Enum.uniq(Helyx.Eject.select(@root, base) ++ product_plugins())
        end
      end

      @doc \"\"\"
      The plugins of the separate developer/repair Core: independent of product
      plugins so repair chat stays available in safe mode.
      \"\"\"
      @spec repair_plugins() :: [module()]
      def repair_plugins do
        Enum.uniq(providers() ++ mode().plugins ++ [Helyx.Hook.Approval])
      end

      @doc "The options of the ordinary domain `Helyx.Core`."
      @spec core_opts([module()]) :: keyword()
      def core_opts(plugins \\\\ plugins()) do
        dir = Application.get_env(:#{p.name}, :data_dir, Path.join(@root, ".helyx/data"))
        [name: #{p.mod}.Core, plugins: plugins, sessions_dir: dir]
      end

      @doc "The options of the separate developer/repair `Helyx.Core`."
      @spec repair_core_opts() :: keyword()
      def repair_core_opts do
        dir = Application.get_env(:#{p.name}, :repair_data_dir, Path.join(@root, ".helyx/repair"))
        [name: #{p.mod}.RepairCore, plugins: repair_plugins(), sessions_dir: dir]
      end

      defp listener_port(supervisor, child_id) do
        with pid when is_pid(pid) <- Process.whereis(supervisor),
             {^child_id, listener, _, _} when is_pid(listener) <-
               List.keyfind(Supervisor.which_children(pid), child_id, 0) do
          Helyx.Transport.WebSocket.port(listener)
        else
          _other -> nil
        end
      end
    end
    """
  end

  defp application(p) do
    """
    defmodule #{p.mod}.Application do
      @moduledoc false
      use Application

      @impl true
      def start(_type, _args) do
        token =
          Application.get_env(:#{p.name}, :server_token) ||
            Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

        repair_token =
          Application.get_env(:#{p.name}, :repair_token) ||
            Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

        repair_subtree =
          if Application.get_env(:#{p.name}, :repair, false) do
            ensure_approval_guard()
            ensure_product_tool()

            repair_children = [
              {Helyx.Core, #{p.mod}.repair_core_opts()},
              {Helyx.Hub, name: #{p.mod}.RepairHub, core: #{p.mod}.RepairCore, default_owner: "owner", server_token: fn -> repair_token end},
              %{id: #{p.mod}.RepairWebSocket, start: {__MODULE__, :listen_repair, []}}
            ]

            [
              %{
                id: #{p.mod}.RepairSupervisor,
                type: :supervisor,
                start: {Supervisor, :start_link, [repair_children, [strategy: :rest_for_one, name: #{p.mod}.RepairSupervisor]]}
              }
            ]
          else
            []
          end

        domain_children = [
          %{id: #{p.mod}.Core, type: :supervisor, start: {__MODULE__, :start_domain_core, []}},
          {Helyx.Hub, name: #{p.mod}.Hub, core: #{p.mod}.Core, default_owner: "owner", server_token: fn -> token end},
          %{id: Helyx.Transport.WebSocket, start: {__MODULE__, :listen, []}},
          %{id: #{p.mod}.ProductSupervisor, start: {__MODULE__, :start_product_supervisor, []}}
        ]

        domain_subtree = %{
          id: #{p.mod}.DomainSupervisor,
          type: :supervisor,
          start: {Supervisor, :start_link, [domain_children, [strategy: :rest_for_one, name: #{p.mod}.DomainSupervisor]]}
        }

        # Top-level :one_for_one isolates the repair and domain subtrees so a
        # domain Core failure or product crash never interrupts repair chat.
        Supervisor.start_link(repair_subtree ++ [domain_subtree], strategy: :one_for_one, name: #{p.mod}.Supervisor)
      end

      @doc false
      def start_domain_core do
        base = #{p.mod}.base_plugins()

        if #{p.mod}.safe_mode?() do
          Application.delete_env(:#{p.name}, :boot_safe_mode)
          Helyx.Core.start_link(#{p.mod}.core_opts(base))
        else
          candidate = #{p.mod}.plugins(false)

          case start_candidate_core(candidate) do
            {:ok, pid} ->
              Application.delete_env(:#{p.name}, :boot_safe_mode)
              {:ok, pid}

            {:error, reason} ->
              if already_started_error?(reason) do
                {:error, reason}
              else
                with {:ok, pid} <- Helyx.Core.start_link(#{p.mod}.core_opts(base)) do
                  Application.put_env(:#{p.name}, :boot_safe_mode, true)

                  Helyx.ProductSupervisor.record_safe_mode(
                    #{p.mod}.safe_mode_file(),
                    "boot_plugins_invalid: \#{Helyx.ProductSupervisor.format_error(reason)}"
                  )

                  {:ok, pid}
                end
              end
          end
        end
      end

      @doc false
      def start_product_supervisor do
        boot_safe? = Application.get_env(:#{p.name}, :boot_safe_mode, false) == true
        Application.delete_env(:#{p.name}, :boot_safe_mode)

        Helyx.ProductSupervisor.start_link(
          name: #{p.mod}.ProductSupervisor,
          core: #{p.mod}.Core,
          product_plugins: #{p.mod}.product_plugins(),
          plugin_replacements: #{p.mod}.plugin_replacements(),
          namespace: #{p.mod},
          children: fn -> #{p.mod}.Plugin.children() end,
          safe_mode: Application.get_env(:#{p.name}, :safe_mode, false) == true or boot_safe?,
          state_file: #{p.mod}.safe_mode_file()
        )
      end

      @doc false
      def listen do
        Helyx.Transport.WebSocket.start_link(
          core: #{p.mod}.Core, authority: Helyx.Hub.authority(#{p.mod}.Hub),
          ip: {127, 0, 0, 1}, port: Application.get_env(:#{p.name}, :port, 0)
        )
      end

      @doc false
      def listen_repair do
        Helyx.Transport.WebSocket.start_link(
          core: #{p.mod}.RepairCore, authority: Helyx.Hub.authority(#{p.mod}.RepairHub),
          ip: {127, 0, 0, 1}, port: Application.get_env(:#{p.name}, :repair_port, 0)
        )
      end

      defp start_candidate_core(candidate) do
        with :ok <- Helyx.ProductSupervisor.validate_plugins(candidate) do
          Helyx.Core.start_link(#{p.mod}.core_opts(candidate))
        end
      end

      defp already_started_error?({:already_started, _pid}), do: true

      defp already_started_error?({:shutdown, {:failed_to_start_child, _id, reason}}),
        do: already_started_error?(reason)

      defp already_started_error?(_other), do: false

      defp ensure_approval_guard do
        current = Application.get_env(:helyx_plugins, :approval_hook)

        if not Keyword.keyword?(current) or not Keyword.has_key?(current, :repo_root) do
          Application.put_env(:helyx_plugins, :approval_hook, #{p.mod}.approval_config())
        end
      end

      defp ensure_product_tool do
        current = Application.get_env(:helyx_plugins, :product_tool)

        if not Keyword.keyword?(current) or not Keyword.has_key?(current, :supervisor) do
          Application.put_env(:helyx_plugins, :product_tool,
            supervisor: #{p.mod}.ProductSupervisor,
            root: #{p.mod}.root()
          )
        end
      end
    end
    """
  end

  defp plugin(p) do
    """
    defmodule #{p.mod}.Plugin do
      @moduledoc \"\"\"
      A starter tool of #{p.title}: the agent can call `greet`. Replace it
      with the domain behavior of the product, and add the processes of the
      product to `children/0`.
      \"\"\"

      @behaviour Helyx.Tool

      @impl true
      def name, do: "greet"

      @impl true
      def description, do: "Greets a person by name, from #{p.title}."

      @impl true
      def parameters do
        %{
          "type" => "object",
          "properties" => %{"name" => %{"type" => "string", "description" => "Who to greet"}},
          "required" => ["name"]
        }
      end

      @impl true
      def run(%{"name" => name}, _cwd) when is_binary(name),
        do: {:ok, "Hello, \#{name}, from #{p.title}."}

      def run(_arguments, _cwd), do: {:error, "name must be a string"}

      @doc "The child specs of the product supervisor."
      @spec children() :: [Supervisor.child_spec()]
      def children, do: []
    end
    """
  end

  defp smoke_test(p) do
    """
    defmodule #{p.mod}Test do
      use ExUnit.Case, async: true

      test "the bare Core and the product supervisor run" do
        assert is_pid(Process.whereis(#{p.mod}.Core))
        assert is_pid(Process.whereis(#{p.mod}.ProductSupervisor))
      end

      test "the ordinary Core omits developer tools and the repair composition configures the edit guard" do
        domain_plugins = #{p.mod}.plugins()
        assert #{p.mod}.Plugin in domain_plugins

        for tool <- Helyx.ProductAgent.developer_tools() do
          refute tool in domain_plugins
        end

        mode = #{p.mod}.mode()
        assert mode.model_context == Helyx.ModelContext.ProductAgent
        assert Enum.all?(mode.plugins, &(&1 in #{p.mod}.repair_plugins()))
        refute #{p.mod}.Plugin in #{p.mod}.repair_plugins()

        approval = #{p.mod}.approval_config()
        assert approval[:repo_root] == #{p.mod}.root()
        assert approval[:default] == :ask
        assert approval[:bash_outside_repo] == :deny
      end

      test "the starter tool greets" do
        assert {:ok, "Hello, Ada" <> _} = #{p.mod}.Plugin.run(%{"name" => "Ada"}, File.cwd!())
        assert {:error, _} = #{p.mod}.Plugin.run(%{}, File.cwd!())
      end
    end
    """
  end

  defp manifest(p) do
    data = %{
      "name" => p.name,
      "platforms" => p.platforms,
      "plugins" => p.plugins,
      "helyx" => %{"version" => helyx_version(), "dependency" => dep_text(p.dep)}
    }

    IO.iodata_to_binary([:json.format(data), "\n"])
  end

  defp helyx_version do
    case Application.spec(:helyx, :vsn) do
      nil -> "unknown"
      vsn -> List.to_string(vsn)
    end
  end

  defp dep_text({:path, path}), do: "path:" <> path
  defp dep_text({:hex, requirement}), do: "hex:" <> requirement

  defp readme(p) do
    clients =
      [
        {"desktop",
         "- `ui/desktop/product.ts`: the Quiet Board contribution to the desktop shell (Tauri v2)."},
        {"mobile",
         "- `ui/mobile/product.ts`: the Quiet Board contribution to the mobile shell (Expo React Native)."}
      ]
      |> Enum.filter(fn {platform, _line} -> platform in p.platforms end)
      |> Enum.map_join("\n", fn {_platform, line} -> line end)

    """
    # #{p.title}

    A product built on Helyx. Platforms: #{Enum.join(p.platforms, ", ")}. Plugins: #{plugin_text(p.plugins)}.

    ## Run

        mix deps.get
        mix test
        mix run --no-halt

    The application starts Core, Hub and an authenticated WebSocket listener on
    loopback. It selects a free port and generates a new token on each start.
    To connect a client, set `:port` and `:server_token` in the runtime
    configuration for `:#{p.name}`. Keep tokens out of version control.
    The default data folder is `.helyx/data`. Set `:data_dir` to change it.

    When `repair: true` is enabled, a separate repair WebSocket listener starts
    on loopback with its own independent token; set `:repair_port` and
    `:repair_token` for `:#{p.name}` to connect a repair client. Durable safe
    mode writes `.helyx/safe_mode` by default; set `:safe_mode_file` to
    override the path (or `nil` to disable persistence, as in `:test`).

    ## Layout

    - `lib/#{p.name}.ex`: the composition root. `#{p.mod}.Core` runs the ordinary domain plugins
      (without shell or file-edit tools), while `#{p.mod}.RepairCore` (opt-in via `repair: true`)
      runs the developer/repair agent with the repository edit guard and no product plugins.
    - `lib/#{p.name}/application.ex`: the OTP application. `#{p.mod}.RepairCore` starts ahead of
      the domain Core and product supervisor so domain failures do not stop repair sessions;
      set `safe_mode: true` to boot bare without product plugins or children.
    - `lib/#{p.name}/plugin.ex`: a starter tool. Put the domain behavior of the product here.
    #{clients}
    - `.helyx/product.json`: the product manifest, which the default agent reads.

    ## The bare layer and the full layer

    Helyx (`:helyx`, `:helyx_plugins`) is the bare layer: a versioned dependency. This repo is
    the full layer. The default agent edits only this repo. To change a bare piece, eject it,
    with the approval of the developer.
    """
  end

  defp plugin_text([]), do: "none"
  defp plugin_text(plugins), do: Enum.join(plugins, ", ")

  defp gitignore do
    """
    /_build/
    /deps/
    /cover/
    /doc/
    erl_crash.dump
    *.ez
    /node_modules/
    /.helyx/data/
    /.helyx/repair/
    /.helyx/safe_mode*
    .elixir_ls/
    """
  end

  defp desktop(p) do
    """
    // The Quiet Board contribution of #{p.title} to the Helyx desktop shell
    // (Tauri v2). It is product code: change it freely. The shell loads it from
    // clients/desktop/src/products/#{p.name}/index.ts, so the imports are
    // relative to that place.
    //
    // A contribution is data first. Only a Stage view and an Inspector detail
    // carry a component. A region with no contribution draws nothing.

    import { createElement } from "react";
    import type {
      CommandContribution,
      Product,
      ShellApi,
      StageViewContribution,
    } from "../../shell/regions";

    /** The stage of the Overview view: a heading row comes from the shell. */
    function Overview({ api }: { api: ShellApi }) {
      return createElement(
        "div",
        { className: "stage-body" },
        createElement("p", null, "Ask the agent to fill this view with the records of #{p.title}."),
        createElement("button", { type: "button", onClick: () => api.newThread() }, "New thread"),
      );
    }

    const overview: StageViewContribution = {
      id: "#{p.name}.overview",
      title: "Overview",
      icon: "table",
      component: Overview,
    };

    const askAgent: CommandContribution = {
      id: "#{p.name}.ask",
      title: "Ask the agent about #{p.title}",
      icon: "compose",
      run: (api) => api.newThread(),
    };

    export const product: Product = {
      id: "#{p.name}",
      name: "#{p.title}",
      stageView: [overview],
      commands: [askAgent],
    };

    export default product;
    """
  end

  defp mobile(p) do
    """
    // The Quiet Board contribution of #{p.title} to the Helyx mobile shell
    // (Expo React Native). It is product code: change it freely. The shell
    // loads it from clients/mobile/src/products/#{p.name}/index.ts, so the
    // imports are relative to that place. A JS change ships over the wire as
    // a mobile bundle, with no native rebuild.

    import { createElement } from "react";
    import { Text } from "react-native";
    import type { Product, ShellContext } from "../../shell/contributions";

    /** The quiet row under the composer: one fact, in tabular figures. */
    function ContextStrip({ ctx }: { ctx: ShellContext }) {
      if (!ctx.thread) return null;
      return createElement(Text, { style: { fontVariant: ["tabular-nums"] } }, "#{p.title}");
    }

    export const product: Product = {
      id: "#{p.name}",
      word: "#{p.title}",
      rowFacet: () => null,
      ContextStrip,
    };

    export default product;
    """
  end
end
