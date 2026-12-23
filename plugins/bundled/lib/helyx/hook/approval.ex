defmodule Helyx.Hook.Approval do
  @default_limit_ms 600_000
  @max_name_bytes 256
  @max_arguments_bytes 16_384

  @moduledoc """
  The approval gate: a hook plugin on `before_tool` that allows, denies,
  or asks the user about each tool call by a rule of its config
  (`docs/features/approval-gate.md`, ADR 0013 §7).

  The config is `:approval_hook` (from Core's `plugin_config:`, falling back
  to the `:helyx_plugins` application env): `rules`, a
  list of rules of `tool`, `provider`, and `action`; `default`; and
  `limit_ms`. Of the rules that match, a deny wins over an ask, and an ask
  over an allow.

  The edit guard (ADR 0015 §8) runs when the config has `repo_root`, an
  absolute path. A call whose `"path"` or `"file_path"` argument resolves
  outside that root, after `..` and symlinks, is denied; the read-only
  Helyx tools `read`, `find`, and `grep` are exempt. A `bash` or `shell` call
  whose folder (`cwd`, or its `"workdir"` argument) is outside the root is
  denied; one whose command names a path outside the root takes the action
  of `bash_outside_repo` (`:ask` by default, or `:deny`). When `default: :allow`
  is paired with `repo_root`, calls that lack Helyx containment — unmatched
  provider-native tool requests (`provider != nil`) and Helyx shell calls when
  `Helyx.Sandbox.active?/0` is false — fall back to `:ask` unless an explicit
  rule allows them. The guard and the rules give one action each, and the
  stricter wins. The guard stops accidents, not a hostile agent: the agent runs
  as the same OS user. A config of another shape is a failed hook: the call is
  denied. `:ask` asks the clients with `Helyx.Hook.ask/1` and an `approval`
  UI block (`docs/features/ui-blocks.md`), its texts cut at
  #{@max_name_bytes} and #{@max_arguments_bytes} bytes; any answer but
  `%{"decision" => "allow"}` denies the call, and with no client that can
  answer the call is denied at once.
  """

  @behaviour Helyx.Hook

  # Strictest first so the highest-priority matching action wins.
  @actions [:deny, :ask, :allow]

  @guard_path "edit guard: path is outside the product repository"
  @guard_cwd "edit guard: the command runs outside the product repository"
  @guard_bash "edit guard: the command names a path outside the product repository"
  @guard_unsandboxed "edit guard: OS sandbox is unavailable for bash"
  @guard_provider "edit guard: provider-native tool requires explicit approval"

  @read_only ["read", "find", "grep"]
  @shells ["bash", "shell"]
  @devices ["/dev/null", "/dev/stdin", "/dev/stdout", "/dev/stderr", "/dev/tty"]
  @max_links 40

  @no_client "no user can approve the call in this run: no client that can answer is " <>
               "attached, as in a print run or the session of a sub-agent; try another way"

  @doc false
  def max_name_bytes, do: @max_name_bytes

  @doc false
  def max_arguments_bytes, do: @max_arguments_bytes

  # Return a present `:limit_ms` raw so Core rejects invalid values at startup.
  @impl true
  def limit(:before_tool), do: limit(:before_tool, %{})

  @impl true
  def limit(:before_tool, config) when is_map(config) do
    env = Helyx.PluginConfig.from_map(config, :approval_hook)

    with true <- Keyword.keyword?(env),
         {:ok, ms} <- Keyword.fetch(env, :limit_ms) do
      ms
    else
      _other -> @default_limit_ms
    end
  end

  @impl true
  def before_tool(call) do
    core = Helyx.PluginConfig.current_core()
    decide(call, env(core), core)
  end

  defp env(core), do: Helyx.PluginConfig.get(core, :approval_hook)

  @doc false
  def decide(call, env, core \\ nil) do
    core = core || Helyx.PluginConfig.current_core()

    case action(env, call) do
      {:ok, action, source} ->
        env |> guard(call, source, core) |> guarded(action, source, call)

      {:error, path} ->
        raise ArgumentError, "its config :approval_hook is invalid: #{inspect(path)}"
    end
  end

  defp guarded(:pass, action, source, call), do: answer(action, source, call)
  defp guarded({:deny, reason}, _action, _source, _call), do: {:deny, reason}
  defp guarded({:ask, _reason}, :deny, source, call), do: answer(:deny, source, call)
  defp guarded({:ask, reason}, _action, _source, call), do: ask(call, reason)

  defp answer(:allow, source, call), do: {:allow, rule_text(source, call, "allows")}
  defp answer(:deny, source, call), do: {:deny, rule_text(source, call, "denies")}
  defp answer(:ask, _source, call), do: ask(call, nil)

  defp ask(call, note), do: call |> request(note) |> Helyx.Hook.ask() |> asked()

  defp rule_text(:rule, call, verb), do: "the rule for #{name(call)} #{verb} the call"

  defp rule_text(:default, call, verb),
    do: "no rule names #{name(call)}, and the default #{verb} the call"

  defp name(%{tool: tool, provider: nil}), do: tool
  defp name(%{tool: tool, provider: provider}), do: "#{tool} of #{provider}"

  @doc false
  def asked({:ok, answer}) when answer == %{"decision" => "allow"},
    do: {:allow, "the user allowed the call"}

  def asked({:ok, answer}) when answer == %{"decision" => "deny"},
    do: {:deny, "the user denied the call"}

  def asked({:ok, _other}), do: {:deny, "the answer of the client was not an allow or a deny"}
  def asked({:error, :no_client}), do: {:deny, @no_client}
  def asked({:error, :not_running}), do: {:deny, "the call no longer runs"}

  @doc false
  def request(call, note \\ nil)

  def request(%{tool: tool, provider: provider, arguments: arguments}, note) do
    {tool, tool_cut?} = cut(tool, @max_name_bytes)
    {provider, provider_cut?} = cut(provider, @max_name_bytes)
    {json, json_cut?} = cut(JSON.encode!(arguments), @max_arguments_bytes)

    block = %{
      "kind" => "approval",
      "text" => text(name(%{tool: tool, provider: provider}), note),
      "tool" => tool,
      "provider" => provider,
      "arguments" => json
    }

    if tool_cut? or provider_cut? or json_cut?, do: Map.put(block, "cut", true), else: block
  end

  defp text(name, nil), do: "allow #{name}?"
  defp text(name, note), do: "allow #{name}? #{note}"

  defp cut(nil, _max), do: {nil, false}
  defp cut(text, max) when byte_size(text) <= max, do: {text, false}
  defp cut(text, max), do: {Helyx.Text.cap(text, max, :head), true}

  defp action(nil, call), do: action([], call)

  defp action(env, call) do
    with :ok <- top(env),
         {:ok, rules} <- rules(Keyword.get(env, :rules, [])) do
      matched =
        for rule <- rules, rule.tool == call.tool, rule.provider == call.provider, do: rule.action

      case Enum.find(@actions, &(&1 in matched)) do
        nil -> {:ok, Keyword.get(env, :default, :ask), :default}
        action -> {:ok, action, :rule}
      end
    end
  end

  defp top(env) do
    cond do
      not keyword?(env, [:rules, :default, :limit_ms, :repo_root, :bash_outside_repo]) ->
        {:error, [:approval_hook]}

      key = Enum.find_value(env, fn {key, value} -> if not top?(key, value), do: key end) ->
        {:error, [:approval_hook, key]}

      true ->
        :ok
    end
  end

  defp top?(:rules, rules), do: is_list(rules) and not List.improper?(rules)
  defp top?(:default, action), do: action in @actions
  defp top?(:limit_ms, ms), do: is_integer(ms) and ms in 1..Helyx.Hook.max_limit_ms()//1
  defp top?(:repo_root, root), do: is_binary(root) and Path.type(root) == :absolute
  defp top?(:bash_outside_repo, action), do: action in [:deny, :ask]

  defp rules(rules) do
    rules
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {rule, index}, {:ok, acc} ->
      case rule(rule) do
        {:ok, rule} -> {:cont, {:ok, [rule | acc]}}
        {:error, path} -> {:halt, {:error, [:approval_hook, :rules, index | path]}}
      end
    end)
  end

  defp rule(rule) do
    cond do
      not keyword?(rule, [:tool, :provider, :action]) ->
        {:error, []}

      not Keyword.has_key?(rule, :tool) ->
        {:error, [:tool]}

      not Keyword.has_key?(rule, :action) ->
        {:error, [:action]}

      key = Enum.find_value(rule, fn {key, value} -> if not rule?(key, value), do: key end) ->
        {:error, [key]}

      true ->
        {:ok, %{tool: rule[:tool], provider: rule[:provider], action: rule[:action]}}
    end
  end

  defp rule?(:tool, tool), do: is_binary(tool)
  defp rule?(:provider, provider), do: is_nil(provider) or is_binary(provider)
  defp rule?(:action, action), do: action in @actions

  # `--` removes each allowed key once, catching both unknown and duplicate keys.
  defp keyword?(value, keys), do: Keyword.keyword?(value) and Keyword.keys(value) -- keys == []

  # The edit guard: :pass, or the action and reason of a call that leaves the
  # root or lacks Helyx containment under an unmatched default.
  defp guard(nil, _call, _source, _core), do: :pass

  defp guard(env, call, source, core) do
    case Keyword.fetch(env, :repo_root) do
      {:ok, root} ->
        guard(call, realpath(root), Keyword.get(env, :bash_outside_repo, :ask), source, core)

      :error ->
        :pass
    end
  end

  defp guard(%{tool: tool} = call, root, bash_action, source, core) when tool in @shells do
    case folder(call, root) do
      {:ok, dir} ->
        cond do
          not inside?(dir, root) -> {:deny, @guard_cwd}
          names_outside?(call.arguments["command"], dir, root) -> {bash_action, @guard_bash}
          true -> shell_containment(call.provider, source, core)
        end

      :outside ->
        {:deny, @guard_cwd}
    end
  end

  defp guard(%{provider: provider} = call, root, _bash_action, source, _core)
       when is_binary(provider) do
    case path_guard(call, root) do
      {:deny, _} = denied -> denied
      :pass -> if source == :default, do: {:ask, @guard_provider}, else: :pass
    end
  end

  defp guard(%{tool: tool, provider: nil}, _root, _bash_action, _source, _core)
       when tool in @read_only,
       do: :pass

  defp guard(call, root, _bash_action, _source, _core), do: path_guard(call, root)

  defp shell_containment(provider, :default, _core) when is_binary(provider),
    do: {:ask, @guard_provider}

  defp shell_containment(nil, :default, core),
    do: if(Helyx.Sandbox.active?(core), do: :pass, else: {:ask, @guard_unsandboxed})

  defp shell_containment(_provider, _source, _core), do: :pass

  defp path_guard(%{cwd: nil} = call, root) do
    inside? =
      call.arguments
      |> Map.take(["path", "file_path"])
      |> Map.values()
      |> Enum.all?(fn
        path when is_binary(path) -> Path.type(path) == :absolute and inside?(path, root)
        _other -> true
      end)

    if inside?, do: :pass, else: {:deny, @guard_path}
  end

  defp path_guard(call, root) do
    inside? =
      case expand_path(call.cwd, root) do
        {:ok, base} ->
          call.arguments
          |> Map.take(["path", "file_path"])
          |> Map.values()
          |> Enum.all?(&(not is_binary(&1) or path_inside?(&1, base, root)))

        :outside ->
          false
      end

    if inside?, do: :pass, else: {:deny, @guard_path}
  end

  defp folder(%{cwd: nil}, _root), do: :outside

  defp folder(call, root) do
    with {:ok, base} <- expand_path(call.cwd, root) do
      case call.arguments["workdir"] do
        workdir when is_binary(workdir) -> expand_path(workdir, base)
        _other -> {:ok, base}
      end
    end
  end

  # A command that cannot be split is ambiguous, so it counts as naming a path outside.
  defp names_outside?(command, dir, root) when is_binary(command) do
    has_expandable_dollar?(command) or
      command
      |> String.replace(~r/[\t\r\n;&|()`]/, " ")
      |> OptionParser.split()
      |> Enum.any?(&token_outside?(&1, dir, root))
  rescue
    RuntimeError -> true
  end

  defp names_outside?(_command, _dir, _root), do: false

  # Flag unquoted or double-quoted `$` (where bash expands variables and
  # command substitutions), while allowing single-quoted literals like
  # `awk '{print $1}'`. Unclosed quotes are conservatively flagged.
  defp has_expandable_dollar?(command), do: expandable_dollar?(command, :normal)

  defp expandable_dollar?(<<>>, :normal), do: false
  defp expandable_dollar?(<<>>, _quote), do: true

  defp expandable_dollar?(<<?\\, _, rest::binary>>, :normal),
    do: expandable_dollar?(rest, :normal)

  defp expandable_dollar?(<<?', rest::binary>>, :normal),
    do: expandable_dollar?(rest, :single)

  defp expandable_dollar?(<<?", rest::binary>>, :normal),
    do: expandable_dollar?(rest, :double)

  defp expandable_dollar?(<<?$, _::binary>>, :normal), do: true
  defp expandable_dollar?(<<_, rest::binary>>, :normal), do: expandable_dollar?(rest, :normal)

  defp expandable_dollar?(<<?', rest::binary>>, :single),
    do: expandable_dollar?(rest, :normal)

  defp expandable_dollar?(<<_, rest::binary>>, :single), do: expandable_dollar?(rest, :single)

  defp expandable_dollar?(<<?\\, c, rest::binary>>, :double) when c in [?", ?\\],
    do: expandable_dollar?(rest, :double)

  defp expandable_dollar?(<<?", rest::binary>>, :double),
    do: expandable_dollar?(rest, :normal)

  defp expandable_dollar?(<<?$, _::binary>>, :double), do: true
  defp expandable_dollar?(<<_, rest::binary>>, :double), do: expandable_dollar?(rest, :double)

  defp token_outside?(token, dir, root) do
    token
    |> String.split(~r/[=<>{},]/)
    |> Enum.any?(&part_outside?(&1, dir, root))
  end

  defp part_outside?(part, dir, root) do
    path = String.replace(part, ~r/\A-[A-Za-z0-9]:?(?=[\/~]|\.\.(?:\/|\z)|\.\/)/, "")
    path != "" and path not in @devices and not path_inside?(path, dir, root)
  end

  defp path_inside?(path, base, root) do
    case expand_path(path, base) do
      {:ok, full} -> inside?(full, root)
      :outside -> false
    end
  end

  # Expand leading `~` and `~/` to the home directory while preserving `..` so
  # `realpath/1` resolves symlinks before parent segments; `~user` forms are
  # conservatively treated as outside the repository.
  defp expand_path("~", _base), do: {:ok, Path.expand("~")}
  defp expand_path("~/" <> rest, _base), do: {:ok, Path.join(Path.expand("~"), rest)}
  defp expand_path("~" <> _user_path, _base), do: :outside
  defp expand_path(path, base), do: {:ok, absolute(path, base)}

  defp absolute(path, base) do
    if Path.type(path) == :absolute, do: path, else: Path.join(base, path)
  end

  # `path` must be absolute; `root` is a resolved path. Check both the OS
  # symlink-first path and the lexically expanded path (`Path.expand/1`, used
  # by `write`, `edit`, and `bash`), since `link/..` collapses differently when
  # a symlink points deeper into the repository.
  defp inside?(path, root) do
    resolved_inside?(path, root) and resolved_inside?(Path.expand(path), root)
  end

  defp resolved_inside?(path, root) do
    parts = path |> realpath() |> Path.split()
    root_parts = Path.split(root)
    Enum.take(parts, length(root_parts)) == root_parts
  end

  # Resolves `.`, `..`, and symlinks from the left, as the OS does; parts that do
  # not exist stay as they are.
  defp realpath(path), do: walk(Path.split(path), "/", 0)

  defp walk([], acc, _links), do: acc
  defp walk(["/" | rest], _acc, links), do: walk(rest, "/", links)
  defp walk(["." | rest], acc, links), do: walk(rest, acc, links)
  defp walk([".." | rest], acc, links), do: walk(rest, Path.dirname(acc), links)

  defp walk([part | rest], acc, links) do
    next = Path.join(acc, part)

    case File.read_link(next) do
      {:ok, target} when links < @max_links ->
        walk(Path.split(absolute(target, acc)) ++ rest, "/", links + 1)

      _other ->
        walk(rest, next, links)
    end
  end
end
