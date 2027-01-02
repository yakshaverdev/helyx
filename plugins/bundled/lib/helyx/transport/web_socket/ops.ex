defmodule Helyx.Transport.WebSocket.Ops do
  @moduledoc false

  alias Helyx.Session
  alias Helyx.Transport.WebSocket.{Bounds, Extension, Outbound, ProductExtensions, Wire}

  @default_tail 200
  @max_effort_bytes Bounds.get("effort_bytes")
  @push_ops ~w(push.register push.unregister)
  @max_name_bytes 64

  @prompt_params %{
    "session" => {:required, :session},
    "text" => {:optional, :string},
    "content" => {:optional, :content},
    "origin" => {:optional, :origin}
  }

  @start_params %{
    "cwd" => {:optional, :opt_string},
    "model" => {:optional, :string},
    "effort" => {:optional, :effort},
    "permission_mode" => {:optional, :permission_mode},
    "interaction_mode" => {:optional, :interaction_mode}
  }

  @fork_params Map.merge(@start_params, %{
                 "session" => {:required, :string},
                 "at" => {:optional, :string}
               })

  @hub_ops ~w(hub.records.get hub.records.update hub.records.delete
              hub.records.search hub.projects.list hub.projects.create
              hub.projects.update hub.projects.delete
              hub.schedules.list hub.schedules.create hub.schedules.delete
              hub.subscriptions.list hub.subscriptions.create hub.subscriptions.delete
              session.organize)

  @ops Map.new(@hub_ops, &{&1, [run: true]})
       |> Map.merge(%{
         "sessions.live" => [params: nil],
         "providers.list" => [params: %{}],
         "commands.list" => [
           params: %{
             "cwd" => {:optional, :string},
             "provider" => {:optional, :name}
           }
         ],
         "sessions.saved" => [
           params: %{
             "cwd" => {:optional, :string},
             "after" => {:optional, :string},
             "limit" => {:optional, :int}
           },
           slot: true
         ],
         "sessions.search" => [
           params: %{
             "query" => {:required, :string},
             "cwd" => {:optional, :string},
             "limit" => {:optional, :int}
           }
         ],
         "session.aside" => [
           params: %{
             "session" => {:required, :string},
             "text" => {:required, :string},
             "model" => {:optional, :string}
           }
         ],
         "session.handoff" => [
           params: %{
             "session" => {:required, :string},
             "goal" => {:optional, :string},
             "model" => {:optional, :string}
           }
         ],
         "start" => [params: @start_params, deadline: :infinity],
         "resume" => [params: nil, deadline: :infinity],
         "fork" => [params: @fork_params, deadline: :infinity],
         "push.register" => [
           params: %{
             "device_id" => {:required, :string},
             "token" => {:required, :string},
             "platform" => {:optional, :string}
           }
         ],
         "push.unregister" => [params: %{"device_id" => {:required, :string}}],
         "prompt" => [params: @prompt_params],
         "steer" => [params: @prompt_params],
         "follow_up" => [params: @prompt_params],
         "subscribe" => [
           params: %{
             "session" => {:required, :session},
             "tail" => {:optional, :int},
             "after" => {:optional, :after},
             "answers" => {:optional, :bool}
           },
           slot: true
         ],
         "unsubscribe" => [],
         "history" => [
           params: %{
             "session" => {:required, :session},
             "instance_id" => {:required, :string},
             "before" => {:required, :string},
             "limit" => {:optional, :int}
           },
           slot: true
         ],
         "abort" => [params: %{"session" => {:required, :session}}],
         "set_model" => [
           params: %{
             "session" => {:required, :session},
             "model" => {:required, :string},
             "effort" => {:optional, :effort}
           }
         ],
         "set_mode" => [
           params: %{
             "session" => {:required, :session},
             "permission_mode" => {:optional, :permission_mode},
             "interaction_mode" => {:optional, :interaction_mode}
           }
         ],
         "compact" => [],
         "stop" => [params: %{"session" => {:required, :session}}],
         "answer" => [],
         "pair.create" => [],
         "pair.revoke" => [],
         "pair.list" => []
       })

  @core_errors ~w(session_not_found too_many_sessions invalid_cwd not_found invalid_utf8
                  invalid_origin queue_full turn_running turn_suspended text_too_large instance_changed
                  unknown_message invalid_answer not_waiting)a

  # Explicit atom table so fresh VMs never crash on `String.to_existing_atom/1` before session modules load.
  @option_atoms %{
    "after" => :after,
    "answer" => :answer,
    "answers" => :answers,
    "ask_id" => :ask_id,
    "at" => :at,
    "before" => :before,
    "cwd" => :cwd,
    "effort" => :effort,
    "id" => :id,
    "instance_id" => :instance_id,
    "interaction_mode" => :interaction_mode,
    "limit" => :limit,
    "model" => :model,
    "origin" => :origin,
    "permission_mode" => :permission_mode,
    "session" => :session,
    "tail" => :tail,
    "text" => :text
  }

  @core_codes Enum.map(@core_errors, &Atom.to_string/1)

  @modes %{
    permission_mode: Map.new(Helyx.Session.Input.permission_modes(), &{Atom.to_string(&1), &1}),
    interaction_mode: Map.new(Helyx.Session.Input.interaction_modes(), &{Atom.to_string(&1), &1})
  }

  def reserved?(op),
    do: Map.has_key?(@ops, op) or String.starts_with?(op, ~w(pair. records. hub.))

  def start_params, do: @start_params

  @spec deadline(String.t()) :: pos_integer() | :infinity
  def deadline(op), do: Keyword.get(facts(op), :deadline, Bounds.deadline(op))

  def slot?(op), do: fact(op, :slot)
  def run?(op), do: fact(op, :run)

  # Large-result ops acquire the encoder slot before starting the deadline timer.
  def within(conn, out, id, %{slot?: slot?, deadline: ms}, body) do
    if slot?, do: Outbound.slot(out)
    timer = ms != :infinity && Process.send_after(conn, {:deadline, self(), id}, ms)

    try do
      body.()
    after
      if timer, do: Process.cancel_timer(timer)
    end
  end

  def error(op, code) do
    if Outbound.transport_code?(code) and (op == "subscribe" or code not in @core_codes),
      do: Outbound.error(code),
      else: {:error, code, String.replace(code, "_", " ")}
  end

  def run(call) do
    call.() |> result()
  catch
    :exit, {:timeout, _call} -> Outbound.error("timeout")
  end

  @spec load(Helyx.Core.name(), String.t(), map()) ::
          :ok | {:error, String.t(), String.t()}
  def load(core, op, %{"session" => id}) when op in ~w(prompt steer follow_up) do
    session = %Session{id: id, core: core}

    if Session.pid(session) do
      :ok
    else
      case plain_load(core, op, session) do
        {:ok, _session} -> :ok
        error -> error
      end
    end
  end

  def load(_core, _op, _params), do: :ok

  defp plain_load(core, op, %Session{id: id}) do
    case Helyx.Sessions.resume(core, id: id, permission_mode: :supervised) do
      {:ok, session, _origin} -> {:ok, session}
      {:error, reason} when reason in [:not_found, :invalid_id] -> error(op, "session_not_found")
      {:error, _reason} -> Outbound.error("failed")
    end
  end

  def bind(state, op, params) do
    case Extension.resolve_op(state, op) do
      nil ->
        bind_builtin(state, op, params, false)

      :reloading ->
        bind_builtin(state, op, params, true)

      {:static, spec} ->
        bind_extension(state, op, params, spec, nil)

      {:dynamic, gen, spec} ->
        bind_extension(state, op, params, spec, gen)
    end
  end

  @doc false
  def cast_extension_params(core, params_spec, params) when is_map(params),
    do: typed(core, params_spec, params)

  def cast_extension_params(_core, _params_spec, _params), do: :bad_params

  defp bind_builtin(state, op, params, reloading?) do
    case builtin(state, op, params) do
      {:ok, call} ->
        {:ok, %{call: call, access: nil, slot?: slot?(op), deadline: deadline(op)}}

      :unknown_op when reloading? ->
        :unavailable

      other ->
        other
    end
  end

  defp bind_extension(state, op, params, spec, dynamic_gen) do
    with {:ok, values} <- typed(state.core, spec.params, params) do
      {env, slot?, deadline} = bind_extension_target(state, op, values, spec)
      call = fn -> extension_call(spec, op, values, env, dynamic_gen) end
      {:ok, %{call: call, access: spec.access, slot?: slot?, deadline: deadline}}
    end
  end

  defp bind_extension_target(state, "ui.surface_invoke", %{"op" => target_op}, spec)
       when is_binary(target_op) do
    resolved = Extension.resolve_op(state, target_op)
    env = Map.put(extension_env(state, "ui.surface_invoke"), :surface_target, resolved)

    {slot?, deadline} =
      case resolved do
        {:static, inner} -> {inner.slot?, inner.deadline}
        {:dynamic, _gen, inner} -> {inner.slot?, inner.deadline}
        _other -> {spec.slot?, spec.deadline}
      end

    {env, slot?, deadline}
  end

  defp bind_extension_target(state, op, _values, spec) do
    {extension_env(state, op), spec.slot?, spec.deadline}
  end

  defp extension_env(state, "ui.surface_invoke") do
    %{
      core: state.core,
      extensions: Map.get(state, :extensions, %{ops: %{}}),
      authorize: Map.get(state, :authorize, fn _target, _params -> :ok end)
    }
  end

  defp extension_env(state, _op), do: %{core: state.core}

  defp extension_call(spec, op, values, %{core: core} = env, dynamic_gen) do
    if dynamic_gen == nil or ProductExtensions.current?(core, dynamic_gen) do
      case spec.module.run(op, values, env, spec.opts) do
        {:error, code} when is_atom(code) -> error(op, Atom.to_string(code))
        other -> other
      end
    else
      {:error, "unavailable", "product reloaded or entered safe mode"}
    end
  end

  defp builtin(env, op, params) when op in @push_ops, do: push(env.push, op, params)

  defp builtin(%{core: core} = env, "start", params) do
    {extensions, dynamic_gen} = Extension.merged_start(env)

    with {:ok, values} <- typed(core, extensions.start_params, params) do
      {:ok, fn -> start(core, values, extensions, dynamic_gen) end}
    end
  end

  defp builtin(env, op, params), do: check(env.core, op, params)

  defp start(core, values, extensions, dynamic_gen) do
    if dynamic_gen == nil or ProductExtensions.current?(core, dynamic_gen) do
      with {:ok, values, extra} <- Extension.prepare(extensions, values, %{core: core}),
           core_values = Map.take(values, Map.keys(@start_params)),
           {:ok, result} <- start_session(core, core_values) do
        {:ok, Map.merge(extra, result)}
      end
    else
      {:error, "unavailable", "product reloaded or entered safe mode"}
    end
  end

  defp start_session(core, values) do
    core |> Helyx.Sessions.start(keyword(values)) |> started()
  end

  defp push(server, op, params) do
    with {:ok, spec} <- params_spec(op),
         {:ok, values} <- typed(nil, spec, params),
         do: {:ok, fn -> push_call(server, op, values) end}
  end

  defp push_call(nil, _op, _values),
    do: {:error, "unavailable", "no push server is configured"}

  defp push_call(server, "push.register", values) do
    opts = if platform = values["platform"], do: [platform: platform], else: []

    case Helyx.Push.register(server, values["device_id"], values["token"], opts) do
      :ok -> :ok
      {:error, reason} when reason in [:device_id, :token, :platform] -> :bad_params
      {:error, :full} -> {:error, "failed", "the server holds as many devices as it may"}
      {:error, reason} -> {:error, "failed", Helyx.Reason.text(reason)}
    end
  end

  defp push_call(server, "push.unregister", values) do
    case Helyx.Push.unregister(server, values["device_id"]) do
      :ok -> :ok
      {:error, reason} -> {:error, "failed", Helyx.Reason.text(reason)}
    end
  end

  def check(core, op, params) when op in ~w(sessions.live resume compact answer),
    do: check_special(core, op, params)

  def check(core, op, params) when op in ~w(prompt steer follow_up) do
    with {:ok, spec} <- params_spec(op),
         {:ok, values} <- typed(core, spec, params),
         {:ok, payload} <- prompt_payload(values) do
      {:ok, call(core, op, Map.put(values, "payload", payload))}
    end
  end

  def check(core, op, params) do
    with {:ok, spec} <- params_spec(op),
         {:ok, values} <- typed(core, spec, params) do
      {:ok, call(core, op, values)}
    end
  end

  defp prompt_payload(%{"content" => {:deferred_error, _} = err}), do: {:ok, err}

  defp prompt_payload(%{"text" => text, "content" => content}) when is_list(content) do
    blocks = if text == "", do: content, else: [%Helyx.Message.Text{text: text} | content]
    validate_prompt_blocks(blocks)
  end

  defp prompt_payload(%{"content" => content}) when is_list(content),
    do: validate_prompt_blocks(content)

  defp prompt_payload(%{"text" => text}) when is_binary(text), do: {:ok, text}
  defp prompt_payload(_values), do: :bad_params

  defp validate_prompt_blocks(blocks) do
    case Helyx.Message.Content.validate_user_blocks(blocks) do
      {:ok, valid} -> {:ok, valid}
      {:error, :text_too_large} -> {:ok, {:deferred_error, :text_too_large}}
      {:error, :invalid_utf8} -> {:ok, {:deferred_error, :invalid_utf8}}
      {:error, :invalid_content} -> :bad_params
    end
  end

  defp check_special(core, "sessions.live", params) do
    with :ok <- keys(params, [], []) do
      {:ok, fn -> {:ok, %{"sessions" => Enum.map(Helyx.Sessions.list_live(core), &live/1)}} end}
    end
  end

  defp check_special(core, "resume", params) do
    with {:ok, opts} <- resume_opts(params),
         do:
           {:ok,
            fn ->
              core
              |> Helyx.Sessions.resume(Keyword.merge(opts, permission_mode: :supervised))
              |> started()
            end}
  end

  defp check_special(core, "compact", params) do
    with :ok <- keys(params, ~w(session), ~w(text)),
         {:ok, session} <- session(core, params),
         {:ok, text} <- string(Map.get(params, "text", "")),
         do: {:ok, fn -> Session.compact(session, text) end}
  end

  # Validate answer bounds before spawning the worker so oversized answers are never retained.
  defp check_special(core, "answer", params) do
    with :ok <- keys(params, ~w(session ask_id answer), []),
         {:ok, session} <- session(core, params),
         {:ok, ask_id} <- string(params["ask_id"]),
         {:ok, answer} <- object(params["answer"]) do
      case Session.check_answer(answer) do
        :ok -> {:ok, fn -> Session.answer(session, ask_id, answer) end}
        error -> {:ok, fn -> error end}
      end
    end
  end

  def subscribe_params(core, params) do
    with {:ok, spec} <- params_spec("subscribe"),
         {:ok, values} <- typed(core, spec, params) do
      opts = values |> Map.take(["tail", "answers"]) |> keyword()
      opts = if after_ = values["after"], do: Keyword.put(opts, :after, after_), else: opts
      # Default wire tail avoids sending the full transcript when omitted.
      {:ok, values["session"], Keyword.put_new(opts, :tail, @default_tail)}
    end
  end

  defp call(core, "fork", values) do
    {source_id, opts_map} = Map.pop!(values, "session")

    fn ->
      core
      |> Helyx.Sessions.fork(source_id, keyword(opts_map))
      |> forked()
    end
  end

  defp call(core, "sessions.saved", values),
    do: fn -> saved_page(Helyx.Sessions.list_saved(core, keyword(values))) end

  defp call(core, "sessions.search", values) do
    fn -> search(core, values) end
  end

  defp call(core, "session.aside", values) do
    fn ->
      core
      |> Helyx.Aside.ask(values["session"], values["text"], model(values))
      |> utility("session.aside", &%{"text" => &1})
    end
  end

  defp call(core, "session.handoff", values) do
    fn ->
      session = values["session"]
      opts = model(values) ++ if goal = values["goal"], do: [goal: goal], else: []

      core
      |> Helyx.Handoff.draft(session, opts)
      |> utility("session.handoff", &%{"prompt" => &1, "source_session" => session})
    end
  end

  defp call(core, "providers.list", _values) do
    fn ->
      providers =
        Enum.flat_map(Helyx.Core.plugins(core, Helyx.Provider), &providers(core, &1))

      {:ok, %{"providers" => providers}}
    end
  end

  defp call(core, "commands.list", values), do: fn -> commands_list(core, values) end

  defp call(_core, op, %{"payload" => {:deferred_error, reason}})
       when op in ~w(prompt steer follow_up),
       do: fn -> {:error, reason} end

  defp call(core, op, values) when op in ~w(prompt steer follow_up) do
    fn ->
      session = values["session"]
      payload = values["payload"]

      Helyx.Send.text(
        session,
        &send_session_payload(&1, String.to_existing_atom(op), payload, origin(values)),
        fn -> plain_load(core, op, session) end
      )
    end
  end

  defp call(_core, "history", values) do
    fn ->
      page(
        Session.history(
          values["session"],
          values["instance_id"],
          values["before"],
          limit(values)
        )
      )
    end
  end

  defp call(_core, "abort", values), do: fn -> Session.abort(values["session"]) end

  defp call(_core, "set_model", values) do
    opts = values |> Map.take(["effort"]) |> keyword()
    fn -> Session.set_model(values["session"], values["model"], opts) end
  end

  defp call(_core, "set_mode", values) do
    {session, modes} = Map.pop(values, "session")
    fn -> Session.set_mode(session, keyword(modes)) end
  end

  defp call(_core, "stop", values),
    do: fn -> stopped(Helyx.Sessions.stop(values["session"])) end

  defp commands_list(core, %{"cwd" => raw} = values) do
    with {:ok, cwd} <- Helyx.Session.Input.cwd(raw),
         true <- Path.type(cwd) == :absolute and File.dir?(cwd) do
      {:ok, %{"commands" => Helyx.SlashCommands.list(core, cwd, provider: values["provider"])}}
    else
      _ -> {:error, :invalid_cwd}
    end
  end

  defp commands_list(core, values) do
    {:ok, %{"commands" => Helyx.SlashCommands.list(core, nil, provider: values["provider"])}}
  end

  defp params_spec(op) do
    case Map.fetch(@ops, op) do
      {:ok, facts} ->
        case Keyword.fetch(facts, :params) do
          {:ok, %{} = spec} -> {:ok, spec}
          _ -> :unknown_op
        end

      :error ->
        :unknown_op
    end
  end

  @doc false
  def cast_params(core, spec, params) when is_map(spec) and is_map(params) do
    typed(core, spec, params)
  end

  def cast_params(_core, _spec, _params), do: :bad_params

  defp typed(core, spec, params) do
    if Enum.all?(spec, fn {key, {need, _}} -> need == :optional or Map.has_key?(params, key) end) and
         Enum.all?(Map.keys(params), &Map.has_key?(spec, &1)) do
      Enum.reduce_while(params, {:ok, %{}}, &cast_param(core, spec, &1, &2))
    else
      :bad_params
    end
  end

  defp cast_param(core, spec, {key, value}, {:ok, values}) do
    {_need, type} = Map.fetch!(spec, key)

    case cast(core, type, value) do
      {:ok, value} -> {:cont, {:ok, Map.put(values, key, value)}}
      :bad_params -> {:halt, :bad_params}
    end
  end

  defp cast(_core, caster, value) when is_function(caster, 1) do
    case caster.(value) do
      {:ok, _} = ok -> ok
      _ -> :bad_params
    end
  rescue
    _ -> :bad_params
  catch
    _kind, _reason -> :bad_params
  end

  defp cast(_core, :string, value) when is_binary(value), do: {:ok, value}
  defp cast(_core, :opt_string, nil), do: {:ok, nil}
  defp cast(_core, :opt_string, value) when is_binary(value), do: {:ok, value}
  defp cast(_core, :int, value) when is_integer(value), do: {:ok, value}
  defp cast(_core, :bool, value) when is_boolean(value), do: {:ok, value}
  defp cast(_core, :object, value) when is_map(value), do: {:ok, value}

  defp cast(_core, :content, list) when is_list(list) and list != [] do
    case Helyx.Message.Content.decode_user_blocks(list) do
      {:ok, blocks} -> {:ok, blocks}
      {:error, :text_too_large} -> {:ok, {:deferred_error, :text_too_large}}
      {:error, :invalid_utf8} -> {:ok, {:deferred_error, :invalid_utf8}}
      {:error, :invalid_content} -> :bad_params
    end
  end

  defp cast(_core, :name, name) when is_binary(name) and byte_size(name) in 1..@max_name_bytes do
    if name =~ ~r/\A[A-Za-z0-9_.-]+\z/, do: {:ok, name}, else: :bad_params
  end

  defp cast(_core, :effort, effort)
       when is_binary(effort) and byte_size(effort) in 1..@max_effort_bytes do
    if effort =~ ~r/\A[a-z0-9_-]+\z/, do: {:ok, effort}, else: :bad_params
  end

  defp cast(_core, :strings, list) when is_list(list) do
    if Enum.all?(list, &is_binary/1), do: {:ok, list}, else: :bad_params
  end

  defp cast(core, :session, id) when is_binary(id),
    do: {:ok, %Session{id: id, core: core}}

  defp cast(_core, kind, mode) when is_map_key(@modes, kind) do
    case Map.fetch(@modes[kind], mode) do
      {:ok, mode} -> {:ok, mode}
      :error -> :bad_params
    end
  end

  defp cast(_core, :origin, nil), do: {:ok, nil}

  defp cast(_core, :origin, %{"kind" => "product", "id" => id} = origin)
       when map_size(origin) == 2 and is_binary(id),
       do: {:ok, %{kind: :product, id: id}}

  defp cast(_core, :after, nil), do: {:ok, nil}

  defp cast(_core, :after, %{"instance_id" => instance_id, "seq" => seq} = after_)
       when map_size(after_) == 2 and is_binary(instance_id) and is_integer(seq) and seq >= 0,
       do: {:ok, {instance_id, seq}}

  defp cast(_core, _type, _value), do: :bad_params

  defp keyword(values),
    do: Enum.map(values, fn {key, value} -> {Map.fetch!(@option_atoms, key), value} end)

  defp origin(%{"origin" => origin}) when origin != nil, do: [origin: origin]
  defp origin(_values), do: []

  defp limit(%{"limit" => limit}), do: [limit: limit]
  defp limit(_values), do: []

  defp resume_opts(%{"id" => id} = params) when map_size(params) == 1 and is_binary(id),
    do: {:ok, id: id}

  defp resume_opts(%{"cwd" => cwd} = params) when map_size(params) == 1 and is_binary(cwd),
    do: {:ok, cwd: cwd}

  defp resume_opts(_params), do: :bad_params

  defp keys(params, required, optional) do
    if Enum.all?(required, &Map.has_key?(params, &1)) and
         Enum.all?(Map.keys(params), &(&1 in required or &1 in optional)),
       do: :ok,
       else: :bad_params
  end

  defp session(core, %{"session" => id}) when is_binary(id),
    do: {:ok, %Session{id: id, core: core}}

  defp session(_core, _params), do: :bad_params

  defp string(value) when is_binary(value), do: {:ok, value}
  defp string(_value), do: :bad_params

  defp object(value) when is_map(value), do: {:ok, value}
  defp object(_value), do: :bad_params

  defp forked({:error, :invalid_id}), do: {:error, :not_found}
  defp forked(other), do: started(other)

  defp started({:ok, %Session{id: id}, _origin}), do: {:ok, %{"session" => id}}
  defp started({:ok, %Session{id: id}}), do: {:ok, %{"session" => id}}
  defp started({:error, reason}) when reason in @core_errors, do: {:error, reason}
  defp started({:error, {:invalid_model_ref, _}} = error), do: error
  defp started({:error, {:unknown_provider, _}} = error), do: error

  defp started({:error, reason}) do
    Helyx.Reason.log_term("wire start failed", reason)
    {:error, "start_failed", Helyx.Reason.text(reason)}
  end

  defp live(%Helyx.Sessions.Live{} = live) do
    %{
      "id" => live.id,
      "instance_id" => live.instance_id,
      "cwd" => live.cwd,
      "model" => live.model,
      "status" => Atom.to_string(live.status)
    }
  end

  # A provider of several ids gives the `status/2` (or `status/1`) of each registered id.
  # A provider with no `status` callback (a test or product plugin) is an API provider that needs no key.
  defp providers(core, module) do
    ids = Helyx.Core.provider_ids_for(core, module)
    multi? = function_exported?(module, :ids, 1) or function_exported?(module, :ids, 0)

    for id <- ids, do: provider(id, provider_status(core, module, id, multi?))
  end

  defp provider_status(core, module, id, true) do
    cond do
      function_exported?(module, :status, 2) -> module.status(id, core)
      function_exported?(module, :status, 1) -> module.status(id)
      true -> %{kind: :api, available: true, models: []}
    end
  end

  defp provider_status(core, module, _id, false) do
    cond do
      function_exported?(module, :status, 1) -> module.status(core: core)
      function_exported?(module, :status, 0) -> module.status()
      true -> %{kind: :api, available: true, models: []}
    end
  end

  @provider_reasons [:not_found, :unauthenticated, :no_models, :unavailable]

  defp provider(id, status) do
    base = %{
      "id" => id,
      "kind" => Atom.to_string(status.kind),
      "available" => status.available,
      "models" => status.models,
      "model_info" => status |> Map.get(:model_info, []) |> Enum.map(&model_info/1)
    }

    case Map.get(status, :reason) do
      reason when reason in @provider_reasons -> Map.put(base, "reason", Atom.to_string(reason))
      _other -> base
    end
  end

  defp model_info(info) do
    %{
      "id" => info.id,
      "display_name" => info.display_name,
      "billing" => Atom.to_string(info.billing),
      "context_window" => info.context_window,
      "effort_levels" => info.effort_levels,
      "default_effort" => info.default_effort,
      "legacy" => Map.get(info, :legacy, false)
    }
  end

  defp search(core, values) do
    store = if Helyx.Core.config(core, :sessions_dir), do: Helyx.Core.store(core)
    opts = values |> Map.take(~w(cwd limit)) |> keyword()
    store |> Helyx.Store.search(values["query"], opts) |> searched()
  end

  defp searched({:ok, hits}), do: {:ok, %{"items" => Enum.map(hits, &search_hit/1)}}
  defp searched({:error, :invalid_cwd} = error), do: error
  defp searched({:error, reason}) when reason in [:invalid_query, :invalid_limit], do: :bad_params

  defp searched({:error, reason}) do
    Helyx.Reason.log_term("wire sessions.search failed", reason)
    Outbound.error("failed")
  end

  defp search_hit(hit) do
    %{
      "id" => hit.session_id,
      "cwd" => hit.cwd,
      "model" => hit.model,
      "snippet" => hit.snippet,
      "mtime" => hit.updated_at
    }
  end

  defp model(%{"model" => model}) when is_binary(model), do: [model: model]
  defp model(_values), do: []

  defp utility({:ok, text}, _op, reply), do: {:ok, reply.(text)}
  defp utility({:error, :not_found}, _op, _reply), do: {:error, :session_not_found}
  defp utility({:error, :text_too_large} = error, _op, _reply), do: error

  defp utility({:error, {code, _text}} = error, _op, _reply)
       when code in [:invalid_model_ref, :unknown_provider],
       do: error

  defp utility({:error, reason}, op, _reply) do
    Helyx.Reason.log_term("wire #{op} failed", reason)
    Outbound.error("failed")
  end

  defp saved_page({:ok, items, next}),
    do: {:ok, %{"items" => Enum.map(items, &saved/1), "next" => next}}

  defp saved_page({:error, :invalid_cwd} = error), do: error
  defp saved_page({:error, _limit_or_cursor}), do: :bad_params

  defp saved(summary) do
    %{
      "id" => summary.id,
      "cwd" => summary.cwd,
      "model" => summary.model,
      "mtime" => summary.mtime,
      "prompt" => summary.prompt
    }
  end

  defp stopped({:error, {:not_released, _handles}}), do: :ok
  defp stopped(result), do: result

  defp page({:ok, page}), do: {:ok, Wire.value(page)}
  defp page({:error, :invalid_limit}), do: :bad_params
  defp page(error), do: error

  defp result(:ok), do: {:ok, %{}}
  defp result({:ok, %{} = result}), do: {:ok, result}

  defp result(:bad_params), do: Outbound.error("bad_params")

  defp result({:error, _code, _text} = error), do: error

  defp result({:error, {code, text}}) when code in [:invalid_model_ref, :unknown_provider],
    do: {:error, Atom.to_string(code), text}

  defp result({:error, {code, _id}})
       when code in [:max_output_tokens_unsupported, :tools_limit_unsupported],
       do: Outbound.error("failed")

  defp result({:error, code})
       when code in [:product_context_failed, :persistence_failed, :stopping],
       do: Outbound.error("failed")

  defp result({:error, code}) when code in @core_errors,
    do: {:error, Atom.to_string(code), String.replace(Atom.to_string(code), "_", " ")}

  defp fact(op, key), do: Keyword.get(facts(op), key, false)
  defp facts(op), do: Map.get(@ops, op, [])

  defp send_session_payload(session, op, payload, origin) do
    case Session.send_text(session, op, payload, origin) do
      {:error, :invalid_content} -> :bad_params
      other -> other
    end
  end
end
