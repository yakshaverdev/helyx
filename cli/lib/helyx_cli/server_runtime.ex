defmodule HelyxCLI.ServerRuntime do
  @moduledoc false
  # Resolves, downloads (with SHA-256 verification), caches, and exposes the
  # prebuilt relocatable Helyx Elixir/OTP toolchain (`otp` + `elixir` +
  # pre-installed Hex/Rebar + native `esbuild` + `helyx_watchdog` +
  # `helyx_quickjs`) so `helyx dev` runs real `mix` with zero local Elixir,
  # Erlang, or C compiler prerequisite.

  alias HelyxCLI.{Catalog, CodeBridge, ReleaseArchive}

  @default_probe_timeout_ms 10_000
  @max_probe_output_bytes 4_096

  @type os_kind :: :macos | :linux
  @type target :: %{triple: String.t(), kind: os_kind()}
  @type resolved :: %{
          root: Path.t(),
          elixir: Path.t(),
          mix: Path.t(),
          erl: Path.t(),
          esbuild: Path.t(),
          watchdog: Path.t(),
          quickjs: Path.t(),
          mix_home: Path.t(),
          tag: String.t() | :custom
        }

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
         "prebuilt Helyx runtime is not available for #{inspect(os)}/#{a}; install Elixir #{Catalog.elixir_version()} / OTP #{Catalog.erlang_version()} or pass `--runtime-dir <path>`"}
    end
  end

  @doc "Ensures a matching Helyx runtime toolchain is installed locally, downloading if needed."
  @spec ensure_installed(keyword()) :: {:ok, resolved()} | {:error, String.t()}
  def ensure_installed(opts \\ []) do
    get_env = Keyword.get(opts, :get_env, &System.get_env/1)

    override =
      Keyword.get(opts, :runtime_dir) ||
        ReleaseArchive.blank_to_nil(get_env.("HELYX_RUNTIME_DIR"))

    if is_binary(override) do
      resolve_override(override)
    else
      with {:ok, target} <- target_triple(opts),
           {:ok, tag} <- resolve_tag(opts, get_env) do
        resolve_or_download(target, tag, opts, get_env)
      end
    end
  end

  @doc "Verifies that the installed runtime's BEAM and `:crypto` NIF execute on this host."
  @spec verify_executable(resolved(), keyword()) :: :ok | {:error, String.t()}
  def verify_executable(runtime, opts \\ []) do
    case Keyword.get(opts, :verify_runtime) do
      fun when is_function(fun, 1) ->
        fun.(runtime)

      _ ->
        timeout_ms = Keyword.get(opts, :probe_timeout_ms, @default_probe_timeout_ms)
        %{env: env} = mix_toolchain(runtime, opts)

        case run_bounded_probe(
               runtime.elixir,
               ["-e", "1 = byte_size(:crypto.strong_rand_bytes(1))"],
               runtime.root,
               env,
               timeout_ms,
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

  @doc "Returns a `Toolchain.resolved()` map (`%{mix, env}`) backed by this runtime."
  @spec mix_toolchain(resolved(), keyword()) ::
          %{mix: Path.t(), env: [{String.t(), String.t()}]}
  def mix_toolchain(runtime, opts \\ []) do
    env = [
      {"PATH", prepend_runtime_path(runtime, opts)},
      {"MIX_HOME", runtime.mix_home},
      {"HEX_HOME", resolve_hex_home(opts)},
      {"HELYX_PREBUILT_WATCHDOG", runtime.watchdog},
      {"HELYX_PREBUILT_QUICKJS", runtime.quickjs}
    ]

    %{mix: runtime.mix, env: env}
  end

  @doc "Parses a `RUNTIME-SHA256SUMS.txt` file and returns the expected 64-hex SHA for `filename`."
  @spec parse_checksum(String.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def parse_checksum(content, filename),
    do: ReleaseArchive.parse_checksum(content, filename, "RUNTIME-SHA256SUMS.txt")

  @doc "Computes the lowercase hex SHA-256 digest of a file in streaming chunks."
  @spec sha256_file(Path.t()) :: {:ok, String.t()} | {:error, String.t()}
  def sha256_file(path), do: ReleaseArchive.sha256_file(path)

  @doc "Validates `tar -tzf` entry paths against absolute paths, traversal, and unexpected prefixes."
  @spec validate_tar_entries([String.t()], String.t()) :: :ok | {:error, String.t()}
  def validate_tar_entries(entries, expected_root),
    do: ReleaseArchive.validate_tar_entries(entries, expected_root)

  @doc false
  @spec sweep_stale_stages(Path.t()) :: :ok
  def sweep_stale_stages(cache_root), do: ReleaseArchive.sweep_stale_stages(cache_root)

  # Internal helpers

  defp resolve_override(path) do
    expanded = Path.expand(path)

    if valid_runtime_dir?(expanded) do
      {:ok, build_resolved(expanded, :custom)}
    else
      {:error,
       "Helyx runtime at #{expanded} is incomplete (expected elixir/bin/{elixir,mix}, otp/bin/erl, bin/{helyx_watchdog,helyx_quickjs,esbuild}, and mix_home)"}
    end
  end

  defp resolve_tag(opts, get_env) do
    explicit =
      Keyword.get(opts, :runtime_tag) ||
        ReleaseArchive.blank_to_nil(get_env.("HELYX_RUNTIME_TAG"))

    case explicit do
      nil ->
        {:ok, "v#{Catalog.generator_version()}"}

      tag ->
        if ReleaseArchive.valid_tag?(tag),
          do: {:ok, tag},
          else: {:error, "invalid runtime release tag #{inspect(tag)}"}
    end
  end

  defp resolve_or_download(target, tag, opts, get_env) do
    cache_root = cache_root(opts, get_env)
    dest_dir = Path.join([cache_root, tag, target.triple])

    cond do
      not ReleaseArchive.safe_dest_path?(cache_root, dest_dir) ->
        {:error, "refusing symlinked cache path #{dest_dir}"}

      safe_runtime_dir?(dest_dir) ->
        ReleaseArchive.sweep_stale_stages(cache_root)
        {:ok, build_resolved(dest_dir, tag)}

      true ->
        ReleaseArchive.sweep_stale_stages(cache_root)
        download_runtime(cache_root, dest_dir, target, tag, opts, get_env)
    end
  end

  defp download_runtime(cache_root, dest_dir, target, tag, opts, get_env) do
    spec = %{
      label: "Helyx runtime #{tag} (#{target.triple})",
      sums_filename: "RUNTIME-SHA256SUMS.txt",
      archive_name: "helyx-runtime-#{tag}-#{target.triple}.tar.gz",
      expected_root: "helyx-runtime-#{tag}-#{target.triple}",
      tag: tag,
      base_url: ReleaseArchive.resolve_base_url("HELYX_RUNTIME_URL_BASE", opts, get_env),
      cache_root: cache_root,
      dest_dir: dest_dir,
      valid_extracted?: &safe_runtime_dir?/1,
      check_symlinks?: true,
      max_time_s: 600
    }

    case ReleaseArchive.download_and_install(spec, opts) do
      {:ok, installed_dir} -> {:ok, build_resolved(installed_dir, tag)}
      {:error, _kind, msg} -> {:error, msg}
    end
  end

  defp build_resolved(root, tag) do
    %{
      root: root,
      elixir: Path.join([root, "elixir", "bin", "elixir"]),
      mix: Path.join([root, "elixir", "bin", "mix"]),
      erl: Path.join([root, "otp", "bin", "erl"]),
      esbuild: Path.join([root, "bin", "esbuild"]),
      watchdog: Path.join([root, "bin", "helyx_watchdog"]),
      quickjs: Path.join([root, "bin", "helyx_quickjs"]),
      mix_home: Path.join(root, "mix_home"),
      tag: tag
    }
  end

  @required_executables [
    ["elixir", "bin", "elixir"],
    ["elixir", "bin", "mix"],
    ["otp", "bin", "erl"],
    ["bin", "helyx_watchdog"],
    ["bin", "helyx_quickjs"],
    ["bin", "esbuild"]
  ]

  @required_stamps [
    ["bin", "helyx_watchdog.src.sha256"],
    ["bin", "helyx_quickjs.src.sha256"]
  ]

  defp valid_runtime_dir?(root) do
    File.dir?(root) and
      Enum.all?(@required_executables, &ReleaseArchive.executable_file?(Path.join([root | &1]))) and
      Enum.all?(@required_stamps, &File.regular?(Path.join([root | &1]))) and
      has_matching_file?(root, "otp/erts-*/bin/beam.smp", &ReleaseArchive.executable_file?/1) and
      has_matching_file?(root, "mix_home/archives/hex-*/hex-*/ebin/hex.app", &File.regular?/1) and
      has_matching_file?(root, "mix_home/elixir/*/rebar3", &ReleaseArchive.executable_file?/1)
  end

  defp safe_runtime_dir?(root) do
    Enum.all?(
      @required_executables,
      &ReleaseArchive.safe_entry_inside?(root, Path.join([root | &1]), :executable)
    ) and
      Enum.all?(
        @required_stamps,
        &ReleaseArchive.safe_entry_inside?(root, Path.join([root | &1]), :regular)
      ) and
      has_matching_file?(
        root,
        "otp/erts-*/bin/beam.smp",
        &ReleaseArchive.safe_entry_inside?(root, &1, :executable)
      ) and
      has_matching_file?(
        root,
        "mix_home/archives/hex-*/hex-*/ebin/hex.app",
        &ReleaseArchive.safe_entry_inside?(root, &1, :regular)
      ) and
      has_matching_file?(
        root,
        "mix_home/elixir/*/rebar3",
        &ReleaseArchive.safe_entry_inside?(root, &1, :executable)
      )
  end

  defp has_matching_file?(root, pattern, pred) do
    root
    |> Path.join(pattern)
    |> Path.wildcard()
    |> Enum.any?(pred)
  end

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

    case ReleaseArchive.blank_to_nil(get_env.("HEX_HOME")) do
      existing when is_binary(existing) ->
        existing

      nil ->
        home = get_env.("HOME") || System.user_home!()
        Path.join([home, ".helyx", "hex"])
    end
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

  # Bounded host probe

  defp run_bounded_probe(exe, cmd_args, cd, extra_env, timeout_ms, opts) do
    case Keyword.get(opts, :run_cmd) do
      runner when is_function(runner, 3) ->
        env_opts = CodeBridge.clean_cmd_env_opts(extra_env, opts)
        {out, status} = runner.(exe, cmd_args, [cd: cd, stderr_to_stdout: true] ++ env_opts)
        {:ok, sanitize_tail(out), status}

      _ ->
        sh = System.find_executable("sh") || "/bin/sh"

        args = [
          "-c",
          CodeBridge.child_wrapper(),
          "helyx-runtime-probe",
          System.pid(),
          exe | cmd_args
        ]

        env_opts = CodeBridge.clean_env_opts(extra_env, opts)

        port =
          Port.open(
            {:spawn_executable, sh},
            [:binary, :exit_status, :stderr_to_stdout, {:cd, cd}, {:args, args}] ++ env_opts
          )

        deadline = System.monotonic_time(:millisecond) + timeout_ms

        case collect_port(port, "", deadline) do
          {:ok, acc, status} -> {:ok, sanitize_tail(acc), status}
          {:timeout, acc} -> {:timeout, sanitize_tail(acc)}
        end
    end
  end

  defp collect_port(port, acc, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      stop_port(port)
      {:timeout, acc}
    else
      receive do
        {^port, {:data, chunk}} ->
          collect_port(port, keep_tail(acc <> chunk), deadline)

        {^port, {:exit_status, status}} ->
          {:ok, acc, status}
      after
        remaining ->
          stop_port(port)
          {:timeout, acc}
      end
    end
  end

  defp keep_tail(bin) when byte_size(bin) <= @max_probe_output_bytes, do: bin

  defp keep_tail(bin),
    do: binary_part(bin, byte_size(bin) - @max_probe_output_bytes, @max_probe_output_bytes)

  defp sanitize_tail(bin), do: bin |> keep_tail() |> String.replace_invalid()

  defp stop_port(port) do
    if Port.info(port) != nil do
      os_pid = port_os_pid(port)
      if os_pid, do: send_signal("-TERM", os_pid)
      wait_port_exit(port, os_pid, System.monotonic_time(:millisecond) + 2_000)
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

  defp wait_port_exit(port, os_pid, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      if os_pid, do: send_signal("-KILL", os_pid)
      close_port_quietly(port)
    else
      receive do
        {^port, {:data, _}} -> wait_port_exit(port, os_pid, deadline)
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
      {^port, _} -> drain_port_messages(port)
    after
      0 -> :ok
    end
  end

  defp close_port_quietly(port) do
    Port.close(port)
  catch
    _, _ -> :ok
  end
end
