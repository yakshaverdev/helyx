defmodule Helyx.HarnessIO.ACP do
  @moduledoc false
  # The Agent Client Protocol (ACP v1) shared by the ACP harness providers:
  # JSON-RPC lines on stdio (`docs/research/agent-client-protocols.md`). A
  # provider passes its `id`, default `program`, and `args` to `init/4` and
  # delegates `request/3` and `info/2` here.
  #
  # `initialize` and `session/new` (or `session/load` of a stored id) run at
  # init; a turn is one `session/prompt`, its `session/update` notifications
  # stream the reply, and an interrupt is `session/cancel`. The permission
  # mode decides how Helyx answers `session/request_permission`. Pending
  # requests settle as cancelled before an interrupt, at the turn's end, and
  # on close.

  alias Helyx.{HarnessIO, MCPServer, Message, ModelInfo, ProviderError}

  @edit_kinds ~w(read edit search fetch think)
  @max_models 100
  @max_efforts 16
  @max_id_bytes 128
  @max_name_bytes 128
  @default_handshake_ms 28_000
  @default_probe_ms 4_500
  @probe_cleanup_ms 500
  @effort_rule ~r/\A[a-z0-9_-]{1,32}\z/
  @auth_error_rule ~r/auth|login|sign.?in|credential|unauthenticated/i

  defmodule State do
    @moduledoc false
    @derive {Inspect, except: [:servers]}
    @enforce_keys [:id, :args, :cwd]
    defstruct [
      :core,
      :id,
      :args,
      :cwd,
      :model,
      :effort,
      :resume,
      :session,
      :interrupt,
      :discovered,
      :initial_options,
      :probe_result,
      permission: :full_access,
      plan?: false,
      model_confirmed?: false,
      probe?: false,
      persist?: true,
      fresh?: false,
      load?: false,
      servers: [],
      mcp: %{},
      pending_commands: nil,
      steps: [],
      phase: :opening,
      due: %{},
      next_id: 1,
      open: MapSet.new(),
      approvals: %{},
      stream: %Helyx.HarnessIO.Stream{}
    ]
  end

  def init(id, program, args, tools, opts) do
    with {:ok, cwd} <- HarnessIO.require_cwd(opts),
         {:ok, options} <- HarnessIO.options(opts),
         {:ok, exe} <- HarnessIO.find(Keyword.get(opts, :program, program)) do
      model = non_empty_string(opts[:model])

      state = %State{
        core: opts[:core],
        id: id,
        args: args,
        cwd: cwd,
        model: model,
        effort: if(model, do: non_empty_string(opts[:effort])),
        resume: HarnessIO.resumable(opts[:resume_id], args),
        permission: Keyword.get(opts, :permission_mode, :full_access),
        plan?: opts[:interaction_mode] == :plan,
        servers: MCPServer.http_servers(opts[:core], tools)
      }

      deadline =
        System.monotonic_time(:millisecond) +
          Keyword.get(opts, :handshake_ms, @default_handshake_ms)

      state = HarnessIO.launch(exe, args, state.cwd, struct!(state, options), deadline: deadline)

      case state.stream do
        %{terminal: {:error, reason}} -> {:error, reason}
        _stream -> handshake(rpc(state, "initialize", initialize()), deadline)
      end
    end
  end

  @doc false
  def probe(id, program, args, opts \\ []) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_probe_ms)
    cwd = Keyword.get(opts, :cwd, System.tmp_dir!())
    exe_name = Keyword.get(opts, :program, program)

    with {:ok, options} <- HarnessIO.options(opts),
         {:ok, exe} <- find_probe_exe(exe_name) do
      deadline = System.monotonic_time(:millisecond) + timeout_ms

      state =
        %State{id: id, args: args, cwd: cwd, probe?: true}
        |> struct!(options)

      state =
        HarnessIO.launch(exe, args, cwd, state,
          hold: false,
          deadline: deadline,
          grace_ms: @probe_cleanup_ms
        )

      try do
        case state.stream do
          %{terminal: {:error, reason}} -> {:error, reason}
          _stream -> probe_handshake(rpc(state, "initialize", initialize()), deadline)
        end
      after
        cleanup_probe(state)
      end
    end
  end

  defp find_probe_exe(program) do
    case HarnessIO.find(program) do
      {:ok, exe} -> {:ok, exe}
      {:error, _reason} -> {:error, :not_found}
    end
  end

  defp non_empty_string(s) when is_binary(s) and s != "", do: s
  defp non_empty_string(_other), do: nil

  defp initialize do
    %{
      protocolVersion: 1,
      clientCapabilities: %{fs: %{readTextFile: false, writeTextFile: false}, terminal: false},
      clientInfo: %{name: "helyx", version: "0"}
    }
  end

  # Receive only port messages until the session opens, so other messages stay queued.
  defp handshake(%State{stream: %{port: port}} = state, deadline) do
    wait = deadline - System.monotonic_time(:millisecond)

    if wait <= 0 do
      HarnessIO.stop(state)
      {:error, :timeout}
    else
      receive do
        {^port, _} = message ->
          case HarnessIO.port_message(message, state, &translate/2) do
            {:lines, _, %State{stream: %{terminal: {:error, reason}}} = next} ->
              HarnessIO.stop(next)
              {:error, reason}

            {:lines, _, %State{phase: :opening} = next} ->
              handshake(next, deadline)

            {:lines, _, next} ->
              {:ok, next}

            {:exit, status} ->
              {:error, {:acp_exit, state.id, status}}
          end
      after
        wait ->
          HarnessIO.stop(state)
          {:error, :timeout}
      end
    end
  end

  defp probe_handshake(%State{stream: %{port: port}} = state, deadline) do
    wait = deadline - System.monotonic_time(:millisecond)

    if wait <= 0 do
      {:error, :timeout}
    else
      receive do
        {^port, _} = message ->
          case HarnessIO.port_message(message, state, &translate/2) do
            {:lines, _, %State{probe_result: {:ok, _} = result}} ->
              result

            {:lines, _, %State{probe_result: {:error, _} = error}} ->
              error

            {:lines, _, %State{stream: %{terminal: {:error, reason}}}} ->
              {:error, reason}

            {:lines, _, %State{phase: :opening} = next} ->
              probe_handshake(next, deadline)

            {:lines, _, _next} ->
              {:ok, %{models: [], current_model: nil, effort: nil}}

            {:exit, status} ->
              {:error, {:acp_exit, state.id, status}}
          end
      after
        wait ->
          {:error, :timeout}
      end
    end
  end

  defp cleanup_probe(%State{stream: %{port: port, handles: handles}} = state) do
    if port, do: HarnessIO.stop(state)

    if handles != [] do
      HarnessIO.release(handles, :cancel, System.monotonic_time(:millisecond) + @probe_cleanup_ms)
    end

    if port, do: drain_port(port)
    :ok
  end

  defp drain_port(port) do
    receive do
      {^port, _} -> drain_port(port)
    after
      0 -> :ok
    end
  end

  def request(
        {:turn, id, _context},
        from,
        %State{phase: :idle, stream: %{terminal: {:error, reason}}} = state
      ) do
    {:ok, [{:reply, from, :ok}, {:event, id, {:error, reason}}], state}
  end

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
          {:event, id,
           {:resume_id, HarnessIO.session_id(state.session, state.args), length(history)}}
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
        {:stop, {:acp_exit, state.id, status}, state}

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
         %{
           "method" => "session/update",
           "params" => %{
             "sessionId" => sid,
             "update" => %{
               "sessionUpdate" => "available_commands_update",
               "availableCommands" => commands
             }
           }
         },
         %State{session: sid} = state
       )
       when is_list(commands) do
    Helyx.SlashCommands.record(state.core, state.id, state.cwd, commands)
    {[], state}
  end

  defp translate(
         %{
           "method" => "session/update",
           "params" => %{
             "sessionId" => sid,
             "update" => %{
               "sessionUpdate" => "available_commands_update",
               "availableCommands" => commands
             }
           }
         },
         %State{session: nil} = state
       )
       when is_binary(sid) and sid != "" and is_list(commands) do
    {[], %{state | pending_commands: {sid, Enum.take(commands, 400)}}}
  end

  defp translate(
         %{
           "method" => "session/update",
           "params" => %{
             "sessionId" => sid,
             "update" => %{
               "sessionUpdate" => "config_option_update",
               "configOptions" => options
             }
           }
         },
         %State{session: sid, model_confirmed?: true} = state
       )
       when is_list(options) do
    case check_model_unchanged(state, %{"configOptions" => options}) do
      :ok -> {[], state}
      {:error, err} -> {[], HarnessIO.update(state, terminal: {:error, err})}
    end
  end

  defp translate(
         %{"method" => "session/update", "params" => %{"sessionId" => sid, "update" => update}},
         %State{session: sid, phase: {:running, id, _rpc_id}} = state
       ),
       do: update(update, id, state)

  defp translate(_object, state), do: {[], state}

  defp answered("initialize", %{"result" => result}, state) do
    load? =
      not state.probe? and match?(%{"agentCapabilities" => %{"loadSession" => true}}, result)

    {[], open_session(%{state | load?: load?})}
  end

  defp answered(
         "session/new",
         %{"result" => %{"sessionId" => sid} = result},
         %State{probe?: true} = state
       )
       when is_binary(sid) and sid != "" do
    {[], %{state | session: sid, probe_result: {:ok, extract_discovery(state.id, result)}}}
  end

  defp answered("session/new", %{"error" => error} = response, %State{probe?: true} = state) do
    result =
      if auth_error?(error),
        do: {:error, :unauthenticated},
        else: {:error, failure(state, "session/new", response)}

    {[], %{state | probe_result: result}}
  end

  defp answered("session/load", %{"result" => result}, state) do
    result = if is_map(result), do: result, else: %{}

    {[],
     state
     |> Map.put(:session, state.resume)
     |> flush_pending_commands()
     |> opened(result)}
  end

  defp answered("session/load", %{"error" => _}, state),
    do: {[], open_session(%{state | resume: nil, pending_commands: nil})}

  defp answered("session/new", %{"result" => %{"sessionId" => sid} = result}, state)
       when is_binary(sid) and sid != "" do
    {[],
     %{state | session: sid, fresh?: true}
     |> flush_pending_commands()
     |> opened(result)}
  end

  defp answered({tag, config_id, expected}, %{"result" => result}, state)
       when tag in [:set_config_model, :set_config_model_fallback] do
    handle_model_config_reply(result, config_id, expected, state)
  end

  defp answered(
         {:set_config_model_fallback, _config_id, expected},
         %{"error" => %{"code" => -32_601}},
         state
       ) do
    {[],
     rpc(state, {:set_model, expected}, "session/set_model", %{
       sessionId: state.session,
       modelId: expected
     })}
  end

  defp answered({:set_config_model_fallback, _config_id, _expected}, response, state),
    do:
      {[],
       HarnessIO.update(state,
         terminal: {:error, failure(state, "session/set_config_option", response)}
       )}

  defp answered({:set_config_model, _config_id, _expected}, response, state),
    do:
      {[],
       HarnessIO.update(state,
         terminal: {:error, failure(state, "session/set_config_option", response)}
       )}

  defp answered({:set_model, expected}, %{"result" => result}, state) do
    actual = extract_set_model_actual(result)

    if is_binary(actual) and actual != expected do
      {[],
       HarnessIO.update(state, terminal: {:error, model_not_selected(state.id, actual, expected)})}
    else
      state =
        %{state | model_confirmed?: true}
        |> queue_effort_after_model(if(is_map(result), do: result, else: %{}))

      {[], next_step(state)}
    end
  end

  defp answered({:set_model, _expected}, response, state),
    do:
      {[],
       HarnessIO.update(state, terminal: {:error, failure(state, "session/set_model", response)})}

  defp answered(tag, %{"result" => result}, state) when tag in [:set_effort, :set_mode_config] do
    case check_model_unchanged(state, result) do
      :ok -> {[], next_step(state)}
      {:error, err} -> {[], HarnessIO.update(state, terminal: {:error, err})}
    end
  end

  defp answered(tag, response, state) when tag in [:set_effort, :set_mode_config],
    do:
      {[],
       HarnessIO.update(state,
         terminal: {:error, failure(state, "session/set_config_option", response)}
       )}

  defp answered("session/set_mode", _response, state), do: {[], next_step(state)}

  defp answered("session/prompt", response, %State{phase: {:running, id, _rpc_id}} = state) do
    closing =
      for call <- state.open, do: {:event, id, {:tool_result, call, {:error, "not completed"}}}

    replies = if state.interrupt, do: [{:reply, state.interrupt, :ok}], else: []
    state = %{settle(state) | phase: :idle, interrupt: nil, open: MapSet.new()}
    {closing ++ [{:event, id, terminal(state, response)}] ++ replies, state}
  end

  defp answered(method, %{"error" => error} = response, %State{probe?: true} = state) do
    result =
      if auth_error?(error),
        do: {:error, :unauthenticated},
        else: {:error, failure(state, method_name(method), response)}

    {[], %{state | probe_result: result}}
  end

  defp answered(method, response, state),
    do:
      {[],
       HarnessIO.update(state, terminal: {:error, failure(state, method_name(method), response)})}

  defp extract_set_model_actual(%{"currentModelId" => mid}) when is_binary(mid), do: mid
  defp extract_set_model_actual(%{"modelId" => mid}) when is_binary(mid), do: mid

  defp extract_set_model_actual(%{"models" => %{"currentModelId" => mid}}) when is_binary(mid),
    do: mid

  defp extract_set_model_actual(_result), do: nil

  defp method_name(method) when is_binary(method), do: method
  defp method_name({:set_model, _}), do: "session/set_model"
  defp method_name(_other), do: "session/set_config_option"

  defp open_session(%State{resume: sid, load?: true} = state) when is_binary(sid),
    do: rpc(state, "session/load", %{sessionId: sid, cwd: state.cwd, mcpServers: state.servers})

  defp open_session(state),
    do: rpc(state, "session/new", %{cwd: state.cwd, mcpServers: state.servers})

  defp flush_pending_commands(%State{session: sid, pending_commands: {sid, commands}} = state) do
    Helyx.SlashCommands.record(state.core, state.id, state.cwd, commands)
    %{state | pending_commands: nil}
  end

  defp flush_pending_commands(state), do: %{state | pending_commands: nil}

  defp opened(state, result) do
    discovered = extract_discovery(state.id, result)
    state = %{state | initial_options: result["configOptions"]}
    state = if discovered.models != [], do: %{state | discovered: discovered}, else: state

    case plan_model_steps(state, result) do
      {:ok, model_steps} ->
        mode_steps = plan_mode_steps(state.plan?, result)
        next_step(%{state | steps: model_steps ++ mode_steps})

      {:error, err} ->
        HarnessIO.update(state, terminal: {:error, err})
    end
  end

  defp plan_model_steps(%State{model: nil}, _result), do: {:ok, []}

  defp plan_model_steps(%State{model: model, id: id}, result) do
    case find_config_option(result["configOptions"], "model") do
      %{} = opt ->
        config_id = option_id(opt)
        offered = opt |> flatten_options() |> Enum.map(& &1.value)

        if offered != [] and model not in offered do
          {:error,
           %ProviderError{
             provider: id,
             kind: "model_unavailable",
             text: "model #{model} is not available for #{id}"
           }}
        else
          {:ok, [{:set_config_model, config_id, model}]}
        end

      nil ->
        plan_legacy_model_steps(model, id, result["models"])
    end
  end

  defp plan_legacy_model_steps(model, id, %{"availableModels" => available})
       when is_list(available) do
    offered = for %{"modelId" => mid} <- available, is_binary(mid) and mid != "", do: mid

    if offered != [] and model not in offered do
      {:error,
       %ProviderError{
         provider: id,
         kind: "model_unavailable",
         text: "model #{model} is not available for #{id}"
       }}
    else
      {:ok, [{:set_model, model}]}
    end
  end

  defp plan_legacy_model_steps(model, _id, _models),
    do: {:ok, [{:set_config_model_fallback, "model", model}]}

  defp handle_model_config_reply(result, config_id, expected, state) when is_map(result) do
    case confirm_config_model(result, config_id, expected) do
      :ok ->
        state = queue_effort_after_model(%{state | model_confirmed?: true}, result)
        {[], next_step(state)}

      {:error, actual} ->
        {[],
         HarnessIO.update(state,
           terminal: {:error, model_not_selected(state.id, actual, expected)}
         )}
    end
  end

  defp handle_model_config_reply(_result, _config_id, expected, state) do
    {[], HarnessIO.update(state, terminal: {:error, model_not_selected(state.id, nil, expected)})}
  end

  defp check_model_unchanged(%State{model: nil}, _result), do: :ok

  defp check_model_unchanged(%State{model: expected, id: id}, %{"configOptions" => options})
       when is_list(options) do
    case find_config_option(options, "model") do
      nil ->
        :ok

      %{"currentValue" => ^expected} ->
        :ok

      %{"currentValue" => actual} when is_binary(actual) ->
        {:error, model_not_selected(id, actual, expected)}

      _other ->
        {:error, model_not_selected(id, nil, expected)}
    end
  end

  defp check_model_unchanged(_state, _result), do: :ok

  defp model_not_selected(provider, actual, expected) when is_binary(actual) do
    %ProviderError{
      provider: provider,
      kind: "model_not_selected",
      text: "agent selected #{actual} instead of #{expected}"
    }
  end

  defp model_not_selected(provider, _actual, expected) do
    %ProviderError{
      provider: provider,
      kind: "model_not_selected",
      text: "agent did not confirm model #{expected}"
    }
  end

  defp plan_effort_steps(nil, _options), do: []

  defp plan_effort_steps(effort, options) do
    case find_config_option(options, "thought_level") do
      %{} = opt ->
        config_id = option_id(opt)
        wanted = String.downcase(effort)

        case Enum.find(flatten_options(opt), &(String.downcase(&1.value) == wanted)) do
          %{value: value} -> [{:set_effort, config_id, value}]
          nil -> []
        end

      nil ->
        []
    end
  end

  defp queue_effort_after_model(%State{effort: nil} = state, _result), do: state

  defp queue_effort_after_model(%State{effort: effort, steps: steps} = state, result) do
    options =
      if Map.has_key?(result, "configOptions"),
        do: result["configOptions"],
        else: state.initial_options

    %{state | steps: plan_effort_steps(effort, options) ++ steps}
  end

  defp plan_mode_steps(false, _result), do: []

  defp plan_mode_steps(true, %{"modes" => %{"availableModes" => modes}}) when is_list(modes) do
    if Enum.any?(modes, &match?(%{"id" => "plan"}, &1)), do: [{:set_mode, "plan"}], else: []
  end

  defp plan_mode_steps(true, result) do
    case find_config_option(result["configOptions"], "mode") do
      %{} = opt ->
        config_id = option_id(opt)

        case Enum.find(flatten_options(opt), &(String.downcase(&1.value) == "plan")) do
          %{value: value} -> [{:set_mode_config, config_id, value}]
          nil -> []
        end

      nil ->
        []
    end
  end

  defp next_step(%State{stream: %{terminal: {:error, _}}} = state), do: state

  defp next_step(%State{steps: []} = state), do: %{state | phase: :idle}

  defp next_step(%State{steps: [{:set_config_model, config_id, model} | rest]} = state) do
    params = %{sessionId: state.session, configId: config_id, value: model}

    rpc(
      %{state | steps: rest},
      {:set_config_model, config_id, model},
      "session/set_config_option",
      params
    )
  end

  defp next_step(%State{steps: [{:set_config_model_fallback, config_id, model} | rest]} = state) do
    params = %{sessionId: state.session, configId: config_id, value: model}

    rpc(
      %{state | steps: rest},
      {:set_config_model_fallback, config_id, model},
      "session/set_config_option",
      params
    )
  end

  defp next_step(%State{steps: [{:set_model, model} | rest]} = state) do
    rpc(%{state | steps: rest}, {:set_model, model}, "session/set_model", %{
      sessionId: state.session,
      modelId: model
    })
  end

  defp next_step(%State{steps: [{tag, config_id, value} | rest]} = state)
       when tag in [:set_effort, :set_mode_config] do
    params = %{sessionId: state.session, configId: config_id, value: value}
    rpc(%{state | steps: rest}, tag, "session/set_config_option", params)
  end

  defp next_step(%State{steps: [{:set_mode, mode} | rest]} = state) do
    rpc(%{state | steps: rest}, "session/set_mode", %{sessionId: state.session, modeId: mode})
  end

  defp confirm_config_model(%{"configOptions" => options}, config_id, expected)
       when is_list(options) do
    opt =
      Enum.find(options, &(option_id(&1) == config_id)) ||
        find_config_option(options, "model")

    case opt do
      %{"currentValue" => ^expected} -> :ok
      %{"currentValue" => actual} when is_binary(actual) -> {:error, actual}
      _other -> {:error, nil}
    end
  end

  defp confirm_config_model(_result, _config_id, _expected), do: {:error, nil}

  @doc false
  def extract_discovery(provider_id, result) when is_map(result) do
    {models, current_model} =
      case find_config_option(result["configOptions"], "model") do
        %{} = opt ->
          {opt |> flatten_options() |> normalize_models(provider_id),
           non_empty_string(opt["currentValue"])}

        nil ->
          {extract_legacy_models(provider_id, result["models"]),
           extract_legacy_current_model(result["models"])}
      end

    effort = extract_effort(result["configOptions"])
    %{models: models, current_model: current_model, effort: effort}
  end

  def extract_discovery(_provider_id, _result), do: %{models: [], current_model: nil, effort: nil}

  defp extract_legacy_current_model(%{"currentModelId" => mid}), do: non_empty_string(mid)
  defp extract_legacy_current_model(_other), do: nil

  defp extract_legacy_models(provider_id, %{"availableModels" => list}) when is_list(list) do
    list
    |> Enum.flat_map(fn
      %{"modelId" => id} = m when is_binary(id) ->
        [%{value: id, name: m["name"]}]

      _other ->
        []
    end)
    |> normalize_models(provider_id)
  end

  defp extract_legacy_models(_provider_id, _other), do: []

  defp normalize_models(items, provider_id) do
    items
    |> Enum.reduce([], fn item, acc ->
      id = String.trim(item.value)

      if valid_model_id?(provider_id, id) do
        name = clean_display_name(item.name)
        [{id, %ModelInfo{name: name}} | acc]
      else
        acc
      end
    end)
    |> Enum.reverse()
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.take(@max_models)
  end

  defp extract_effort(options) when is_list(options) do
    case find_config_option(options, "thought_level") do
      %{} = opt -> parse_effort_option(opt)
      nil -> nil
    end
  end

  defp extract_effort(_other), do: nil

  defp parse_effort_option(opt) do
    levels =
      opt
      |> flatten_options()
      |> Enum.map(&(&1.value |> String.trim() |> String.downcase()))
      |> Enum.filter(&Regex.match?(@effort_rule, &1))
      |> Enum.uniq()
      |> Enum.take(@max_efforts)

    if levels == [] do
      nil
    else
      {levels, matching_default(opt["currentValue"], levels)}
    end
  end

  defp matching_default(val, levels) when is_binary(val) do
    norm = val |> String.trim() |> String.downcase()
    if norm in levels, do: norm, else: nil
  end

  defp matching_default(_val, _levels), do: nil

  defp find_config_option(options, key) when is_list(options) do
    Enum.find(options, &(is_map(&1) and is_binary(option_id(&1)) and &1["category"] == key)) ||
      Enum.find(options, &(is_map(&1) and option_id(&1) == key))
  end

  defp find_config_option(_other, _key), do: nil

  defp option_id(%{"id" => id}) when is_binary(id) and id != "", do: id
  defp option_id(%{"configId" => id}) when is_binary(id) and id != "", do: id
  defp option_id(_other), do: nil

  defp flatten_options(%{"options" => options}) when is_list(options) do
    Enum.flat_map(options, fn
      %{"value" => value} = opt when is_binary(value) ->
        [%{value: value, name: opt["name"]}]

      %{"options" => nested} when is_list(nested) ->
        for %{"value" => value} = opt <- nested,
            is_binary(value),
            do: %{value: value, name: opt["name"]}

      _other ->
        []
    end)
  end

  defp flatten_options(_other), do: []

  defp valid_model_id?(provider_id, id) do
    byte_size(id) in 1..@max_id_bytes and
      match?({:ok, _}, Helyx.ModelRef.parse("#{provider_id}/#{id}"))
  end

  defp clean_display_name(name) when is_binary(name) do
    clean =
      name
      |> String.replace(~r/[\x00-\x1f\x7f]+/, " ")
      |> String.trim()
      |> Helyx.Text.cap(@max_name_bytes, :head)

    if clean == "", do: nil, else: clean
  end

  defp clean_display_name(_other), do: nil

  defp auth_error?(%{"code" => -32_000}), do: true

  defp auth_error?(%{"message" => msg}) when is_binary(msg),
    do: Regex.match?(@auth_error_rule, msg)

  defp auth_error?(_other), do: false

  defp terminal(_state, %{"result" => %{"stopReason" => reason}})
       when reason in ["end_turn", "max_turn_requests"],
       do: {:done, %{stop_reason: :end_turn, usage: nil}}

  defp terminal(_state, %{"result" => %{"stopReason" => "max_tokens"}}),
    do: {:done, %{stop_reason: :max_tokens, usage: nil}}

  defp terminal(_state, %{"result" => %{"stopReason" => "refusal"}}),
    do: {:done, %{stop_reason: :refused, usage: nil}}

  defp terminal(state, response), do: {:error, failure(state, "session/prompt", response)}

  defp failure(state, _method, %{"result" => %{"stopReason" => reason}})
       when is_binary(reason),
       do: %ProviderError{provider: state.id, kind: reason, text: "the turn ended: " <> reason}

  defp failure(state, method, response) do
    text = get_in(response, ["error", "message"])
    text = if is_binary(text), do: text, else: "unexpected response"
    ProviderError.reason(state.id, method, text, {:acp, method, ""})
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

  defp rpc(state, method, params), do: rpc(state, method, method, params)

  defp rpc(state, tag, method, params) do
    {rpc_id, state} = open(state, tag)
    send_line(state, %{id: rpc_id, method: method, params: params})
    state
  end

  defp open(%State{next_id: rpc_id} = state, method),
    do: {rpc_id, %{state | next_id: rpc_id + 1, due: Map.put(state.due, rpc_id, method)}}

  defp send_line(state, map),
    do: HarnessIO.write(state, [JSON.encode!(Map.put(map, :jsonrpc, "2.0")), "\n"])
end
