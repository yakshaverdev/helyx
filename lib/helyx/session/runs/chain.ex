defmodule Helyx.Session.Runs.Chain do
  @moduledoc false

  alias Helyx.Message.{Content, ToolCall}
  alias Helyx.Session.{HookEntry, Suspension}

  @type tool_content :: String.t() | [Helyx.Message.content_block()]
  @type suspend_return :: {:suspend_tool, map()} | {:suspend_hook, map()}

  @spec run(module(), ToolCall.t(), String.t() | nil, String.t(), map()) ::
          {:ok | :error, tool_content()}
          | {:ok | :error, tool_content(), [Helyx.UIBlock.t()]}
          | suspend_return()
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
      :ok -> reject_nested_suspend(run_tool(tool, call, cwd))
      {:error, _} = stale -> stale
    end
  end

  def run_nested(tool, %ToolCall{} = call, cwd, turn_id, hooks, parent_call_id) do
    reject_nested_suspend(run_chain(tool, call, cwd, turn_id, hooks, parent_call_id))
  end

  @doc "Resumes a durably parked tool call with a delivered result or ask answer."
  @spec resume_tool(
          module() | nil,
          ToolCall.t(),
          String.t(),
          term(),
          String.t() | nil,
          String.t(),
          map(),
          [String.t()]
        ) ::
          {:ok | :error, tool_content()}
          | {:ok | :error, tool_content(), [Helyx.UIBlock.t()]}
          | suspend_return()
  def resume_tool(
        tool,
        %ToolCall{} = call,
        token,
        delivery,
        cwd,
        turn_id,
        hooks,
        approved_hooks \\ []
      ) do
    input = input(call, cwd, turn_id, nil, nil)
    Process.put(:helyx_chain, %{hooks: hooks, input: input, after: :pending})
    approved = MapSet.new(approved_hooks)

    with :ok <- check_tool_available(tool, call.name),
         :ok <- check_call_fresh(tool),
         {:ok, result} <-
           execute_tool_resume(tool, call, token, delivery, cwd, input, hooks, approved) do
      case result do
        {:suspend_tool, spec} ->
          {:suspend_tool, Map.put(spec, :approved_hooks, approved_hooks)}

        other ->
          after_tool(other)
      end
    else
      {:denied, text} -> {:error, text}
      {:error, _} = err -> err
    end
  end

  defp execute_tool_resume(tool, call, token, delivery, cwd, input, hooks, approved) do
    cond do
      function_exported?(tool, :resume, 3) ->
        run_authorized_tool_resume(tool, call, token, delivery, cwd, input, hooks, approved)

      match?({:result, _}, delivery) ->
        {:ok, elem(delivery, 1)}

      match?({:answer, _}, delivery) ->
        {:ok, {:ok, JSON.encode!(elem(delivery, 1))}}
    end
  end

  defp run_authorized_tool_resume(tool, call, token, delivery, cwd, input, hooks, approved) do
    case before(Map.get(hooks, :before_tool, []), input, :first, false, approved) do
      {:ok, _decided?} ->
        with :ok <- check_call_fresh(tool) do
          {:ok, run_tool_resume(tool, call, token, delivery, cwd)}
        end

      {:suspend_hook, %{hook: mod}} ->
        {:denied, "hook #{inspect(mod)} cannot suspend during tool resume"}

      {:denied, _} = denied ->
        denied
    end
  end

  @doc "Resumes a durably suspended `before_tool` hook ask and continues remaining hooks and tool."
  @spec resume_approval(
          {[{module(), pos_integer()}], {module(), pos_integer()}, [{module(), pos_integer()}]},
          module() | nil,
          ToolCall.t(),
          String.t() | nil,
          String.t(),
          map(),
          map(),
          [String.t()]
        ) ::
          {:ok | :error, tool_content()}
          | {:ok | :error, tool_content(), [Helyx.UIBlock.t()]}
          | suspend_return()
  def resume_approval(
        {prefix_before, {hook, ms}, suffix_before},
        tool,
        %ToolCall{} = call,
        cwd,
        turn_id,
        hooks,
        answer,
        approved_hooks \\ []
      ) do
    input = input(call, cwd, turn_id, nil, nil)
    Process.put(:helyx_chain, %{hooks: hooks, input: input, after: :pending})
    approved = MapSet.new(approved_hooks)
    next_approved_list = Enum.uniq(approved_hooks ++ [Atom.to_string(hook)])
    next_approved = MapSet.new(next_approved_list)

    with {:ok, decided?} <- before(prefix_before, input, :first, false, approved),
         {:ok, _decided?} <-
           resume_before(hook, ms, suffix_before, input, answer, decided?, next_approved),
         :ok <- check_tool_available(tool, call.name),
         :ok <- check_call_fresh(tool),
         :ok <- mark_executing(call.id) do
      case run_tool(tool, call, cwd) do
        {:suspend_tool, spec} ->
          {:suspend_tool, Map.put(spec, :approved_hooks, next_approved_list)}

        result ->
          after_tool(result)
      end
    else
      {:denied, text} ->
        {:error, text}

      {:suspend_hook, spec} ->
        carried = if spec.hook == hook, do: approved_hooks, else: next_approved_list
        {:suspend_hook, Map.put(spec, :approved_hooks, carried)}

      {:error, _} = err ->
        err
    end
  end

  defp mark_executing(call_id) do
    GenServer.call(Process.get(:helyx_session), {:suspension_executing, call_id}, :infinity)
  end

  defp reject_nested_suspend({kind, _}) when kind in [:suspend_tool, :suspend_hook],
    do: {:error, "durable suspension is not supported in nested tool calls"}

  defp reject_nested_suspend(other), do: other

  defp check_tool_available(nil, name), do: {:error, "tool #{name} is no longer available"}
  defp check_tool_available(_tool, _name), do: :ok

  defp run_chain(tool, %ToolCall{} = call, cwd, turn_id, hooks, parent_call_id) do
    input = input(call, cwd, turn_id, nil, parent_call_id)
    Process.put(:helyx_chain, %{hooks: hooks, input: input, after: :pending})

    with {:ok, _decided?} <- before(Map.get(hooks, :before_tool, []), input, :first, false),
         :ok <- check_call_fresh(tool) do
      case run_tool(tool, call, cwd) do
        {:suspend_tool, _} = suspended -> suspended
        result -> after_tool(result)
      end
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
      {:ok, false} ->
        {:deny, "no before_tool hook decided the call of the provider's own tools"}

      {:suspend_hook, _} ->
        {:deny, "durable suspension is not supported for provider-owned tool approvals"}

      {:denied, text} ->
        {:deny, text}

      {:error, text} ->
        {:deny, text}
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
  def run_hook(module, point, input), do: run_hook(module, point, input, :none)

  @spec run_hook(module(), Helyx.Hook.point(), map(), term()) ::
          {:answer, term()} | {:failed, String.t()}
  def run_hook(module, point, input, resume_answer) do
    answer =
      if resume_answer == :none,
        do: apply(module, point, [input]),
        else: module.resume_before_tool(input, resume_answer)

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

  defp run_tool_resume(tool, %ToolCall{} = call, token, delivery, cwd) do
    check_tool_return(call, tool.resume(token, delivery, cwd))
  catch
    kind, reason ->
      caught = caught(kind, reason, __STACKTRACE__)
      Helyx.Reason.log("tool #{call.name} resume failed", caught)
      {:error, Helyx.Reason.text(caught)}
  end

  defp check_tool_return(call, {:suspend, token, metadata}) do
    check_tool_suspend(call, token, metadata, [], {:suspend, token, metadata})
  end

  defp check_tool_return(call, {:suspend, token, metadata, opts}) when is_list(opts) do
    check_tool_suspend(call, token, metadata, opts, {:suspend, token, metadata, opts})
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

  defp check_tool_suspend(call, token, metadata, opts, raw) do
    case Suspension.validate_tool_suspend(token, metadata, opts) do
      {:ok, spec} -> {:suspend_tool, spec}
      :error -> outside(call, raw)
    end
  end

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

  defp before(hooks, input, record, decided?, approved \\ MapSet.new())
  defp before([], _input, _record, decided?, _approved), do: {:ok, decided?}

  defp before([{module, ms} | rest], input, record, decided?, approved) do
    case step(module, ms, :before_tool, input, record) do
      {:answer, :allow} ->
        before(rest, input, nil, true, approved)

      {:answer, {:allow, _reason}} ->
        before(rest, input, nil, true, approved)

      {:answer, :pass} ->
        before(rest, input, record, decided?, approved)

      {:answer, {:suspend, request}} ->
        handle_before_suspend(module, request, nil, rest, input, approved)

      {:answer, {:suspend, request, opts}} ->
        handle_before_suspend(module, request, opts[:ttl_ms], rest, input, approved)

      {:answer, {:deny, reason}} ->
        {:denied, "the hook #{inspect(module)} denied the call: " <> reason}

      {:failed, how} ->
        {:denied, "the hook #{inspect(module)} failed: #{how}; the call was not run"}
    end
  end

  defp handle_before_suspend(module, request, ttl_ms, rest, input, approved) do
    if MapSet.member?(approved, Atom.to_string(module)) do
      before(rest, input, nil, true, approved)
    else
      {:suspend_hook, %{hook: module, request: request, ttl_ms: ttl_ms}}
    end
  end

  defp resume_before(module, ms, rest, input, answer, decided?, approved) do
    case step(module, ms, :before_tool, input, nil, answer) do
      {:answer, :allow} ->
        before(rest, input, nil, true, approved)

      {:answer, {:allow, _reason}} ->
        before(rest, input, nil, true, approved)

      {:answer, :pass} ->
        before(rest, input, nil, decided?, approved)

      {:answer, {:suspend, request}} ->
        {:suspend_hook, %{hook: module, request: request, ttl_ms: nil}}

      {:answer, {:suspend, request, opts}} ->
        {:suspend_hook, %{hook: module, request: request, ttl_ms: opts[:ttl_ms]}}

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

  defp step(module, ms, point, input, record, resume_answer \\ :none) do
    request = %{
      module: module,
      ms: ms,
      point: point,
      input: input,
      record: if(record == :first, do: record_call(input)),
      context: Helyx.Tool.context(),
      resume_answer: resume_answer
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

  defp answer?(:before_tool, {:suspend, request}),
    do: Suspension.validate_hook_suspend(request) != :error

  defp answer?(:before_tool, {:suspend, request, opts}),
    do: Suspension.validate_hook_suspend(request, opts) != :error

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
