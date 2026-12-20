defmodule Helyx.Session.Hands.Chain do
  @moduledoc false

  alias Helyx.Message.ToolCall
  alias Helyx.Session.Hands.Run
  alias Helyx.Session.HookEntry

  @spec run(module(), ToolCall.t(), String.t(), String.t(), map()) ::
          {:ok | :error, String.t()} | {:ok | :error, String.t(), [Helyx.UIBlock.t()]}
  def run(tool, %ToolCall{} = call, cwd, _turn_id, hooks)
      when not is_map_key(hooks, :before_tool) and not is_map_key(hooks, :after_tool),
      do: run_if_enabled(tool, call, cwd)

  def run(tool, %ToolCall{} = call, cwd, turn_id, hooks) do
    if plugin_disabled?(tool) do
      {:error, "tool disabled: safe mode is active"}
    else
      input = input(call, cwd, turn_id, nil)
      Process.put(:helyx_chain, %{hooks: hooks, input: input, after: :pending})

      case before(Map.get(hooks, :before_tool, []), input, :first) do
        :allow -> run_after_approval(tool, call, cwd)
        {:error, _text} = denied -> denied
      end
    end
  end

  defp run_after_approval(tool, call, cwd) do
    if plugin_disabled?(tool) do
      {:error, "tool disabled: safe mode is active"}
    else
      after_tool(Run.tool(tool, call, cwd))
    end
  end

  defp run_if_enabled(tool, call, cwd) do
    if plugin_disabled?(tool),
      do: {:error, "tool disabled: safe mode is active"},
      else: Run.tool(tool, call, cwd)
  end

  defp plugin_disabled?(tool),
    do: Helyx.Core.plugin_disabled?(Helyx.Tool.context().core, tool)

  @spec approve(ToolCall.t(), String.t(), String.t(), [{module(), pos_integer()}], String.t()) ::
          :allow | {:deny, String.t()}
  def approve(%ToolCall{} = call, cwd, turn_id, hooks, provider) do
    case before(hooks, input(call, cwd, turn_id, provider), :first) do
      :allow -> :allow
      {:error, text} -> {:deny, text}
    end
  end

  defp input(call, cwd, turn_id, provider) do
    %{
      tool: call.name,
      arguments: call.arguments,
      cwd: cwd,
      session_id: Helyx.Tool.context().session_id,
      turn_id: turn_id,
      call_id: call.id,
      provider: provider
    }
  end

  defp before([], _input, _record), do: :allow

  defp before([{module, ms} | rest], input, record) do
    case step(module, ms, :before_tool, input, record) do
      {:answer, :allow} ->
        before(rest, input, nil)

      {:answer, {:allow, _reason}} ->
        before(rest, input, nil)

      {:answer, {:deny, reason}} ->
        {:error, "the hook #{inspect(module)} denied the call: " <> reason}

      {:failed, how} ->
        {:error, "the hook #{inspect(module)} failed: #{how}; the call was not run"}
    end
  end

  defp after_tool(result) do
    case Process.get(:helyx_chain) do
      %{after: :pending} = chain ->
        Process.put(:helyx_chain, %{chain | after: :done})
        hooks = Map.get(chain.hooks, :after_tool, [])
        after_each(hooks, chain.input, :first, result)

      %{after: :done} ->
        result
    end
  end

  def after_start(result) do
    if Process.get(:helyx_chain) && Process.get(:helyx_place),
      do: after_tool(result),
      else: result
  end

  defp after_each([], _input, _record, result), do: result

  # Hooks see {status, text} without UI blocks; :keep preserves tool UI blocks, :replace drops them.
  defp after_each([{module, ms} | rest], input, record, result) do
    seen = text_result(result)

    case step(module, ms, :after_tool, Map.put(input, :result, seen), record) do
      {:answer, :keep} -> after_each(rest, input, record, result)
      {:answer, {:replace, replaced}} -> after_each(rest, input, nil, replaced)
      {:failed, _how} -> after_each(rest, input, nil, result)
    end
  end

  defp text_result({status, text, _blocks}), do: {status, text}
  defp text_result(result), do: result

  @spec settle([{module(), pos_integer()}], Helyx.Hook.settle()) ::
          :settle | {:continue, module(), String.t()}
  def settle([], _input), do: :settle

  def settle([{module, ms} | rest], input) do
    case step(module, ms, :before_settle, input, nil) do
      {:answer, {:continue, text}} -> {:continue, module, text}
      _settle_or_failed -> settle(rest, input)
    end
  end

  defp step(module, ms, point, input, record) do
    request = %{
      module: module,
      ms: ms,
      point: point,
      input: input,
      record: if(record == :first, do: record_call(input)),
      context: Helyx.Tool.context()
    }

    GenServer.call(Process.get(:helyx_hands), {:hook, request}, :infinity)
  end

  # Encode and truncate arguments in the call Task so the session never encodes large payloads.
  defp record_call(%{tool: tool, arguments: arguments}) do
    {json, cut?} = HookEntry.cut(JSON.encode!(arguments))
    %{tool: tool, arguments: json, arguments_cut: cut?}
  end
end
