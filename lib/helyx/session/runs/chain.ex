defmodule Helyx.Session.Runs.Chain do
  @moduledoc false

  alias Helyx.Message.{Content, ToolCall}
  alias Helyx.Session.HookEntry

  @type tool_content :: String.t() | [Helyx.Message.content_block()]

  @spec run(module(), ToolCall.t(), String.t() | nil, String.t(), map()) ::
          {:ok | :error, tool_content()}
          | {:ok | :error, tool_content(), [Helyx.UIBlock.t()]}
  def run(tool, %ToolCall{} = call, cwd, _turn_id, hooks)
      when not is_map_key(hooks, :before_tool) and not is_map_key(hooks, :after_tool) do
    case check_call_fresh(tool) do
      :ok -> run_tool(tool, call, cwd)
      {:error, _} = stale -> stale
    end
  end

  def run(tool, %ToolCall{} = call, cwd, turn_id, hooks) do
    case run_chain(tool, call, cwd, turn_id, hooks, nil) do
      {:denied, text} -> {:error, text}
      result -> result
    end
  end

  @spec run_nested(module(), ToolCall.t(), String.t() | nil, String.t(), map(), String.t()) ::
          {:ok | :error | :denied, tool_content()}
          | {:ok | :error, tool_content(), [Helyx.UIBlock.t()]}
  def run_nested(tool, %ToolCall{} = call, cwd, _turn_id, hooks, _parent_call_id)
      when not is_map_key(hooks, :before_tool) and not is_map_key(hooks, :after_tool) do
    case check_call_fresh(tool) do
      :ok -> run_tool(tool, call, cwd)
      {:error, _} = stale -> stale
    end
  end

  def run_nested(tool, %ToolCall{} = call, cwd, turn_id, hooks, parent_call_id) do
    run_chain(tool, call, cwd, turn_id, hooks, parent_call_id)
  end

  defp run_chain(tool, %ToolCall{} = call, cwd, turn_id, hooks, parent_call_id) do
    input = input(call, cwd, turn_id, nil, parent_call_id)
    Process.put(:helyx_chain, %{hooks: hooks, input: input, after: :pending})

    with {:ok, _decided?} <- before(Map.get(hooks, :before_tool, []), input, :first, false),
         :ok <- check_call_fresh(tool) do
      after_tool(run_tool(tool, call, cwd))
    end
  end

  @spec approve(
          ToolCall.t(),
          String.t() | nil,
          String.t(),
          [{module(), pos_integer()}],
          String.t()
        ) ::
          :allow | {:deny, String.t()}
  def approve(%ToolCall{} = call, cwd, turn_id, hooks, provider) do
    with {:ok, true} <- before(hooks, input(call, cwd, turn_id, provider, nil), :first, false),
         :ok <- check_call_fresh(nil) do
      :allow
    else
      {:ok, false} -> {:deny, "no before_tool hook decided the call of the provider's own tools"}
      {:denied, text} -> {:deny, text}
      {:error, text} -> {:deny, text}
    end
  end

  @spec settle([{module(), pos_integer()}], Helyx.Hook.settle()) ::
          :settle | {:continue, module(), String.t()}
  def settle([], _input), do: :settle

  def settle([{module, ms} | rest], input) do
    case step(module, ms, :before_settle, input, nil) do
      {:answer, {:continue, text}} -> {:continue, module, text}
      _settle_or_failed -> settle(rest, input)
    end
  end

  @spec after_start({:ok | :error, String.t()}) :: {:ok | :error, String.t()}
  def after_start(result) do
    if Process.get(:helyx_chain) && Process.get(:helyx_place),
      do: after_tool(result),
      else: result
  end

  @spec run_hook(module(), Helyx.Hook.point(), map()) :: {:answer, term()} | {:failed, String.t()}
  def run_hook(module, point, input) do
    answer = apply(module, point, [input])

    if answer?(point, answer) do
      {:answer, answer}
    else
      Helyx.Reason.log("hook #{inspect(module)} returned a value outside its contract", answer)
      {:failed, "it returned a value outside its contract"}
    end
  catch
    kind, reason ->
      caught = caught(kind, reason, __STACKTRACE__)
      Helyx.Reason.log("hook #{inspect(module)} failed", caught)
      {:failed, Helyx.Reason.text(caught)}
  end

  defp check_call_fresh(tool) do
    case Process.get(:helyx_call) do
      %{core: core, plugin_generation: gen} = ctx when is_atom(core) and is_integer(gen) ->
        cond do
          current_generation(core) != gen ->
            {:error, "tool call aborted: plugins reloaded while awaiting approval"}

          tool != nil and Map.get(ctx, :tool_md5) != nil and current_md5(tool) != ctx.tool_md5 ->
            {:error, "tool call aborted: tool module reloaded while awaiting approval"}

          true ->
            :ok
        end

      _other ->
        :ok
    end
  end

  defp current_generation(core) do
    Helyx.Core.PluginState.snapshot!(core).generation
  rescue
    ArgumentError -> nil
  end

  defp current_md5(tool) do
    tool.module_info(:md5)
  rescue
    _ -> nil
  end

  defp run_tool(tool, %ToolCall{} = call, cwd) do
    check_tool_return(call, tool.run(call.arguments, cwd))
  catch
    kind, reason ->
      caught = caught(kind, reason, __STACKTRACE__)
      Helyx.Reason.log("tool #{call.name} failed", caught)
      {:error, Helyx.Reason.text(caught)}
  end

  defp check_tool_return(_call, {status, text} = result)
       when status in [:ok, :error] and is_binary(text),
       do: result

  defp check_tool_return(call, {status, blocks})
       when status in [:ok, :error] and is_list(blocks),
       do: check_tool_blocks(call, status, blocks, [])

  defp check_tool_return(call, {status, text, ui_blocks} = other)
       when status in [:ok, :error] and is_binary(text),
       do: check_ui_blocks(call, status, text, ui_blocks, other)

  defp check_tool_return(call, {status, blocks, ui_blocks} = other)
       when status in [:ok, :error] and is_list(blocks) do
    case Content.normalize_tool_blocks(blocks) do
      {:ok, normalized} -> check_ui_blocks(call, status, normalized, ui_blocks, other)
      :error -> outside(call, other)
    end
  end

  defp check_tool_return(call, other), do: outside(call, other)

  defp check_tool_blocks(call, status, blocks, _ui_blocks) do
    case Content.normalize_tool_blocks(blocks) do
      {:ok, normalized} -> {status, normalized}
      :error -> outside(call, {status, blocks})
    end
  end

  defp check_ui_blocks(call, status, content, ui_blocks, raw) do
    case Helyx.UIBlock.check_list(ui_blocks) do
      {:ok, []} -> {status, content}
      {:ok, valid} -> {status, content, valid}
      :error -> outside(call, raw)
    end
  end

  defp input(call, cwd, turn_id, provider, parent_call_id) do
    ctx = Helyx.Tool.context()

    base = %{
      tool: call.name,
      arguments: call.arguments,
      cwd: cwd,
      session_id: ctx.session_id,
      turn_id: turn_id,
      call_id: call.id,
      execution_id: ctx.execution_id,
      message_id: ctx.message_id,
      provider: provider
    }

    base =
      if parent_call_id, do: Map.put(base, :parent_call_id, parent_call_id), else: base

    case Map.get(ctx, :parent_execution_id) do
      nil -> base
      parent_exec_id -> Map.put(base, :parent_execution_id, parent_exec_id)
    end
  end

  defp before([], _input, _record, decided?), do: {:ok, decided?}

  defp before([{module, ms} | rest], input, record, decided?) do
    case step(module, ms, :before_tool, input, record) do
      {:answer, :allow} ->
        before(rest, input, nil, true)

      {:answer, {:allow, _reason}} ->
        before(rest, input, nil, true)

      {:answer, :pass} ->
        before(rest, input, record, decided?)

      {:answer, {:deny, reason}} ->
        {:denied, "the hook #{inspect(module)} denied the call: " <> reason}

      {:failed, how} ->
        {:denied, "the hook #{inspect(module)} failed: #{how}; the call was not run"}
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

  defp text_result({status, content, _blocks}), do: text_result({status, content})

  defp text_result({status, blocks}) when is_list(blocks),
    do: {status, Content.render_blocks(blocks)}

  defp text_result(result), do: result

  defp step(module, ms, point, input, record) do
    request = %{
      module: module,
      ms: ms,
      point: point,
      input: input,
      record: if(record == :first, do: record_call(input)),
      context: Helyx.Tool.context()
    }

    GenServer.call(Process.get(:helyx_session), {:hook, request}, :infinity)
  end

  # Encode and truncate arguments in the call Task so the session never encodes large payloads.
  defp record_call(%{tool: tool, arguments: arguments}) do
    {json, cut?} = HookEntry.cut(JSON.encode!(arguments))
    %{tool: tool, arguments: json, arguments_cut: cut?}
  end

  defp answer?(:before_tool, :allow), do: true
  defp answer?(:before_tool, {:allow, reason}), do: text?(reason)
  defp answer?(:before_tool, :pass), do: true
  defp answer?(:before_tool, {:deny, reason}), do: text?(reason)
  defp answer?(:after_tool, :keep), do: true

  defp answer?(:after_tool, {:replace, {status, text}}) when status in [:ok, :error],
    do: text?(text)

  defp answer?(:before_settle, :settle), do: true

  defp answer?(:before_settle, {:continue, text}) when is_binary(text),
    do: Helyx.Session.Input.text(text) == :ok

  defp answer?(_point, _answer), do: false

  defp text?(value), do: is_binary(value) and String.valid?(value)

  defp outside(call, other) do
    Helyx.Reason.log("tool #{call.name} returned a value outside its contract", other)
    {:error, "the tool returned a value outside its contract"}
  end

  defp caught(:error, reason, stacktrace), do: {reason, stacktrace}
  defp caught(kind, reason, _stacktrace), do: {kind, reason}
end
