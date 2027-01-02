defmodule Helyx.Provider.ClaudeCode do
  @moduledoc """
  Harness control-plane provider that drives the unmodified `claude` CLI over
  stream-json stdio. Model refs use `claude-code/<model>`, passing `<model>`
  to `claude --model`.

  One `claude` process serves the session with its own native tools,
  settings, and compaction. Each turn writes a user line with a `uuid`; a
  steer writes an additional user line.

  Permission and interaction modes map to `--permission-mode` (every mode
  except full access routes `can_use_tool` through approvals), a running
  transport exposes Helyx tools over `/mcp`, and `:effort` maps to `--effort`
  (restarting and resuming the session when changed).
  """

  @behaviour Helyx.Provider

  @steer_wait_ms 5_000

  alias Helyx.{HarnessIO, MCPServer, Message, ModelInfo, ProviderError}
  alias Helyx.Provider.ClaudeCode.{Meter, Program, Replay, State, Turn}

  import Turn, only: [started?: 1]
  import Program, only: [uuid: 0]

  @lost "No conversation found with session ID"
  @required_caps ["interrupt_cancel_queued_v1", "msg_lifecycle_v1"]

  @impl true
  def id, do: "claude-code"

  @impl true
  defdelegate release(handles, mode, deadline), to: HarnessIO

  @doc false
  def status(opts \\ []),
    do: HarnessIO.status("claude", "anthropic", {~w(low medium high max), "high"}, opts[:core])

  @impl true
  def init(model, tools, opts) do
    with {:ok, cwd} <- HarnessIO.require_cwd(opts),
         {:ok, info} <- ModelInfo.lookup_for(opts[:core], id(), "anthropic", model),
         {:ok, options, resume} <- Program.resume(opts, tools),
         {:ok, exe} <- HarnessIO.find("claude") do
      state = %State{
        core: opts[:core],
        exe: exe,
        model: model,
        cwd: cwd,
        resume: resume,
        permission: Program.permission(opts),
        meter: Meter.start(resume && opts[:resume_usage], info.context_window)
      }

      {:ok, struct!(state, options)}
    end
  end

  @impl true
  def request({kind, id, arg}, from, %State{turn: turn} = state)
      when kind in [:turn, :compact] and (turn.phase == :idle or turn.phase == :program) do
    case program(state, kind) do
      %State{stream: %{terminal: nil}} = state ->
        case write_turn(%{state | turn: Turn.new(kind, id, uuid(), arg)}) do
          {:ok, events, state} -> {:ok, [{:reply, from, :ok} | events], state}
          {:error, reason} -> {:ok, [{:reply, from, {:error, reason}}], state}
        end

      %State{stream: %{terminal: {:error, reason}}} = state ->
        {:ok, [{:reply, from, {:error, reason}}], state}
    end
  end

  def request({:steer, id, steer_id, text}, from, %State{turn: %Turn{id: id} = turn} = state) do
    uuid = uuid()
    steer = Replay.user_line(uuid, Replay.user_content(Message.user(text)))

    {write?, turn} = Turn.steer(turn, steer)
    if write?, do: HarnessIO.write(state, steer)

    turn = %{turn | steers: Map.put(turn.steers, uuid, steer_id)}
    {:ok, [{:reply, from, :ok}], %{state | turn: turn}}
  end

  def request({:steer, _id, _steer_id, _text}, from, state),
    do: {:ok, [{:reply, from, :rejected}], state}

  def request({:interrupt, id}, from, %State{turn: %Turn{id: id} = turn} = state) do
    state = settle(state)
    {actions, state} = interrupt(%{state | turn: Turn.interrupt(turn, from)})
    {:ok, actions, state}
  end

  def request({:interrupt, _id}, from, state), do: {:ok, [{:reply, from, :ok}], state}

  def request(:idle_close, from, %State{tasks: [], notified?: false, turn: turn} = state)
      when turn.phase == :idle,
      do: request(:close, from, state)

  # Stay open across a `task_notification` gap (~100-150ms before a program turn starts) or active program turn.
  def request(:idle_close, from, state),
    do: {:ok, [{:reply, from, :busy}], %{state | notified?: false}}

  def request(:close, from, %State{stream: %{port: nil}} = state),
    do: {:ok, [{:reply, from, :ok}], state}

  def request(:close, from, state), do: {:ok, [], HarnessIO.close(settle(state), from)}

  def request({:approval, _turn_id, approval_id, decision}, from, state) do
    state =
      case Map.pop(state.approvals, approval_id) do
        {nil, _approvals} ->
          state

        {request, approvals} ->
          answer(%{state | approvals: approvals}, approval_id, request, decision)
      end

    {:ok, [{:reply, from, :ok}], state}
  end

  def request({:tool_result, _turn_id, call_id, _exec_id, result}, from, state),
    do: {:ok, [{:reply, from, :ok}], %{state | mcp: MCPServer.result(state.mcp, call_id, result)}}

  @impl true
  def info({:timeout, ref, :steer_wait}, %State{turn: %Turn{phase: {:steer_wait, ref}}} = state),
    do: {:stop, :steer_not_started, state}

  def info(call, %State{turn: turn} = state)
      when is_tuple(call) and tuple_size(call) in [5, 6] and elem(call, 0) == :mcp_call do
    turn_id = if started?(turn), do: turn.id
    tool_use_id = if tuple_size(call) == 6, do: elem(call, 5)

    turn =
      if turn_id && is_binary(tool_use_id),
        do: Turn.note_joined_mcp(turn, tool_use_id),
        else: turn

    {actions, mcp} = MCPServer.request(state.mcp, turn_id, call)
    {:ok, actions, %{state | mcp: mcp, turn: turn}}
  end

  def info(message, state) do
    case HarnessIO.port_message(message, state, &translate/2) do
      {:lines, actions, state} -> read(actions, state)
      {:closed, from} -> {:ok, [{:reply, from, :ok}], HarnessIO.update(state, port: nil)}
      {:exit, status} -> {:stop, {:claude_code_exit, status}, state}
      :other -> {:ok, [], state}
    end
  end

  defp read(actions, %State{stream: %{terminal: nil}} = state), do: {:ok, actions, state}

  defp read(actions, %State{stream: %{terminal: :lost, closing: nil}} = state),
    do: relaunch(actions, state)

  defp read(actions, %State{stream: %{terminal: :lost}} = state), do: {:ok, actions, state}

  defp read(actions, %State{stream: %{terminal: {:error, reason}}} = state),
    do: {:stop, reason, actions, state}

  # Avoid spawning a program just to fail compaction on an empty session.
  defp program(%State{resume: nil, sent?: false} = state, :compact), do: state
  defp program(state, _kind), do: Program.ensure(state)

  # Lost resumed sessions exit without running; relaunch fresh and replay the transcript.
  defp relaunch(actions, state) do
    turn = %{state.turn | steers: %{}}
    fresh = Program.replace(state, turn: turn, meter: Meter.start(nil, state.meter.config_window))

    case Program.start(fresh) do
      %State{stream: %{terminal: {:error, reason}}} = state ->
        {:stop, reason, actions, state}

      %State{turn: %Turn{phase: :idle}} = state ->
        {:ok, actions, state}

      state ->
        case write_turn(state) do
          {:ok, events, state} -> {:ok, actions ++ events, state}
          {:error, reason} -> {:stop, reason, actions, state}
        end
    end
  end

  defp write_turn(%State{turn: %Turn{compact: :asked}, resume: nil, sent?: false} = state),
    do: {:ok, [{:event, state.turn.id, HarnessIO.no_history(id())}], %{state | turn: %Turn{}}}

  defp write_turn(
         %State{turn: %Turn{phase: {:queued, messages, _, _}, ephemeral: ephemeral} = turn} =
           state
       ) do
    {prompt, history} = HarnessIO.split_prompt(messages, ephemeral)
    content = Enum.flat_map(prompt, &Replay.user_content/1)
    prompt_line = Replay.user_line(turn.uuid, content)

    if state.resume || state.sent? do
      HarnessIO.write(state, prompt_line)
      {:ok, [], %{state | sent?: true}}
    else
      with {:ok, [first | chunks], cut, replay?} <- Replay.chunks(history, prompt_line, id()) do
        HarnessIO.write(state, first)
        turn = %{turn | phase: {:queued, messages, chunks, replay?}}
        {:ok, Program.resume_events(state, turn.id, cut), %{state | sent?: true, turn: turn}}
      end
    end
  end

  # Defer interrupt until `init` (caps verified) and past replay (`cancel_queued` would drop replay lines).
  defp interrupt(%State{init?: false} = state), do: {[], state}
  defp interrupt(%State{turn: %Turn{phase: {:queued, _, _, true}}} = state), do: {[], state}

  defp interrupt(%State{turn: %Turn{interrupt: {:pending, from, seen}} = turn} = state) do
    id = "interrupt_" <> turn.uuid
    request = %{subtype: "interrupt", cancel_queued: true}

    HarnessIO.write(
      state,
      Replay.line(%{type: "control_request", request_id: id, request: request})
    )

    {[], %{state | turn: %{turn | interrupt: {:sent, from, id, seen}}}}
  end

  # Interrupt completes once both control_response and turn result arrive (in either order).
  defp interrupt_progress(%State{turn: turn} = state, key) do
    turn = Turn.interrupt_seen(turn, key)

    if Turn.interrupt_done?(turn),
      do: answer_interrupt(%{state | turn: turn}, :ok),
      else: {[], %{state | turn: turn}}
  end

  defp resume_interrupt(%State{turn: %Turn{interrupt: {:pending, _from, _seen}}} = state),
    do: interrupt(state)

  defp resume_interrupt(state), do: {[], state}

  defp answer_interrupt(%State{turn: turn} = state, answer),
    do: {[{:reply, Turn.interrupt_from(turn), answer}], %{state | turn: %Turn{}}}

  defp translate(%{"type" => "system", "subtype" => "background_tasks_changed"} = line, state),
    do: {[], %{state | tasks: line["tasks"]}}

  defp translate(%{"type" => "system", "subtype" => "task_notification"}, state),
    do: {[], %{state | notified?: true}}

  # Drop sub-agent events; only top-level harness messages surface to Helyx.
  defp translate(%{"parent_tool_use_id" => parent}, state) when parent != nil, do: {[], state}

  # An `init` while idle means `claude` started an unsolicited program turn (e.g. background task completion).
  defp translate(%{"type" => "system", "subtype" => "init"} = init, state) do
    caps = if is_list(init["capabilities"]), do: init["capabilities"], else: []
    missing = @required_caps -- caps
    state = %{state | init?: true, notified?: false}

    raw_commands =
      if(is_list(init["slash_commands"]), do: init["slash_commands"], else: []) ++
        if(is_list(init["skills"]), do: init["skills"], else: [])

    if raw_commands != [] do
      Helyx.SlashCommands.record(state.core, id(), state.cwd, raw_commands)
    end

    cond do
      missing != [] ->
        {[], HarnessIO.update(state, terminal: {:error, {:missing_capabilities, missing}})}

      state.turn.phase == :idle ->
        id = uuid()
        turn = %Turn{id: id, uuid: id, phase: :program}
        {[{:event, id, :turn_start}], %{state | turn: turn}}

      true ->
        resume_interrupt(state)
    end
  end

  defp translate(
         %{"type" => "command_lifecycle", "state" => "started", "command_uuid" => uuid},
         %State{turn: %Turn{uuid: uuid} = turn} = state
       ),
       do: resume_interrupt(%{state | turn: Turn.start(turn)})

  defp translate(
         %{"type" => "command_lifecycle", "state" => "started", "command_uuid" => uuid},
         %State{turn: %Turn{steers: steers} = turn} = state
       )
       when is_map_key(steers, uuid),
       do: emit(state, Turn.steer_start(turn, uuid))

  defp translate(
         %{"type" => "control_response", "response" => %{"request_id" => id} = response},
         %State{turn: %Turn{uuid: uuid, interrupt: {:sent, _from, id, _seen}}} = state
       )
       when is_binary(id) do
    # Require `still_queued: []` explicitly; a cancelled turn emits no `result`.
    case response do
      %{"subtype" => "success", "response" => %{"still_queued" => []} = body} ->
        if :lists.member(uuid, body["cancelled"]),
          do: answer_interrupt(state, :ok),
          else: interrupt_progress(state, :response)

      %{"subtype" => "success"} ->
        answer_interrupt(state, {:error, :still_queued})

      _error ->
        error = ProviderError.reason(id(), :interrupt, response["error"], {:interrupt, ""})
        answer_interrupt(state, {:error, error})
    end
  end

  # A permission request of the turn's own call is an approval of the session.
  defp translate(
         %{
           "type" => "control_request",
           "request_id" => id,
           "request" => %{"subtype" => "can_use_tool", "tool_use_id" => call} = request
         },
         %State{turn: turn} = state
       )
       when is_binary(id) and is_binary(call) and started?(turn) do
    approvals = Map.put(state.approvals, id, request)
    {[{:event, turn.id, {:approval, id, call}}], %{state | approvals: approvals}}
  end

  defp translate(
         %{
           "type" => "control_request",
           "request_id" => id,
           "request" => %{"subtype" => "can_use_tool"}
         },
         state
       )
       when is_binary(id) do
    deny(state, id, "no turn of Helyx is running")
    {[], state}
  end

  # Refuse any unexpected control_request explicitly so `claude` does not hang waiting.
  defp translate(%{"type" => "control_request", "request_id" => id}, state)
       when is_binary(id) do
    response = %{subtype: "error", request_id: id, error: "not supported by Helyx"}
    HarnessIO.write(state, Replay.line(%{type: "control_response", response: response}))
    {[], state}
  end

  defp translate(%{"type" => "result"} = result, state) do
    state = %{state | meter: Meter.result(state.meter, result)}

    cond do
      lost?(result, state) -> {[], HarnessIO.update(state, terminal: :lost)}
      state.turn.phase == :idle -> {[], state}
      started?(state.turn) -> turn_result(result, state)
      true -> release(result, state)
    end
  end

  # Ignore events before our turn starts, but still meter assistant lines for program totals.
  defp translate(object, %State{turn: turn} = state) when not started?(turn),
    do: {[], %{state | meter: Meter.line(state.meter, object)}}

  defp translate(%{"type" => type} = line, %State{turn: turn} = state)
       when type == "system" or (turn.compact != nil and type in ~w(stream_event assistant user)),
       do: emit(state, Turn.compaction(turn, line))

  defp translate(
         %{
           "type" => "stream_event",
           "event" => %{"type" => "content_block_delta", "delta" => delta}
         },
         %State{turn: turn} = state
       ),
       do: emit(state, {Turn.delta(delta), turn})

  defp translate(
         %{"type" => "assistant", "message" => %{"content" => blocks}} = line,
         %State{turn: turn, meter: meter} = state
       )
       when is_list(blocks),
       do: emit(%{state | meter: Meter.line(meter, line)}, Turn.assistant(blocks, turn))

  defp translate(
         %{"type" => "user", "message" => %{"content" => blocks}},
         %State{turn: turn} = state
       )
       when is_list(blocks),
       do: emit(state, {Turn.results(blocks, turn), turn})

  defp translate(_object, state), do: {[], state}

  # Only `num_turns: 0` results acknowledge a `shouldQuery: false` replay chunk; advance to the next chunk.
  defp release(
         %{"num_turns" => 0},
         %State{turn: %Turn{phase: {:queued, messages, [next | chunks], replay?}} = turn} = state
       ) do
    HarnessIO.write(state, next)
    {[], %{state | turn: %{turn | phase: {:queued, messages, chunks, replay?}}}}
  end

  defp release(_result, state), do: {[], state}

  defp emit(state, {events, turn}),
    do: {for(event <- events, do: {:event, turn.id, event}), %{state | turn: turn}}

  # Require `queued_turn_count: 0` before ending or completing an interrupt; any other shape stops the provider.
  defp turn_result(%{"queued_turn_count" => n}, state) when is_integer(n) and n > 0,
    do: {[], state}

  defp turn_result(
         %{"queued_turn_count" => 0},
         %State{turn: %Turn{interrupt: interrupt}} = state
       )
       when is_tuple(interrupt),
       do: interrupt_progress(state, :result)

  # Keep the turn open while a written steer hasn't started yet; `claude` runs it after this result.
  defp turn_result(
         %{"queued_turn_count" => 0},
         %State{turn: %Turn{steers: steers, phase: phase} = turn} = state
       )
       when map_size(steers) > 0 do
    phase =
      case phase do
        {:steer_wait, _ref} -> phase
        _ -> {:steer_wait, :erlang.start_timer(@steer_wait_ms, self(), :steer_wait)}
      end

    {[], %{state | turn: %{turn | phase: phase}}}
  end

  defp turn_result(%{"queued_turn_count" => 0} = result, state) do
    {terminal, meter} = Turn.terminal(result, state.turn, state.meter)
    {[{:event, state.turn.id, terminal}], %{state | turn: %Turn{}, meter: meter}}
  end

  defp turn_result(_result, state),
    do: {[], HarnessIO.update(state, terminal: {:error, :no_queued_turn_count})}

  # Settle each open permission request before an interrupt or a close, so `claude` waits on none.
  defp settle(state) do
    for {id, _request} <- state.approvals, do: deny(state, id, "the turn was interrupted")
    %{state | approvals: %{}}
  end

  defp answer(state, id, request, :allow) do
    response = %{behavior: "allow", updatedInput: request["input"] || %{}}

    # An approved plan leaves plan mode for the mode of the session.
    response =
      if request["tool_name"] == "ExitPlanMode" do
        mode = Program.exit_plan_mode(state.permission)

        Map.put(response, :updatedPermissions, [
          %{type: "setMode", mode: mode, destination: "session"}
        ])
      else
        response
      end

    permission_response(state, id, response)
  end

  defp answer(state, id, _request, {:deny, reason}) do
    deny(state, id, reason)
    state
  end

  defp deny(state, id, reason),
    do: permission_response(state, id, %{behavior: "deny", message: reason})

  defp permission_response(state, id, response) do
    body = %{subtype: "success", request_id: id, response: response}
    HarnessIO.write(state, Replay.line(%{type: "control_response", response: body}))
    state
  end

  defp lost?(result, state) do
    state.resume != nil and not state.init? and
      Enum.any?(Turn.errors(result), &String.starts_with?(&1, @lost))
  end
end
