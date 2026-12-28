defmodule HelyxCLI.DesktopRuntime do
  @moduledoc false
  # Resolves, downloads (with SHA-256 verification), caches, and locates the
  # prebuilt bare Helyx Desktop shell (`Helyx.app` on macOS, `helyx-desktop` on
  # Linux) for `helyx dev`.

  alias HelyxCLI.{Catalog, CodeBridge}

  @tag_re ~r/\A[A-Za-z0-9._-]+\z/
  @sha_re ~r/\A[0-9a-f]{64}\z/
  @http_marker "__HELYX_HTTP__:"
  @default_base_url "https://github.com/#{Catalog.github_repo()}/releases/download"

  # Runs `curl` in its own process group tied to the parent BEAM PID so Ctrl-C
  # (SIGINT) or SIGKILL never leaves an orphan download running.
  @curl_wrapper ~S"""
  set -m
  ppid="$1"
  shift
  "$@" &
  child=$!
  kill_group() {
    sig="$1"
    kill "-$sig" -- -"$child" 2>/dev/null || kill "-$sig" -"$child" 2>/dev/null || kill "-$sig" "$child" 2>/dev/null
  }
  stop_child() {
    kill_group TERM
    i=0
    while [ "$i" -lt 10 ] && kill -0 "$child" 2>/dev/null; do
      sleep 0.1
      i=$((i + 1))
    done
    kill_group KILL
  }
  trapped=0
  trap 'trapped=1; stop_child' TERM HUP INT
  (
    while kill -0 "$ppid" 2>/dev/null; do
      sleep 0.2
    done
    stop_child
  ) </dev/null >/dev/null 2>&1 &
  watcher=$!
  while :; do
    trapped=0
    wait "$child"
    status=$?
    if [ "$trapped" -eq 1 ]; then
      continue
    fi
    break
  done
  kill "$watcher" 2>/dev/null
  exit "$status"
  """

  @type os_kind :: :macos | :linux
  @type target :: %{triple: String.t(), kind: os_kind()}
  @type resolved :: %{executable: Path.t(), kind: os_kind(), tag: String.t() | :custom}

  @doc "Detects the host OS/architecture triple for prebuilt Helyx Desktop releases."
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

      {os, a} ->
        {:error,
         "prebuilt Helyx Desktop is not available for #{inspect(os)}/#{a} yet; run `helyx dev --no-desktop` or pass `--desktop-app <path>`"}
    end
  end

  @doc "Ensures a matching Helyx Desktop binary is available locally, downloading if needed."
  @spec ensure_installed(keyword()) :: {:ok, resolved()} | {:error, String.t()}
  def ensure_installed(opts \\ []) do
    get_env = Keyword.get(opts, :get_env, &System.get_env/1)
    override = Keyword.get(opts, :desktop_app) || blank_to_nil(get_env.("HELYX_DESKTOP_APP"))

    if is_binary(override) do
      resolve_override(override, opts)
    else
      with {:ok, target} <- target_triple(opts),
           {:ok, tags} <- resolve_candidate_tags(opts, get_env) do
        resolve_or_download(target, tags, opts, get_env)
      end
    end
  end

  @doc "Parses a `DESKTOP-SHA256SUMS.txt` file and returns the expected 64-hex SHA for `filename`."
  @spec parse_checksum(String.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def parse_checksum(content, filename) when is_binary(content) and is_binary(filename) do
    result =
      content
      |> String.split(["\r\n", "\n"], trim: true)
      |> Enum.find_value(&match_checksum_line(&1, filename))

    case result do
      nil -> {:error, "checksum for #{filename} not found in DESKTOP-SHA256SUMS.txt"}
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
      entry -> {:error, "refusing unsafe Desktop archive entry: #{inspect(entry)}"}
    end
  end

  @doc false
  @spec parse_curl_http_code(String.t()) :: String.t() | nil
  def parse_curl_http_code(output) when is_binary(output) do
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

  @doc false
  @spec sweep_stale_stages(Path.t()) :: :ok
  def sweep_stale_stages(cache_root) do
    case File.ls(cache_root) do
      {:ok, entries} ->
        Enum.each(entries, &maybe_remove_stale_stage(cache_root, &1))

      {:error, _} ->
        :ok
    end
  end

  # Internal helpers

  defp maybe_remove_stale_stage(cache_root, ".stage-" <> _ = name) do
    dir = Path.join(cache_root, name)
    pid_file = Path.join(dir, ".owner_pid")

    if not owner_alive?(pid_file) do
      _ = File.rm_rf(dir)
    end

    :ok
  end

  defp maybe_remove_stale_stage(_cache_root, _other), do: :ok

  defp owner_alive?(pid_file) do
    with {:ok, raw} <- File.read(pid_file),
         pid_str <- String.trim(raw),
         true <- Regex.match?(~r/\A\d+\z/, pid_str),
         {_, 0} <- System.cmd("kill", ["-0", pid_str], stderr_to_stdout: true) do
      true
    else
      _ -> false
    end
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

  defp resolve_override(path, opts) do
    expanded = Path.expand(path)
    os_type = Keyword.get_lazy(opts, :os_type, &:os.type/0)
    kind = if os_type == {:unix, :darwin}, do: :macos, else: :linux

    cond do
      String.ends_with?(expanded, ".app") and File.dir?(expanded) ->
        bin = Path.join([expanded, "Contents", "MacOS", "helyx-desktop"])

        if executable_file?(bin),
          do: {:ok, %{executable: bin, kind: :macos, tag: :custom}},
          else: {:error, "Desktop app bundle #{expanded} is missing executable #{bin}"}

      executable_file?(expanded) ->
        {:ok, %{executable: expanded, kind: kind, tag: :custom}}

      true ->
        {:error, "Desktop binary not found or not executable: #{expanded}"}
    end
  end

  defp resolve_candidate_tags(opts, get_env) do
    explicit = Keyword.get(opts, :desktop_tag) || blank_to_nil(get_env.("HELYX_DESKTOP_TAG"))

    case explicit do
      nil ->
        ver = Catalog.generator_version()
        {:ok, ["v#{ver}", "desktop-v#{ver}"]}

      tag ->
        if valid_tag?(tag),
          do: {:ok, [tag]},
          else: {:error, "invalid Desktop release tag #{inspect(tag)}"}
    end
  end

  defp valid_tag?(tag) when is_binary(tag) do
    tag not in [".", ".."] and Regex.match?(@tag_re, tag) and not String.contains?(tag, "..")
  end

  defp resolve_or_download(target, tags, opts, get_env) do
    cache_root = cache_root(opts, get_env)
    sweep_stale_stages(cache_root)

    case find_cached(cache_root, target, tags) do
      {:ok, resolved} ->
        {:ok, resolved}

      :miss ->
        download_first_available(cache_root, target, tags, opts, get_env)
    end
  end

  defp find_cached(cache_root, target, tags) do
    Enum.find_value(tags, :miss, fn tag ->
      dest_dir = Path.join(cache_root, tag)
      bin = cached_binary_path(cache_root, tag, target.kind)

      if safe_executable_inside?(dest_dir, bin) do
        {:ok, %{executable: bin, kind: target.kind, tag: tag}}
      end
    end)
  end

  defp download_first_available(cache_root, target, [tag | rest], opts, get_env) do
    case download_and_install(cache_root, target, tag, opts, get_env) do
      {:ok, resolved} ->
        {:ok, resolved}

      {:error, :not_found, _msg} when rest != [] ->
        download_first_available(cache_root, target, rest, opts, get_env)

      {:error, _kind, msg} ->
        {:error, msg}
    end
  end

  defp download_and_install(cache_root, target, tag, opts, get_env) do
    write = Keyword.get(opts, :write, &IO.puts/1)
    base_url = resolve_base_url(opts, get_env)
    archive_name = "helyx-desktop-#{tag}-#{target.triple}.tar.gz"
    expected_root = "helyx-desktop-#{tag}-#{target.triple}"
    sums_url = "#{base_url}/#{tag}/DESKTOP-SHA256SUMS.txt"
    archive_url = "#{base_url}/#{tag}/#{archive_name}"

    rand = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    stage_dir = Path.join(cache_root, ".stage-#{rand}")
    sums_path = Path.join(stage_dir, "DESKTOP-SHA256SUMS.txt")
    archive_path = Path.join(stage_dir, archive_name)
    extract_dir = Path.join(stage_dir, "extract")

    with :ok <- wrap_io(File.mkdir_p(extract_dir), "could not create #{extract_dir}") do
      _ = File.write(Path.join(stage_dir, ".owner_pid"), System.pid())

      try do
        with :ok <- download_file(sums_url, sums_path, opts),
             {:ok, sums_text} <- wrap_io(File.read(sums_path), "could not read checksums"),
             {:ok, expected_sha} <- wrap_err(parse_checksum(sums_text, archive_name)),
             _ = write.("Downloading Helyx Desktop #{tag} (#{target.triple})..."),
             :ok <- download_file(archive_url, archive_path, opts),
             {:ok, actual_sha} <- wrap_err(sha256_file(archive_path)),
             :ok <- verify_sha(actual_sha, expected_sha, archive_name),
             :ok <- safe_extract(archive_path, extract_dir, expected_root, opts),
             {:ok, final_bin} <-
               install_extracted(
                 Path.join(extract_dir, expected_root),
                 Path.join(cache_root, tag),
                 target.kind
               ) do
          {:ok, %{executable: final_bin, kind: target.kind, tag: tag}}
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
        {:error, :failed, "`tar` is required to unpack Helyx Desktop"}

      tar_exe ->
        env_opts = CodeBridge.clean_cmd_env_opts([], opts)

        with {:ok, list_out} <- run_tool(tar_exe, ["-tzf", archive_path], env_opts),
             entries <- String.split(list_out, ["\r\n", "\n"], trim: true),
             :ok <- wrap_err(validate_tar_entries(entries, expected_root)),
             {:ok, _} <- run_tool(tar_exe, ["-xzf", archive_path, "-C", extract_dir], env_opts) do
          :ok
        end
    end
  end

  defp install_extracted(extracted_root, dest_dir, kind) do
    staged_bin = binary_inside(extracted_root, kind)

    if safe_executable_inside?(extracted_root, staged_bin) do
      rename_extracted(extracted_root, dest_dir, kind)
    else
      {:error, :failed, "unpacked Desktop archive is missing safe executable #{staged_bin}"}
    end
  end

  defp rename_extracted(extracted_root, dest_dir, kind) do
    case File.rename(extracted_root, dest_dir) do
      :ok ->
        {:ok, binary_inside(dest_dir, kind)}

      {:error, reason} ->
        handle_rename_conflict(extracted_root, dest_dir, kind, reason)
    end
  end

  defp handle_rename_conflict(extracted_root, dest_dir, kind, reason) do
    existing = binary_inside(dest_dir, kind)

    if safe_executable_inside?(dest_dir, existing) do
      {:ok, existing}
    else
      # Recover from a damaged/incomplete existing directory.
      _ = File.rm_rf(dest_dir)

      case File.rename(extracted_root, dest_dir) do
        :ok ->
          {:ok, binary_inside(dest_dir, kind)}

        {:error, retry_reason} ->
          {:error, :failed,
           "could not install Helyx Desktop into #{dest_dir}: #{:file.format_error(retry_reason || reason)}"}
      end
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
      nil -> {:error, :failed, "`curl` is required to download Helyx Desktop"}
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
      "300",
      "-w",
      "\n#{@http_marker}%{http_code}\n",
      "-o",
      dest_path,
      url
    ]

    args = ["-c", @curl_wrapper, "helyx-curl", System.pid() | curl_args]

    port_opts =
      [:binary, :exit_status, :stderr_to_stdout, args: args] ++
        CodeBridge.clean_env_opts([], opts)

    port = Port.open({:spawn_executable, sh}, port_opts)
    collect_curl_port(port, [], url, dest_path)
  end

  defp collect_curl_port(port, chunks, url, dest_path) do
    receive do
      {:cancel_download, caller} ->
        kill_port_group(port)
        _ = File.rm(dest_path)
        send(caller, {:download_canceled, self()})
        {:error, :canceled, "download canceled"}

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
        {:error, :not_found, "Desktop release asset not found at #{url}"}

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

  defp kill_port_group(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} ->
        _ = System.cmd("kill", ["-TERM", Integer.to_string(os_pid)], stderr_to_stdout: true)

      _ ->
        :ok
    end

    receive do
      {^port, {:exit_status, _}} -> :ok
    after
      1_500 ->
        try do
          Port.close(port)
        catch
          _, _ -> :ok
        end
    end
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
    case CodeBridge.clean_path(opts) do
      path when is_binary(path) -> find_in_path(path, name)
      _ -> System.find_executable(name)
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
    override = Keyword.get(opts, :url_base) || blank_to_nil(get_env.("HELYX_DESKTOP_URL_BASE"))
    String.trim_trailing(override || @default_base_url, "/")
  end

  defp cache_root(opts, get_env) do
    case Keyword.get(opts, :cache_dir) do
      dir when is_binary(dir) and dir != "" ->
        Path.expand(dir)

      _ ->
        home = get_env.("HOME") || System.user_home!()
        Path.join([home, ".helyx", "desktop"])
    end
  end

  defp cached_binary_path(cache_root, tag, kind) do
    binary_inside(Path.join(cache_root, tag), kind)
  end

  defp binary_inside(dir, :macos),
    do: Path.join([dir, "Helyx.app", "Contents", "MacOS", "helyx-desktop"])

  defp binary_inside(dir, :linux), do: Path.join(dir, "helyx-desktop")

  # Ensures `bin` is a real regular executable file strictly under `root` with
  # no symlink components inside `root` (blocks tar symlink escapes cleanly on
  # both macOS BSD tar and Linux GNU tar).
  defp safe_executable_inside?(root, bin) do
    rel = Path.relative_to(bin, root)
    segments = Path.split(rel)

    not String.starts_with?(rel, "/") and
      ".." not in segments and
      no_symlink_segments?(root, segments) and
      regular_executable_lstat?(bin)
  end

  defp no_symlink_segments?(_acc, []), do: true

  defp no_symlink_segments?(acc, [last]) do
    case File.lstat(Path.join(acc, last)) do
      {:ok, %File.Stat{type: :regular}} -> true
      _ -> false
    end
  end

  defp no_symlink_segments?(acc, [seg | rest]) do
    next = Path.join(acc, seg)

    case File.lstat(next) do
      {:ok, %File.Stat{type: :directory}} -> no_symlink_segments?(next, rest)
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

  defp wrap_io(:ok, _prefix), do: :ok
  defp wrap_io({:ok, val}, _prefix), do: {:ok, val}

  defp wrap_io({:error, reason}, prefix),
    do: {:error, :failed, "#{prefix}: #{:file.format_error(reason)}"}

  defp wrap_err(:ok), do: :ok
  defp wrap_err({:ok, val}), do: {:ok, val}
  defp wrap_err({:error, msg}), do: {:error, :failed, msg}

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil
  defp blank_to_nil(val) when is_binary(val), do: val
end
