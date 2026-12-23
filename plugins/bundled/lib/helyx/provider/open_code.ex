defmodule Helyx.Provider.OpenCode do
  @moduledoc """
  A connected harness control-plane adapter (ADR 0007, ADR 0016) that drives
  the unmodified OpenCode program over the Agent Client Protocol: JSON-RPC
  lines of `opencode acp` on stdio. The model ref is `opencode/<model>`,
  where `<model>` is an OpenCode model id such as `opencode-go/glm-5.3`.
  The provider option `:program` names the executable (default `"opencode"`).

  One program serves the session's provider process, running OpenCode's own
  native tools, settings, and history. A turn is one `session/prompt`; steers
  are rejected and compaction is unsupported.

  The permission mode merges its `permission` rules into any existing
  `OPENCODE_CONFIG_CONTENT` JSON object (dropping top-level `permissions` and
  per-agent `permission`/`permissions`/`tools` overrides under `agent`,
  `agents`, or `mode` so that value cannot weaken the mode; non-JSON or JSONC
  values fall back to Helyx's permission config): `:supervised` asks for every
  tool,
  `:auto_accept_edits` allows edits, `:auto` keeps the user's rules and
  allows what they leave to ask, and `:full_access` allows everything. Under
  `:supervised` and `:auto_accept_edits`, each `session/request_permission`
  of the running turn becomes `{:approval, approval_id, call_id}`. Plan mode
  selects OpenCode's `plan` agent. A running transport gives the program the
  `/mcp` server of the Helyx tools in `session/new` and `session/load`, so
  its token is on stdin, never in the arguments.
  """

  @behaviour Helyx.Provider

  alias Helyx.{HarnessIO, MCPServer, Message, ProviderError}

  @args ["acp"]
  @config_env "OPENCODE_CONFIG_CONTENT"
  @agent_sections ~w(agent agents mode)
  @permission_keys ~w(permission permissions tools)
  @rules %{
    supervised: %{"*" => "ask"},
    auto_accept_edits: %{"*" => "ask", "edit" => "allow"},
    auto: nil,
    full_access: %{"*" => "allow"}
  }
  @stops %{"end_turn" => :end_turn, "max_tokens" => :max_tokens, "refusal" => :refused}
  @allow ["allow_once", "allow_always"]
  @reject ["reject_once", "reject_always"]
  @cancelled %{outcome: %{outcome: "cancelled"}}

  @enforce_keys [:exe, :model, :cwd]
  defstruct [
    :core,
    :exe,
    :model,
    :cwd,
    :resume,
    :session,
    :turn,
    :pending_commands,
    permission: :full_access,
    mode: "build",
    mcp_servers: [],
    fresh?: false,
    phase: :down,
    steps: [],
    due: %{},
    next_id: 1,
    approvals: %{},
    mcp: %{},
    persist?: true,
    stream: %HarnessIO.Stream{}
  ]

  @impl true
  def id, do: "opencode"

  @impl true
  defdelegate release(handles, mode, deadline), to: HarnessIO

  @doc false
  def status, do: HarnessIO.status("opencode", nil)

  @impl true
  def init(model, tools, opts) do
    with {:ok, cwd} <- HarnessIO.require_cwd(opts),
         {:ok, program} <- program(opts),
         {:ok, options} <- HarnessIO.options(opts),
         {:ok, exe} <- HarnessIO.find(program) do
      state =
        struct!(
          __MODULE__,
          [
            core: opts[:core],
            exe: exe,
            model: model,
            cwd: cwd,
            resume: HarnessIO.resumable(opts[:resume_id], @args),
            permission: Keyword.get(opts, :permission_mode, :full_access),
            mode: if(opts[:interaction_mode] == :plan, do: "plan", else: "build"),
            mcp_servers: MCPServer.http_servers(opts[:core], tools)
          ] ++ options
        )

      {:ok, rules(state)}
    end
  end

  defp program(opts) do
    case Keyword.get(opts, :program, "opencode") do
      program when is_binary(program) and program != "" -> {:ok, program}
      _other -> {:error, {:invalid_option, :program}}
    end
  end

  defp rules(%__MODULE__{permission: permission, stream: stream} = state) do
    case Map.fetch!(@rules, permission) do
      nil ->
        state

      rules ->
        existing =
          case List.keyfind(stream.env, @config_env, 0) do
            {@config_env, value} -> value
            nil -> System.get_env(@config_env)
          end

        config = merge_config(existing, rules)
        env = Enum.reject(stream.env, &(elem(&1, 0) == @config_env)) ++ [{@config_env, config}]
        %{state | stream: %{stream | env: env}}
    end
  end

  defp merge_config(raw, rules) do
    raw
    |> decode_config()
    |> Map.delete("permissions")
    |> strip_agent_permissions()
    |> Map.put("permission", rules)
    |> JSON.encode!()
  end

  defp strip_agent_permissions(config) do
    Enum.reduce(@agent_sections, config, fn section, acc ->
      case acc do
        %{^section => %{} = entries} ->
          Map.put(acc, section, Map.new(entries, &clean_agent_entry/1))

        _other ->
          acc
      end
    end)
  end

  defp clean_agent_entry({name, %{} = entry}), do: {name, Map.drop(entry, @permission_keys)}
  defp clean_agent_entry(pair), do: pair

  defp decode_config(raw) when is_binary(raw) do
    case Helyx.JSON.decode(raw) do
      {:ok, %{} = map} -> map
      _other -> %{}
    end
  end

  defp decode_config(_other), do: %{}

  def stored_id(session), do: HarnessIO.session_id(session, @args)

  @impl true
  def request({:turn, id, %Helyx.Context{messages: messages}}, from, %{turn: nil} = state) do
    {prompt, history} = HarnessIO.split_prompt(messages)
    blocks = for %Message{content: content} <- prompt, %Message.Text{text: t} <- content, do: t
    prompt = Enum.map(blocks, &%{type: "text", text: &1})

    turn = %{
      id: id,
      prompt: prompt,
      cut: length(history),
      sent?: false,
      interrupt: nil,
      calls: %{}
    }

    case ensure(%{state | turn: turn}) do
      %{stream: %{terminal: {:error, reason}}} = state ->
        {:ok, [{:reply, from, {:error, reason}}],
         HarnessIO.update(%{state | turn: nil}, terminal: nil)}

      state ->
        {actions, state} = send_prompt(state)
        {:ok, [{:reply, from, :ok} | actions], state}
    end
  end

  def request({:turn, _id, _context}, from, state),
    do: {:ok, [{:reply, from, {:error, :turn_running}}], state}

  def request({:compact, _id, _text}, from, state),
    do: {:ok, [{:reply, from, :unsupported}], state}

  def request({:steer, _id, _steer_id, _text}, from, state),
    do: {:ok, [{:reply, from, :rejected}], state}

  # Before its prompt goes out a turn ends at once; after, `session/cancel` ends it with `cancelled`.
  def request({:interrupt, id}, from, %{turn: %{id: id, sent?: false}} = state),
    do: {:ok, [{:event, id, interrupted()}, {:reply, from, :ok}], %{state | turn: nil}}

  def request({:interrupt, id}, from, %{turn: %{id: id, interrupt: nil} = turn} = state) do
    state = settle(state)

    send_line(state, %{
      jsonrpc: "2.0",
      method: "session/cancel",
      params: %{sessionId: state.session}
    })

    {:ok, [], %{state | turn: %{turn | interrupt: from}}}
  end

  def request({:interrupt, _id}, from, state), do: {:ok, [{:reply, from, :ok}], state}

  def request({:approval, _turn_id, approval_id, decision}, from, state) do
    state =
      case Map.pop(state.approvals, approval_id) do
        {nil, _approvals} ->
          state

        {{rpc_id, options}, approvals} ->
          choose(%{state | approvals: approvals}, rpc_id, options, kinds(decision))
      end

    {:ok, [{:reply, from, :ok}], state}
  end

  def request({:tool_result, _turn_id, call_id, result}, from, state),
    do: {:ok, [{:reply, from, :ok}], %{state | mcp: MCPServer.result(state.mcp, call_id, result)}}

  def request(:idle_close, from, %{turn: nil} = state), do: request(:close, from, state)
  def request(:idle_close, from, state), do: {:ok, [{:reply, from, :busy}], state}

  def request(:close, from, %{stream: %{port: nil}} = state),
    do: {:ok, [{:reply, from, :ok}], state}

  def request(:close, from, state), do: {:ok, [], HarnessIO.close(settle(state), from)}

  @impl true
  def info({:mcp_call, _caller, _ref, _name, _arguments} = call, %{turn: turn} = state) do
    turn_id = if turn && turn.sent?, do: turn.id
    {actions, mcp} = MCPServer.request(state.mcp, turn_id, call)
    {:ok, actions, %{state | mcp: mcp}}
  end

  def info(message, state) do
    case HarnessIO.port_message(message, state, &translate/2) do
      {:lines, actions, %{stream: %{terminal: {:error, reason}}} = state} ->
        {:stop, reason, actions, state}

      {:lines, actions, state} ->
        {:ok, actions, state}

      {:closed, from} ->
        {:ok, [{:reply, from, :ok}], HarnessIO.update(state, port: nil)}

      {:exit, status} ->
        {:stop, {:opencode_exit, status}, state}

      :other ->
        {:ok, [], state}
    end
  end

  defp ensure(%{phase: :down} = state) do
    state = HarnessIO.launch(state.exe, @args, state.cwd, state)

    if state.stream.port,
      do:
        rpc(%{state | phase: :starting}, :initialize, "initialize", %{
          protocolVersion: 1,
          clientCapabilities: %{}
        }),
      else: state
  end

  defp ensure(state), do: state

  defp open_session(%{resume: nil} = state),
    do: rpc(state, :new, "session/new", %{cwd: state.cwd, mcpServers: state.mcp_servers})

  defp open_session(state) do
    params = %{sessionId: state.resume, cwd: state.cwd, mcpServers: state.mcp_servers}
    rpc(state, :load, "session/load", params)
  end

  # The model and the agent are config options of the session, set one after the other.
  defp setup(state), do: step(%{state | steps: [{"model", state.model}, {"mode", state.mode}]})

  defp step(%{steps: [{config, value} | rest]} = state) do
    params = %{sessionId: state.session, configId: config, value: value}
    {[], rpc(%{state | steps: rest}, :config, "session/set_config_option", params)}
  end

  defp step(%{steps: []} = state), do: send_prompt(%{state | phase: :ready})

  defp send_prompt(%{phase: :ready, turn: %{sent?: false} = turn} = state) do
    params = %{sessionId: state.session, prompt: turn.prompt}

    events =
      if state.persist? and state.fresh?,
        do: [{:resume_id, stored_id(state.session), turn.cut}],
        else: []

    state = %{state | turn: %{turn | sent?: true}, fresh?: false}

    {for(event <- events, do: {:event, turn.id, event}),
     rpc(state, :prompt, "session/prompt", params)}
  end

  defp send_prompt(state), do: {[], state}

  defp rpc(state, tag, method, params) do
    id = state.next_id
    send_line(state, %{jsonrpc: "2.0", id: id, method: method, params: params})
    %{state | next_id: id + 1, due: Map.put(state.due, id, tag)}
  end

  defp respond(state, rpc_id, result),
    do: send_line(state, %{jsonrpc: "2.0", id: rpc_id, result: result})

  defp send_line(state, map), do: HarnessIO.write(state, [JSON.encode!(map), "\n"])

  defp translate(
         %{
           "id" => rpc_id,
           "method" => "session/request_permission",
           "params" => %{"toolCall" => %{"toolCallId" => call} = info, "options" => options}
         },
         %{turn: %{sent?: true, interrupt: nil} = turn} = state
       )
       when is_binary(call) and call != "" and is_list(options) do
    {events, state} = tool(state, info, true)

    if state.permission in [:auto, :full_access] do
      {events, choose(state, rpc_id, options, @allow)}
    else
      approval_id = JSON.encode!(rpc_id)
      approvals = Map.put(state.approvals, approval_id, {rpc_id, options})

      {events ++ [{:event, turn.id, {:approval, approval_id, call}}],
       %{state | approvals: approvals}}
    end
  end

  defp translate(%{"id" => rpc_id, "method" => "session/request_permission"}, state) do
    respond(state, rpc_id, @cancelled)
    {[], state}
  end

  # Helyx offers no client capabilities (fs, terminal), so any other request is refused.
  defp translate(%{"id" => rpc_id, "method" => _method}, state) do
    error = %{code: -32_601, message: "not supported by Helyx"}
    send_line(state, %{jsonrpc: "2.0", id: rpc_id, error: error})
    {[], state}
  end

  defp translate(%{"id" => rpc_id} = response, %{due: due} = state)
       when is_map_key(due, rpc_id) do
    {tag, due} = Map.pop(due, rpc_id)
    answered(tag, response, %{state | due: due})
  end

  defp translate(
         %{
           "method" => "session/update",
           "params" => %{
             "sessionId" => session,
             "update" => %{
               "sessionUpdate" => "available_commands_update",
               "availableCommands" => commands
             }
           }
         },
         %{session: session} = state
       )
       when is_list(commands) do
    Helyx.SlashCommands.record(state.core, id(), state.cwd, commands)
    {[], state}
  end

  defp translate(
         %{
           "method" => "session/update",
           "params" => %{
             "sessionId" => session,
             "update" => %{
               "sessionUpdate" => "available_commands_update",
               "availableCommands" => commands
             }
           }
         },
         %{session: nil} = state
       )
       when is_binary(session) and session != "" and is_list(commands) do
    {[], %{state | pending_commands: {session, Enum.take(commands, 400)}}}
  end

  # `session/load` replays history before its answer; only updates of a sent prompt count.
  defp translate(
         %{
           "method" => "session/update",
           "params" => %{"sessionId" => session, "update" => %{"sessionUpdate" => kind} = update}
         },
         %{session: session, turn: %{sent?: true} = turn} = state
       ),
       do: update(kind, update, turn, state)

  defp translate(_object, state), do: {[], state}

  defp answered(:initialize, %{"result" => _}, state), do: {[], open_session(state)}

  defp answered(:load, %{"result" => _}, state),
    do: %{state | session: state.resume} |> flush_pending_commands() |> setup()

  defp answered(:load, _error, state),
    do: {[], open_session(%{state | resume: nil, pending_commands: nil})}

  defp answered(:new, %{"result" => %{"sessionId" => session}}, state)
       when is_binary(session) and session != "",
       do: %{state | session: session, fresh?: true} |> flush_pending_commands() |> setup()

  defp answered(:config, %{"result" => _}, state), do: step(state)
  defp answered(:prompt, response, state), do: finish(response, state)

  defp answered(tag, response, state),
    do: {[], HarnessIO.update(state, terminal: {:error, failure(tag, response)})}

  defp flush_pending_commands(%{session: sid, pending_commands: {sid, commands}} = state) do
    Helyx.SlashCommands.record(state.core, id(), state.cwd, commands)
    %{state | pending_commands: nil}
  end

  defp flush_pending_commands(state), do: %{state | pending_commands: nil}

  defp finish(response, %{turn: turn} = state) do
    terminal =
      case response do
        %{"result" => %{"stopReason" => "cancelled"}} ->
          interrupted()

        %{"result" => %{"stopReason" => reason}} when is_map_key(@stops, reason) ->
          {:done, %{stop_reason: @stops[reason], usage: nil}}

        _other ->
          {:error, failure(:prompt, response)}
      end

    replies = if turn.interrupt, do: [{:reply, turn.interrupt, :ok}], else: []
    {[{:event, turn.id, terminal} | replies], %{settle(state) | turn: nil}}
  end

  defp update(kind, %{"content" => %{"type" => "text", "text" => text}}, turn, state)
       when kind in ["agent_message_chunk", "agent_thought_chunk"] and is_binary(text) do
    event = if kind == "agent_message_chunk", do: :text_delta, else: :thinking_delta
    {[{:event, turn.id, {event, text}}], state}
  end

  defp update(kind, update, _turn, state) when kind in ["tool_call", "tool_call_update"],
    do: tool(state, update, false)

  defp update(_kind, _update, _turn, state), do: {[], state}

  # A call opens once its input is known (past `pending`, or at a permission request) and closes once.
  defp tool(%{turn: turn} = state, %{"toolCallId" => id} = fields, force?)
       when is_binary(id) and id != "" do
    {phase, info} = Map.get(turn.calls, id, {:pending, %{}})
    info = Map.merge(info, Map.reject(fields, fn {_key, value} -> value == nil end))

    {opened, phase} =
      if phase == :pending and (force? or info["status"] != "pending"),
        do: {[{:tool_call, call(id, info)}], :open},
        else: {[], phase}

    {closed, phase} =
      if phase == :open and info["status"] in ["completed", "failed"],
        do: {[{:tool_result, id, result(info)}], :done},
        else: {[], phase}

    events = for event <- opened ++ closed, do: {:event, turn.id, event}
    {events, %{state | turn: %{turn | calls: Map.put(turn.calls, id, {phase, info})}}}
  end

  defp tool(state, _fields, _force?), do: {[], state}

  defp call(id, info) do
    name = Enum.find([info["kind"], info["title"]], &(is_binary(&1) and &1 != "")) || "tool"
    arguments = if is_map(info["rawInput"]), do: info["rawInput"], else: %{}
    %Message.ToolCall{id: id, name: name, arguments: arguments}
  end

  defp result(info) do
    text =
      case info["rawOutput"] do
        %{"output" => output} when is_binary(output) -> output
        output when is_binary(output) -> output
        nil -> content_text(info["content"])
        output -> JSON.encode!(output)
      end

    {if(info["status"] == "failed", do: :error, else: :ok), Helyx.Text.truncate(text, :tail)}
  end

  defp content_text(content) when is_list(content),
    do: Enum.join(for(%{"content" => %{"text" => t}} when is_binary(t) <- content, do: t), "\n")

  defp content_text(_content), do: ""

  # Settle each open permission request before an interrupt or a close, so OpenCode waits on none.
  defp settle(state) do
    for {_id, {rpc_id, _options}} <- state.approvals, do: respond(state, rpc_id, @cancelled)
    %{state | approvals: %{}}
  end

  defp kinds(:allow), do: @allow
  defp kinds({:deny, _reason}), do: @reject

  defp choose(state, rpc_id, options, kinds) do
    option =
      Enum.find_value(kinds, fn kind ->
        Enum.find_value(options, fn
          %{"kind" => ^kind, "optionId" => option} -> option
          _other -> nil
        end)
      end)

    outcome =
      if option, do: %{outcome: %{outcome: "selected", optionId: option}}, else: @cancelled

    respond(state, rpc_id, outcome)
    state
  end

  defp interrupted, do: {:error, {:opencode, "cancelled"}}

  defp failure(tag, response) do
    text =
      case response do
        %{"error" => %{"message" => message}} when is_binary(message) -> message
        _other -> "unexpected response"
      end

    ProviderError.reason(id(), tag, text, {:opencode, tag})
  end
end
