defmodule Helyx.Provider.Codex do
  @moduledoc """
  Harness control-plane provider that drives the unmodified `codex app-server`
  over JSON-RPC stdio. Model refs use `codex/<model>`.

  One process serves the session with Codex's own native tools, settings, and
  compaction. Permission mode sets `approvalPolicy`, `sandbox`, and
  `approvalsReviewer` on `thread/start` and `thread/resume`; plan mode sends
  `collaborationMode` on `turn/start`; `:effort` sets `effort` on
  `turn/start`; and a running transport exposes Helyx tools over `/mcp`.
  """

  @behaviour Helyx.Provider

  alias Helyx.{HarnessIO, MCPServer, ModelInfo}
  alias Helyx.Provider.Codex.{Approvals, Check, Items, Program, State, Turn}

  import Helyx.Provider.Codex.Wire

  @impl true
  def id, do: "codex"

  @impl true
  defdelegate release(handles, mode, deadline), to: HarnessIO

  @doc false
  def status(opts \\ []),
    do: HarnessIO.status("codex", "openai", {~w(low medium high xhigh), "medium"}, opts[:core])

  @impl true
  def init(model, tools, opts) do
    with {:ok, cwd} <- HarnessIO.require_cwd(opts),
         {:ok, info} <- ModelInfo.lookup_for(opts[:core], id(), "openai", model),
         {:ok, options} <- Program.options(opts, tools),
         {:ok, exe} <- HarnessIO.find("codex") do
      state = %State{
        exe: exe,
        model: model,
        items: %Items{info: info},
        cwd: cwd,
        resume: Program.resumable(opts[:resume_id])
      }

      case Program.launch(struct!(state, options)) do
        %State{stream: %{terminal: {:error, reason}}} -> {:error, reason}
        state -> handshake(state)
      end
    end
  end

  # Receive only port messages during `initialize` so non-port messages stay queued for the main loop.
  defp handshake(%State{stream: %{port: port}} = state) do
    message =
      receive do
        {^port, _} = message -> message
      end

    case HarnessIO.port_message(message, state, &translate/2) do
      {:lines, _, %State{stream: %{terminal: {:error, reason}}}} -> {:error, reason}
      {:lines, _, %State{due: due} = state} when map_size(due) > 0 -> handshake(state)
      {:lines, _, state} -> {:ok, state}
      {:exit, status} -> {:error, {:codex_exit, status}}
    end
  end

  @impl true
  def request(
        {:turn, id, %Helyx.Context{messages: messages, ephemeral: ephemeral}},
        from,
        %State{phase: :idle} = state
      ) do
    {prompt, history} = HarnessIO.split_prompt(messages, ephemeral)
    state = %{state | phase: {:opening, id, from, prompt, history}}
    actions(thread(state))
  end

  def request({:compact, id, _text}, from, %State{phase: :idle} = state)
      when state.thread == nil and state.resume == nil,
      do: {:ok, [{:reply, from, :ok}, {:event, id, HarnessIO.no_history(id())}], state}

  def request({:compact, id, _text}, from, %State{phase: :idle} = state) do
    state = %{state | phase: {:compacting, id, from}}
    actions(thread(state))
  end

  def request({:interrupt, id}, from, state) do
    if State.turn_id(state) == id,
      do: interrupt(Approvals.settle(state), from),
      else: actions(reply(state, from, :ok))
  end

  def request(
        {:steer, id, steer_id, text},
        from,
        %State{phase: {:running, id, turn, _mode}} = state
      ) do
    {rpc_id, state} = open(state, "turn/steer")

    send_line(state, %{
      id: rpc_id,
      method: "turn/steer",
      params: %{
        threadId: state.thread,
        expectedTurnId: turn,
        input: [%{type: "text", text: text}],
        clientUserMessageId: steer_id
      }
    })

    actions(%{state | asked: Map.put(state.asked, rpc_id, from)})
  end

  def request({:steer, _id, _steer_id, _text}, from, state),
    do: actions(reply(state, from, :rejected))

  def request(:idle_close, from, %State{agents: agents} = state)
      when map_size(agents) > 0,
      do: actions(reply(state, from, :busy))

  def request(:idle_close, from, state), do: request(:close, from, state)

  def request({:approval, _turn_id, approval_id, decision}, from, state),
    do: actions(reply(Approvals.answer(state, approval_id, decision), from, :ok))

  def request(:close, from, state), do: actions(HarnessIO.close(Approvals.settle(state), from))

  def request({:tool_result, _turn_id, call_id, _exec_id, result}, from, state),
    do: actions(reply(%{state | mcp: MCPServer.result(state.mcp, call_id, result)}, from, :ok))

  @impl true
  def info(call, state)
      when is_tuple(call) and tuple_size(call) in [5, 6] and elem(call, 0) == :mcp_call do
    turn_id = if State.program(state), do: State.turn_id(state)
    {call, items} = join_mcp_call(call, turn_id, state.items)
    {events, mcp} = MCPServer.request(state.mcp, turn_id, call)
    {:ok, events, %{state | mcp: mcp, items: items}}
  end

  def info(message, state) do
    case HarnessIO.port_message(message, state, &translate/2) do
      {:lines, _, %State{stream: %{terminal: {:error, reason}}} = state} -> stop(reason, state)
      {:lines, _, state} -> actions(state)
      {:closed, from} -> actions(reply(state, from, :ok))
      {:exit, status} -> {:stop, {:codex_exit, status}, state}
      :other -> actions(state)
    end
  end

  defp join_mcp_call({:mcp_call, _, _, _, _, tool_use_id} = call, turn_id, items)
       when is_binary(turn_id) and is_binary(tool_use_id),
       do: {call, Items.mark_joined_mcp(items, tool_use_id)}

  defp join_mcp_call({:mcp_call, caller, ref, name, args} = call, turn_id, items)
       when is_binary(turn_id) do
    case Items.claim_helyx_mcp(items, name, args) do
      {item_id, items} when is_binary(item_id) ->
        {{:mcp_call, caller, ref, name, args, item_id}, items}

      {nil, items} ->
        {call, items}
    end
  end

  defp join_mcp_call(call, _turn_id, items), do: {call, items}

  # Stop the provider if a tool item or aborted child agent outlives `turn/completed` so release TERMs it.
  defp end_turn(%State{} = state, result) do
    compact? = State.compaction?(state)

    if reason = outlives(state) do
      HarnessIO.update(state, terminal: {:error, reason})
    else
      terminal = Items.terminal(result, state.items, compact?)
      state = Turn.interrupted(push(state, [terminal]))
      %{state | phase: :idle, items: Items.next(terminal, state.items, compact?)}
    end
  end

  defp outlives(state) do
    cond do
      command?(state) -> :command_running
      map_size(state.items.open) > 0 -> :tool_running
      state.interrupt != nil and agent?(state) -> :agent_running
      true -> nil
    end
  end

  defp command?(state), do: "commandExecution" in Map.values(state.items.open)

  defp agent?(state), do: State.program(state) in Map.values(state.agents)

  # Buffer events into `state.out` to preserve ordering with replies emitted in the same chunk.
  defp translate(object, state) do
    case Check.malformed(object, state) do
      nil ->
        {events, state} = dispatch(object, state)
        {[], push(state, events)}

      what ->
        {[], HarnessIO.update(state, terminal: {:error, {:malformed, what}})}
    end
  end

  defp dispatch(%{"id" => _, "method" => _} = request, state),
    do: Approvals.dispatch(request, state)

  defp dispatch(%{"id" => id} = response, %State{due: due} = state) when is_map_key(due, id) do
    {method, due} = Map.pop(due, id)
    answered(method, response, %{state | due: due})
  end

  defp dispatch(%{"method" => "thread/tokenUsage/updated"} = line, state),
    do: {[], %{state | items: Items.usage(line, state.thread, State.program(state), state.items)}}

  defp dispatch(%{"method" => method, "params" => %{"threadId" => thread} = params}, state)
       when thread == state.thread and is_binary(thread),
       do: turn_notification(method, params, state)

  defp dispatch(_object, state), do: {[], state}

  defp answered("initialize", %{"result" => _}, state) do
    send_line(state, %{method: "initialized"})
    {[], state}
  end

  defp answered("thread/resume", %{"error" => _}, state),
    do: {[], Program.open_thread(%{state | resume: nil})}

  defp answered("thread/resume", _response, state),
    do: {[], Turn.opened(%{state | thread: state.resume})}

  defp answered("thread/start", %{"result" => %{"thread" => %{"id" => thread}}}, state),
    do: {[], Turn.opened(%{state | thread: thread, fresh?: true})}

  defp answered(method, response, state)
       when method in [
              "thread/inject_items",
              "turn/start",
              "turn/interrupt",
              "thread/compact/start"
            ],
       do: {[], Turn.answer(method, response, state)}

  # Only this exact RPC error guarantees Codex did not consume the steer; other errors stay ambiguous.
  defp answered("turn/steer", %{"id" => id} = response, state) do
    {from, asked} = Map.pop!(state.asked, id)
    state = %{state | asked: asked}

    case response do
      %{"result" => _} ->
        {[], reply(state, from, :ok)}

      %{"error" => %{"code" => -32_600, "message" => "no active turn to steer"}} ->
        {[], reply(state, from, :rejected)}

      _error ->
        {[], reply(state, from, {:error, Turn.failure("turn/steer", response)})}
    end
  end

  defp answered(method, response, state),
    do: {[], HarnessIO.update(state, terminal: {:error, Turn.failure(method, response)})}

  defp turn_notification(
         "turn/started",
         %{"turn" => %{"id" => turn}},
         %State{phase: {:running, _id, turn, _mode}} = state
       )
       when is_binary(turn),
       do: {[], state}

  defp turn_notification(
         "turn/started",
         %{"turn" => %{"id" => turn}},
         %State{phase: {:compacting, id, _from}} = state
       )
       when is_binary(turn),
       do: {[], Turn.send_interrupt(%{state | phase: {:running, id, turn, :compact}})}

  defp turn_notification("turn/started", _params, state),
    do: {[], HarnessIO.update(state, terminal: {:error, :turn_not_asked})}

  defp turn_notification(
         "turn/completed",
         %{"turn" => %{"id" => turn} = result},
         %State{phase: {:running, _id, turn, _mode}} = state
       ),
       do: {[], end_turn(state, result)}

  defp turn_notification("turn/completed", _params, state),
    do: {[], HarnessIO.update(state, terminal: {:error, :turn_not_asked})}

  # Sub-agent completion may arrive referencing an ended turn; accept it on any turn.
  defp turn_notification(
         method,
         %{"item" => %{"type" => "subAgentActivity", "kind" => "completed"} = item},
         state
       )
       when method in ["item/started", "item/completed"],
       do: {[], %{state | agents: Map.delete(state.agents, item["agentThreadId"])}}

  defp turn_notification(
         method,
         %{"turnId" => turn, "item" => %{"type" => "subAgentActivity"} = item},
         %State{phase: {:running, _id, turn, _mode}} = state
       )
       when method in ["item/started", "item/completed"] and is_binary(turn) do
    agents = Map.put(state.agents, item["agentThreadId"], turn)
    {[], %{state | agents: agents, items: Items.sub_agent(state.items)}}
  end

  defp turn_notification(
         method,
         %{"turnId" => turn} = params,
         %State{phase: {:running, _id, turn, _mode}} = state
       )
       when is_binary(turn),
       do: notification(method, params, state)

  defp turn_notification("item/" <> _, %{"turnId" => turn}, state) when is_binary(turn),
    do: {[], HarnessIO.update(state, terminal: {:error, :item_of_ended_turn})}

  defp turn_notification(_method, _params, state), do: {[], state}

  # Open commands and child agents outlive `turn/interrupt`, so fail interrupt and let Core stop the program.
  defp interrupt(state, from) do
    cond do
      command?(state) -> actions(reply(state, from, {:error, :command_running}))
      agent?(state) -> actions(reply(state, from, {:error, :agent_running}))
      true -> actions(Turn.send_interrupt(%{state | interrupt: {:pending, from}}))
    end
  end

  defp notification(
         "item/started",
         %{"item" => %{"type" => "userMessage", "clientId" => id}},
         state
       )
       when is_binary(id),
       do: {[{:user_message, id}], state}

  defp notification(method, params, state) do
    {events, items} = Items.notification(method, params, state.items)
    {events, %{state | items: items}}
  end

  defp thread(%State{thread: nil} = state), do: Program.open_thread(state)
  defp thread(state), do: Turn.opened(state)
end
