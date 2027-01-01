defmodule HelyxCLI.ServerRuntime do
  @moduledoc false
  # Resolves, downloads (with SHA-256 verification), caches, and uses the
  # prebuilt Helyx server runtime (relocatable OTP + Elixir + Hex/Rebar +
  # precompiled framework apps + esbuild) for zero-setup `helyx dev`.

  alias HelyxCLI.{Catalog, CodeBridge}

  @app_name_re ~r/\A[a-z][a-z0-9_]*\z/
  @max_app_name_bytes 255
  @tag_re ~r/\A[A-Za-z0-9._-]+\z/
  @sha_re ~r/\A[0-9a-f]{64}\z/
  @stage_pid_re ~r/\A(\d+)-[0-9a-f]+\z/
  @http_marker "__HELYX_HTTP__:"
  @default_base_url "https://github.com/#{Catalog.github_repo()}/releases/download"
  @framework_apps MapSet.new([:helyx, :helyx_plugins])
  @stripped_otp_apps MapSet.new([
                       :wx,
                       :megaco,
                       :diameter,
                       :snmp,
                       :observer,
                       :debugger,
                       :et,
                       :reltool,
                       :common_test,
                       :edoc,
                       :erl_docgen,
                       :eldap,
                       :ftp,
                       :tftp,
                       :jinterface,
                       :odbc,
                       :dialyzer
                     ])
  @allowed_project_keys MapSet.new([
                          :app,
                          :version,
                          :elixir,
                          :start_permanent,
                          :deps,
                          :releases,
                          :name,
                          :description
                        ])
  @default_compile_timeout_ms 120_000
  @default_probe_timeout_ms 10_000
  @max_compile_output_bytes 16_384
  @max_symlink_depth 32

  @type os_kind :: :macos | :linux
  @type target :: %{triple: String.t(), kind: os_kind()}
  @type resolved :: %{
          root: Path.t(),
          elixir: Path.t(),
          elixirc: Path.t(),
          mix: Path.t(),
          erl: Path.t(),
          esbuild: Path.t(),
          framework_dir: Path.t(),
          framework_lib: Path.t(),
          compile_exs: Path.t(),
          boot_exs: Path.t(),
          mix_home: Path.t(),
          tag: String.t() | :custom,
          version: String.t(),
          elixir_version: String.t()
        }

  @doc "Validates an OTP application name string before using it in filesystem paths or atom conversion."
  @spec valid_app_name?(term()) :: boolean()
  def valid_app_name?(app) when is_binary(app) do
    byte_size(app) in 1..@max_app_name_bytes and Regex.match?(@app_name_re, app)
  end

  def valid_app_name?(_other), do: false

  @doc "Detects the host OS/architecture triple for prebuilt Helyx server runtimes."
  @spec target_triple(keyword()) :: {:ok, target()} | {:error, String.t()}
  def target_triple(opts \\ []) do
    os_type = Keyword.get_lazy(opts, :os_type, &:os.type/0)

    arch =
      Keyword.get_lazy(opts, :arch, fn ->
        :erlang.system_info(:system_architecture)
        |> List.to_string()
        |> String.split("-")
        |> hd()
      end)

    case {os_type, arch} do
      {{:unix, :darwin}, a} when a in ["aarch64", "arm64", "arm"] ->
        {:ok, %{triple: "aarch64-apple-darwin", kind: :macos}}

      {{:unix, :darwin}, a} when a in ["x86_64", "amd64"] ->
        {:ok, %{triple: "x86_64-apple-darwin", kind: :macos}}

      {{:unix, :linux}, a} when a in ["x86_64", "amd64"] ->
        {:ok, %{triple: "x86_64-unknown-linux-gnu", kind: :linux}}

      {{:unix, :linux}, a} when a in ["aarch64", "arm64"] ->
        {:ok, %{triple: "aarch64-unknown-linux-gnu", kind: :linux}}

      {os, a} ->
        {:error,
         "prebuilt Helyx server runtime is not available for #{inspect(os)}/#{a}; install Elixir #{Catalog.elixir_version()} / OTP #{Catalog.erlang_version()} or pass `--runtime-dir <path>`"}
    end
  end

  @doc "Ensures a matching Helyx server runtime is available locally, downloading if needed."
  @spec ensure_installed(keyword()) :: {:ok, resolved()} | {:error, String.t()}
  def ensure_installed(opts \\ []) do
    get_env = Keyword.get(opts, :get_env, &System.get_env/1)
    override = Keyword.get(opts, :runtime_dir) || blank_to_nil(get_env.("HELYX_RUNTIME_DIR"))

    if is_binary(override) do
      resolve_override(override)
    else
      with {:ok, target} <- target_triple(opts),
           {:ok, tag} <- resolve_tag(opts, get_env) do
        resolve_or_download(target, tag, opts, get_env)
      end
    end
  end

  @doc "Verifies that the installed runtime's `elixir` / BEAM binary actually executes on this host (catching glibc or arch mismatches before committing to Runtime Mode)."
  @spec verify_executable(resolved(), keyword()) :: :ok | {:error, String.t()}
  def verify_executable(runtime, opts \\ []) do
    case Keyword.get(opts, :verify_runtime) do
      fun when is_function(fun, 1) ->
        fun.(runtime)

      _ ->
        timeout_ms = Keyword.get(opts, :probe_timeout_ms, @default_probe_timeout_ms)
        env = runtime_env(runtime, opts)

        case run_bounded_cmd(
               runtime.elixir,
               [
                 "-e",
                 "1 = byte_size(:crypto.strong_rand_bytes(1)); {:ok, c} = Exqlite.Sqlite3.open(\":memory:\"); :ok = Exqlite.Sqlite3.close(c)"
               ],
               runtime.root,
               env,
               timeout_ms,
               4_096,
               "helyx-runtime-probe",
               opts
             ) do
          {:ok, _out, 0} ->
            :ok

          {:ok, out, status} ->
            {:error, "prebuilt runtime failed host check (exit #{status}): #{String.trim(out)}"}

          {:timeout, _out} ->
            {:error, "prebuilt runtime failed host check (timed out)"}
        end
    end
  end

  @doc "Returns true when `mix.exs` matches the standard framework-only scaffold shape and version requirements for the target runtime."
  @spec product_uses_only_framework_deps?(Path.t(), resolved() | keyword()) :: boolean()
  def product_uses_only_framework_deps?(project_dir, runtime_or_opts \\ [])

  def product_uses_only_framework_deps?(project_dir, runtime_or_opts)
      when is_binary(project_dir) do
    {rt_ver, rt_elixir} = target_versions(runtime_or_opts)
    mix_exs = Path.join(project_dir, "mix.exs")

    with {:ok, raw} <- File.read(mix_exs),
         {:ok, ast} <- Code.string_to_quoted(raw),
         false <- contains_alias?(ast),
         {:ok, proj_kw} <- extract_single_keyword_fn(ast, :project),
         true <- allowed_project_keys?(proj_kw),
         true <- static_project_metadata?(ast, proj_kw),
         true <- compatible_elixir_req?(Keyword.fetch(proj_kw, :elixir), rt_elixir),
         true <- compatible_application_fn?(ast),
         {:ok, deps_list} <- resolve_project_deps_list(ast, Keyword.fetch(proj_kw, :deps)),
         true <- deps_list != [] do
      Enum.all?(deps_list, &standard_framework_dep?(&1, rt_ver))
    else
      _ -> false
    end
  end

  @doc "Compiles the product's `lib/**/*.ex` into an isolated per-launch build directory using the runtime's `compile.exs` (loading `config/config.exs`) and writes `<app>.app` + `priv` link."
  @spec compile_product(
          resolved(),
          Path.t(),
          %{
            required(:app) => String.t(),
            optional(:module) => String.t() | nil,
            optional(atom()) => term()
          },
          keyword()
        ) :: {:ok, Path.t()} | {:error, String.t()}
  def compile_product(runtime, project_dir, manifest, opts \\ []) do
    app_str = manifest.app

    if valid_app_name?(app_str) do
      do_compile_product(runtime, project_dir, manifest, app_str, opts)
    else
      {:error, "invalid OTP application name #{inspect(app_str)}"}
    end
  end

  defp do_compile_product(runtime, project_dir, manifest, app_str, opts) do
    sources =
      project_dir
      |> Path.join("lib/**/*.ex")
      |> Path.wildcard()
      |> Enum.map(&Path.relative_to(&1, project_dir))
      |> Enum.sort()

    if sources == [] do
      {:error, "no .ex source files found under #{Path.join(project_dir, "lib")}"}
    else
      compile_into_isolated_run(runtime, project_dir, manifest, app_str, sources, opts)
    end
  end

  defp compile_into_isolated_run(runtime, project_dir, manifest, app_str, sources, opts) do
    app_atom = String.to_atom(app_str)
    builds_root = Path.expand(Path.join([project_dir, "_build", "helyx_runtime"]))
    sweep_stale_builds(builds_root)

    rand = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    run_dir = Path.join(builds_root, "run-#{System.pid()}-#{rand}")
    app_dir = Path.join([run_dir, "lib", app_str])
    ebin = Path.join(app_dir, "ebin")

    with :ok <- verify_strict_descendant(ebin, builds_root),
         :ok <- wrap_plain_io(File.mkdir_p(ebin), "could not create #{ebin}"),
         :ok <- sync_priv_link(project_dir, app_dir),
         :ok <- write_app_file(project_dir, ebin, app_atom, manifest, []),
         :ok <- run_runtime_compile(runtime, project_dir, ebin, sources, opts),
         {:ok, modules} <- read_compiled_modules(ebin),
         :ok <- write_app_file(project_dir, ebin, app_atom, manifest, modules) do
      {:ok, ebin}
    else
      {:error, _} = err ->
        _ = File.rm_rf(run_dir)
        err
    end
  end

  @doc "Environment overrides for running a product in fast Runtime Mode (`elixir boot.exs` + `elixirc` reload)."
  @spec runtime_env(resolved(), keyword()) :: [{String.t(), String.t() | nil}]
  def runtime_env(runtime, opts \\ []) do
    [
      {"PATH", prepend_runtime_path(runtime, opts)},
      {"ERL_LIBS", runtime.framework_lib},
      {"HELYX_RUNTIME_FRAMEWORK_DIR", runtime.framework_dir},
      {"MIX_HOME", runtime.mix_home},
      {"HEX_HOME", resolve_hex_home(opts)}
    ]
  end

  @doc "Toolchain map (`%{mix, env}`) for running Mix Mode with the bundled Elixir/OTP/Hex (custom Hex deps escape hatch)."
  @spec bundled_mix_toolchain(resolved(), keyword()) ::
          %{mix: Path.t(), env: [{String.t(), String.t() | nil}]}
  def bundled_mix_toolchain(runtime, opts \\ []) do
    env = [
      {"PATH", prepend_runtime_path(runtime, opts)},
      {"MIX_HOME", runtime.mix_home},
      {"HEX_HOME", resolve_hex_home(opts)},
      {"ERL_LIBS", nil},
      {"HELYX_RUNTIME_FRAMEWORK_DIR", nil}
    ]

    %{mix: runtime.mix, env: env}
  end

  @doc "Parses a `RUNTIME-SHA256SUMS.txt` file and returns the expected 64-hex SHA for `filename`."
  @spec parse_checksum(String.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def parse_checksum(content, filename) when is_binary(content) and is_binary(filename) do
    result =
      content
      |> String.split(["\r\n", "\n"], trim: true)
      |> Enum.find_value(&match_checksum_line(&1, filename))

    case result do
      nil -> {:error, "checksum for #{filename} not found in RUNTIME-SHA256SUMS.txt"}
      sha -> {:ok, sha}
    end
  end

  @doc "Computes the lowercase hex SHA-256 digest of a file in streaming chunks."
  @spec sha256_file(Path.t()) :: {:ok, String.t()} | {:error, String.t()}
  def sha256_file(path) do
    digest =
      path
      |> File.stream!(65_536)
      |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)

    {:ok, digest}
  rescue
    e in File.Error ->
      {:error, "could not hash #{path}: #{Exception.message(e)}"}
  end

  @doc "Validates `tar -tzf` entry paths against absolute paths, traversal, and unexpected prefixes."
  @spec validate_tar_entries([String.t()], String.t()) :: :ok | {:error, String.t()}
  def validate_tar_entries(entries, expected_root) do
    prefix = expected_root <> "/"

    bad =
      Enum.find(entries, fn raw ->
        entry = String.trim_leading(raw, "./")
        segments = String.split(entry, "/")

        entry == "" or
          String.starts_with?(raw, "/") or
          ".." in segments or
          not (entry == expected_root or String.starts_with?(entry, prefix))
      end)

    case bad do
      nil -> :ok
      entry -> {:error, "refusing unsafe server runtime archive entry: #{inspect(entry)}"}
    end
  end

  @doc false
  @spec sweep_stale_stages(Path.t()) :: :ok
  def sweep_stale_stages(cache_root), do: sweep_prefixed_dirs(cache_root, ".stage-")

  @doc false
  @spec sweep_stale_builds(Path.t()) :: :ok
  def sweep_stale_builds(builds_root), do: sweep_prefixed_dirs(builds_root, "run-")

  # AST helpers (safe static inspection of mix.exs — never Code.eval_file)

  defp target_versions(%{version: ver, elixir_version: ex_ver})
       when is_binary(ver) and is_binary(ex_ver),
       do: {ver, ex_ver}

  defp target_versions(opts) when is_list(opts) do
    ver = Keyword.get(opts, :version, Catalog.generator_version())
    ex_ver = Keyword.get(opts, :elixir_version, default_elixir_semver())
    {ver, ex_ver}
  end

  defp default_elixir_semver do
    Catalog.elixir_version() |> String.split("-otp-", parts: 2) |> hd()
  end

  defp extract_single_keyword_fn(ast, fn_name) do
    case extract_zero_arity_clauses(ast, fn_name) do
      [body] when is_list(body) ->
        if Keyword.keyword?(body), do: {:ok, body}, else: :error

      _ ->
        :error
    end
  end

  defp extract_zero_arity_clauses(ast, fn_name) do
    {_ast, clauses} =
      Macro.prewalk(ast, [], fn
        {def_kind, _, [{^fn_name, _, args}, [do: body]]} = node, acc
        when def_kind in [:def, :defp] and (is_nil(args) or args == []) ->
          {node, [body | acc]}

        node, acc ->
          {node, acc}
      end)

    clauses
  end

  defp contains_alias?(ast) do
    {_ast, found?} =
      Macro.prewalk(ast, false, fn
        {:alias, _, _} = node, _acc ->
          {node, true}

        {:require, _, [_, opts]} = node, acc when is_list(opts) ->
          if Keyword.keyword?(opts) and Keyword.has_key?(opts, :as),
            do: {node, true},
            else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    found?
  end

  defp static_project_metadata?(ast, proj_kw) do
    valid_app? =
      case Keyword.fetch(proj_kw, :app) do
        :error -> true
        {:ok, atom} when is_atom(atom) -> valid_app_name?(Atom.to_string(atom))
        _ -> false
      end

    valid_version? =
      case Keyword.fetch(proj_kw, :version) do
        :error ->
          true

        {:ok, vsn} when is_binary(vsn) ->
          true

        {:ok, {:@, _, [{:version, _, nil}]}} ->
          is_binary(extract_version_attr(ast))

        _ ->
          false
      end

    valid_app? and valid_version?
  end

  defp extract_version_attr(ast) do
    {_ast, found} =
      Macro.prewalk(ast, nil, fn
        {:@, _, [{:version, _, [v]}]} = node, nil when is_binary(v) -> {node, v}
        node, acc -> {node, acc}
      end)

    found
  end

  defp allowed_project_keys?(proj_kw) do
    Enum.all?(proj_kw, fn {k, _v} -> MapSet.member?(@allowed_project_keys, k) end)
  end

  defp compatible_elixir_req?(:error, _rt_elixir), do: true

  defp compatible_elixir_req?({:ok, req}, rt_elixir) when is_binary(req) do
    match_version_req?(rt_elixir, req)
  end

  defp compatible_elixir_req?({:ok, _non_literal}, _rt_elixir), do: false

  defp compatible_application_fn?(ast) do
    case extract_zero_arity_clauses(ast, :application) do
      [] ->
        true

      [kw] when is_list(kw) ->
        Keyword.keyword?(kw) and Enum.all?(kw, &allowed_application_entry?/1)

      _ ->
        false
    end
  end

  defp allowed_application_entry?({:extra_applications, apps}) when is_list(apps) do
    Enum.all?(apps, fn app -> is_atom(app) and not MapSet.member?(@stripped_otp_apps, app) end)
  end

  defp allowed_application_entry?({:mod, {{:__aliases__, _, parts}, []}}) when is_list(parts),
    do: Enum.all?(parts, &is_atom/1)

  defp allowed_application_entry?(_other), do: false

  defp resolve_project_deps_list(ast, {:ok, {:deps, _, args}}) when is_nil(args) or args == [] do
    case extract_zero_arity_clauses(ast, :deps) do
      [list] when is_list(list) -> {:ok, list}
      _ -> :error
    end
  end

  defp resolve_project_deps_list(_ast, {:ok, list}) when is_list(list), do: {:ok, list}
  defp resolve_project_deps_list(_ast, _other), do: :error

  defp standard_framework_dep?({dep, opts}, _rt_ver) when is_atom(dep) and is_list(opts) do
    MapSet.member?(@framework_apps, dep) and standard_framework_dep_opts?(dep, opts)
  end

  defp standard_framework_dep?({dep, req}, rt_ver) when is_atom(dep) and is_binary(req) do
    MapSet.member?(@framework_apps, dep) and match_version_req?(rt_ver, req)
  end

  defp standard_framework_dep?({:{}, _, [dep, req, opts]}, rt_ver)
       when is_atom(dep) and is_binary(req) and is_list(opts) do
    MapSet.member?(@framework_apps, dep) and match_version_req?(rt_ver, req) and
      standard_framework_dep_opts?(dep, opts)
  end

  defp standard_framework_dep?(_other, _rt_ver), do: false

  defp match_version_req?(version_str, req_str) do
    with {:ok, ver} <- Version.parse(version_str),
         {:ok, req} <- Version.parse_requirement(req_str) do
      Version.match?(ver, req)
    else
      _ -> false
    end
  end

  defp standard_framework_dep_opts?(dep, opts) do
    Keyword.keyword?(opts) and
      Enum.all?(opts, fn
        {:github, repo} -> repo == Catalog.github_repo()
        {:branch, branch} -> branch == Catalog.default_branch()
        {:subdir, "plugins/bundled"} -> dep == :helyx_plugins
        {:override, val} when is_boolean(val) -> true
        _ -> false
      end)
  end

  defp read_mix_app_metadata(project_dir, manifest) do
    default_mod =
      case manifest[:module] do
        mod when is_binary(mod) and mod != "" -> Module.concat([Elixir, mod, Application])
        _ -> nil
      end

    defaults = %{vsn: "0.1.0", mod: default_mod, extra_applications: [:logger, :crypto]}

    with {:ok, raw} <- File.read(Path.join(project_dir, "mix.exs")),
         {:ok, ast} <- Code.string_to_quoted(raw) do
      %{
        vsn: extract_version(ast) || defaults.vsn,
        mod: extract_app_mod(ast) || defaults.mod,
        extra_applications: extract_extra_applications(ast) || defaults.extra_applications
      }
    else
      _ -> defaults
    end
  end

  defp extract_version(ast) do
    case extract_single_keyword_fn(ast, :project) do
      {:ok, proj_kw} -> extract_project_version(ast, proj_kw)
      :error -> nil
    end
  end

  defp extract_project_version(ast, proj_kw) do
    case Keyword.get(proj_kw, :version) do
      v when is_binary(v) -> v
      {:@, _, [{:version, _, nil}]} -> extract_version_attr(ast)
      _ -> nil
    end
  end

  defp extract_app_mod(ast) do
    {_ast, found} =
      Macro.prewalk(ast, nil, fn
        {:mod, {{:__aliases__, _, parts}, []}} = node, nil ->
          if Enum.all?(parts, &is_atom/1), do: {node, Module.concat(parts)}, else: {node, nil}

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp extract_extra_applications(ast) do
    {_ast, found} =
      Macro.prewalk(ast, nil, fn
        {:extra_applications, apps} = node, nil when is_list(apps) ->
          if Enum.all?(apps, &is_atom/1), do: {node, apps}, else: {node, nil}

        node, acc ->
          {node, acc}
      end)

    found
  end

  # Product compilation helpers

  defp run_runtime_compile(runtime, project_dir, ebin, sources, opts) do
    timeout_ms = Keyword.get(opts, :compile_timeout_ms, @default_compile_timeout_ms)
    env = runtime_env(runtime, opts)
    args = [runtime.compile_exs, project_dir, ebin | sources]

    case run_bounded_cmd(
           runtime.elixir,
           args,
           project_dir,
           env,
           timeout_ms,
           @max_compile_output_bytes,
           "helyx-runtime-compile",
           opts
         ) do
      {:ok, _out, 0} ->
        :ok

      {:ok, out, status} ->
        {:error,
         "failed to compile product with runtime compiler (exit #{status}):\n#{String.trim(out)}"}

      {:timeout, out} ->
        {:error, "product compilation timed out after #{timeout_ms}ms:\n#{String.trim(out)}"}
    end
  end

  defp run_bounded_cmd(exe, cmd_args, cd, extra_env, timeout_ms, max_bytes, label, opts) do
    runner = Keyword.get(opts, :run_cmd)

    if is_function(runner, 3) do
      env_opts = CodeBridge.clean_cmd_env_opts(extra_env, opts)
      {out, status} = runner.(exe, cmd_args, [cd: cd, stderr_to_stdout: true] ++ env_opts)
      {:ok, sanitize_tail(out, max_bytes), status}
    else
      sh = System.find_executable("sh") || "/bin/sh"
      args = ["-c", CodeBridge.child_wrapper(), label, System.pid(), exe | cmd_args]
      env_opts = CodeBridge.clean_env_opts(extra_env, opts)

      port =
        Port.open(
          {:spawn_executable, sh},
          [:binary, :exit_status, :stderr_to_stdout, {:cd, cd}, {:args, args}] ++ env_opts
        )

      deadline = System.monotonic_time(:millisecond) + timeout_ms

      case collect_bounded_port(port, "", max_bytes, deadline) do
        {:ok, acc, status} -> {:ok, sanitize_tail(acc, max_bytes), status}
        {:timeout, acc} -> {:timeout, sanitize_tail(acc, max_bytes)}
      end
    end
  end

  defp collect_bounded_port(port, acc, max_bytes, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      stop_port(port)
      {:timeout, acc}
    else
      receive do
        {^port, {:data, chunk}} ->
          collect_bounded_port(port, keep_tail(acc <> chunk, max_bytes), max_bytes, deadline)

        {^port, {:exit_status, status}} ->
          {:ok, acc, status}
      after
        remaining ->
          stop_port(port)
          {:timeout, acc}
      end
    end
  end

  defp keep_tail(bin, max_bytes) when byte_size(bin) <= max_bytes, do: bin

  defp keep_tail(bin, max_bytes) do
    binary_part(bin, byte_size(bin) - max_bytes, max_bytes)
  end

  defp sanitize_tail(bin, max_bytes) do
    bin |> keep_tail(max_bytes) |> String.replace_invalid()
  end

  defp stop_port(port) do
    if Port.info(port) != nil do
      os_pid = port_os_pid(port)
      if os_pid, do: send_signal("-TERM", os_pid)
      await_or_kill_port(port, os_pid)
    end

    drain_port_messages(port)
  end

  defp port_os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} when is_integer(pid) -> pid
      _ -> nil
    end
  end

  defp send_signal(flag, os_pid) do
    _ = System.cmd("kill", [flag, Integer.to_string(os_pid)], stderr_to_stdout: true)
    :ok
  end

  defp await_or_kill_port(port, os_pid) do
    deadline = System.monotonic_time(:millisecond) + 2_000
    wait_port_exit(port, os_pid, deadline)
  end

  defp wait_port_exit(port, os_pid, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      if os_pid, do: send_signal("-KILL", os_pid)
      close_port_quietly(port)
    else
      receive do
        {^port, {:data, _chunk}} -> wait_port_exit(port, os_pid, deadline)
        {^port, {:exit_status, _}} -> :ok
      after
        remaining ->
          if os_pid, do: send_signal("-KILL", os_pid)
          close_port_quietly(port)
      end
    end
  end

  defp drain_port_messages(port) do
    receive do
      {^port, _msg} -> drain_port_messages(port)
    after
      0 -> :ok
    end
  end

  defp close_port_quietly(port) do
    Port.close(port)
  catch
    _, _ -> :ok
  end

  defp read_compiled_modules(ebin) do
    case File.ls(ebin) do
      {:ok, files} ->
        files
        |> Enum.filter(&String.ends_with?(&1, ".beam"))
        |> Enum.sort()
        |> read_beam_modules(ebin, [])

      {:error, reason} ->
        {:error, "could not list #{ebin}: #{:file.format_error(reason)}"}
    end
  end

  defp read_beam_modules([], _ebin, acc), do: {:ok, Enum.reverse(acc)}

  defp read_beam_modules([file | rest], ebin, acc) do
    path = Path.join(ebin, file)

    with {:ok, bin} <- File.read(path),
         {:ok, {mod, _}} <- :beam_lib.chunks(bin, []) do
      read_beam_modules(rest, ebin, [mod | acc])
    else
      {:error, reason} ->
        {:error, "could not read compiled beam #{path}: #{inspect(reason)}"}

      {:error, :beam_lib, reason} ->
        {:error, "invalid compiled beam #{path}: #{inspect(reason)}"}
    end
  end

  defp write_app_file(project_dir, ebin, app_atom, manifest, modules) do
    meta = read_mix_app_metadata(project_dir, manifest)

    apps =
      ([:kernel, :stdlib, :elixir, :logger, :crypto, :helyx, :helyx_plugins] ++
         meta.extra_applications)
      |> Enum.uniq()

    base = [
      description: String.to_charlist(manifest.app),
      vsn: String.to_charlist(meta.vsn),
      modules: modules,
      registered: [],
      applications: apps
    ]

    props = if meta.mod, do: base ++ [mod: {meta.mod, []}], else: base
    content = :io_lib.format("~tp.~n", [{:application, app_atom, props}]) |> IO.iodata_to_binary()
    dest = Path.join(ebin, "#{app_atom}.app")
    tmp = "#{dest}.tmp-#{System.unique_integer([:positive])}"

    with :ok <- wrap_plain_io(File.write(tmp, content, [:binary]), "could not write #{dest}"),
         :ok <- wrap_plain_io(File.rename(tmp, dest), "could not write #{dest}") do
      :ok
    else
      err ->
        _ = File.rm(tmp)
        err
    end
  end

  defp sync_priv_link(project_dir, app_dir) do
    src_priv = Path.join(project_dir, "priv")
    dest_priv = Path.join(app_dir, "priv")

    if File.dir?(src_priv) do
      case File.read_link(dest_priv) do
        {:ok, ^src_priv} ->
          :ok

        {:ok, _other} ->
          _ = File.rm(dest_priv)
          wrap_plain_io(File.ln_s(src_priv, dest_priv), "could not link priv directory")

        {:error, :enoent} ->
          wrap_plain_io(File.ln_s(src_priv, dest_priv), "could not link priv directory")

        {:error, _} ->
          :ok
      end
    else
      _ = File.rm(dest_priv)
      :ok
    end
  end

  defp verify_strict_descendant(path, root) do
    expanded_root = Path.expand(root)
    expanded_path = Path.expand(path)

    if String.starts_with?(expanded_path, expanded_root <> "/"),
      do: :ok,
      else: {:error, "refusing build path outside #{expanded_root}: #{inspect(path)}"}
  end

  # Environment helpers

  defp prepend_runtime_path(runtime, opts) do
    dirs = [
      Path.join(runtime.root, "bin"),
      Path.join([runtime.root, "elixir", "bin"]),
      Path.join([runtime.root, "otp", "bin"])
    ]

    case CodeBridge.clean_path(opts) do
      existing when is_binary(existing) and existing != "" ->
        Enum.join(dirs, ":") <> ":" <> existing

      _ ->
        Enum.join(dirs, ":")
    end
  end

  defp resolve_hex_home(opts) do
    get_env = Keyword.get(opts, :get_env, &System.get_env/1)

    case blank_to_nil(get_env.("HEX_HOME")) do
      existing when is_binary(existing) ->
        existing

      nil ->
        home = get_env.("HOME") || System.user_home!()
        Path.join([home, ".helyx", "hex"])
    end
  end

  # Download, verification, extraction, and caching

  defp resolve_override(path) do
    expanded = Path.expand(path)

    if valid_runtime_dir?(expanded) do
      {:ok, build_resolved(expanded, :custom)}
    else
      {:error,
       "Helyx server runtime at #{expanded} is incomplete (expected elixir/bin/{elixir,elixirc,mix}, otp/bin/erl, compile.exs, boot.exs, and framework/lib)"}
    end
  end

  defp resolve_tag(opts, get_env) do
    explicit = Keyword.get(opts, :runtime_tag) || blank_to_nil(get_env.("HELYX_RUNTIME_TAG"))

    case explicit do
      nil ->
        {:ok, "v#{Catalog.generator_version()}"}

      tag ->
        if valid_tag?(tag),
          do: {:ok, tag},
          else: {:error, "invalid server runtime release tag #{inspect(tag)}"}
    end
  end

  defp valid_tag?(tag) when is_binary(tag) do
    tag not in [".", ".."] and Regex.match?(@tag_re, tag) and not String.contains?(tag, "..")
  end

  defp resolve_or_download(target, tag, opts, get_env) do
    cache_root = cache_root(opts, get_env)
    sweep_stale_stages(cache_root)
    dest_dir = Path.join([cache_root, tag, target.triple])

    if safe_runtime_dir?(dest_dir) do
      {:ok, build_resolved(dest_dir, tag)}
    else
      case download_and_install(cache_root, dest_dir, target, tag, opts, get_env) do
        {:ok, resolved} -> {:ok, resolved}
        {:error, _kind, msg} -> {:error, msg}
      end
    end
  end

  defp download_and_install(cache_root, dest_dir, target, tag, opts, get_env) do
    write = Keyword.get(opts, :write, &IO.puts/1)
    base_url = resolve_base_url(opts, get_env)
    archive_name = "helyx-runtime-#{tag}-#{target.triple}.tar.gz"
    expected_root = "helyx-runtime-#{tag}-#{target.triple}"
    sums_url = "#{base_url}/#{tag}/RUNTIME-SHA256SUMS.txt"
    archive_url = "#{base_url}/#{tag}/#{archive_name}"

    rand = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    stage_dir = Path.join(cache_root, ".stage-#{System.pid()}-#{rand}")
    sums_path = Path.join(stage_dir, "RUNTIME-SHA256SUMS.txt")
    archive_path = Path.join(stage_dir, archive_name)
    extract_dir = Path.join(stage_dir, "extract")

    with :ok <- wrap_io(File.mkdir_p(extract_dir), "could not create #{extract_dir}") do
      try do
        with :ok <- download_file(sums_url, sums_path, opts),
             {:ok, sums_text} <- wrap_io(File.read(sums_path), "could not read checksums"),
             {:ok, expected_sha} <- wrap_err(parse_checksum(sums_text, archive_name)),
             _ = write.("Downloading Helyx server runtime #{tag} (#{target.triple})..."),
             :ok <- download_file(archive_url, archive_path, opts),
             {:ok, actual_sha} <- wrap_err(sha256_file(archive_path)),
             :ok <- verify_sha(actual_sha, expected_sha, archive_name),
             :ok <- safe_extract(archive_path, extract_dir, expected_root, opts),
             {:ok, final_dir} <-
               install_extracted(Path.join(extract_dir, expected_root), dest_dir) do
          {:ok, build_resolved(final_dir, tag)}
        end
      after
        _ = File.rm_rf(stage_dir)
      end
    end
  end

  defp verify_sha(same, same, _archive_name), do: :ok

  defp verify_sha(actual, expected, archive_name) do
    {:error, :failed,
     "SHA-256 mismatch for #{archive_name} (expected #{expected}, got #{actual})"}
  end

  defp safe_extract(archive_path, extract_dir, expected_root, opts) do
    case find_tool("tar", opts) do
      nil ->
        {:error, :failed, "`tar` is required to unpack Helyx server runtime"}

      tar_exe ->
        env_opts = CodeBridge.clean_cmd_env_opts([], opts)

        with {:ok, list_out} <- run_tool(tar_exe, ["-tzf", archive_path], env_opts),
             entries <- String.split(list_out, ["\r\n", "\n"], trim: true),
             :ok <- wrap_err(validate_tar_entries(entries, expected_root)),
             {:ok, _} <- run_tool(tar_exe, ["-xzf", archive_path, "-C", extract_dir], env_opts) do
          verify_no_escaping_symlinks(Path.join(extract_dir, expected_root))
        end
    end
  end

  defp verify_no_escaping_symlinks(root) do
    expanded_root = Path.expand(root)

    case check_tree_symlinks(expanded_root, [], expanded_root) do
      :ok ->
        :ok

      {:error, bad} ->
        {:error, :failed, "refusing symlink escaping runtime root: #{inspect(bad)}"}
    end
  end

  defp check_tree_symlinks(dir, rel_dir, root) do
    case File.ls(dir) do
      {:ok, entries} -> check_entries_symlinks(entries, dir, rel_dir, root)
      {:error, reason} -> {:error, {dir, reason}}
    end
  end

  defp check_entries_symlinks([], _dir, _rel_dir, _root), do: :ok

  defp check_entries_symlinks([entry | rest], dir, rel_dir, root) do
    case check_entry_symlink(Path.join(dir, entry), rel_dir, entry, root) do
      :ok -> check_entries_symlinks(rest, dir, rel_dir, root)
      err -> err
    end
  end

  defp check_entry_symlink(full, rel_dir, entry, root) do
    case File.lstat(full) do
      {:ok, %File.Stat{type: :symlink}} -> resolve_symlink_from(full, rel_dir, root)
      {:ok, %File.Stat{type: :directory}} -> check_tree_symlinks(full, rel_dir ++ [entry], root)
      {:ok, %File.Stat{type: :regular}} -> :ok
      {:ok, %File.Stat{type: other}} -> {:error, {full, other}}
      {:error, reason} -> {:error, {full, reason}}
    end
  end

  # Resolves symlink targets component-by-component in filesystem order (never
  # collapsing `..` before resolving intermediate symlinks) with bounded depth.
  defp resolve_symlink_from(link_path, parent_rel, root) do
    case File.read_link(link_path) do
      {:ok, "/" <> _} ->
        {:error, link_path}

      {:ok, target} ->
        step_path(parent_rel, String.split(target, "/", trim: true), root, 1)

      _ ->
        {:error, link_path}
    end
  end

  defp step_path(_cur_rel, [], _root, _depth), do: :ok

  defp step_path(cur_rel, ["." | rest], root, depth),
    do: step_path(cur_rel, rest, root, depth)

  defp step_path([], [".." | _rest], root, _depth), do: {:error, root}

  defp step_path(cur_rel, [".." | rest], root, depth) do
    step_path(Enum.drop(cur_rel, -1), rest, root, depth)
  end

  defp step_path(cur_rel, [seg | rest], root, depth) do
    next_rel = cur_rel ++ [seg]
    next_path = Path.join([root | next_rel])

    case File.lstat(next_path) do
      {:ok, %File.Stat{type: :symlink}} ->
        follow_intermediate_symlink(next_path, cur_rel, rest, root, depth)

      {:ok, %File.Stat{type: :directory}} ->
        step_path(next_rel, rest, root, depth)

      {:ok, %File.Stat{type: :regular}} when rest == [] ->
        :ok

      {:error, :enoent} when rest == [] ->
        :ok

      _ ->
        {:error, next_path}
    end
  end

  defp follow_intermediate_symlink(link_path, _parent_rel, _rest, _root, depth)
       when depth >= @max_symlink_depth,
       do: {:error, link_path}

  defp follow_intermediate_symlink(link_path, parent_rel, rest, root, depth) do
    case File.read_link(link_path) do
      {:ok, "/" <> _} ->
        {:error, link_path}

      {:ok, target} ->
        step_path(parent_rel, String.split(target, "/", trim: true) ++ rest, root, depth + 1)

      _ ->
        {:error, link_path}
    end
  end

  defp install_extracted(extracted_root, dest_dir) do
    if safe_runtime_dir?(extracted_root) do
      with :ok <- wrap_io(File.mkdir_p(Path.dirname(dest_dir)), "could not create cache dir") do
        rename_extracted(extracted_root, dest_dir)
      end
    else
      {:error, :failed,
       "unpacked server runtime archive is missing required files under #{extracted_root}"}
    end
  end

  defp rename_extracted(extracted_root, dest_dir) do
    case File.rename(extracted_root, dest_dir) do
      :ok -> {:ok, dest_dir}
      {:error, reason} -> handle_rename_conflict(extracted_root, dest_dir, reason)
    end
  end

  defp handle_rename_conflict(extracted_root, dest_dir, reason) do
    if safe_runtime_dir?(dest_dir) do
      {:ok, dest_dir}
    else
      _ = File.rm_rf(dest_dir)

      case File.rename(extracted_root, dest_dir) do
        :ok ->
          {:ok, dest_dir}

        {:error, retry_reason} ->
          {:error, :failed,
           "could not install Helyx server runtime into #{dest_dir}: #{:file.format_error(retry_reason || reason)}"}
      end
    end
  end

  defp build_resolved(root, tag) do
    {version, elixir_version} = read_manifest_versions(root)

    %{
      root: root,
      elixir: Path.join([root, "elixir", "bin", "elixir"]),
      elixirc: Path.join([root, "elixir", "bin", "elixirc"]),
      mix: Path.join([root, "elixir", "bin", "mix"]),
      erl: Path.join([root, "otp", "bin", "erl"]),
      esbuild: Path.join([root, "bin", "esbuild"]),
      framework_dir: Path.join(root, "framework"),
      framework_lib: Path.join([root, "framework", "lib"]),
      compile_exs: Path.join(root, "compile.exs"),
      boot_exs: Path.join(root, "boot.exs"),
      mix_home: Path.join(root, "mix_home"),
      tag: tag,
      version: version,
      elixir_version: elixir_version
    }
  end

  defp read_manifest_versions(root) do
    default = {Catalog.generator_version(), default_elixir_semver()}

    with {:ok, raw} <- File.read(Path.join(root, "manifest.json")),
         {:ok, %{} = map} <- decode_json_map(raw) do
      ver = blank_to_nil(map["version"]) || elem(default, 0)
      ex_ver = blank_to_nil(map["elixir"]) || elem(default, 1)
      {ver, ex_ver}
    else
      _ -> default
    end
  end

  defp decode_json_map(raw) do
    case JSON.decode!(raw) do
      %{} = map -> {:ok, map}
      _ -> :error
    end
  rescue
    _ -> :error
  end

  # Override validation allows symlinks in user-specified local paths.
  defp valid_runtime_dir?(root) do
    File.dir?(root) and
      executable_file?(Path.join([root, "elixir", "bin", "elixir"])) and
      executable_file?(Path.join([root, "elixir", "bin", "elixirc"])) and
      executable_file?(Path.join([root, "elixir", "bin", "mix"])) and
      executable_file?(Path.join([root, "otp", "bin", "erl"])) and
      File.regular?(Path.join(root, "compile.exs")) and
      File.regular?(Path.join(root, "boot.exs")) and
      File.dir?(Path.join([root, "framework", "lib"]))
  end

  # Strict cache validation blocks symlink escapes inside downloaded tarballs.
  defp safe_runtime_dir?(root) do
    match?({:ok, %File.Stat{type: :directory}}, File.lstat(root)) and
      safe_executable_inside?(root, Path.join([root, "elixir", "bin", "elixir"])) and
      safe_executable_inside?(root, Path.join([root, "elixir", "bin", "elixirc"])) and
      safe_executable_inside?(root, Path.join([root, "elixir", "bin", "mix"])) and
      safe_executable_inside?(root, Path.join([root, "otp", "bin", "erl"])) and
      safe_regular_inside?(root, Path.join(root, "compile.exs")) and
      safe_regular_inside?(root, Path.join(root, "boot.exs")) and
      safe_dir_inside?(root, Path.join([root, "framework", "lib"]))
  end

  defp safe_executable_inside?(root, file) do
    safe_regular_inside?(root, file) and regular_executable_lstat?(file)
  end

  defp safe_regular_inside?(root, file) do
    rel = Path.relative_to(file, root)
    segments = Path.split(rel)

    not String.starts_with?(rel, "/") and
      ".." not in segments and
      no_symlink_segments?(root, segments, :regular)
  end

  defp safe_dir_inside?(root, dir) do
    rel = Path.relative_to(dir, root)
    segments = Path.split(rel)

    not String.starts_with?(rel, "/") and
      ".." not in segments and
      no_symlink_segments?(root, segments, :directory)
  end

  defp no_symlink_segments?(_acc, [], _leaf_type), do: true

  defp no_symlink_segments?(acc, [last], leaf_type) do
    match?({:ok, %File.Stat{type: ^leaf_type}}, File.lstat(Path.join(acc, last)))
  end

  defp no_symlink_segments?(acc, [seg | rest], leaf_type) do
    next = Path.join(acc, seg)

    case File.lstat(next) do
      {:ok, %File.Stat{type: :directory}} -> no_symlink_segments?(next, rest, leaf_type)
      _ -> false
    end
  end

  defp regular_executable_lstat?(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end

  defp executable_file?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end

  defp download_file(url, dest_path, opts) do
    downloader = Keyword.get(opts, :download)

    if is_function(downloader, 2) do
      downloader.(url, dest_path)
    else
      default_download_file(url, dest_path, opts)
    end
  end

  defp default_download_file(url, dest_path, opts) do
    case find_tool("curl", opts) do
      nil -> {:error, :failed, "`curl` is required to download Helyx server runtime"}
      curl -> run_curl(curl, url, dest_path, opts)
    end
  end

  defp run_curl(curl, url, dest_path, opts) do
    sh = System.find_executable("sh") || "/bin/sh"

    curl_args = [
      curl,
      "-sSL",
      "--connect-timeout",
      "15",
      "--max-time",
      "600",
      "-w",
      "\n#{@http_marker}%{http_code}\n",
      "-o",
      dest_path,
      url
    ]

    args = ["-c", CodeBridge.child_wrapper(), "helyx-runtime-curl", System.pid() | curl_args]

    port_opts =
      [:binary, :exit_status, :stderr_to_stdout, args: args] ++
        CodeBridge.clean_env_opts([], opts)

    port = Port.open({:spawn_executable, sh}, port_opts)
    collect_curl_port(port, [], url, dest_path)
  end

  defp collect_curl_port(port, chunks, url, dest_path) do
    receive do
      {^port, {:data, data}} ->
        collect_curl_port(port, [data | chunks], url, dest_path)

      {^port, {:exit_status, status}} ->
        out = chunks |> Enum.reverse() |> IO.iodata_to_binary()
        classify_curl_result(status, out, url, dest_path)
    end
  end

  defp classify_curl_result(0, out, url, dest_path) do
    case parse_curl_http_code(out) do
      "200" ->
        :ok

      "404" ->
        _ = File.rm(dest_path)
        {:error, :not_found, "server runtime release asset not found at #{url}"}

      code ->
        _ = File.rm(dest_path)
        {:error, :failed, "HTTP #{code || "unknown"} downloading #{url}"}
    end
  end

  defp classify_curl_result(_status, out, url, dest_path) do
    _ = File.rm(dest_path)
    cleaned = out |> String.replace(~r/#{Regex.escape(@http_marker)}\d{3}/, "") |> String.trim()
    {:error, :failed, "failed to download #{url}: #{cleaned}"}
  end

  defp parse_curl_http_code(output) when is_binary(output) do
    output
    |> String.split(["\r\n", "\n"], trim: true)
    |> Enum.reverse()
    |> Enum.find_value(fn line ->
      case String.split(line, @http_marker, parts: 2) do
        [_, code] when byte_size(code) == 3 -> code
        _ -> nil
      end
    end)
  end

  defp run_tool(exe, args, env_opts) do
    case System.cmd(exe, args, [stderr_to_stdout: true] ++ env_opts) do
      {out, 0} ->
        {:ok, out}

      {out, status} ->
        {:error, :failed, "#{Path.basename(exe)} failed (#{status}): #{String.trim(out)}"}
    end
  end

  defp find_tool(name, opts) do
    case Keyword.get(opts, :find_executable) do
      fun when is_function(fun, 1) ->
        fun.(name)

      _ ->
        case CodeBridge.clean_path(opts) do
          path when is_binary(path) -> find_in_path(path, name)
          _ -> System.find_executable(name)
        end
    end
  end

  defp find_in_path(path, name) do
    path
    |> String.split(":", trim: true)
    |> Enum.find_value(fn dir ->
      candidate = Path.join(dir, name)
      if executable_file?(candidate), do: candidate
    end)
  end

  defp resolve_base_url(opts, get_env) do
    override = Keyword.get(opts, :url_base) || blank_to_nil(get_env.("HELYX_RUNTIME_URL_BASE"))
    String.trim_trailing(override || @default_base_url, "/")
  end

  defp cache_root(opts, get_env) do
    case Keyword.get(opts, :cache_dir) do
      dir when is_binary(dir) and dir != "" ->
        Path.expand(dir)

      _ ->
        home = get_env.("HOME") || System.user_home!()
        Path.join([home, ".helyx", "runtime"])
    end
  end

  defp sweep_prefixed_dirs(root, prefix) do
    case File.ls(root) do
      {:ok, entries} ->
        Enum.each(entries, &maybe_remove_stale_dir(root, prefix, &1))

      {:error, _} ->
        :ok
    end
  end

  defp maybe_remove_stale_dir(root, prefix, name) do
    if String.starts_with?(name, prefix) do
      rest = String.replace_prefix(name, prefix, "")
      dir = Path.join(root, name)

      alive? =
        case Regex.run(@stage_pid_re, rest) do
          [_, pid_str] -> pid_alive?(pid_str)
          _ -> false
        end

      if not alive?, do: _ = File.rm_rf(dir)
    end

    :ok
  end

  defp pid_alive?(pid_str) do
    Regex.match?(~r/\A\d+\z/, pid_str) and
      match?({_, 0}, System.cmd("kill", ["-0", pid_str], stderr_to_stdout: true))
  end

  defp match_checksum_line(line, filename) do
    case String.split(String.trim(line), ~r/\s+/, parts: 2) do
      [sha, name] ->
        clean_name = String.trim_leading(name, "*")
        lower = String.downcase(sha)
        if clean_name == filename and Regex.match?(@sha_re, lower), do: lower

      _ ->
        nil
    end
  end

  defp wrap_io(:ok, _prefix), do: :ok
  defp wrap_io({:ok, val}, _prefix), do: {:ok, val}

  defp wrap_io({:error, reason}, prefix),
    do: {:error, :failed, "#{prefix}: #{:file.format_error(reason)}"}

  defp wrap_plain_io(:ok, _prefix), do: :ok

  defp wrap_plain_io({:error, reason}, prefix),
    do: {:error, "#{prefix}: #{:file.format_error(reason)}"}

  defp wrap_err(:ok), do: :ok
  defp wrap_err({:ok, val}), do: {:ok, val}
  defp wrap_err({:error, msg}), do: {:error, :failed, msg}

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil
  defp blank_to_nil(val) when is_binary(val), do: val
end
