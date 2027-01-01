defmodule HelyxCLI.ReleaseArchive do
  @moduledoc false
  # Shared SHA-256 verified release archive downloader, safe tarball extractor
  # (tar-entry + component-by-component symlink escape checks), atomic cache
  # installer, and stale-stage sweeper used by `DesktopRuntime` and `ServerRuntime`.

  alias HelyxCLI.{Catalog, CodeBridge}

  @tag_re ~r/\A[A-Za-z0-9._-]+\z/
  @sha_re ~r/\A[0-9a-f]{64}\z/
  @stage_pid_re ~r/\A(\d+)-[0-9a-f]+\z/
  @http_marker "__HELYX_HTTP__:"
  @default_base_url "https://github.com/#{Catalog.github_repo()}/releases/download"
  @max_symlink_depth 32

  @type spec :: %{
          label: String.t(),
          sums_filename: String.t(),
          archive_name: String.t(),
          expected_root: String.t(),
          tag: String.t(),
          base_url: String.t(),
          cache_root: Path.t(),
          dest_dir: Path.t(),
          valid_extracted?: (Path.t() -> boolean()),
          check_symlinks?: boolean(),
          max_time_s: pos_integer()
        }

  @doc "Validates a release tag against path traversal and unexpected characters."
  @spec valid_tag?(term()) :: boolean()
  def valid_tag?(tag) when is_binary(tag) do
    tag not in [".", ".."] and Regex.match?(@tag_re, tag) and not String.contains?(tag, "..")
  end

  def valid_tag?(_), do: false

  @doc "Resolves the release download base URL from opts, env var, or GitHub Releases default."
  @spec resolve_base_url(String.t(), keyword(), (String.t() -> String.t() | nil)) :: String.t()
  def resolve_base_url(env_var, opts, get_env) do
    override = Keyword.get(opts, :url_base) || blank_to_nil(get_env.(env_var))
    String.trim_trailing(override || @default_base_url, "/")
  end

  @doc "Downloads, SHA-256 verifies, safely extracts, and atomically installs a release archive."
  @spec download_and_install(spec(), keyword()) ::
          {:ok, Path.t()} | {:error, :not_found | :canceled | :failed, String.t()}
  def download_and_install(spec, opts) do
    if safe_dest_path?(spec.cache_root, spec.dest_dir) do
      do_download_and_install(spec, opts)
    else
      {:error, :failed, "refusing symlinked cache path #{spec.dest_dir}"}
    end
  end

  defp do_download_and_install(spec, opts) do
    write = Keyword.get(opts, :write, &IO.puts/1)
    sums_url = "#{spec.base_url}/#{spec.tag}/#{spec.sums_filename}"
    archive_url = "#{spec.base_url}/#{spec.tag}/#{spec.archive_name}"

    rand = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    stage_dir = Path.join(spec.cache_root, ".stage-#{System.pid()}-#{rand}")
    sums_path = Path.join(stage_dir, spec.sums_filename)
    archive_path = Path.join(stage_dir, spec.archive_name)
    extract_dir = Path.join(stage_dir, "extract")

    with :ok <- wrap_io(File.mkdir_p(extract_dir), "could not create #{extract_dir}") do
      try do
        with :ok <- download_file(sums_url, sums_path, spec, opts),
             {:ok, sums_text} <- wrap_io(File.read(sums_path), "could not read checksums"),
             {:ok, expected_sha} <-
               wrap_err(parse_checksum(sums_text, spec.archive_name, spec.sums_filename)),
             _ = write.("Downloading #{spec.label}..."),
             :ok <- download_file(archive_url, archive_path, spec, opts),
             {:ok, actual_sha} <- wrap_err(sha256_file(archive_path)),
             :ok <- verify_sha(actual_sha, expected_sha, spec.archive_name),
             :ok <- safe_extract(archive_path, extract_dir, spec, opts) do
          install_extracted(
            Path.join(extract_dir, spec.expected_root),
            spec.dest_dir,
            stage_dir,
            spec
          )
        end
      after
        _ = File.rm_rf(stage_dir)
      end
    end
  end

  @doc "Parses a SHA-256 sums file and returns the expected lowercase 64-hex digest for `filename`."
  @spec parse_checksum(String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def parse_checksum(content, filename, sums_name)
      when is_binary(content) and is_binary(filename) do
    result =
      content
      |> String.split(["\r\n", "\n"], trim: true)
      |> Enum.find_value(&match_checksum_line(&1, filename))

    case result do
      nil -> {:error, "checksum for #{filename} not found in #{sums_name}"}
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
      entry -> {:error, "refusing unsafe archive entry: #{inspect(entry)}"}
    end
  end

  @doc "Verifies no symlink inside `root` escapes `root` when resolved component-by-component."
  @spec verify_no_escaping_symlinks(Path.t()) :: :ok | {:error, :failed, String.t()}
  def verify_no_escaping_symlinks(root) do
    expanded_root = Path.expand(root)

    case check_tree_symlinks(expanded_root, [], expanded_root) do
      :ok ->
        :ok

      {:error, bad} ->
        {:error, :failed, "refusing symlink escaping archive root: #{inspect(bad)}"}
    end
  end

  @doc "Extracts the 3-digit HTTP status code written by `curl -w`."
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

  @doc "Removes abandoned `.stage-<dead_pid>-*` directories under `cache_root` (refusing symlinked roots)."
  @spec sweep_stale_stages(Path.t()) :: :ok
  def sweep_stale_stages(cache_root) do
    with {:ok, %File.Stat{type: :directory}} <- File.lstat(cache_root),
         {:ok, entries} <- File.ls(cache_root) do
      Enum.each(entries, &maybe_remove_stale_stage(cache_root, &1))
    else
      _ -> :ok
    end
  end

  @doc "Checks that `dest_dir` is strictly under `cache_root` and no existing path component from `cache_root` through `dest_dir` is a symlink."
  @spec safe_dest_path?(Path.t(), Path.t()) :: boolean()
  def safe_dest_path?(cache_root, dest_dir) do
    root = Path.expand(cache_root)
    dest = Path.expand(dest_dir)
    rel = Path.relative_to(dest, root)
    segments = Path.split(rel)

    dest != root and
      not String.starts_with?(rel, "/") and
      ".." not in segments and
      no_symlink_cache_prefix?(root, segments)
  end

  @doc "Checks `root` is a real directory and `path` is a real file/dir strictly under `root` with no symlink components."
  @spec safe_entry_inside?(Path.t(), Path.t(), :regular | :directory | :executable) :: boolean()
  def safe_entry_inside?(root, path, kind) do
    rel = Path.relative_to(path, root)
    segments = Path.split(rel)
    leaf_type = if kind == :directory, do: :directory, else: :regular

    match?({:ok, %File.Stat{type: :directory}}, File.lstat(root)) and
      not String.starts_with?(rel, "/") and
      ".." not in segments and
      no_symlink_segments?(root, segments, leaf_type) and
      (kind != :executable or regular_executable_lstat?(path))
  end

  @doc "Checks whether `path` resolves to a regular executable file (following symlinks)."
  @spec executable_file?(Path.t()) :: boolean()
  def executable_file?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end

  @doc "Finds an executable on the cleaned PATH (or via test `:find_executable` override)."
  @spec find_tool(String.t(), keyword()) :: Path.t() | nil
  def find_tool(name, opts) do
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

  @doc "Returns nil for nil or empty string, otherwise the string."
  @spec blank_to_nil(String.t() | nil) :: String.t() | nil
  def blank_to_nil(nil), do: nil
  def blank_to_nil(""), do: nil
  def blank_to_nil(val) when is_binary(val), do: val

  # Internal helpers

  defp safe_extract(archive_path, extract_dir, spec, opts) do
    case find_tool("tar", opts) do
      nil ->
        {:error, :failed, "`tar` is required to unpack #{spec.label}"}

      tar_exe ->
        env_opts = CodeBridge.clean_cmd_env_opts([], opts)

        with {:ok, list_out} <- run_tool(tar_exe, ["-tzf", archive_path], env_opts),
             entries <- String.split(list_out, ["\r\n", "\n"], trim: true),
             :ok <- wrap_err(validate_tar_entries(entries, spec.expected_root)),
             {:ok, _} <- run_tool(tar_exe, ["-xzf", archive_path, "-C", extract_dir], env_opts) do
          maybe_verify_symlinks(spec.check_symlinks?, Path.join(extract_dir, spec.expected_root))
        end
    end
  end

  defp maybe_verify_symlinks(true, root), do: verify_no_escaping_symlinks(root)
  defp maybe_verify_symlinks(false, _root), do: :ok

  defp install_extracted(extracted_root, dest_dir, stage_dir, spec) do
    cond do
      not safe_dest_path?(spec.cache_root, dest_dir) ->
        {:error, :failed, "refusing symlinked cache path #{dest_dir}"}

      not spec.valid_extracted?.(extracted_root) ->
        {:error, :failed,
         "unpacked archive for #{spec.label} is missing safe executable/files under #{extracted_root}"}

      true ->
        install_under_lock(extracted_root, dest_dir, stage_dir, spec)
    end
  end

  defp install_under_lock(extracted_root, dest_dir, stage_dir, spec) do
    with :ok <- wrap_io(File.mkdir_p(Path.dirname(dest_dir)), "could not create cache dir"),
         true <- safe_dest_path?(spec.cache_root, dest_dir) do
      with_dest_lock(dest_dir, stage_dir, fn ->
        do_locked_install(extracted_root, dest_dir, stage_dir, spec)
      end)
    else
      false -> {:error, :failed, "refusing symlinked cache path #{dest_dir}"}
      err -> err
    end
  end

  defp do_locked_install(extracted_root, dest_dir, stage_dir, spec) do
    cond do
      not safe_dest_path?(spec.cache_root, dest_dir) ->
        {:error, :failed, "refusing symlinked cache path #{dest_dir}"}

      spec.valid_extracted?.(dest_dir) ->
        {:ok, dest_dir}

      true ->
        replace_dest_dir(extracted_root, dest_dir, stage_dir, spec)
    end
  end

  # Never run `rm_rf` on `dest_dir` in place: move any broken existing tree into our
  # private `stage_dir` first (which is cleaned up by `after`), then rename in the new tree.
  defp replace_dest_dir(extracted_root, dest_dir, stage_dir, spec) do
    case File.rename(extracted_root, dest_dir) do
      :ok ->
        {:ok, dest_dir}

      {:error, reason} ->
        recover_dest_rename(extracted_root, dest_dir, stage_dir, spec, reason)
    end
  end

  defp recover_dest_rename(extracted_root, dest_dir, stage_dir, spec, reason) do
    if spec.valid_extracted?.(dest_dir) do
      {:ok, dest_dir}
    else
      trash = Path.join(stage_dir, "old-#{System.unique_integer([:positive])}")
      _ = File.rename(dest_dir, trash)
      rename_or_fallback(extracted_root, dest_dir, spec, reason)
    end
  end

  defp rename_or_fallback(extracted_root, dest_dir, spec, reason) do
    case File.rename(extracted_root, dest_dir) do
      :ok ->
        {:ok, dest_dir}

      {:error, retry_reason} ->
        if spec.valid_extracted?.(dest_dir),
          do: {:ok, dest_dir},
          else:
            {:error, :failed,
             "could not install #{spec.label} into #{dest_dir}: #{:file.format_error(retry_reason || reason)}"}
    end
  end

  # Atomic lock acquisition via directory rename of a private directory pre-populated
  # with a unique marker filename `owner-<pid>-<rand>`. Because every live lock is
  # non-empty and uniquely named, neither POSIX `rename` nor `rmdir` can ever displace
  # a live lock, and stale-lock reclamation unlinks only the exact dead marker name.
  defp with_dest_lock(dest_dir, stage_dir, fun) do
    lock_dir = dest_dir <> ".lock"
    rand = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    marker = "owner-#{System.pid()}-#{rand}"
    my_lock = Path.join(stage_dir, "lock-#{System.unique_integer([:positive])}")
    deadline = System.monotonic_time(:millisecond) + 15_000

    with :ok <- wrap_io(File.mkdir_p(my_lock), "could not prepare cache lock"),
         :ok <- wrap_io(File.write(Path.join(my_lock, marker), ""), "could not write lock marker"),
         :ok <- acquire_dest_lock(my_lock, lock_dir, deadline) do
      try do
        fun.()
      after
        release_dest_lock(lock_dir, marker)
      end
    end
  end

  defp acquire_dest_lock(my_lock, lock_dir, deadline) do
    case File.rename(my_lock, lock_dir) do
      :ok ->
        :ok

      {:error, reason} when reason in [:eexist, :enotempty] ->
        retry_dest_lock(my_lock, lock_dir, deadline)

      {:error, reason} ->
        {:error, :failed,
         "could not acquire cache lock #{lock_dir}: #{:file.format_error(reason)}"}
    end
  end

  defp retry_dest_lock(my_lock, lock_dir, deadline) do
    reclaim_if_dead(lock_dir)

    if System.monotonic_time(:millisecond) >= deadline do
      {:error, :failed, "timed out waiting for cache lock #{lock_dir}"}
    else
      Process.sleep(25)
      acquire_dest_lock(my_lock, lock_dir, deadline)
    end
  end

  defp reclaim_if_dead(lock_dir) do
    case File.ls(lock_dir) do
      {:ok, []} ->
        # Empty directory cannot be a live lock (live locks always hold their marker);
        # POSIX rmdir fails atomically with ENOTEMPTY if a live lock appears meanwhile.
        _ = File.rmdir(lock_dir)
        :ok

      {:ok, entries} ->
        Enum.each(entries, &maybe_unlink_dead_marker(lock_dir, &1))

      {:error, _} ->
        :ok
    end
  end

  defp maybe_unlink_dead_marker(lock_dir, "owner-" <> rest = marker) do
    case Regex.run(@stage_pid_re, rest) do
      [_, pid_str] ->
        if not pid_alive?(pid_str) and File.rm(Path.join(lock_dir, marker)) == :ok do
          _ = File.rmdir(lock_dir)
        end

      _ ->
        :ok
    end
  end

  defp maybe_unlink_dead_marker(_lock_dir, _other), do: :ok

  defp release_dest_lock(lock_dir, marker) do
    if File.rm(Path.join(lock_dir, marker)) == :ok do
      _ = File.rmdir(lock_dir)
    end

    :ok
  end

  defp download_file(url, dest_path, spec, opts) do
    case Keyword.get(opts, :download) do
      downloader when is_function(downloader, 2) -> downloader.(url, dest_path)
      _ -> default_download_file(url, dest_path, spec, opts)
    end
  end

  defp default_download_file(url, dest_path, spec, opts) do
    case find_tool("curl", opts) do
      nil -> {:error, :failed, "`curl` is required to download #{spec.label}"}
      curl -> run_curl(curl, url, dest_path, spec, opts)
    end
  end

  defp run_curl(curl, url, dest_path, spec, opts) do
    sh = System.find_executable("sh") || "/bin/sh"

    curl_args = [
      curl,
      "-sSL",
      "--connect-timeout",
      "15",
      "--max-time",
      Integer.to_string(spec.max_time_s),
      "-w",
      "\n#{@http_marker}%{http_code}\n",
      "-o",
      dest_path,
      url
    ]

    args = ["-c", CodeBridge.child_wrapper(), "helyx-curl", System.pid() | curl_args]

    port_opts =
      [:binary, :exit_status, :stderr_to_stdout, args: args] ++
        CodeBridge.clean_env_opts([], opts)

    port = Port.open({:spawn_executable, sh}, port_opts)
    collect_curl_port(port, [], url, dest_path, spec.label)
  end

  defp collect_curl_port(port, chunks, url, dest_path, label) do
    receive do
      {:cancel_download, caller} ->
        kill_port_group(port)
        _ = File.rm(dest_path)
        send(caller, {:download_canceled, self()})
        {:error, :canceled, "download canceled"}

      {^port, {:data, data}} ->
        collect_curl_port(port, [data | chunks], url, dest_path, label)

      {^port, {:exit_status, status}} ->
        out = chunks |> Enum.reverse() |> IO.iodata_to_binary()
        classify_curl_result(status, out, url, dest_path, label)
    end
  end

  defp classify_curl_result(0, out, url, dest_path, label) do
    case parse_curl_http_code(out) do
      "200" ->
        :ok

      "404" ->
        _ = File.rm(dest_path)
        {:error, :not_found, "#{label} release asset not found at #{url}"}

      code ->
        _ = File.rm(dest_path)
        {:error, :failed, "HTTP #{code || "unknown"} downloading #{url}"}
    end
  end

  defp classify_curl_result(_status, out, url, dest_path, _label) do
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
      2_500 ->
        try do
          Port.close(port)
        catch
          _, _ -> :ok
        end
    end
  end

  # Symlink traversal checks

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

  defp resolve_symlink_from(link_path, parent_rel, root) do
    case File.read_link(link_path) do
      {:ok, "/" <> _} -> {:error, link_path}
      {:ok, target} -> step_path(parent_rel, String.split(target, "/", trim: true), root, 1)
      _ -> {:error, link_path}
    end
  end

  defp step_path(_cur_rel, [], _root, _depth), do: :ok
  defp step_path(cur_rel, ["." | rest], root, depth), do: step_path(cur_rel, rest, root, depth)
  defp step_path([], [".." | _rest], root, _depth), do: {:error, root}

  defp step_path(cur_rel, [".." | rest], root, depth),
    do: step_path(Enum.drop(cur_rel, -1), rest, root, depth)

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

  # Misc helpers

  defp maybe_remove_stale_stage(cache_root, ".stage-" <> rest = name) do
    dir = Path.join(cache_root, name)

    alive? =
      case Regex.run(@stage_pid_re, rest) do
        [_, pid_str] -> pid_alive?(pid_str)
        _ -> owner_file_alive?(Path.join(dir, ".owner_pid"))
      end

    if not alive?, do: _ = File.rm_rf(dir)
    :ok
  end

  defp maybe_remove_stale_stage(_cache_root, _other), do: :ok

  defp owner_file_alive?(pid_file) do
    case File.read(pid_file) do
      {:ok, raw} -> pid_alive?(String.trim(raw))
      _ -> false
    end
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

  defp verify_sha(same, same, _archive_name), do: :ok

  defp verify_sha(actual, expected, archive_name) do
    {:error, :failed,
     "SHA-256 mismatch for #{archive_name} (expected #{expected}, got #{actual})"}
  end

  defp run_tool(exe, args, env_opts) do
    case System.cmd(exe, args, [stderr_to_stdout: true] ++ env_opts) do
      {out, 0} ->
        {:ok, out}

      {out, status} ->
        {:error, :failed, "#{Path.basename(exe)} failed (#{status}): #{String.trim(out)}"}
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

  defp no_symlink_cache_prefix?(root, segments) do
    case File.lstat(root) do
      {:ok, %File.Stat{type: :directory}} -> check_cache_segments(root, segments)
      {:error, :enoent} -> true
      _ -> false
    end
  end

  defp check_cache_segments(_acc, []), do: true

  defp check_cache_segments(acc, [seg | rest]) do
    next = Path.join(acc, seg)

    case File.lstat(next) do
      {:ok, %File.Stat{type: :directory}} -> check_cache_segments(next, rest)
      {:error, :enoent} -> true
      _ -> false
    end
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

  defp wrap_io(:ok, _prefix), do: :ok
  defp wrap_io({:ok, val}, _prefix), do: {:ok, val}

  defp wrap_io({:error, reason}, prefix),
    do: {:error, :failed, "#{prefix}: #{:file.format_error(reason)}"}

  defp wrap_err(:ok), do: :ok
  defp wrap_err({:ok, val}), do: {:ok, val}
  defp wrap_err({:error, msg}), do: {:error, :failed, msg}
end
