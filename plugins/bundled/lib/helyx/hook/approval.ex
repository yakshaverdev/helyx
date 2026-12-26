defmodule Helyx.Hook.Approval do
  @default_limit_ms 600_000

  @moduledoc """
  The approval gate: a hook plugin on `before_tool` that allows, denies,
  or asks the user about each tool call by a rule of its config
  (`docs/features/approval-gate.md`, ADR 0013 §7).

  The config is `:approval_hook` (from Core's `plugin_config:`, falling back
  to the `:helyx_plugins` application env): `rules`, a list of rules of
  `tool`, `provider`, and `action`; `default`; and `limit_ms`. Of the rules
  that match, a deny wins over an ask, and an ask over an allow. A config of
  another shape is a failed hook: the call is denied. `:ask` asks the clients
  with `Helyx.Hook.ask/1` and an `approval` UI block
  (`docs/features/ui-blocks.md`), its texts cut at #{Helyx.ApprovalPrompt.max_name_bytes()} and
  #{Helyx.ApprovalPrompt.max_arguments_bytes()} bytes; any answer but `%{"decision" => "allow"}`
  denies the call, and with no client that can answer the call is denied at
  once.
  """

  @behaviour Helyx.Hook

  alias Helyx.ApprovalPrompt

  # Strictest first so the highest-priority matching action wins.
  @actions [:deny, :ask, :allow]

  @doc false
  def max_name_bytes, do: ApprovalPrompt.max_name_bytes()

  @doc false
  def max_arguments_bytes, do: ApprovalPrompt.max_arguments_bytes()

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
    decide(call, Helyx.PluginConfig.get(core, :approval_hook))
  end

  @doc false
  def decide(call, env) do
    case action(env, call) do
      {:ok, action, source} ->
        answer(action, source, call)

      {:error, path} ->
        raise ArgumentError, "its config :approval_hook is invalid: #{inspect(path)}"
    end
  end

  defp answer(:allow, source, call), do: {:allow, rule_text(source, call, "allows")}
  defp answer(:deny, source, call), do: {:deny, rule_text(source, call, "denies")}
  defp answer(:ask, _source, call), do: call |> request() |> Helyx.Hook.ask() |> asked()

  defp rule_text(:rule, call, verb), do: "the rule for #{name(call)} #{verb} the call"

  defp rule_text(:default, call, verb),
    do: "no rule names #{name(call)}, and the default #{verb} the call"

  defp name(call), do: ApprovalPrompt.name(call)

  @doc false
  def asked(result), do: ApprovalPrompt.asked(result)

  @doc false
  def request(call), do: ApprovalPrompt.request(call)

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
      not keyword?(env, [:rules, :default, :limit_ms]) ->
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
end
