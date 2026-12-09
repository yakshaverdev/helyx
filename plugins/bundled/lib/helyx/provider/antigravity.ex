defmodule Helyx.Provider.Antigravity do
  @moduledoc """
  A connected harness control-plane adapter (ADR 0007, ADR 0016) that drives
  the Antigravity agent over the Agent Client Protocol (ACP v1): JSON-RPC
  lines on stdio (`docs/research/agent-client-protocols.md`). The model ref
  is `antigravity/<model>`; the `:program` option names the executable
  (default `antigravity`).

  One program serves the session's provider process and runs its own native
  tools. `initialize` and `session/new` (or `session/load` of a stored id)
  run at init; a turn is one `session/prompt`, its `session/update`
  notifications stream the reply, and an interrupt is `session/cancel`.

  ACP has no sandbox or approval policy, so the permission mode decides how
  Helyx answers `session/request_permission`: `:supervised` asks the session
  for every request, `:auto_accept_edits` allows reads and edits and asks for
  the rest, and `:auto` and `:full_access` allow all. Plan mode selects the
  agent's `plan` session mode when it offers one. A running transport gives
  the program the `/mcp` server of the Helyx tools as an HTTP `mcpServers`
  entry with a bearer header.
  """

  @behaviour Helyx.Provider

  alias Helyx.{HarnessIO, MCPServer, Message, ProviderError}

  @program "antigravity"
  @args ~w(acp)
  @edit_kinds ~w(read edit search fetch think)

  defmodule State do
    @moduledoc false
    @derive {Inspect, except: [:servers]}
    @enforce_keys [:cwd]
    defstruct [
      :cwd,
      :resume,
      :session,
      :interrupt,
      permission: :full_access,
      plan?: false,
      persist?: true,
      fresh?: false,
      load?: false,
      servers: [],
      mcp: %{},
      phase: :opening,
      due: %{},
      next_id: 1,
      open: MapSet.new(),
      approvals: %{},
      stream: %Helyx.HarnessIO.Stream{}
    ]
  end

  @impl true
  def id, do: "antigravity"

  @impl true
  defdelegate release(handles, mode, deadline), to: HarnessIO

  @doc false
  def status, do: HarnessIO.status(@program, nil)

  @impl true
  def init(_model, tools, opts) do
    with {:ok, options} <- HarnessIO.options(opts),
         {:ok, exe} <- HarnessIO.find(Keyword.get(opts, :program, @program)) do
      state = %State{
        cwd: Keyword.fetch!(opts, :cwd),
        resume: HarnessIO.resumable(opts[:resume_id], @args),
        permission: Keyword.get(opts, :permission_mode, :full_access),
        plan?: opts[:interaction_mode] == :plan,
        servers: servers(opts[:core], tools)
      }

      state = HarnessIO.launch(exe, @args, state.cwd, struct!(state, options))

      case state.stream do
        %{terminal: {:error, reason}} -> {:error, reason}
        _stream -> handshake(rpc(state, "initialize", initialize()))
      end
    end
  end

  defp initialize do
    %{
      protocolVersion: 1,
      clientCapabilities: %{fs: %{readTextFile: false, writeTextFile: false}, terminal: false},
      clientInfo: %{name: "helyx", version: "0"}
    }
  end

  defp servers(core, tools) do
    case MCPServer.grant(core, tools) do
      {:ok, url, token} ->
        header = %{name: "Authorization", value: "Bearer " <> token}
        [%{type: "http", name: MCPServer.server(), url: url, headers: [header]}]

      :none ->
        []
    end
  end

  # Receive only port messages until the session opens, so other messages stay queued.
  defp handshake(%State{stream: %{port: port}} = state) do
    message =
      receive do
        {^port, _} = message -> message
      end

    case HarnessIO.port_message(message, state, &translate/2) do
      {:lines, _, %State{stream: %{terminal: {:error, reason}}}} -> {:error, reason}
      {:lines, _, %State{phase: :opening} = state} -> handshake(state)
      {:lines, _, state} -> {:ok, state}
      {:exit, status} -> {:error, {:antigravity_exit, status}}
    end
  end

  @impl true
  def request({:turn, id, %Helyx.Context{messages: messages}}, from, %State{phase: :idle} = state) do
    {prompt, history} = HarnessIO.split_prompt(messages)

    blocks =
      for %Message{content: content} <- prompt,
          %Message.Text{text: text} <- content,
          text != "",
          do: %{type: "text", text: text}

    {rpc_id, state} = open(state, "session/prompt")

    send_line(state, %{
      id: rpc_id,
      method: "session/prompt",
      params: %{sessionId: state.session, prompt: blocks}
    })

    resume =
      if state.fresh? and state.persist?,
        do: [
          {:event, id, {:resume_id, HarnessIO.session_id(state.session, @args), length(history)}}
        ],
        else: []

    state = %{state | phase: {:running, id, rpc_id}, fresh?: false, open: MapSet.new()}
    {:ok, [{:reply, from, :ok} | resume], state}
  end

  def request({:compact, _id, _text}, from, state),
    do: {:ok, [{:reply, from, :unsupported}], state}

  def request({:steer, _id, _steer_id, _text}, from, state),
    do: {:ok, [{:reply, from, :rejected}], state}

  def request({:interrupt, id}, from, %State{phase: {:running, id, _rpc_id}} = state) do
    state = settle(state)
    send_line(state, %{method: "session/cancel", params: %{sessionId: state.session}})
    {:ok, [], %{state | interrupt: from}}
  end

  def request({:interrupt, _id}, from, state), do: {:ok, [{:reply, from, :ok}], state}

  def request(:idle_close, from, %State{phase: {:running, _, _}} = state),
    do: {:ok, [{:reply, from, :busy}], state}

  def request(:idle_close, from, state), do: request(:close, from, state)

  def request(:close, from, state), do: {:ok, [], HarnessIO.close(settle(state), from)}

  def request({:approval, _turn_id, approval_id, decision}, from, state) do
    state =
      case Map.pop(state.approvals, approval_id) do
        {nil, _approvals} ->
          state

        {{rpc_id, options}, approvals} ->
          answer(state, rpc_id, choose(options, decision))
          %{state | approvals: approvals}
      end

    {:ok, [{:reply, from, :ok}], state}
  end

  def request({:tool_result, _turn_id, call_id, result}, from, state),
    do: {:ok, [{:reply, from, :ok}], %{state | mcp: MCPServer.result(state.mcp, call_id, result)}}

  @impl true
  def info({:mcp_call, _caller, _ref, _name, _arguments} = call, state) do
    {actions, mcp} = MCPServer.request(state.mcp, turn_id(state), call)
    {:ok, actions, %{state | mcp: mcp}}
  end

  def info(message, state) do
    case HarnessIO.port_message(message, state, &translate/2) do
      {:lines, actions, %State{stream: %{terminal: {:error, reason}}} = state} ->
        {:stop, reason, actions, state}

      {:lines, actions, state} ->
        {:ok, actions, state}

      {:closed, from} ->
        {:ok, [{:reply, from, :ok}], state}

      {:exit, status} ->
        {:stop, {:antigravity_exit, status}, state}

      :other ->
        {:ok, [], state}
    end
  end

  defp turn_id(%State{phase: {:running, id, _rpc_id}}), do: id
  defp turn_id(_state), do: nil

  # Agent requests: a request of a server, then responses to our requests, then notifications.
  defp translate(
         %{"id" => rpc_id, "method" => "session/request_permission", "params" => params},
         state
       ),
       do: permission(rpc_id, params, state)

  defp translate(%{"id" => rpc_id, "method" => _}, state) do
    send_line(state, %{id: rpc_id, error: %{code: -32_601, message: "not supported by Helyx"}})
    {[], state}
  end

  defp translate(%{"id" => rpc_id} = response, %State{due: due} = state)
       when is_map_key(due, rpc_id) do
    {method, due} = Map.pop(due, rpc_id)
    answered(method, response, %{state | due: due})
  end

  defp translate(
         %{"method" => "session/update", "params" => %{"sessionId" => sid, "update" => update}},
         %State{session: sid, phase: {:running, id, _rpc_id}} = state
       ),
       do: update(update, id, state)

  defp translate(_object, state), do: {[], state}

  defp answered("initialize", %{"result" => result}, state) do
    load? = get_in(result, ["agentCapabilities", "loadSession"]) == true
    {[], open_session(%{state | load?: load?})}
  end

  defp answered("session/load", %{"result" => result}, state),
    do: {[], opened(%{state | session: state.resume}, result)}

  defp answered("session/load", %{"error" => _}, state),
    do: {[], open_session(%{state | resume: nil})}

  defp answered("session/new", %{"result" => %{"sessionId" => sid} = result}, state)
       when is_binary(sid) and sid != "",
       do: {[], opened(%{state | session: sid, fresh?: true}, result)}

  defp answered("session/set_mode", _response, state), do: {[], %{state | phase: :idle}}

  defp answered("session/prompt", response, %State{phase: {:running, id, _rpc_id}} = state) do
    closing =
      for call <- state.open, do: {:event, id, {:tool_result, call, {:error, "not completed"}}}

    replies = if state.interrupt, do: [{:reply, state.interrupt, :ok}], else: []
    state = %{settle(state) | phase: :idle, interrupt: nil, open: MapSet.new()}
    {closing ++ [{:event, id, terminal(response)}] ++ replies, state}
  end

  defp answered(method, response, state),
    do: {[], HarnessIO.update(state, terminal: {:error, failure(method, response)})}

  defp open_session(%State{resume: sid, load?: true} = state) when is_binary(sid),
    do: rpc(state, "session/load", %{sessionId: sid, cwd: state.cwd, mcpServers: state.servers})

  defp open_session(state),
    do: rpc(state, "session/new", %{cwd: state.cwd, mcpServers: state.servers})

  defp opened(%State{plan?: true} = state, %{"modes" => %{"availableModes" => modes}})
       when is_list(modes) do
    if Enum.any?(modes, &match?(%{"id" => "plan"}, &1)),
      do: rpc(state, "session/set_mode", %{sessionId: state.session, modeId: "plan"}),
      else: %{state | phase: :idle}
  end

  defp opened(state, _result), do: %{state | phase: :idle}

  defp terminal(%{"result" => %{"stopReason" => reason}})
       when reason in ["end_turn", "max_turn_requests"],
       do: {:done, %{stop_reason: :end_turn, usage: nil}}

  defp terminal(%{"result" => %{"stopReason" => "max_tokens"}}),
    do: {:done, %{stop_reason: :max_tokens, usage: nil}}

  defp terminal(%{"result" => %{"stopReason" => "refusal"}}),
    do: {:done, %{stop_reason: :refused, usage: nil}}

  defp terminal(response), do: {:error, failure("session/prompt", response)}

  defp failure(_method, %{"result" => %{"stopReason" => reason}}) when is_binary(reason),
    do: %ProviderError{provider: id(), kind: reason, text: "the turn ended: " <> reason}

  defp failure(method, response) do
    text = get_in(response, ["error", "message"])
    text = if is_binary(text), do: text, else: "unexpected response"
    ProviderError.reason(id(), method, text, {:antigravity, method, ""})
  end

  defp update(
         %{"sessionUpdate" => "agent_message_chunk", "content" => %{"text" => text}},
         id,
         state
       )
       when is_binary(text) and text != "",
       do: {[{:event, id, {:text_delta, text}}], state}

  defp update(
         %{"sessionUpdate" => "agent_thought_chunk", "content" => %{"text" => text}},
         id,
         state
       )
       when is_binary(text) and text != "",
       do: {[{:event, id, {:thinking_delta, text}}], state}

  defp update(%{"sessionUpdate" => kind, "toolCallId" => call} = update, id, state)
       when kind in ["tool_call", "tool_call_update"] and is_binary(call) and call != "" do
    {start, state} = start_call(update, id, state)
    {start ++ finish_call(update, id), %{state | open: finish_open(update, state.open)}}
  end

  defp update(_update, _id, state), do: {[], state}

  defp start_call(%{"toolCallId" => call} = update, id, state) do
    if MapSet.member?(state.open, call) do
      {[], state}
    else
      arguments = if is_map(update["rawInput"]), do: update["rawInput"], else: %{}
      arguments = Map.put(arguments, "title", update["title"])
      name = if is_binary(update["kind"]), do: update["kind"], else: "other"
      tool = %Message.ToolCall{id: call, name: name, arguments: arguments}
      {[{:event, id, {:tool_call, tool}}], %{state | open: MapSet.put(state.open, call)}}
    end
  end

  defp finish_call(%{"toolCallId" => call, "status" => status} = update, id)
       when status in ["completed", "failed"] do
    outcome = if status == "failed", do: :error, else: :ok
    [{:event, id, {:tool_result, call, {outcome, Helyx.Text.truncate(output(update), :tail)}}}]
  end

  defp finish_call(_update, _id), do: []

  defp finish_open(%{"toolCallId" => call, "status" => status}, open)
       when status in ["completed", "failed"],
       do: MapSet.delete(open, call)

  defp finish_open(_update, open), do: open

  defp output(update) do
    texts =
      for %{"type" => "content", "content" => %{"text" => text}} <- List.wrap(update["content"]),
          is_binary(text),
          do: text

    cond do
      texts != [] -> Enum.join(texts, "\n")
      update["rawOutput"] != nil -> JSON.encode!(update["rawOutput"])
      true -> ""
    end
  end

  # A permission request of the running turn: allowed by the mode, or asked of the session.
  defp permission(
         rpc_id,
         %{
           "sessionId" => sid,
           "toolCall" => %{"toolCallId" => call} = tool,
           "options" => options
         },
         %State{session: sid, phase: {:running, id, _}} = state
       )
       when is_binary(call) and call != "" and is_list(options) do
    if allowed?(state.permission, tool["kind"]) do
      answer(state, rpc_id, choose(options, :allow))
      {[], state}
    else
      {start, state} = start_call(tool, id, state)
      approval_id = JSON.encode!(rpc_id)
      approvals = Map.put(state.approvals, approval_id, {rpc_id, options})
      {start ++ [{:event, id, {:approval, approval_id, call}}], %{state | approvals: approvals}}
    end
  end

  defp permission(rpc_id, _params, state) do
    answer(state, rpc_id, nil)
    {[], state}
  end

  defp allowed?(mode, _kind) when mode in [:auto, :full_access], do: true
  defp allowed?(:auto_accept_edits, kind), do: kind in @edit_kinds
  defp allowed?(_mode, _kind), do: false

  defp choose(options, :allow), do: pick(options, ["allow_once", "allow_always"])
  defp choose(options, {:deny, _reason}), do: pick(options, ["reject_once", "reject_always"])

  defp pick(options, kinds) do
    Enum.find_value(kinds, fn kind ->
      Enum.find_value(options, fn
        %{"kind" => ^kind, "optionId" => option} -> option
        _option -> nil
      end)
    end)
  end

  defp answer(state, rpc_id, nil),
    do: send_line(state, %{id: rpc_id, result: %{outcome: %{outcome: "cancelled"}}})

  defp answer(state, rpc_id, option),
    do:
      send_line(state, %{id: rpc_id, result: %{outcome: %{outcome: "selected", optionId: option}}})

  # Pending requests settle as cancelled before an interrupt, at the turn's end, and on close.
  defp settle(state) do
    for {_approval_id, {rpc_id, _options}} <- state.approvals, do: answer(state, rpc_id, nil)
    %{state | approvals: %{}}
  end

  defp rpc(state, method, params) do
    {rpc_id, state} = open(state, method)
    send_line(state, %{id: rpc_id, method: method, params: params})
    state
  end

  defp open(%State{next_id: rpc_id} = state, method),
    do: {rpc_id, %{state | next_id: rpc_id + 1, due: Map.put(state.due, rpc_id, method)}}

  defp send_line(state, map), do: HarnessIO.write(state, [JSON.encode!(map), "\n"])
end
