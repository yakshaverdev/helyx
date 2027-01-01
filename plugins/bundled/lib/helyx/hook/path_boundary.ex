defmodule Helyx.Hook.PathBoundary do
  @default_limit_ms 600_000
  @default_exempt_tools ["read", "find", "grep"]
  @default_path_keys ["path", "file_path", "filePath", "notebook_path", "workdir"]

  @moduledoc """
  Per-session path-boundary hook on `before_tool`.

  Prevents tool calls with absolute paths, `..` traversal, or symlinks from
  silently operating outside the session's working folder (or a configured
  root), while keeping `Helyx.Hook.Approval` a pure rule matcher and leaving
  shell command containment to `Helyx.Sandbox`.

  Configured via Core's `plugin_config:` under `:path_boundary_hook` (falling
  back to the `:helyx_plugins` application env), with built-in defaults when
  omitted:

      [
        root: :cwd,                              # :cwd (session folder) or an absolute path
        outside: :ask,                           # :ask (default), :deny, or :allow
        allow_paths: [],                         # optional extra allowed folders
        exempt_tools: ["read", "find", "grep"],  # Helyx tools skipped by the boundary check
        path_keys: ["path", "file_path", "filePath", "notebook_path", "workdir"],
        limit_ms: 600_000
      ]

  String values under `path_keys` (plus nested `changes[].path` for provider
  file-change requests) are checked against both lexical expansion relative to
  `call.cwd` and OS-style symlink-then-`..` resolution via
  `Helyx.ProtectedPath.realpath/1`.

  When a path escapes the allowed roots — or when a provider-owned tool call
  (`provider != nil`) carries no verifiable path arguments:

  - `outside: :ask` allows automatically when the session's `permission_mode`
    is `:full_access`, and otherwise prompts the user with an `approval` UI
    block via `Helyx.Hook.ask/1` naming the reason and destination path.
  - `outside: :deny` denies unconditionally, even under `:full_access`.
  - `outside: :allow` disables the boundary check (config is still validated).

  Invalid config raises `ArgumentError` so Core fails closed and denies the call.
  """

  @behaviour Helyx.Hook

  alias Helyx.ApprovalPrompt
  alias Helyx.ProtectedPath

  @outside_modes [:ask, :deny, :allow]
  @config_keys [:root, :outside, :allow_paths, :exempt_tools, :path_keys, :limit_ms]

  # Return a present `:limit_ms` raw so Core rejects invalid values at startup.
  @impl true
  def limit(:before_tool), do: limit(:before_tool, %{})

  @impl true
  def limit(:before_tool, config) when is_map(config) do
    env = Helyx.PluginConfig.from_map(config, :path_boundary_hook)

    with true <- Keyword.keyword?(env),
         {:ok, ms} <- Keyword.fetch(env, :limit_ms) do
      ms
    else
      _other -> @default_limit_ms
    end
  end

  @impl true
  def before_tool(call) do
    ctx = Helyx.Tool.context()
    env = Helyx.PluginConfig.get(ctx.core, :path_boundary_hook)
    decide(call, env, ctx.permission_mode)
  end

  @doc false
  def decide(call, env, permission_mode \\ :supervised) do
    case parse_config(env) do
      {:ok, cfg} ->
        evaluate(call, cfg, permission_mode)

      {:error, path} ->
        raise ArgumentError, "its config :path_boundary_hook is invalid: #{inspect(path)}"
    end
  end

  defp evaluate(_call, %{outside: :allow}, _mode), do: :allow

  defp evaluate(call, cfg, mode) do
    if exempt?(call, cfg), do: :allow, else: check_call(call, cfg, mode)
  end

  # Only exempt built-in Helyx tools (provider: nil) so an untrusted provider
  # tool cannot bypass the boundary by colliding with a bare name like "read".
  defp exempt?(%{provider: nil, tool: tool}, %{exempt_tools: exempt}), do: tool in exempt
  defp exempt?(_call, _cfg), do: false

  defp check_call(call, cfg, mode) do
    case extract_paths(call, cfg.path_keys) do
      {:ok, [], _sufficient?} ->
        handle_no_paths(call, cfg.outside, mode)

      {:ok, paths, sufficient?} ->
        verify_paths(paths, sufficient?, call, cfg, mode)

      :unverifiable ->
        handle_outside("unverifiable provider tool arguments", call, cfg.outside, mode)
    end
  end

  # Built-in tools with no path arguments are unaffected (e.g. bash relies on
  # Helyx.Sandbox). Provider-owned calls without checkable path arguments MUST
  # NOT return `:allow`, because the last hook's `:allow` approves the call.
  defp handle_no_paths(%{provider: nil}, _outside, _mode), do: :allow

  defp handle_no_paths(call, outside, mode),
    do:
      handle_outside("provider tool cannot be checked against path boundary", call, outside, mode)

  defp extract_paths(%{arguments: args, provider: provider}, keys) when is_map(args) do
    matched =
      for key <- keys,
          {:ok, value} <- [Map.fetch(args, key)],
          is_binary(value),
          do: {key, value}

    extract_provider_paths(provider, args, matched)
  end

  defp extract_paths(%{provider: nil}, _keys), do: {:ok, [], true}
  defp extract_paths(_call, _keys), do: :unverifiable

  defp extract_provider_paths(nil, _args, matched),
    do: {:ok, Enum.map(matched, &elem(&1, 1)), true}

  defp extract_provider_paths(_provider, args, matched) do
    with {:ok, change_paths} <- extract_changes(args) do
      top_paths = Enum.map(matched, &elem(&1, 1))
      all_paths = top_paths ++ change_paths
      # For provider calls, an in-root `workdir` or a call carrying a shell
      # `command` is never sufficient proof of containment (still checked for
      # escapes / invalid paths, then falls through to the `outside` policy).
      non_workdir_file? =
        change_paths != [] or Enum.any?(matched, fn {key, _} -> key != "workdir" end)

      sufficient? = non_workdir_file? and not Map.has_key?(args, "command")
      {:ok, all_paths, sufficient?}
    end
  end

  defp extract_changes(%{"changes" => changes}) when is_list(changes) do
    case collect_change_paths(changes, []) do
      {:ok, paths} when paths != [] -> {:ok, paths}
      _other -> :unverifiable
    end
  end

  defp extract_changes(%{"changes" => _bad}), do: :unverifiable
  defp extract_changes(_args), do: {:ok, []}

  defp collect_change_paths([], acc), do: {:ok, Enum.reverse(acc)}

  defp collect_change_paths([%{"path" => p} = change | rest], acc) when is_binary(p) do
    case extract_move_path(Map.get(change, "kind")) do
      {:ok, nil} -> collect_change_paths(rest, [p | acc])
      {:ok, move_path} -> collect_change_paths(rest, [move_path, p | acc])
      :error -> :error
    end
  end

  defp collect_change_paths(_other, _acc), do: :error

  defp extract_move_path(nil), do: {:ok, nil}

  defp extract_move_path(kind) when is_map(kind) do
    case Map.get(kind, "move_path") do
      nil -> {:ok, nil}
      dest when is_binary(dest) -> {:ok, dest}
      _bad -> :error
    end
  end

  defp extract_move_path(_bad), do: :error

  defp verify_paths(paths, sufficient?, call, cfg, mode) do
    with {:ok, roots} <- resolve_roots(cfg, call.cwd),
         :ok <- check_all_within(paths, roots, call.cwd) do
      if sufficient?,
        do: :allow,
        else:
          handle_outside(
            "provider tool cannot be checked against path boundary",
            call,
            cfg.outside,
            mode
          )
    else
      {:invalid, reason} ->
        {:deny, reason}

      {:outside, path} ->
        handle_outside("outside boundary: #{tail_path(path)}", call, cfg.outside, mode)
    end
  end

  @max_path_summary_bytes 200
  defp tail_path(path) when byte_size(path) <= @max_path_summary_bytes, do: path
  defp tail_path(path), do: "..." <> Helyx.Text.cap(path, @max_path_summary_bytes - 3, :tail)

  defp handle_outside(reason, _call, :deny, _mode), do: {:deny, reason}

  defp handle_outside(_reason, _call, :ask, :full_access),
    do: {:allow, "full_access mode allows call outside the path boundary"}

  defp handle_outside(reason, call, :ask, _mode) do
    case call |> ApprovalPrompt.request(reason: reason) |> Helyx.Hook.ask() do
      {:ok, answer} when answer == %{"decision" => "allow_session"} ->
        {:allow, "the user allowed this outside-boundary call (one-time)"}

      result ->
        ApprovalPrompt.asked(result)
    end
  end

  defp resolve_roots(%{root: root_cfg, allow_paths: allow_paths}, cwd) do
    with {:ok, root} <- resolve_root(root_cfg, cwd) do
      extras = resolve_allow_paths(allow_paths, root)
      {:ok, [root | extras]}
    end
  end

  defp resolve_root(:cwd, cwd) when is_binary(cwd) and cwd != "" do
    resolve_canonical(Path.expand(cwd))
  end

  defp resolve_root(:cwd, _cwd),
    do: {:invalid, "session has no working directory for path boundary"}

  defp resolve_root(path, _cwd), do: resolve_canonical(path)

  defp resolve_allow_paths(paths, root) do
    Enum.flat_map(paths, fn entry ->
      expanded = Path.expand(entry, root)

      case resolve_canonical(expanded) do
        {:ok, resolved} -> [resolved]
        {:invalid, _} -> []
      end
    end)
  end

  # Evaluate all paths so `:invalid` (NUL byte / symlink loop) always takes
  # precedence over `:outside`, even under `:full_access`.
  defp check_all_within(paths, roots, cwd) do
    root_parts = Enum.map(roots, &Path.split/1)

    Enum.reduce_while(paths, :ok, fn raw, acc ->
      case check_one(raw, cwd, root_parts) do
        {:invalid, _} = err -> {:halt, err}
        {:outside, _} = out -> {:cont, if(acc == :ok, do: out, else: acc)}
        :ok -> {:cont, acc}
      end
    end)
  end

  defp check_one(raw, cwd, root_parts) do
    with :ok <- check_valid_path_string(raw),
         {:ok, candidates} <- candidate_paths(raw, cwd),
         {:ok, resolved_list} <- resolve_all_candidates(candidates) do
      if Enum.all?(resolved_list, &within_any?(Path.split(&1), root_parts)),
        do: :ok,
        else: {:outside, raw}
    end
  end

  defp check_valid_path_string(raw) do
    cond do
      not String.valid?(raw) -> {:invalid, "path is not valid UTF-8"}
      String.contains?(raw, <<0>>) -> {:invalid, "path cannot contain NUL bytes"}
      true -> :ok
    end
  end

  # Check both lexical expansion (`Path.expand`) and raw joined path so
  # `symlink/../escape` cannot slip past either Elixir tools or raw OS opens.
  defp candidate_paths(raw, cwd) do
    cond do
      Path.type(raw) == :absolute ->
        {:ok, Enum.uniq([Path.expand(raw), raw])}

      raw == "~" or String.starts_with?(raw, "~/") ->
        {:ok, [Path.expand(raw)]}

      is_binary(cwd) and cwd != "" ->
        base = Path.expand(cwd)
        {:ok, Enum.uniq([Path.expand(raw, base), Path.join(base, raw)])}

      true ->
        {:outside, raw}
    end
  end

  defp resolve_all_candidates(candidates) do
    Enum.reduce_while(candidates, {:ok, []}, fn candidate, {:ok, acc} ->
      case resolve_canonical(candidate) do
        {:ok, resolved} -> {:cont, {:ok, [resolved | acc]}}
        {:invalid, _} = err -> {:halt, err}
      end
    end)
  end

  defp resolve_canonical(path) do
    if String.contains?(path, <<0>>) do
      {:invalid, "path cannot contain NUL bytes"}
    else
      case ProtectedPath.realpath(path) do
        {:ok, resolved} -> {:ok, resolved}
        {:error, :symlink_loop} -> {:invalid, "too many symbolic links"}
      end
    end
  end

  defp within_any?(path_parts, root_parts) do
    Enum.any?(root_parts, &List.starts_with?(path_parts, &1))
  end

  # Config validation

  defp parse_config(nil), do: parse_config([])

  defp parse_config(env) do
    with :ok <- check_keyword(env),
         :ok <- check_entries(env) do
      {:ok,
       %{
         root: Keyword.get(env, :root, :cwd),
         outside: Keyword.get(env, :outside, :ask),
         allow_paths: Keyword.get(env, :allow_paths, []),
         exempt_tools: Keyword.get(env, :exempt_tools, @default_exempt_tools),
         path_keys: Keyword.get(env, :path_keys, @default_path_keys)
       }}
    end
  end

  defp check_keyword(env) do
    if Keyword.keyword?(env) and unique_keys?(env) and
         Enum.all?(env, fn {k, _} -> k in @config_keys end) do
      :ok
    else
      {:error, [:path_boundary_hook]}
    end
  end

  defp check_entries(env) do
    case Enum.find(env, fn {key, value} -> not valid_entry?(key, value) end) do
      nil -> :ok
      {key, _value} -> {:error, [:path_boundary_hook, key]}
    end
  end

  defp valid_entry?(:root, :cwd), do: true
  defp valid_entry?(:root, path), do: valid_abs_string?(path)
  defp valid_entry?(:outside, mode), do: mode in @outside_modes
  defp valid_entry?(:allow_paths, list), do: string_list?(list, &valid_path_entry?/1)
  defp valid_entry?(:exempt_tools, list), do: string_list?(list, &non_empty_utf8?/1)
  defp valid_entry?(:path_keys, list), do: string_list?(list, &non_empty_utf8?/1)
  defp valid_entry?(:limit_ms, ms), do: is_integer(ms) and ms in 1..Helyx.Hook.max_limit_ms()//1

  defp string_list?(list, pred),
    do: is_list(list) and not List.improper?(list) and Enum.all?(list, pred)

  defp non_empty_utf8?(v), do: is_binary(v) and v != "" and String.valid?(v)

  defp valid_path_entry?(v), do: non_empty_utf8?(v) and not String.contains?(v, <<0>>)

  defp valid_abs_string?(v), do: valid_path_entry?(v) and Path.type(v) == :absolute

  defp unique_keys?(kw) do
    keys = Keyword.keys(kw)
    length(keys) == length(Enum.uniq(keys))
  end
end
