defmodule HelyxCLI.Scaffold do
  @moduledoc """
  Generates a standalone, self-contained Helyx product repository.

  All input validation (app name, module collisions, platforms, plugins, target
  directory) runs before any file is written. Generated products use versioned
  `:helyx` and `:helyx_plugins` dependencies (or an explicit `--helyx-path` for
  local development), package `priv/helyx_manifest.json` inside the OTP release,
  isolate each product's default data directory, enforce single-server locking
  and path boundaries, and boot into the neutral blank-canvas bare shell.
  """

  alias HelyxCLI.Catalog

  @reserved_names MapSet.new(~w(
    nil true false and or not in fn do end when after else catch rescue hex
    helyx helyx_plugins helyx_cli coding_agent
    elixir erlang kernel stdlib logger mix ex_unit eex iex crypto ssl public_key inets
    plug plug_crypto req bandit exqlite jason finch telemetry mint hpax
    nimble_options nimble_pool thousand_island websock db_connection tz
    yaml_elixir yamerl mime cc_precompiler elixir_make
  ))

  @type spec :: %{
          app: String.t(),
          module: String.t(),
          display_name: String.t(),
          dir: Path.t(),
          platforms: [String.t()],
          plugins: [String.t()],
          db: boolean(),
          custom_ui: boolean(),
          intent: String.t(),
          helyx_path: Path.t() | nil,
          helyx_ref: String.t() | nil,
          model: String.t()
        }

  @type result :: %{
          spec: spec(),
          files: [Path.t()]
        }

  @doc "Validates options and generates the product files in `spec.dir`."
  @spec generate(String.t(), keyword()) :: {:ok, result()} | {:error, String.t()}
  def generate(name, opts \\ []) do
    with {:ok, spec} <- build_spec(name, opts),
         :ok <- check_target_dir(spec.dir),
         files <- render_files(spec),
         :ok <- write_files(spec.dir, files) do
      written = Enum.map(files, fn {rel, _content} -> Path.join(spec.dir, rel) end)
      {:ok, %{spec: spec, files: written}}
    end
  end

  @doc "Validates `name` and options without touching the filesystem."
  @spec build_spec(String.t(), keyword()) :: {:ok, spec()} | {:error, String.t()}
  def build_spec(name, opts \\ []) do
    with {:ok, app} <- validate_name(name),
         {:ok, platforms} <- resolve_platforms(Keyword.get(opts, :platforms)),
         {:ok, db_opt} <- validate_db_opt(Keyword.get(opts, :db, true)),
         {:ok, custom_ui} <-
           validate_custom_ui_opt(Keyword.get(opts, :custom_ui, false), platforms),
         {:ok, plugins, db} <- resolve_plugins_and_db(Keyword.get(opts, :plugins), db_opt),
         {:ok, helyx_path, helyx_ref} <-
           validate_helyx_source(Keyword.get(opts, :helyx_path), Keyword.get(opts, :helyx_ref)) do
      dir =
        case Keyword.get(opts, :dir) do
          nil -> Path.expand(app)
          "" -> Path.expand(app)
          custom -> Path.expand(custom)
        end

      intent = opts |> Keyword.get(:intent, "") |> to_string() |> String.trim()
      model = Keyword.get(opts, :model) || "fake/echo"

      {:ok,
       %{
         app: app,
         module: Macro.camelize(app),
         display_name: display_name(app),
         dir: dir,
         platforms: platforms,
         plugins: plugins,
         db: db,
         custom_ui: custom_ui,
         intent: intent,
         helyx_path: helyx_path,
         helyx_ref: helyx_ref,
         model: model
       }}
    end
  end

  @doc "Validates a snake_case OTP application name and rejects reserved or colliding Elixir module names."
  @spec validate_name(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def validate_name(raw) when is_binary(raw) do
    name = raw |> String.trim() |> String.downcase() |> String.replace("-", "_")

    cond do
      name == "" ->
        {:error, "app name cannot be empty"}

      byte_size(name) > 63 ->
        {:error, "app name #{inspect(raw)} is too long (maximum 63 characters)"}

      not Regex.match?(~r/^[a-z][a-z0-9_]*$/, name) ->
        {:error,
         "invalid app name #{inspect(raw)} (use lowercase letters, digits, and underscores starting with a letter)"}

      String.ends_with?(name, "_") or String.contains?(name, "__") ->
        {:error, "invalid app name #{inspect(raw)} (avoid trailing or consecutive underscores)"}

      MapSet.member?(@reserved_names, name) ->
        {:error, "app name #{inspect(name)} is reserved"}

      module_collision?(name) ->
        {:error,
         "app name #{inspect(name)} collides with existing Elixir module #{Macro.camelize(name)}"}

      true ->
        {:ok, name}
    end
  end

  def validate_name(_), do: {:error, "app name must be a string"}

  defp module_collision?(name) do
    mod = String.to_existing_atom("Elixir." <> Macro.camelize(name))
    Code.ensure_loaded?(mod)
  rescue
    ArgumentError -> false
  end

  defp resolve_platforms(nil), do: {:ok, Catalog.supported_platforms()}
  defp resolve_platforms(value), do: Catalog.parse_platforms(value)

  defp validate_db_opt(val) when is_boolean(val), do: {:ok, val}

  defp validate_db_opt(other),
    do: {:error, "invalid :db option #{inspect(other)}: expected boolean"}

  defp validate_custom_ui_opt(val, platforms) when is_boolean(val) do
    if val and not has_ui_platform?(platforms) do
      {:error,
       "cannot combine `--custom-ui` with `--platforms server` (include `desktop` or `mobile`)"}
    else
      {:ok, val}
    end
  end

  defp validate_custom_ui_opt(other, _platforms),
    do: {:error, "invalid :custom_ui option #{inspect(other)}: expected boolean"}

  defp has_ui_platform?(platforms), do: "desktop" in platforms or "mobile" in platforms

  defp resolve_plugins_and_db(nil, true) do
    plugins = Catalog.default_plugins()
    {:ok, plugins, "product_db" in plugins}
  end

  defp resolve_plugins_and_db(nil, false) do
    {:ok, Enum.reject(Catalog.default_plugins(), &(&1 == "product_db")), false}
  end

  defp resolve_plugins_and_db(value, true) do
    with {:ok, plugins} <- Catalog.parse_plugins(value) do
      {:ok, plugins, "product_db" in plugins}
    end
  end

  defp resolve_plugins_and_db(value, false) do
    with {:ok, plugins} <- Catalog.parse_plugins(value) do
      if "product_db" in plugins do
        {:error, "cannot combine `--no-db` with the `product_db` plugin"}
      else
        {:ok, plugins, false}
      end
    end
  end

  defp validate_helyx_source(path, ref) when not is_nil(path) and not is_nil(ref) do
    {:error, "pass either `--helyx-path` or `--helyx-ref`, not both"}
  end

  defp validate_helyx_source(path, nil) do
    with {:ok, valid_path} <- validate_helyx_path(path), do: {:ok, valid_path, nil}
  end

  defp validate_helyx_source(nil, ref) do
    with {:ok, valid_ref} <- validate_helyx_ref(ref), do: {:ok, nil, valid_ref}
  end

  defp validate_helyx_ref(ref) when is_binary(ref) do
    if ref != "" and byte_size(ref) <= 128 and Regex.match?(~r/\A[A-Za-z0-9._\/-]+\z/, ref) do
      {:ok, ref}
    else
      {:error, "--helyx-ref #{inspect(ref)} must be a valid git tag or commit SHA"}
    end
  end

  defp validate_helyx_ref(other) do
    {:error, "--helyx-ref #{inspect(other)} must be a non-empty string"}
  end

  defp validate_helyx_path(nil), do: {:ok, nil}

  defp validate_helyx_path(path) when is_binary(path) do
    expanded = Path.expand(path)

    if File.regular?(Path.join(expanded, "mix.exs")) and
         File.regular?(Path.join([expanded, "plugins", "bundled", "mix.exs"])) do
      {:ok, expanded}
    else
      {:error,
       "--helyx-path #{inspect(path)} must point to a Helyx repository checkout containing mix.exs and plugins/bundled/mix.exs"}
    end
  end

  defp check_target_dir(dir) do
    cond do
      File.regular?(dir) ->
        {:error, "target path #{dir} already exists and is a file"}

      File.dir?(dir) ->
        case File.ls(dir) do
          {:ok, []} ->
            :ok

          {:ok, _entries} ->
            {:error, "target directory #{dir} is not empty"}

          {:error, reason} ->
            {:error, "cannot read target directory #{dir}: #{:file.format_error(reason)}"}
        end

      true ->
        :ok
    end
  end

  defp write_files(dir, files) do
    Enum.reduce_while(files, :ok, fn {rel, content}, :ok ->
      path = Path.join(dir, rel)

      with :ok <- File.mkdir_p(Path.dirname(path)),
           :ok <- File.write(path, content) do
        {:cont, :ok}
      else
        {:error, reason} ->
          {:halt, {:error, "could not write #{path}: #{:file.format_error(reason)}"}}
      end
    end)
  end

  defp display_name(app) do
    app
    |> String.split("_", trim: true)
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  @doc "Returns canonical next-step commands after generating a product."
  @spec next_steps(spec(), keyword()) :: [String.t()]
  def next_steps(%{dir: dir}, opts \\ []) do
    if Keyword.get(opts, :relative?, true) do
      case Path.relative_to_cwd(dir, force: true) do
        "." -> ["helyx dev"]
        rel_dir -> ["cd #{shell_quote(rel_dir)}", "helyx dev"]
      end
    else
      ["cd #{shell_quote(dir)}", "helyx dev"]
    end
  end

  defp shell_quote(path) do
    if Regex.match?(~r/^[A-Za-z0-9_.\/-]+$/, path) do
      path
    else
      "'" <> String.replace(path, "'", ~S('\'')) <> "'"
    end
  end

  @doc false
  @spec render_files(spec()) :: [{String.t(), String.t()}]
  def render_files(spec) do
    base = [
      {"mix.exs", render_mix_exs(spec)},
      {".tool-versions", render_tool_versions()},
      {".formatter.exs", render_formatter_exs()},
      {".gitignore", render_gitignore()},
      {"README.md", render_readme(spec)},
      {"AGENTS.md", render_agents_md(spec)},
      {"CLAUDE.md", "@AGENTS.md\n"},
      {"priv/helyx_manifest.json", render_manifest(spec)},
      {"config/config.exs", render_config_exs(spec)},
      {"config/test.exs", render_test_exs(spec)},
      {"config/runtime.exs", render_runtime_exs(spec)},
      {"lib/#{spec.app}.ex", render_product_module(spec)},
      {"lib/#{spec.app}/application.ex", render_application(spec)},
      {"lib/#{spec.app}/server.ex", render_server(spec)},
      {"lib/#{spec.app}/tools/starter.ex", render_starter_tool(spec)},
      {"test/test_helper.exs", "ExUnit.start()\n"},
      {"test/#{spec.app}_test.exs", render_product_test(spec)}
    ]

    screens =
      if has_ui_platform?(spec.platforms) do
        [{"lib/#{spec.app}/screens/home.ex", render_home_screen(spec)}]
      else
        []
      end

    desktop =
      if spec.custom_ui and "desktop" in spec.platforms do
        [
          {"clients/desktop/tsconfig.json", render_desktop_tsconfig(spec)},
          {"clients/desktop/index.tsx", render_desktop_product(spec)}
        ]
      else
        []
      end

    mobile =
      if spec.custom_ui and "mobile" in spec.platforms do
        [
          {"clients/mobile/index.ts", render_mobile_product(spec)},
          {"clients/mobile/App.tsx", render_mobile_entry(spec)}
        ]
      else
        []
      end

    (base ++ screens ++ desktop ++ mobile)
    |> Enum.map(fn {rel, content} -> {rel, maybe_format_elixir(rel, content)} end)
  end

  defp maybe_format_elixir(rel, content) do
    if Path.extname(rel) in [".ex", ".exs"] do
      content |> Code.format_string!() |> IO.iodata_to_binary() |> Kernel.<>("\n")
    else
      content
    end
  end

  defp render_mix_exs(spec) do
    deps_block =
      case {spec.helyx_path, spec.helyx_ref} do
        {nil, nil} ->
          repo = Catalog.github_repo()
          branch = Catalog.default_branch()

          """
              [
                {:helyx, github: #{inspect(repo)}, branch: #{inspect(branch)}, override: true},
                {:helyx_plugins, github: #{inspect(repo)}, subdir: "plugins/bundled", branch: #{inspect(branch)}}
              ]
          """

        {nil, ref} ->
          repo = Catalog.github_repo()

          """
              [
                {:helyx, github: #{inspect(repo)}, ref: #{inspect(ref)}, override: true},
                {:helyx_plugins, github: #{inspect(repo)}, subdir: "plugins/bundled", ref: #{inspect(ref)}}
              ]
          """

        {helyx_path, _ref} ->
          bundled_path = Path.join([helyx_path, "plugins", "bundled"])

          """
              [
                {:helyx, path: #{inspect(helyx_path)}, override: true},
                {:helyx_plugins, path: #{inspect(bundled_path)}}
              ]
          """
      end

    """
    defmodule #{spec.module}.MixProject do
      use Mix.Project

      @version "0.1.0"

      def project do
        [
          app: :#{spec.app},
          version: @version,
          elixir: ">= 1.20.5 and < 2.0.0",
          start_permanent: Mix.env() == :prod,
          deps: deps(),
          releases: [
            #{spec.app}: [
              include_executables_for: [:unix]
            ]
          ]
        ]
      end

      def application do
        [
          extra_applications: [:logger, :crypto],
          mod: {#{spec.module}.Application, []}
        ]
      end

      defp deps do
    #{String.trim_trailing(deps_block)}
      end
    end
    """
  end

  defp render_tool_versions do
    """
    erlang #{Catalog.erlang_version()}
    elixir #{Catalog.elixir_version()}
    """
  end

  defp render_formatter_exs do
    """
    [
      inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"]
    ]
    """
  end

  defp render_gitignore do
    """
    /_build/
    /deps/
    /.elixir_ls/
    /erl_crash.dump
    /tmp/
    """
  end

  defp render_manifest(spec) do
    req =
      case {spec.helyx_path, spec.helyx_ref} do
        {nil, nil} -> "github:#{Catalog.github_repo()}@#{Catalog.default_branch()}"
        {nil, ref} -> "github:#{Catalog.github_repo()}@#{ref}"
        {_path, _} -> "path"
      end

    manifest = %{
      "schema_version" => 1,
      "app" => spec.app,
      "module" => spec.module,
      "name" => spec.display_name,
      "intent" => spec.intent,
      "platforms" => spec.platforms,
      "plugins" => spec.plugins,
      "generator_version" => Catalog.generator_version(),
      "dependency_requirements" => %{
        "helyx" => req,
        "helyx_plugins" => req
      }
    }

    encode_json_pretty(manifest) <> "\n"
  end

  defp render_config_exs(spec) do
    """
    import Config

    config :#{spec.app},
      start_server: true,
      model: #{inspect(spec.model)},
      ip: {127, 0, 0, 1},
      port: 0

    if File.exists?(Path.join(__DIR__, "\#{config_env()}.exs")) do
      import_config "\#{config_env()}.exs"
    end
    """
  end

  defp render_test_exs(spec) do
    """
    import Config

    # Tests start isolated instances against temporary directories explicitly.
    config :#{spec.app},
      start_server: false,
      model: "fake/echo"
    """
  end

  defp render_runtime_exs(spec) do
    default_data_dir = "~/.helyx/products/#{spec.app}"

    """
    import Config

    # Resolve all paths at runtime so releases remain relocatable with zero build-tree references.
    data_dir =
      case System.get_env("HELYX_DATA_DIR") do
        nil -> Path.expand(#{inspect(default_data_dir)})
        "" -> Path.expand(#{inspect(default_data_dir)})
        dir -> Path.expand(dir)
      end

    {source_dir, strict_boundary} =
      case System.get_env("HELYX_SOURCE_DIR") do
        dir when is_binary(dir) and dir != "" ->
          {Path.expand(dir), true}

        _ ->
          if config_env() == :dev and File.regular?("mix.exs") do
            {File.cwd!(), false}
          else
            {nil, false}
          end
      end

    port =
      case System.get_env("HELYX_PORT") do
        nil ->
          Application.get_env(:#{spec.app}, :port, 0)

        "" ->
          Application.get_env(:#{spec.app}, :port, 0)

        raw ->
          case Integer.parse(raw) do
            {n, ""} when n in 0..65_535 -> n
            _ -> raise "HELYX_PORT must be an integer between 0 and 65535, got: \#{inspect(raw)}"
          end
      end

    model =
      case System.get_env("HELYX_MODEL") do
        nil -> Application.get_env(:#{spec.app}, :model, #{inspect(spec.model)})
        "" -> Application.get_env(:#{spec.app}, :model, #{inspect(spec.model)})
        value -> value
      end

    public_listener =
      if config_env() != :test do
        [
          public_listen: System.get_env("HELYX_PUBLIC_LISTEN"),
          public_address: System.get_env("HELYX_PUBLIC_ADDRESS"),
          public_port: System.get_env("HELYX_PUBLIC_PORT")
        ]
        |> Enum.reject(fn {_k, v} -> is_nil(v) or String.trim(v) == "" end)
      else
        []
      end

    config :#{spec.app},
      data_dir: data_dir,
      source_dir: source_dir,
      strict_boundary: strict_boundary,
      port: port,
      model: model,
      public_listener: public_listener
    """
  end

  defp render_product_module(spec) do
    plugin_mods =
      spec.plugins
      |> Catalog.plugin_modules()
      |> Enum.map_join(",\n      ", & &1)

    bare_extras =
      if plugin_mods == "" do
        ""
      else
        ",\n      " <> plugin_mods
      end

    """
    defmodule #{spec.module} do
      @moduledoc \"\"\"
      Product entrypoint for #{spec.display_name}.

      Owns this product's dynamic plugins, supervised children, packaged manifest
      lookup, and live framework version inspection.
      \"\"\"

      @doc "Bare server plugins always loaded in `Helyx.Core` (survive Safe Mode)."
      @spec bare_plugins() :: [module()]
      def bare_plugins do
        [
          Helyx.Provider.Fake,
          Helyx.Provider.ClaudeCode,
          Helyx.Provider.Codex,
          Helyx.Provider.OpenAI,
          Helyx.ModelContext.Product,
          Helyx.Tool.Product#{bare_extras}
        ]
        |> Enum.uniq()
      end

      @doc "Product-owned plugins managed dynamically by `Helyx.ProductSupervisor`."
      @spec plugins() :: [module()]
      def plugins do
        [#{spec.module}.Tools.Starter]
      end

      @doc "Product-owned OTP children supervised under `Helyx.ProductSupervisor`."
      @spec children(map()) :: [Supervisor.child_spec() | {module(), term()} | module()]
    #{render_children_clause(spec)}#{render_db_name_helper(spec)}

      @doc "Product-owned WebSocket extensions managed live by `Helyx.ProductSupervisor`."
      @spec wire_extensions() :: [module() | {module(), term()}]
    #{render_wire_extensions_clause(spec)}

      @doc "Reads the packaged `priv/helyx_manifest.json` from the OTP application directory."
      @spec manifest() :: {:ok, map()} | {:error, term()}
      def manifest do
        path = Application.app_dir(:#{spec.app}, "priv/helyx_manifest.json")

        with {:ok, raw} <- File.read(path) do
          Helyx.JSON.decode(raw)
        end
      end

      @doc "Returns the actual loaded versions of the product and Helyx framework packages."
      @spec runtime_versions() :: %{app: String.t(), helyx: String.t(), helyx_plugins: String.t()}
      def runtime_versions do
        %{
          app: app_vsn(:#{spec.app}),
          helyx: app_vsn(:helyx),
          helyx_plugins: app_vsn(:helyx_plugins)
        }
      end

      defp app_vsn(app) do
        case Application.spec(app, :vsn) do
          vsn when is_list(vsn) -> List.to_string(vsn)
          _ -> "unknown"
        end
      end
    end
    """
  end

  defp render_children_clause(%{db: true, platforms: platforms}) do
    migrations_expr =
      if has_ui_platform?(platforms) do
        """
        [
            \"\"\"
            CREATE TABLE IF NOT EXISTS items (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              title TEXT NOT NULL CHECK (
                typeof(title) = 'text' AND
                length(trim(title)) > 0 AND
                length(CAST(title AS BLOB)) <= 256
              ),
              notes TEXT NOT NULL DEFAULT '' CHECK (
                typeof(notes) = 'text' AND
                length(CAST(notes AS BLOB)) <= 4096
              ),
              created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
              CHECK (id > 0)
            );
            CREATE TABLE IF NOT EXISTS item_requests (
              request_id TEXT PRIMARY KEY,
              payload_hash TEXT NOT NULL,
              created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
            );
            \"\"\"
          ]
        """
        |> String.trim_trailing()
      else
        "[]"
      end

    """
      def children(%{data_dir: data_dir, core: core}) do
        [
          {Helyx.DB.Server, data_dir: data_dir, name: db_name(core), migrations: #{migrations_expr}}
        ]
      end
    """
    |> String.trim_trailing()
  end

  defp render_children_clause(_spec), do: "  def children(_ctx), do: []"

  defp render_wire_extensions_clause(spec) do
    if has_ui_platform?(spec.platforms) do
      """
        def wire_extensions do
          [
            {Helyx.UI.Extension,
             title: #{inspect(spec.display_name)},
             workspace: :canvas,
             screens: [#{spec.module}.Screens.Home]}
          ]
        end
      """
      |> String.trim_trailing()
    else
      "  def wire_extensions, do: []"
    end
  end

  defp render_db_name_helper(%{db: true, module: mod}) do
    """


      @doc "Returns the `Helyx.DB.Server` process name scoped to `core`."
      @spec db_name(Helyx.Core.name()) :: atom()
      def db_name(core \\\\ #{mod}.Core)
      def db_name(#{mod}.Core), do: #{mod}.DB
      def db_name(core), do: Module.concat(core, DB)
    """
    |> String.trim_trailing()
  end

  defp render_db_name_helper(_spec), do: ""

  defp render_product_db_plugin_config(%{db: true, module: mod}) do
    ",\n         product_db: [db: #{mod}.db_name(core_name), data_dir: data_dir]"
  end

  defp render_product_db_plugin_config(_spec), do: ""

  defp render_application(spec) do
    """
    defmodule #{spec.module}.Application do
      @moduledoc false

      use Application

      @impl true
      def start(_type, _args) do
        if Application.get_env(:#{spec.app}, :start_server, true) do
          start_product_tree(
            data_dir: Application.fetch_env!(:#{spec.app}, :data_dir),
            source_dir: Application.get_env(:#{spec.app}, :source_dir),
            strict_boundary: Application.get_env(:#{spec.app}, :strict_boundary, true),
            ip: Application.get_env(:#{spec.app}, :ip, {127, 0, 0, 1}),
            port: Application.get_env(:#{spec.app}, :port, 0),
            model: Application.get_env(:#{spec.app}, :model, #{inspect(spec.model)}),
            public_listener: Application.get_env(:#{spec.app}, :public_listener, [])
          )
        else
          Supervisor.start_link([], strategy: :one_for_one, name: #{spec.module}.Supervisor)
        end
      end

      @doc "Starts an isolated product supervision tree confined to `opts[:data_dir]`."
      @spec start_product_tree(keyword()) :: Supervisor.on_start()
      def start_product_tree(opts) do
        data_dir = opts |> Keyword.fetch!(:data_dir) |> Path.expand()
        File.mkdir_p!(data_dir)
        File.chmod!(data_dir, 0o700)

        if #{spec.module}.Server.running?(data_dir) do
          {:error, :already_running}
        else
          do_start_product_tree(data_dir, opts)
        end
      end

      defp do_start_product_tree(data_dir, opts) do
        core_name = Keyword.get(opts, :core_name, #{spec.module}.Core)
        hub_name = Keyword.get(opts, :hub_name, #{spec.module}.Hub)

        product_sup_name =
          Keyword.get(opts, :product_supervisor_name, #{spec.module}.ProductSupervisor)

        server_name = Keyword.get(opts, :server_name, #{spec.module}.Server)
        sup_name = Keyword.get(opts, :supervisor_name, #{spec.module}.Supervisor)
        model = Keyword.get(opts, :model, "fake/echo")
        ip = Keyword.get(opts, :ip, {127, 0, 0, 1})
        port = Keyword.get(opts, :port, 0)
        public_listener = Keyword.get(opts, :public_listener, [])
        source_dir = Keyword.get(opts, :source_dir)
        strict_boundary = Keyword.get(opts, :strict_boundary, true)
        token = make_token()

        path_boundary_cfg =
          cond do
            is_binary(source_dir) and strict_boundary ->
              [root: source_dir, outside: :deny]

            is_binary(source_dir) ->
              [root: source_dir, outside: :ask]

            true ->
              [root: :cwd, outside: :ask]
          end

        product_sup_opts =
          [
            name: product_sup_name,
            core: core_name,
            product_module: #{spec.module},
            app: :#{spec.app},
            data_dir: data_dir,
            state_file: Path.join(data_dir, "safe_mode.json")
          ] ++ if(is_binary(source_dir), do: [project_dir: source_dir], else: [])

        children = [
          {Helyx.Core,
           name: core_name,
           plugins: #{spec.module}.bare_plugins(),
           plugin_config: %{
             product_tool: [
               supervisor: product_sup_name,
               app: :#{spec.app},
               name: #{inspect(spec.display_name)},
               source_dir: source_dir
             ],
             coordinator_hubs: %{core_name => hub_name},
             path_boundary_hook: path_boundary_cfg#{render_product_db_plugin_config(spec)}
           },
           sessions_dir: data_dir,
           model: model},
          {Helyx.Hub, name: hub_name, core: core_name, server_token: token},
          {#{spec.module}.Server,
           name: server_name,
           core: core_name,
           hub: hub_name,
           data_dir: data_dir,
           ip: ip,
           port: port,
           public_listener: public_listener,
           token: token},
          {Helyx.ProductSupervisor, product_sup_opts}
        ]

        case Supervisor.start_link(children, strategy: :rest_for_one, name: sup_name) do
          {:error, {:shutdown, {:failed_to_start_child, _child, :already_running}}} ->
            {:error, :already_running}

          other ->
            other
        end
      end

      defp make_token do
        raw = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
        fn -> raw end
      end
    end
    """
  end

  defp render_server(spec) do
    """
    defmodule #{spec.module}.Server do
      @moduledoc false

      use GenServer

      require Logger

      alias Helyx.Transport.WebSocket
      alias Helyx.Transport.WebSocket.PublicListener

      @spec start_link(keyword()) :: GenServer.on_start()
      def start_link(opts) do
        name = Keyword.get(opts, :name, __MODULE__)
        GenServer.start_link(__MODULE__, opts, name: name)
      end

      @doc "Returns the bound loopback port of the WebSocket listener."
      @spec port(GenServer.server()) :: :inet.port_number()
      def port(server \\\\ __MODULE__), do: GenServer.call(server, :port)

      @doc "Returns the bound public TLS port, or `nil` when running loopback-only."
      @spec public_port(GenServer.server()) :: :inet.port_number() | nil
      def public_port(server \\\\ __MODULE__), do: GenServer.call(server, :public_port)

      @doc "Returns true when another live server currently holds the exclusive lock in `data_dir`."
      @spec running?(Path.t()) :: boolean()
      def running?(data_dir) do
        lock_db = Path.join(data_dir, "server.lock.db")

        if File.regular?(lock_db) do
          case acquire_lock(lock_db) do
            {:ok, conn} ->
              release_lock(conn)
              false

            {:error, :already_running} ->
              true

            {:error, _} ->
              false
          end
        else
          false
        end
      end

      @impl true
      def init(opts) do
        Process.flag(:trap_exit, true)
        core = Keyword.fetch!(opts, :core)
        hub = Keyword.fetch!(opts, :hub)
        data_dir = Keyword.fetch!(opts, :data_dir)
        ip = Keyword.get(opts, :ip, {127, 0, 0, 1})
        port = Keyword.get(opts, :port, 0)
        public_listener = Keyword.get(opts, :public_listener, [])
        token = Keyword.fetch!(opts, :token)
        lock_db = Path.join(data_dir, "server.lock.db")
        server_file = Path.join(data_dir, "server.json")

        case acquire_lock(lock_db) do
          {:ok, lock_conn} ->
            start_listener(
              core,
              hub,
              data_dir,
              ip,
              port,
              public_listener,
              token,
              server_file,
              lock_conn
            )

          {:error, reason} ->
            {:stop, reason}
        end
      end

      @impl true
      def handle_call(:port, _from, state) do
        {:reply, state.port, state}
      end

      def handle_call(:public_port, _from, state) do
        {:reply, state.public_port, state}
      end

      @impl true
      def handle_info({:EXIT, pid, reason}, %{transport: pid} = state) do
        {:stop, reason, %{state | transport: nil}}
      end

      def handle_info(_msg, state), do: {:noreply, state}

      @impl true
      def terminate(_reason, state) do
        if is_pid(state.transport) and Process.alive?(state.transport) do
          try do
            Supervisor.stop(state.transport, :shutdown, 5_000)
          catch
            :exit, _ -> :ok
          end
        end

        remove_owned_server_file(state.server_file, state.token)
        release_lock(state.lock_conn)
        :ok
      end

      defp start_listener(
             core,
             hub,
             data_dir,
             ip,
             port,
             public_listener,
             token,
             server_file,
             lock_conn
           ) do
        authority = Helyx.Hub.authority(hub)

        resolved =
          if public_listener == [] do
            {:ok, :disabled}
          else
            PublicListener.resolve(
              data_dir,
              Keyword.put(public_listener, :get_env, fn _ -> nil end)
            )
          end

        case resolved do
          {:ok, :disabled} ->
            boot_websocket(
              [core: core, ip: ip, port: port, authority: authority],
              nil,
              ip,
              token,
              server_file,
              lock_conn
            )

          {:ok, {:enabled, pub}} ->
            boot_websocket(
              [
                core: core,
                ip: ip,
                port: port,
                authority: authority,
                public: pub.public,
                tls: pub.tls,
                pairing: hub
              ],
              pub,
              ip,
              token,
              server_file,
              lock_conn
            )

          {:error, reason} ->
            Logger.error("#{spec.app}: \#{PublicListener.format_error(reason)}")
            release_lock(lock_conn)
            {:stop, reason}
        end
      end

      defp boot_websocket(ws_opts, pub, ip, token, server_file, lock_conn) do
        case WebSocket.start_link(ws_opts) do
          {:ok, transport} ->
            bound_port = WebSocket.port(transport)
            bound_public_port = if pub, do: WebSocket.public_port(transport), else: nil

            case write_server_file(server_file, ip, bound_port, token) do
              :ok ->
                Logger.info("#{spec.app}: serving on ws://\#{:inet.ntoa(ip)}:\#{bound_port}")

                if pub do
                  routes_note =
                    case pub.routes do
                      [] -> ""
                      routes -> " (routes: \#{Enum.join(routes, ", ")})"
                    end

                  Logger.info("#{spec.app}: public TLS pairing on \#{pub.address}\#{routes_note}")
                end

                {:ok,
                 %{
                   transport: transport,
                   port: bound_port,
                   public_port: bound_public_port,
                   server_file: server_file,
                   lock_conn: lock_conn,
                   token: token
                 }}

              {:error, reason} ->
                Supervisor.stop(transport)
                release_lock(lock_conn)
                {:stop, reason}
            end

          {:error, reason} ->
            release_lock(lock_conn)
            {:stop, reason}
        end
      end

      # Kernel-released exclusive lock via SQLite: atomic across concurrent starts,
      # released automatically by the OS on SIGKILL/crash, and immune to PID reuse.
      defp acquire_lock(path) do
        case Exqlite.Sqlite3.open(path) do
          {:ok, conn} ->
            with :ok <- Exqlite.Sqlite3.execute(conn, "PRAGMA busy_timeout = 0"),
                 :ok <- Exqlite.Sqlite3.execute(conn, "PRAGMA locking_mode = EXCLUSIVE"),
                 :ok <- Exqlite.Sqlite3.execute(conn, "BEGIN EXCLUSIVE") do
              _ = File.chmod(path, 0o600)
              {:ok, conn}
            else
              {:error, reason} ->
                _ = Exqlite.Sqlite3.close(conn)
                {:error, classify_lock_error(reason)}
            end

          {:error, reason} ->
            {:error, classify_lock_error(reason)}
        end
      end

      defp classify_lock_error(reason) do
        msg = String.downcase(to_string(reason))

        if String.contains?(msg, "locked") or String.contains?(msg, "busy") do
          :already_running
        else
          reason
        end
      end

      defp release_lock(nil), do: :ok

      defp release_lock(conn) do
        _ = Exqlite.Sqlite3.execute(conn, "ROLLBACK")
        _ = Exqlite.Sqlite3.close(conn)
        :ok
      end

      defp remove_owned_server_file(path, token) do
        expected = token.()

        with {:ok, raw} <- File.read(path),
             {:ok, %{"token" => ^expected}} <- Helyx.JSON.decode(raw) do
          _ = File.rm(path)
        else
          _ -> :ok
        end
      end

      defp write_server_file(path, ip, port, token) do
        tmp = path <> ".tmp.\#{System.pid()}"

        payload =
          JSON.encode!(%{
            address: List.to_string(:inet.ntoa(ip)),
            port: port,
            token: token.(),
            protocol: WebSocket.protocol(),
            pid: String.to_integer(System.pid())
          })

        with :ok <- File.write(tmp, payload),
             :ok <- File.chmod(tmp, 0o600),
             :ok <- File.rename(tmp, path) do
          :ok
        else
          {:error, _} = error ->
            _ = File.rm(tmp)
            error
        end
      end
    end
    """
  end

  defp render_starter_tool(spec) do
    """
    defmodule #{spec.module}.Tools.Starter do
      @moduledoc \"\"\"
      Starter domain tool owned by #{spec.display_name}.
      \"\"\"

      @behaviour Helyx.Tool

      @impl true
      def name, do: "#{spec.app}_info"

      @impl true
      def concurrent?, do: true

      @impl true
      def description do
        "Return metadata and live framework versions for #{spec.display_name}."
      end

      @impl true
      def parameters do
        %{
          "type" => "object",
          "properties" => %{},
          "additionalProperties" => false
        }
      end

      @impl true
      def run(_args, _cwd) do
        manifest =
          case #{spec.module}.manifest() do
            {:ok, data} -> data
            {:error, _} -> %{"app" => "#{spec.app}"}
          end

        payload = %{
          "app" => manifest["app"],
          "name" => manifest["name"],
          "intent" => manifest["intent"],
          "versions" => #{spec.module}.runtime_versions()
        }

        {:ok, JSON.encode!(payload)}
      end
    end
    """
  end

  defp render_home_screen(%{db: true} = spec) do
    subtitle =
      if spec.intent == "",
        do: "Cross-platform Helyx.UI screen (Desktop & Mobile)",
        else: spec.intent

    """
    defmodule #{spec.module}.Screens.Home do
      @moduledoc \"\"\"
      Starter declarative cross-platform screen for #{spec.display_name}.

      Rendered natively on both Desktop and Mobile by `Helyx.UI.Extension`.
      \"\"\"

      @behaviour Helyx.UI.Screen

      alias Helyx.{DB, ProductDB, UI}

      @subtitle #{inspect(subtitle, printable_limit: :infinity)}
      @page_size 50
      @max_sqlite_int 9_223_372_036_854_775_807

      @impl true
      def meta do
        %{
          id: "home",
          title: "Home",
          icon: "list",
          topics: ["app.data"],
          default: true
        }
      end

      @impl true
      def render(params, ctx) do
        query = extract_query(params)
        cursor = parse_cursor(Map.get(params, "cursor"))
        {total, rows, next_cursor, db_error} = load_items(ctx.core, query, cursor)

        add_form =
          UI.form(
            "new_item",
            "create",
            [
              UI.field("title", "text", "Title", required: true, placeholder: "New item"),
              UI.field("notes", "textarea", "Notes", placeholder: "Optional notes")
            ],
            title: "Add Item",
            submit_label: "Save"
          )

        body =
          if db_error do
            [UI.callout("Database unavailable", db_error, tone: "warning")]
          else
            list_items = Enum.flat_map(rows, &format_item/1)

            list_opts =
              [
                searchable: true,
                search_param: "q",
                search_query: query,
                empty_title: "No items yet",
                empty_body: "Click Add Item or ask the assistant to create one."
              ] ++ if(next_cursor, do: [next: next_cursor], else: [])

            [
              UI.stat("Items", total),
              UI.list(list_items, list_opts)
            ]
          end

        UI.screen(
          #{inspect(spec.display_name)},
          body,
          subtitle: @subtitle,
          actions: [
            UI.sheet("add_item", "Add Item", add_form, icon: "plus", tone: "info"),
            UI.open_chat("Ask Agent", prompt: "Summarize my items in #{spec.display_name}", icon: "chat")
          ]
        )
      end

      @impl true
      def handle_action("create", params, ctx) do
        with {:ok, title} <- validate_title(Map.get(params, "title")),
             {:ok, notes} <- validate_notes(Map.get(params, "notes")) do
          request_id = normalize_request_id(ctx[:request_id])

          case ProductDB.transaction(ctx.core, &insert_item(&1, title, notes, request_id)) do
            :ok ->
              {:ok, %{"toast" => "Added \#{truncate_utf8(title, 80)}", "close_sheet" => true}}

            {:error, :request_id_conflict} ->
              {:conflict, "request_id already used with different input"}

            {:error, reason} ->
              {:error, "could not save item: \#{inspect(reason)}"}
          end
        end
      end

      def handle_action("delete", params, ctx) do
        case parse_positive_int(Map.get(params, "id")) do
          {:ok, id} ->
            case ProductDB.transaction(ctx.core, fn conn ->
                   DB.run(conn, "DELETE FROM items WHERE id = ?1", [id])
                 end) do
              :ok -> {:ok, %{"toast" => "Deleted item"}}
              {:error, reason} -> {:error, "could not delete item: \#{inspect(reason)}"}
            end

          :error ->
            {:error, "invalid item id"}
        end
      end

      def handle_action(other, _params, _ctx), do: {:error, "unknown action \#{inspect(other)}"}

      defp format_item([id, raw_title, raw_notes]) when is_integer(id) and id > 0 do
        id_str = Integer.to_string(id)
        title = normalize_display_title(raw_title)
        notes = normalize_display_notes(raw_notes)

        opts =
          [
            actions: [
              UI.action("delete", "Delete",
                params: %{"id" => id_str},
                tone: "danger",
                confirm: %{
                  title: "Delete item?",
                  body: "Remove this item from #{spec.display_name}?",
                  confirm_label: "Delete",
                  tone: "danger"
                }
              )
            ]
          ] ++ if(notes != "", do: [subtitle: notes], else: [])

        [UI.list_item(id_str, title, opts)]
      end

      defp format_item(_other), do: []

      defp load_items(core, query, cursor) do
        db = Elixir.#{spec.module}.db_name(core)

        case DB.read_transaction(db, fn conn ->
               with {:ok, [count]} <- count_items(conn, query),
                    {:ok, rows} <- query_page(conn, query, cursor) do
                 {:ok, count, rows}
               end
             end) do
          {:ok, count, rows} ->
            {page_rows, next_cursor} = split_page(rows)
            {count, page_rows, next_cursor, nil}

          {:error, reason} ->
            {0, [], nil, "Could not query items (\#{inspect(reason)})"}
        end
      end

      defp count_items(conn, "") do
        DB.one(conn, "SELECT COUNT(*) FROM items WHERE id > 0", [])
      end

      defp count_items(conn, query) do
        pattern = "%\#{escape_like(query)}%"

        DB.one(
          conn,
          "SELECT COUNT(*) FROM items WHERE id > 0 AND (title LIKE ?1 ESCAPE '\\\\' OR notes LIKE ?1 ESCAPE '\\\\')",
          [pattern]
        )
      end

      defp query_page(conn, "", nil) do
        DB.all(
          conn,
          "SELECT id, substr(title, 1, 257), substr(notes, 1, 257) FROM items WHERE id > 0 ORDER BY id DESC LIMIT ?1",
          [@page_size + 1]
        )
      end

      defp query_page(conn, "", cursor) do
        DB.all(
          conn,
          "SELECT id, substr(title, 1, 257), substr(notes, 1, 257) FROM items WHERE id > 0 AND id < ?1 ORDER BY id DESC LIMIT ?2",
          [cursor, @page_size + 1]
        )
      end

      defp query_page(conn, query, nil) do
        pattern = "%\#{escape_like(query)}%"

        DB.all(
          conn,
          "SELECT id, substr(title, 1, 257), substr(notes, 1, 257) FROM items WHERE id > 0 AND (title LIKE ?1 ESCAPE '\\\\' OR notes LIKE ?1 ESCAPE '\\\\') ORDER BY id DESC LIMIT ?2",
          [pattern, @page_size + 1]
        )
      end

      defp query_page(conn, query, cursor) do
        pattern = "%\#{escape_like(query)}%"

        DB.all(
          conn,
          "SELECT id, substr(title, 1, 257), substr(notes, 1, 257) FROM items WHERE id > 0 AND id < ?1 AND (title LIKE ?2 ESCAPE '\\\\' OR notes LIKE ?2 ESCAPE '\\\\') ORDER BY id DESC LIMIT ?3",
          [cursor, pattern, @page_size + 1]
        )
      end

      defp split_page(rows) do
        if length(rows) > @page_size do
          page = Enum.take(rows, @page_size)
          [last_id | _] = List.last(page)
          {page, Integer.to_string(last_id)}
        else
          {rows, nil}
        end
      end

      defp insert_item(conn, title, notes, nil) do
        DB.run(conn, "INSERT INTO items (title, notes) VALUES (?1, ?2)", [title, notes])
      end

      defp insert_item(conn, title, notes, request_id) do
        payload_hash = request_digest(title, notes)

        case DB.one(conn, "SELECT payload_hash FROM item_requests WHERE request_id = ?1", [
               request_id
             ]) do
          {:ok, [^payload_hash]} ->
            :ok

          {:ok, [_other_hash]} ->
            {:error, :request_id_conflict}

          {:ok, nil} ->
            with :ok <-
                   DB.run(
                     conn,
                     "INSERT INTO item_requests (request_id, payload_hash) VALUES (?1, ?2)",
                     [request_id, payload_hash]
                   ) do
              DB.run(conn, "INSERT INTO items (title, notes) VALUES (?1, ?2)", [title, notes])
            end

          {:error, _} = err ->
            err
        end
      end

      defp request_digest(title, notes) do
        :crypto.hash(:sha256, JSON.encode!([title, notes]))
        |> Base.encode16(case: :lower)
      end

      defp validate_title(nil), do: {:invalid, %{"title" => "Title is required"}}

      defp validate_title(raw) when is_binary(raw) do
        cond do
          not String.valid?(raw) ->
            {:invalid, %{"title" => "Title must be valid UTF-8"}}

          String.contains?(raw, <<0>>) ->
            {:invalid, %{"title" => "Title cannot contain NUL bytes"}}

          true ->
            trimmed = String.trim(raw)

            cond do
              trimmed == "" ->
                {:invalid, %{"title" => "Title is required"}}

              byte_size(trimmed) > 256 ->
                {:invalid, %{"title" => "Title must be 256 bytes or fewer"}}

              true ->
                {:ok, trimmed}
            end
        end
      end

      defp validate_title(_other), do: {:invalid, %{"title" => "Title must be text"}}

      defp validate_notes(nil), do: {:ok, ""}

      defp validate_notes(raw) when is_binary(raw) do
        cond do
          not String.valid?(raw) ->
            {:invalid, %{"notes" => "Notes must be valid UTF-8"}}

          String.contains?(raw, <<0>>) ->
            {:invalid, %{"notes" => "Notes cannot contain NUL bytes"}}

          true ->
            trimmed = String.trim(raw)

            if byte_size(trimmed) > 4_096 do
              {:invalid, %{"notes" => "Notes must be 4,096 bytes or fewer"}}
            else
              {:ok, trimmed}
            end
        end
      end

      defp validate_notes(_other), do: {:invalid, %{"notes" => "Notes must be text"}}

      defp normalize_display_title(raw) when is_binary(raw) do
        clean = raw |> String.replace_invalid() |> String.trim()
        if clean == "", do: "(untitled)", else: truncate_utf8(clean, 128)
      end

      defp normalize_display_title(_), do: "(untitled)"

      defp normalize_display_notes(raw) when is_binary(raw) do
        clean = raw |> String.replace_invalid() |> String.trim()
        if clean == "", do: "", else: truncate_utf8(clean, 200)
      end

      defp normalize_display_notes(_), do: ""

      defp truncate_utf8(str, max_bytes) when byte_size(str) <= max_bytes, do: str

      defp truncate_utf8(str, max_bytes) do
        take_utf8_bytes(str, max(max_bytes - 3, 0)) <> "…"
      end

      defp take_utf8_bytes(str, max_bytes) when byte_size(str) <= max_bytes, do: str

      defp take_utf8_bytes(str, max_bytes) do
        str
        |> String.graphemes()
        |> Enum.reduce_while({[], 0}, fn g, {acc, used} ->
          size = byte_size(g)

          if used + size <= max_bytes do
            {:cont, {[g | acc], used + size}}
          else
            {:halt, {acc, used}}
          end
        end)
        |> elem(0)
        |> Enum.reverse()
        |> IO.iodata_to_binary()
      end

      defp extract_query(params) do
        case Map.get(params, "q") do
          q when is_binary(q) ->
            q |> String.replace_invalid() |> String.trim() |> take_utf8_bytes(256)

          _ ->
            ""
        end
      end

      defp escape_like(str) do
        str
        |> String.replace("\\\\", "\\\\\\\\")
        |> String.replace("%", "\\\\%")
        |> String.replace("_", "\\\\_")
      end

      defp parse_cursor(raw) do
        case parse_positive_int(raw) do
          {:ok, id} -> id
          :error -> nil
        end
      end

      defp normalize_request_id(id) when is_binary(id) and id != "", do: id
      defp normalize_request_id(_), do: nil

      defp parse_positive_int(id) when is_integer(id) and id > 0 and id <= @max_sqlite_int,
        do: {:ok, id}

      defp parse_positive_int(id) when is_binary(id) do
        case Integer.parse(id) do
          {n, ""} when n > 0 and n <= @max_sqlite_int -> {:ok, n}
          _ -> :error
        end
      end

      defp parse_positive_int(_), do: :error
    end
    """
  end

  defp render_home_screen(spec) do
    subtitle =
      if spec.intent == "",
        do: "Cross-platform Helyx.UI screen (Desktop & Mobile)",
        else: spec.intent

    """
    defmodule #{spec.module}.Screens.Home do
      @moduledoc \"\"\"
      Starter declarative cross-platform screen for #{spec.display_name}.

      Rendered natively on both Desktop and Mobile by `Helyx.UI.Extension`.
      \"\"\"

      @behaviour Helyx.UI.Screen

      alias Helyx.UI

      @subtitle #{inspect(subtitle, printable_limit: :infinity)}

      @impl true
      def meta do
        %{
          id: "home",
          title: "Home",
          icon: "list",
          default: true
        }
      end

      @impl true
      def render(_params, _ctx) do
        versions = Elixir.#{spec.module}.runtime_versions()

        UI.screen(
          #{inspect(spec.display_name)},
          [
            UI.callout(
              "Cross-platform declarative UI",
              "Edit lib/#{spec.app}/screens/home.ex and save — Desktop and paired Mobile devices update automatically.",
              tone: "info"
            ),
            UI.key_value(
              [
                %{label: "Product", value: #{inspect(spec.display_name)}},
                %{label: "App", value: ":#{spec.app}"},
                %{label: "Helyx", value: versions.helyx},
                %{label: "Plugins", value: versions.helyx_plugins}
              ],
              title: "Runtime"
            )
          ],
          subtitle: @subtitle,
          actions: [
            UI.open_chat("Ask Agent", prompt: "Help me build #{spec.display_name}", icon: "chat")
          ]
        )
      end
    end
    """
  end

  defp render_product_test(spec) do
    """
    defmodule #{spec.module}Test do
      use ExUnit.Case, async: false

      @moduletag :tmp_dir

      test "loads packaged manifest and live framework versions" do
        assert {:ok, manifest} = #{spec.module}.manifest()
        assert manifest["app"] == "#{spec.app}"
        assert manifest["name"] == #{inspect(spec.display_name)}

        versions = #{spec.module}.runtime_versions()
        assert versions.app != "unknown"
        assert versions.helyx != "unknown"
        assert versions.helyx_plugins != "unknown"
      end

      test "starter tool runs without API keys" do
        assert {:ok, raw} = #{spec.module}.Tools.Starter.run(%{}, ".")
        assert {:ok, decoded} = Helyx.JSON.decode(raw)
        assert decoded["app"] == "#{spec.app}"
      end

      test "boots Core, Hub, WebSocket, and ProductSupervisor confined to data_dir and locks against duplicates",
           %{tmp_dir: dir} do
        data_dir = Path.join(dir, "data")
        core_name = :"#{spec.app}_test_core_\#{System.unique_integer([:positive])}"

        {:ok, sup} =
          #{spec.module}.Application.start_product_tree(
            data_dir: data_dir,
            model: "fake/echo",
            supervisor_name: :"#{spec.app}_test_sup_\#{System.unique_integer([:positive])}",
            core_name: core_name,
            hub_name: :"#{spec.app}_test_hub_\#{System.unique_integer([:positive])}",
            server_name: server_name = :"#{spec.app}_test_srv_\#{System.unique_integer([:positive])}",
            product_supervisor_name:
              psup = :"#{spec.app}_test_psup_\#{System.unique_integer([:positive])}"
          )

        on_exit(fn ->
          if Process.alive?(sup), do: Supervisor.stop(sup, :shutdown, 5_000)
        end)

        assert #{spec.module}.Server.port(server_name) > 0
        assert File.regular?(Path.join(data_dir, "helyx.db"))
        assert File.regular?(Path.join(data_dir, "server.json"))
        assert %{mode: :full, running: true} = Helyx.ProductSupervisor.status(psup)#{render_ui_boot_assertions(spec)}

        # A second server on the same data_dir is rejected without disturbing the first.
        assert {:error, :already_running} =
                 #{spec.module}.Application.start_product_tree(
                   data_dir: data_dir,
                   model: "fake/echo",
                   supervisor_name: :"#{spec.app}_dup_sup_\#{System.unique_integer([:positive])}",
                   core_name: :"#{spec.app}_dup_core_\#{System.unique_integer([:positive])}",
                   hub_name: :"#{spec.app}_dup_hub_\#{System.unique_integer([:positive])}",
                   server_name: :"#{spec.app}_dup_srv_\#{System.unique_integer([:positive])}",
                   product_supervisor_name: :"#{spec.app}_dup_psup_\#{System.unique_integer([:positive])}"
                 )

        assert File.regular?(Path.join(data_dir, "server.json"))
      end

      test "releases server lock if WebSocket startup fails so retry succeeds", %{tmp_dir: dir} do
        data_dir = Path.join(dir, "retry_data")
        {:ok, occupied} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, reuseaddr: true])
        {:ok, busy_port} = :inet.port(occupied)

        prev_trap = Process.flag(:trap_exit, true)

        try do
          assert {:error, _} =
                   #{spec.module}.Application.start_product_tree(
                     data_dir: data_dir,
                     port: busy_port,
                     model: "fake/echo",
                     supervisor_name:
                       :"#{spec.app}_fail_sup_\#{System.unique_integer([:positive])}",
                     core_name: :"#{spec.app}_fail_core_\#{System.unique_integer([:positive])}",
                     hub_name: :"#{spec.app}_fail_hub_\#{System.unique_integer([:positive])}",
                     server_name: :"#{spec.app}_fail_srv_\#{System.unique_integer([:positive])}",
                     product_supervisor_name:
                       :"#{spec.app}_fail_psup_\#{System.unique_integer([:positive])}"
                   )

          receive do
            {:EXIT, _pid, _reason} -> :ok
          after
            0 -> :ok
          end
        after
          Process.flag(:trap_exit, prev_trap)
        end

        :ok = :gen_tcp.close(occupied)
        refute #{spec.module}.Server.running?(data_dir)

        {:ok, sup} =
          #{spec.module}.Application.start_product_tree(
            data_dir: data_dir,
            port: busy_port,
            model: "fake/echo",
            supervisor_name: :"#{spec.app}_ok_sup_\#{System.unique_integer([:positive])}",
            core_name: :"#{spec.app}_ok_core_\#{System.unique_integer([:positive])}",
            hub_name: :"#{spec.app}_ok_hub_\#{System.unique_integer([:positive])}",
            server_name: :"#{spec.app}_ok_srv_\#{System.unique_integer([:positive])}",
            product_supervisor_name:
              :"#{spec.app}_ok_psup_\#{System.unique_integer([:positive])}"
          )

        on_exit(fn ->
          if Process.alive?(sup), do: Supervisor.stop(sup, :shutdown, 5_000)
        end)

        assert #{spec.module}.Server.running?(data_dir)
      end
    end
    """
  end

  defp render_ui_boot_assertions(%{db: true, platforms: platforms}) do
    if has_ui_platform?(platforms) do
      """


        assert {:ok, %{"screens" => [%{"id" => "home"} | _]}} =
                 Helyx.ProductControl.invoke(core_name, "ui.screens", %{})

        assert {:ok, %{"status" => "ok"}} =
                 Helyx.ProductControl.invoke(core_name, "ui.action", %{
                   "screen" => "home",
                   "action" => "create",
                   "params" => %{"title" => "First item"},
                   "request_id" => "boot-req-1"
                 })

        assert {:ok, %{"status" => "ok"}} =
                 Helyx.ProductControl.invoke(core_name, "ui.action", %{
                   "screen" => "home",
                   "action" => "create",
                   "params" => %{"title" => "First item"},
                   "request_id" => "boot-req-1"
                 })

        assert {:ok,
                %{
                  "screen" => "home",
                  "tree" => %{
                    "type" => "screen",
                    "children" => [
                      %{"type" => "stat", "value" => "1"},
                      %{"type" => "list", "items" => [%{"id" => item_id, "title" => "First item"}]}
                    ]
                  }
                }} = Helyx.ProductControl.invoke(core_name, "ui.render", %{"screen" => "home"})

        assert {:ok, %{"status" => "ok"}} =
                 Helyx.ProductControl.invoke(core_name, "ui.action", %{
                   "screen" => "home",
                   "action" => "delete",
                   "params" => %{"id" => item_id}
                 })

        assert {:ok,
                %{
                  "tree" => %{
                    "children" => [
                      %{"type" => "stat", "value" => "0"},
                      %{"type" => "list", "items" => []}
                    ]
                  }
                }} = Helyx.ProductControl.invoke(core_name, "ui.render", %{"screen" => "home"})

        # Retrying the same request_id after delete is a safe no-op; reusing it with new input conflicts.
        assert {:ok, %{"status" => "ok"}} =
                 Helyx.ProductControl.invoke(core_name, "ui.action", %{
                   "screen" => "home",
                   "action" => "create",
                   "params" => %{"title" => "First item"},
                   "request_id" => "boot-req-1"
                 })

        assert {:ok, %{"tree" => %{"children" => [%{"value" => "0"}, %{"items" => []}]}}} =
                 Helyx.ProductControl.invoke(core_name, "ui.render", %{"screen" => "home"})

        assert {:ok, %{"status" => "conflict"}} =
                 Helyx.ProductControl.invoke(core_name, "ui.action", %{
                   "screen" => "home",
                   "action" => "create",
                   "params" => %{"title" => "Different item"},
                   "request_id" => "boot-req-1"
                 })
      """
      |> String.trim_trailing()
    else
      ""
    end
  end

  defp render_ui_boot_assertions(%{platforms: platforms}) do
    if has_ui_platform?(platforms) do
      """


        assert {:ok, %{"screens" => [%{"id" => "home"} | _]}} =
                 Helyx.ProductControl.invoke(core_name, "ui.screens", %{})

        assert {:ok, %{"screen" => "home", "tree" => %{"type" => "screen"}}} =
                 Helyx.ProductControl.invoke(core_name, "ui.render", %{"screen" => "home"})
      """
      |> String.trim_trailing()
    else
      ""
    end
  end

  defp render_desktop_tsconfig(spec) do
    type_dirs =
      case spec.helyx_path do
        nil ->
          [
            "../../deps/helyx_plugins/plugins/bundled/priv/desktop_types",
            "../../deps/helyx_plugins/priv/desktop_types"
          ]

        helyx_path ->
          [
            Path.join([helyx_path, "plugins", "bundled", "priv", "desktop_types"]),
            "../../deps/helyx_plugins/plugins/bundled/priv/desktop_types",
            "../../deps/helyx_plugins/priv/desktop_types"
          ]
      end

    type_paths = fn file -> Enum.map(type_dirs, &Path.join(&1, file)) end

    # Load ambient asset declarations unconditionally so screens without a `regions`
    # import still type-check CSS/image/font imports; pick one path for local checkouts
    # so `assets.d.ts` is never matched twice.
    asset_includes =
      case spec.helyx_path do
        nil ->
          type_paths.("assets.d.ts")

        helyx_path ->
          [Path.join([helyx_path, "plugins", "bundled", "priv", "desktop_types", "assets.d.ts"])]
      end

    config = %{
      "compilerOptions" => %{
        "target" => "ES2022",
        "lib" => ["ES2022", "DOM", "DOM.Iterable"],
        "module" => "ESNext",
        "moduleResolution" => "bundler",
        "jsx" => "react-jsx",
        "strict" => true,
        "noEmit" => true,
        "skipLibCheck" => true,
        "types" => [],
        "paths" => %{
          "react" => [
            "./node_modules/@types/react/index.d.ts",
            "../../node_modules/@types/react/index.d.ts"
            | type_paths.("react.d.ts")
          ],
          "react/jsx-runtime" => [
            "./node_modules/@types/react/jsx-runtime.d.ts",
            "../../node_modules/@types/react/jsx-runtime.d.ts"
            | type_paths.("react-jsx-runtime.d.ts")
          ],
          "react-dom" => [
            "./node_modules/@types/react-dom/index.d.ts",
            "../../node_modules/@types/react-dom/index.d.ts"
            | type_paths.("react-dom.d.ts")
          ],
          "@helyx/desktop-shell/shell/regions" => type_paths.("regions.d.ts"),
          "@helyx/desktop-shell/shell/icons" => type_paths.("icons.d.ts"),
          "@helyx/desktop-shell/shell/ui" => type_paths.("ui.d.ts"),
          "@helyx/desktop-shell/lib/invoke" => type_paths.("invoke.d.ts")
        }
      },
      "include" => ["./**/*.ts", "./**/*.tsx" | asset_includes]
    }

    encode_json_pretty(config) <> "\n"
  end

  defp render_desktop_product(spec) do
    intent_jsx =
      if spec.intent == "" do
        ""
      else
        "\n          <p>{#{JSON.encode!(spec.intent)}}</p>"
      end

    """
    // Desktop product UI for #{spec.display_name}.
    // Edit this file and save — `helyx dev` hot-reloads it in Helyx Desktop automatically.

    import { useState } from "react";
    import { Icon } from "@helyx/desktop-shell/shell/icons";
    import type { Product, ScreenContribution, ShellApi } from "@helyx/desktop-shell/shell/regions";

    function CustomScreen({ api }: { api: ShellApi }) {
      const [count, setCount] = useState(0);
      const connected = api.state.server.kind === "connected";

      return (
        <section className="screen-pad">
          <h1>#{spec.display_name}</h1>#{intent_jsx}
          <p>
            <Icon name="check" small /> Server: {connected ? "connected" : api.state.server.kind}
          </p>
          <p>
            <button type="button" className="btn ink" onClick={() => setCount((n) => n + 1)}>
              Clicks: {count}
            </button>
          </p>
          <p>Edit <code>clients/desktop/index.tsx</code> and save to see live hot-reload.</p>
        </section>
      );
    }

    const customScreen: ScreenContribution = {
      id: "custom",
      title: "Custom",
      component: CustomScreen,
    };

    export const product: Product = {
      id: #{inspect(spec.app)},
      name: #{inspect(spec.display_name)},
      workspace: "canvas",
      screens: [customScreen],
    };
    """
  end

  defp render_mobile_product(spec) do
    """
    // Mobile product contribution for #{spec.display_name}.
    // Boots in the neutral blank-canvas bare shell.

    import type { Product } from "@helyx/mobile-shell/shell/contributions";

    export const product: Product = {
      id: #{inspect(spec.app)},
      word: #{inspect(spec.display_name)},
      workspace: "canvas",
      screens: [],
    };

    export const PRODUCTS: Product[] = [product];
    """
  end

  defp render_mobile_entry(spec) do
    """
    // Mobile entrypoint for #{spec.display_name}.
    // Loads the product lazily inside ProductLoader so OTA safe mode stays intact.

    import { HelyxApp, type ProductLoader } from "@helyx/mobile-shell/App";

    const loadProduct: ProductLoader = () => {
      // eslint-disable-next-line @typescript-eslint/no-require-imports
      const mod = require("./index") as typeof import("./index");
      if (!Array.isArray(mod.PRODUCTS)) {
        throw new Error("#{spec.display_name} product exports are unavailable");
      }
      return { products: mod.PRODUCTS };
    };

    export default function App() {
      return <HelyxApp loadProducts={loadProduct} />;
    }
    """
  end

  defp render_readme(spec) do
    intent_line = if spec.intent == "", do: "", else: "\n#{spec.intent}\n"
    default_data_dir = "~/.helyx/products/#{spec.app}"
    has_ui? = has_ui_platform?(spec.platforms)
    has_custom_desktop? = spec.custom_ui and "desktop" in spec.platforms

    ui_summary =
      cond do
        has_custom_desktop? ->
          "opens the prebuilt Helyx Desktop app showing `lib/#{spec.app}/screens/home.ex` (`Helyx.UI`) and `clients/desktop/index.tsx`, and hot-reloads Elixir (`lib/`) and Desktop UI (`clients/desktop/`) changes on save."

        has_ui? ->
          "opens the prebuilt Helyx Desktop app rendering `lib/#{spec.app}/screens/home.ex` (`Helyx.UI`), and hot-reloads Elixir (`lib/`) changes on save across Desktop and paired Mobile devices."

        true ->
          "and hot-reloads Elixir (`lib/`) changes on save."
      end

    mobile_note =
      if has_ui? do
        " Your `Helyx.UI` screens appear immediately on Mobile with zero Expo build."
      else
        ""
      end

    """
    # #{spec.display_name}
    #{intent_line}
    A standalone Helyx product generated by `helyx_cli` #{Catalog.generator_version()}.

    ## Run locally

    ```bash
    helyx dev
    ```

    `helyx dev` fetches dependencies on first run, boots `Helyx.Core`, `Helyx.Hub`, `Helyx.Transport.WebSocket`, and `Helyx.ProductSupervisor` (writing `#{default_data_dir}/server.json`), #{ui_summary}

    To run headless without opening Desktop:

    ```bash
    helyx dev --no-desktop
    ```

    Run tests with:

    ```bash
    mix test
    ```

    ## Connect Mobile / Remote Devices

    Start with the public TLS listener enabled on your LAN (or pass `--public-address <tailscale-host:port>`):

    ```bash
    helyx dev --public
    ```

    Then open **Desktop → Settings → Servers & Devices → Create pairing QR** and scan the QR code with Helyx Mobile.#{mobile_note}

    ## Configuration (runtime environment variables)

    - `HELYX_DATA_DIR` — data folder for `helyx.db`, `server.json`, `server.lock.db`, `tls/`, and safe-mode state (default `#{default_data_dir}`)
    - `HELYX_PORT` — loopback WebSocket port (default `0`, OS-assigned)
    - `HELYX_PUBLIC_LISTEN` — set to `auto`, an IP, or `ip:port` to enable the pinned TLS public listener for remote pairing (default disabled)
    - `HELYX_PUBLIC_ADDRESS` — explicit advertised `host:port` or `[ipv6]:port` for pairing links (overrides LAN auto-detection)
    - `HELYX_PUBLIC_PORT` — override local public TLS bind port `1..65535` (otherwise persisted in `<data_dir>/tls/public_port`)
    - `HELYX_MODEL` — default model ref (default `#{spec.model}`)
    - `HELYX_SOURCE_DIR` — optional source checkout path for strict edit boundaries (`outside: :deny`) and live reload (defaults to the project root in `:dev` with `outside: :ask`)

    ## Build a standalone release

    ```bash
    MIX_ENV=prod mix release
    HELYX_DATA_DIR=/tmp/#{spec.app}-data _build/prod/rel/#{spec.app}/bin/#{spec.app} start
    ```
    """
  end

  defp render_agents_md(spec) do
    guides_path =
      case spec.helyx_path do
        nil -> "deps/helyx_plugins/plugins/bundled/priv/guides/"
        helyx_path -> Path.join([helyx_path, "plugins", "bundled", "priv", "guides"]) <> "/"
      end

    client_block = render_agents_client_block(spec)
    ui_section = render_agents_ui_section(spec)

    """
    # AGENTS.md

    #{spec.display_name} (`:#{spec.app}`, module `#{spec.module}`) is a standalone Helyx product.
    `CLAUDE.md` imports this file; treat this file as developer-owned project policy.

    ## Project layout

    - `priv/helyx_manifest.json` — product metadata and dependency requirements
    - `lib/#{spec.app}.ex` — root product module (`plugins/0`, `children/1`, `wire_extensions/0`)
    - `lib/#{spec.app}/tools/` — product-owned `Helyx.Tool` modules#{client_block}#{ui_section}

    ## Versioned Helyx guides & live control (read before modifying this app)

    - **Inside the running app:** call the `product` tool (`action: "guide"`, `topic`: `"extend"` | `"ui_screens"` | `"reload_and_safety"` | an allowlisted `Helyx.*` API module such as `"Helyx.UI"` or `"Helyx.Transport.WebSocket.Extension"`) and `product` (`action: "status"` / `"reload"`).
    - **From an external coding agent (CLI or MCP):** prefer `helyx guide <topic>` or MCP `helyx_run` (`action: "guide"`) to get version-matched guides with live BEAM API signatures, or read `#{guides_path}` (`extend.md`, `ui_screens.md`, `reload_and_safety.md`). Start the dev loop with `helyx dev`, and inspect, hot-reload, or invoke product ops via `helyx status`, `helyx reload`, `helyx ops`, `helyx op <name> [json]` (or `helyx mcp` with `helyx_discover` + `helyx_run`).

    ## Guardrails

    - Keep all product modules under `#{spec.module}.*` (never define modules under `Helyx.*`).
    - `.tool-versions` pins Elixir `#{Catalog.elixir_version()}` and Erlang `#{Catalog.erlang_version()}`. Run `mix test` (or `mise x -- mix test` if your default shell `mix` is older) to verify changes.
    - `product` (`action: "reload"`, optional `scope`: `"all"` | `"server"` | `"ui"`) compiles and hot-reloads Elixir product code (including `Helyx.UI` screens) and optional Desktop TSX (`clients/desktop/`); `mix.exs`/`mix.lock` changes require a restart.
    """
  end

  defp render_agents_client_block(spec) do
    lines =
      [
        if(has_ui_platform?(spec.platforms),
          do:
            "- `lib/#{spec.app}/screens/` — declarative cross-platform `Helyx.UI.Screen` modules (rendered natively on Desktop and Mobile)"
        ),
        if(spec.custom_ui and "desktop" in spec.platforms,
          do:
            "- `clients/desktop/index.tsx` — optional custom Desktop TSX screens (type-check with `tsc --noEmit -p clients/desktop/tsconfig.json`)"
        ),
        if(spec.custom_ui and "mobile" in spec.platforms,
          do: "- `clients/mobile/index.ts` — optional custom Mobile React Native screens"
        )
      ]
      |> Enum.reject(&is_nil/1)

    case lines do
      [] -> ""
      items -> "\n" <> Enum.join(items, "\n")
    end
  end

  defp render_agents_ui_section(spec) do
    if has_ui_platform?(spec.platforms) do
      """

      ## UI & Cross-Platform Model

      - **Prefer `Helyx.UI` first:** define screens once in `lib/#{spec.app}/screens/` (`@behaviour Helyx.UI.Screen`) and register them in `Helyx.UI.Extension`. Both Helyx Desktop and Helyx Mobile render them natively on hot reload with zero Node/Expo build step.
      - **Inline chat visuals:** return display-only blocks via `Helyx.UI.to_ui_block/2`, or sandboxed custom HTML widgets via `Helyx.UIBlocks.html/3`.
      - **Custom client UI (escape hatch):** only add `clients/desktop/index.tsx` or `clients/mobile/` (or scaffold with `--custom-ui`) when you need bespoke native/React components.
      - **Mobile pairing:** run `helyx dev --public` (or `--public-address <host:port>`) and scan the QR code from Desktop **Settings → Servers & Devices → Create pairing QR**.
      """
    else
      ""
    end
  end

  defp encode_json_pretty(map) when is_map(map) do
    entries =
      map
      |> Enum.sort_by(fn {k, _} -> k end)
      |> Enum.map_join(",\n", fn {k, v} ->
        "  #{JSON.encode!(k)}: #{encode_json_value(v, 2)}"
      end)

    "{\n#{entries}\n}"
  end

  defp encode_json_value(map, indent) when is_map(map) do
    pad = String.duplicate(" ", indent + 2)
    close = String.duplicate(" ", indent)

    entries =
      map
      |> Enum.sort_by(fn {k, _} -> k end)
      |> Enum.map_join(",\n", fn {k, v} ->
        "#{pad}#{JSON.encode!(k)}: #{encode_json_value(v, indent + 2)}"
      end)

    "{\n#{entries}\n#{close}}"
  end

  defp encode_json_value(value, _indent), do: JSON.encode!(value)
end
