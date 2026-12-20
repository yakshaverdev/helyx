defmodule Helyx.Transport.WebSocket.Ops do
  @moduledoc false

  alias Helyx.{Checkpoint, Git, Session, Worktree}
  alias Helyx.Transport.WebSocket.{Bounds, Outbound, Wire}

  @default_tail 200
  @max_effort_bytes Bounds.get("effort_bytes")
  @mobile_ops ~w(mobile.manifest mobile.health)
  @push_ops ~w(push.register push.unregister)
  # The `Cloud` synthesizer takes at most 60,000 ms by default, plus a margin.
  @synthesize_ms 65_000
  # The git runner of `Helyx.Files` takes at most 15,000 ms, plus a margin.
  @files_ms 20_000
  @max_name_bytes 64
  @max_speech_bytes Helyx.Voice.max_speech_bytes()

  @prompt_params %{
    "session" => {:required, :session},
    "text" => {:required, :string},
    "origin" => {:optional, :origin},
    "actor" => {:optional, :actor}
  }

  @start_params %{
    "cwd" => {:required, :string},
    "model" => {:optional, :string},
    "effort" => {:optional, :effort},
    "permission_mode" => {:optional, :permission_mode},
    "interaction_mode" => {:optional, :interaction_mode}
  }

  @coding_ops %{
    "worktrees.list" => [params: %{"cwd" => {:required, :string}}],
    "worktrees.remove" => [
      params: %{"path" => {:required, :string}, "force" => {:optional, :bool}}
    ],
    "git.diff" => [
      params: %{
        "cwd" => {:required, :string},
        "scope" => {:optional, :scope},
        "base" => {:optional, :string}
      },
      slot: true
    ],
    "git.commit" => [
      params: %{
        "cwd" => {:required, :string},
        "message" => {:required, :string},
        "paths" => {:optional, :strings}
      }
    ],
    "git.push" => [params: %{"cwd" => {:required, :string}}],
    "checkpoints.list" => [params: %{"session" => {:required, :string}}],
    "checkpoints.diff" => [
      params: %{
        "session" => {:required, :string},
        "from" => {:required, :string},
        "to" => {:optional, :string}
      },
      slot: true
    ],
    "checkpoints.restore" => [
      params: %{"session" => {:required, :string}, "turn_id" => {:required, :string}}
    ],
    "files.tree" => [
      params: %{
        "cwd" => {:required, :string},
        "prefix" => {:optional, :string},
        "max_entries" => {:optional, :int}
      },
      slot: true,
      deadline: @files_ms
    ],
    "files.read" => [
      params: %{
        "cwd" => {:required, :string},
        "path" => {:required, :string},
        "offset" => {:optional, :int},
        "limit" => {:optional, :int}
      },
      slot: true,
      deadline: @files_ms
    ]
  }

  @coding_op_names Map.keys(@coding_ops)

  @hub_ops ~w(hub.me hub.records.get hub.records.update hub.records.delete
              hub.records.search hub.projects.list hub.projects.create
              hub.projects.update hub.projects.delete hub.tokens.list hub.tokens.revoke
              hub.schedules.list hub.schedules.create hub.schedules.delete
              hub.subscriptions.list hub.subscriptions.create hub.subscriptions.delete
              session.organize)

  @ops Map.new(@hub_ops, &{&1, [run: true]})
       |> Map.merge(@coding_ops)
       |> Map.merge(%{
         "sessions.live" => [params: nil, result: true],
         "providers.list" => [params: %{}],
         "sessions.saved" => [
           params: %{
             "cwd" => {:optional, :string},
             "after" => {:optional, :string},
             "limit" => {:optional, :int}
           },
           slot: true,
           run: true
         ],
         "sessions.search" => [
           params: %{
             "query" => {:required, :string},
             "cwd" => {:optional, :string},
             "limit" => {:optional, :int}
           },
           run: true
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
         "start" => [
           params: @start_params,
           deadline: :infinity,
           result: true,
           release: true
         ],
         "resume" => [params: nil, deadline: :infinity, result: true, release: true],
         "voice.transcribe" => [
           params: %{
             "audio" => {:required, :audio},
             "mime" => {:optional, :mime},
             "language" => {:optional, :string},
             "draft" => {:optional, :string},
             "cleanup_model" => {:optional, :string}
           }
         ],
         "voice.synthesize" => [
           params: %{
             "text" => {:required, :speech},
             "voice" => {:optional, :name},
             "format" => {:optional, :name}
           },
           deadline: @synthesize_ms
         ],
         "mobile.manifest" => [params: %{"platform" => {:required, :string}}],
         "mobile.health" => [
           params: %{"version" => {:required, :string}, "status" => {:required, :string}}
         ],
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
                  invalid_origin queue_full turn_running text_too_large instance_changed
                  unknown_message invalid_answer not_waiting)a

  # Explicit atom table so fresh VMs never crash on `String.to_existing_atom/1` before session modules load.
  @option_atoms %{
    "after" => :after,
    "answer" => :answer,
    "answers" => :answers,
    "ask_id" => :ask_id,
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

  # The base64 of the largest audio of `Helyx.Voice`, checked before the decode.
  @max_audio_base64 div(Helyx.Voice.max_audio_bytes() + 2, 3) * 4

  @modes %{
    permission_mode: Map.new(Helyx.Session.Input.permission_modes(), &{Atom.to_string(&1), &1}),
    interaction_mode: Map.new(Helyx.Session.Input.interaction_modes(), &{Atom.to_string(&1), &1})
  }

  @doc "The coding operations enabled only when `:coding` is true."
  @spec coding_ops() :: [String.t()]
  def coding_ops, do: @coding_op_names

  @spec deadline(String.t()) :: pos_integer() | :infinity
  def deadline(op), do: Keyword.get(facts(op), :deadline, Bounds.deadline(op))

  def slot?(op), do: fact(op, :slot)

  @saved_run_ms 10_000 + 5_000
  @spec deadline(String.t(), boolean()) :: pos_integer() | :infinity
  def deadline("sessions.saved", true), do: @saved_run_ms
  def deadline(op, _authority?), do: deadline(op)

  def result?(op), do: fact(op, :result)
  def release?(op), do: fact(op, :release)
  def run?(op), do: fact(op, :run)

  # Large-result ops acquire the encoder slot before starting the deadline timer.
  def within(conn, out, id, op, ms, body) do
    if slot?(op), do: Outbound.slot(out)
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

  @doc """
  The checked call of `op` for a connection of `env`, `%{core: core, push:
  push, mobile: mobile, coding: coding}`: the push ops go to the `Helyx.Push`
  server of the transport, the mobile ops to `Helyx.MobileBundle`, and every
  other op to `check/3` or `check/4` (with coding ops enabled only when
  `coding: true`).
  """
  def bind(env, op, params) when op in @mobile_ops, do: mobile(env.mobile, op, params)
  def bind(env, op, params) when op in @push_ops, do: push(env.push, op, params)
  def bind(env, op, params), do: bind_core(env, op, params, nil)

  def bind(env, op, params, _load) when op in @mobile_ops, do: mobile(env.mobile, op, params)
  def bind(env, op, params, _load) when op in @push_ops, do: push(env.push, op, params)
  def bind(env, op, params, load), do: bind_core(env, op, params, load)

  defp bind_core(env, op, params, load) do
    coding? = Map.get(env, :coding, false)

    cond do
      not coding? and is_map_key(@coding_ops, op) -> :unknown_op
      is_nil(load) -> check_op(env.core, op, params, coding?)
      true -> check_op(env.core, op, params, load, coding?)
    end
  end

  defp mobile(config, op, params) do
    with {:ok, spec} <- params_spec(op),
         {:ok, values} <- typed(nil, spec, params),
         do: {:ok, fn -> mobile_call(config, op, values) end}
  end

  defp mobile_call(nil, _, _),
    do: {:error, "unavailable", "no mobile bundle server is configured"}

  defp mobile_call(%{server: server}, "mobile.manifest", %{"platform" => platform})
       when platform in ["ios", "android"] do
    case Helyx.MobileBundle.manifest(server, platform: platform) do
      {:ok, manifest} -> {:ok, manifest}
      :none -> {:error, "not_found", "no bundle for this platform"}
    end
  end

  defp mobile_call(%{server: server}, "mobile.health", %{"version" => version, "status" => status})
       when status in ["healthy", "failed"] do
    report = if status == "healthy", do: :healthy, else: {:failed, "repeated launch failure"}

    case Helyx.MobileBundle.report_health(server, version, report) do
      {:ok, _} -> :ok
      {:error, :not_found} -> {:error, "not_found", "unknown bundle"}
    end
  end

  defp mobile_call(_, _, _), do: :bad_params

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

  def check(core, op, params), do: check_op(core, op, params, false)

  def check(core, op, params, load), do: check_op(core, op, params, load, false)

  defp check_op(core, op, params, _coding?) when op in ~w(sessions.live resume compact answer),
    do: check_special(core, op, params)

  defp check_op(core, op, params, coding?) do
    with {:ok, spec} <- params_spec(op, coding?),
         {:ok, values} <- typed(core, spec, params) do
      {:ok, call(core, op, values)}
    end
  end

  defp check_op(core, op, params, _load, _coding?)
       when op in ~w(sessions.live resume compact answer),
       do: check_special(core, op, params)

  defp check_op(core, op, params, load, coding?) do
    with {:ok, spec} <- params_spec(op, coding?),
         {:ok, values} <- typed(core, spec, params) do
      {:ok, call(core, op, values, load)}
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
              |> Helyx.Sessions.resume(Keyword.put(opts, :permission_mode, :supervised))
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
    with :ok <- keys(params, ~w(session ask_id answer), ~w(actor)),
         {:ok, session} <- session(core, params),
         {:ok, ask_id} <- string(params["ask_id"]),
         {:ok, answer} <- object(params["answer"]),
         {:ok, actor} <- cast(core, :actor, params["actor"]) do
      opts = if actor, do: [actor: actor], else: []

      case Session.check_answer(answer) do
        :ok -> {:ok, fn -> Session.answer(session, ask_id, answer, opts) end}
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

  defp call(core, "sessions.saved", values),
    do: fn -> saved_page(Helyx.Sessions.list_saved(core, keyword(values))) end

  defp call(core, "sessions.search", values) do
    fn -> search(core, values, :all) end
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
      providers = Enum.flat_map(Helyx.Core.plugins(core, Helyx.Provider), &providers/1)
      {:ok, %{"providers" => providers}}
    end
  end

  defp call(core, "start", %{"worktree" => worktree} = values) do
    fn ->
      opts = [start_from_origin: worktree.start_from_origin, hold: false]

      case Worktree.create(values["cwd"], worktree.branch, worktree.base, opts) do
        {:ok, made} ->
          values = values |> Map.delete("worktree") |> Map.put("cwd", Worktree.cwd(made))
          core |> Helyx.Sessions.start(keyword(values)) |> started() |> in_worktree(made)

        {:error, text} ->
          {:error, "start_failed", text}
      end
    end
  end

  defp call(core, "start", values),
    do: fn -> core |> Helyx.Sessions.start(keyword(values)) |> started() end

  defp call(_core, "worktrees.list", values) do
    fn ->
      case Worktree.list(values["cwd"], hold: false) do
        {:ok, items} -> {:ok, %{"worktrees" => Enum.map(items, &Wire.value/1)}}
        {:error, text} -> {:error, "failed", text}
      end
    end
  end

  defp call(_core, "worktrees.remove", values) do
    fn ->
      case Worktree.remove(values["path"], force: Map.get(values, "force", false), hold: false) do
        :ok -> :ok
        {:error, :dirty_worktree} -> {:error, "dirty_worktree", "the worktree has changes"}
        {:error, text} -> {:error, "failed", text}
      end
    end
  end

  defp call(_core, "git.diff", values) do
    fn ->
      opts = [scope: Map.get(values, "scope", "uncommitted"), base: values["base"], hold: false]

      case Git.diff(values["cwd"], opts) do
        {:ok, diff} -> {:ok, Wire.value(diff)}
        {:error, text} -> {:error, "failed", text}
      end
    end
  end

  defp call(_core, "git.commit", values) do
    fn ->
      opts = [paths: values["paths"], hold: false]

      case Git.commit(values["cwd"], values["message"], opts) do
        {:ok, sha} -> {:ok, %{"sha" => sha}}
        {:error, text} -> {:error, "failed", text}
      end
    end
  end

  defp call(_core, "git.push", values) do
    fn ->
      case Git.push(values["cwd"], hold: false) do
        {:ok, output} -> {:ok, %{"output" => output}}
        {:error, text} -> {:error, "failed", text}
      end
    end
  end

  defp call(core, "checkpoints.list", values),
    do: fn -> checkpoints_list(core, values["session"]) end

  defp call(core, "checkpoints.diff", values),
    do: fn -> checkpoints_diff(core, values) end

  defp call(core, "checkpoints.restore", values),
    do: fn -> checkpoints_restore(core, values) end

  defp call(core, "voice.transcribe", values) do
    fn ->
      opts = Application.get_env(:helyx_plugins, :voice, [])

      with {:transcriber, true} <- {:transcriber, Keyword.has_key?(opts, :transcriber)},
           {:ok, audio} <- Base.decode64(values["audio"]) do
        audio |> Helyx.Voice.transcribe(voice_opts(core, opts, values)) |> transcribed()
      else
        {:transcriber, false} -> {:error, "unavailable", "no voice transcriber is configured"}
        :error -> :bad_params
      end
    end
  end

  defp call(_core, "voice.synthesize", values),
    do: fn -> synthesize(Application.get_env(:helyx_plugins, :voice, []), values) end

  defp call(_core, "files.tree", values) do
    fn ->
      opts =
        [prefix: values["prefix"], max_entries: values["max_entries"], hold: false]
        |> Enum.reject(fn {_key, value} -> is_nil(value) end)

      with {:ok, cwd} <- folder(values["cwd"]), do: files(Helyx.Files.tree(cwd, opts))
    end
  end

  defp call(_core, "files.read", values) do
    fn ->
      opts =
        [offset: values["offset"], max_bytes: values["limit"]]
        |> Enum.reject(fn {_key, value} -> is_nil(value) end)

      with {:ok, cwd} <- folder(values["cwd"]),
           do: files(Helyx.Files.read(cwd, values["path"], opts))
    end
  end

  defp call(core, op, values) when op in ~w(prompt steer follow_up),
    do: call(core, op, values, &plain_load(core, op, &1))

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

  defp call(_core, op, values, load) when op in ~w(prompt steer follow_up) do
    fn ->
      session = values["session"]

      Helyx.Send.text(
        session,
        fn current ->
          opts = origin(values) ++ actor(values)
          Session.send_text(current, String.to_existing_atom(op), values["text"], opts)
        end,
        fn -> load.(session) end
      )
    end
  end

  defp call(core, op, values, _load), do: call(core, op, values)

  defp checkpoints_list(core, session) do
    with {:ok, cwd} <- session_cwd(core, session) do
      case Checkpoint.list(cwd, session, hold: false) do
        {:ok, items} -> {:ok, %{"checkpoints" => Enum.map(items, &checkpoint/1)}}
        {:error, text} -> {:error, "failed", text}
      end
    end
  end

  defp checkpoints_diff(core, values) do
    session = values["session"]

    with {:ok, from} <- checkpoint_ref(session, values["from"]),
         {:ok, to} <- checkpoint_ref(session, values["to"]),
         {:ok, cwd} <- session_cwd(core, session) do
      case Checkpoint.diff(cwd, from, to, hold: false) do
        {:ok, diff} -> {:ok, Wire.value(diff)}
        {:error, text} -> {:error, "failed", text}
      end
    end
  end

  defp checkpoints_restore(core, %{"session" => session, "turn_id" => turn_id}) do
    with {:ok, cwd} <- session_cwd(core, session) do
      case Checkpoint.restore(cwd, session, turn_id, hold: false) do
        :ok -> {:ok, %{"restored" => true, "turn_id" => turn_id}}
        {:error, text} -> {:error, "failed", text}
      end
    end
  end

  defp params_spec(op, coding? \\ false)

  defp params_spec("start", true),
    do: {:ok, Map.put(@start_params, "worktree", {:optional, :worktree})}

  defp params_spec(op, false) when is_map_key(@coding_ops, op), do: :unknown_op

  defp params_spec(op, _coding?) do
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

  defp cast(_core, :string, value) when is_binary(value), do: {:ok, value}
  defp cast(_core, :int, value) when is_integer(value), do: {:ok, value}
  defp cast(_core, :bool, value) when is_boolean(value), do: {:ok, value}
  defp cast(_core, :object, value) when is_map(value), do: {:ok, value}

  defp cast(_core, :audio, audio) when is_binary(audio) and byte_size(audio) <= @max_audio_base64,
    do: {:ok, audio}

  defp cast(_core, :mime, mime) when is_binary(mime) do
    case Regex.run(~r"^(?:audio|video)/(?:x-)?([a-z0-9]{1,8})\s*(?:;.*)?$", mime) do
      [_, "mpeg"] -> {:ok, "mp3"}
      [_, "wave"] -> {:ok, "wav"}
      [_, format] -> {:ok, format}
      nil -> :bad_params
    end
  end

  defp cast(_core, :speech, text)
       when is_binary(text) and byte_size(text) in 1..@max_speech_bytes,
       do: {:ok, text}

  defp cast(_core, :name, name) when is_binary(name) and byte_size(name) in 1..@max_name_bytes do
    if name =~ ~r/\A[A-Za-z0-9_.-]+\z/, do: {:ok, name}, else: :bad_params
  end

  defp cast(_core, :effort, effort)
       when is_binary(effort) and byte_size(effort) in 1..@max_effort_bytes do
    if effort =~ ~r/\A[a-z0-9_-]+\z/, do: {:ok, effort}, else: :bad_params
  end

  defp cast(_core, :scope, scope) when scope in ~w(uncommitted branch), do: {:ok, scope}

  defp cast(_core, :strings, list) when is_list(list) do
    if Enum.all?(list, &is_binary/1), do: {:ok, list}, else: :bad_params
  end

  defp cast(core, :session, id) when is_binary(id),
    do: {:ok, %Session{id: id, core: core}}

  defp cast(_core, :worktree, %{"branch" => branch} = worktree) when is_binary(branch) do
    base = Map.get(worktree, "base")
    origin = Map.get(worktree, "start_from_origin", false)

    if Enum.all?(Map.keys(worktree), &(&1 in ~w(branch base start_from_origin))) and
         (is_nil(base) or is_binary(base)) and is_boolean(origin),
       do: {:ok, %{branch: branch, base: base, start_from_origin: origin}},
       else: :bad_params
  end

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

  defp cast(_core, :actor, nil), do: {:ok, nil}

  defp cast(_core, :actor, %{"id" => id, "name" => name} = actor) when map_size(actor) == 2 do
    actor = %{id: id, name: name}
    if Helyx.Message.actor?(actor), do: {:ok, actor}, else: :bad_params
  end

  defp cast(_core, :after, nil), do: {:ok, nil}

  defp cast(_core, :after, %{"instance_id" => instance_id, "seq" => seq} = after_)
       when map_size(after_) == 2 and is_binary(instance_id) and is_integer(seq) and seq >= 0,
       do: {:ok, {instance_id, seq}}

  defp cast(_core, _type, _value), do: :bad_params

  defp keyword(values),
    do: Enum.map(values, fn {key, value} -> {Map.fetch!(@option_atoms, key), value} end)

  defp origin(%{"origin" => origin}) when origin != nil, do: [origin: origin]
  defp origin(_values), do: []

  defp actor(%{"actor" => actor}) when actor != nil, do: [actor: actor]
  defp actor(_values), do: []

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

  defp started({:ok, %Session{id: id}, _origin}), do: {:ok, %{"session" => id}}
  defp started({:ok, %Session{id: id}}), do: {:ok, %{"session" => id}}
  defp started({:error, reason}) when reason in @core_errors, do: {:error, reason}
  defp started({:error, {:invalid_model_ref, _}} = error), do: error
  defp started({:error, {:unknown_provider, _}} = error), do: error

  defp started({:error, reason}) do
    Helyx.Reason.log_term("wire start failed", reason)
    {:error, "start_failed", Helyx.Reason.text(reason)}
  end

  defp in_worktree({:ok, result}, made),
    do: {:ok, Map.put(result, "worktree", %{"path" => made.path, "branch" => made.branch})}

  # The worktree stays after a failed start: `worktrees.list` shows it.
  defp in_worktree(error, _made), do: error

  defp live(%Helyx.Sessions.Live{} = live) do
    %{
      "id" => live.id,
      "instance_id" => live.instance_id,
      "cwd" => live.cwd,
      "model" => live.model,
      "status" => Atom.to_string(live.status)
    }
  end

  # A provider of several ids gives the `status/1` of each.
  # A provider with no `status/0` (a test or product plugin) is an API provider that needs no key.
  defp providers(module) do
    cond do
      function_exported?(module, :ids, 0) ->
        for id <- module.ids(), do: provider(id, module.status(id))

      function_exported?(module, :status, 0) ->
        [provider(module.id(), module.status())]

      true ->
        [provider(module.id(), %{kind: :api, available: true, models: []})]
    end
  end

  defp provider(id, status) do
    %{
      "id" => id,
      "kind" => Atom.to_string(status.kind),
      "available" => status.available,
      "models" => status.models,
      "model_info" => status |> Map.get(:model_info, []) |> Enum.map(&model_info/1)
    }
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

  # `mime` names the format: `:filename` for `Cloud`, `:format` for `Local`.
  defp voice_opts(core, opts, values) do
    format = values["mime"]

    wire =
      [
        language: values["language"],
        draft: values["draft"],
        cleanup_model: values["cleanup_model"]
      ] ++
        if format, do: [filename: "audio." <> format, format: format], else: []

    opts = Keyword.merge(opts, Enum.reject(wire, fn {_key, value} -> is_nil(value) end))
    if opts[:cleanup_model], do: Keyword.put(opts, :core, core), else: opts
  end

  @checkpoint_prefix "refs/helyx/checkpoints/"

  # A turn id names a checkpoint of the session; a full ref must be one of it.
  defp checkpoint_ref(_session, nil), do: {:ok, nil}

  defp checkpoint_ref(session, @checkpoint_prefix <> rest = ref) do
    if String.starts_with?(rest, session <> "/"), do: {:ok, ref}, else: :bad_params
  end

  defp checkpoint_ref(session, turn_id),
    do: {:ok, @checkpoint_prefix <> session <> "/" <> turn_id}

  # The folder of a saved session, else of a live one when the Core keeps no store.
  defp session_cwd(core, id) do
    with dir when dir != nil <- Helyx.Core.config(core, :sessions_dir),
         {:ok, %{cwd: cwd}} <- Helyx.Store.find(Helyx.Core.store(core), id) do
      {:ok, cwd}
    else
      _missing ->
        case Enum.find(Helyx.Sessions.list_live(core), &(&1.id == id)) do
          %{cwd: cwd} -> {:ok, cwd}
          nil -> {:error, :session_not_found}
        end
    end
  end

  defp checkpoint(item) do
    %{
      "turn_id" => item.turn_id,
      "ref" => item.ref,
      "sha" => item.sha,
      "created_at" => DateTime.to_unix(item.created_at, :millisecond)
    }
  end

  defp transcribed({:ok, text}), do: {:ok, %{"text" => text}}

  defp transcribed({:error, reason}) when reason in [:empty_audio, :audio_too_large],
    do: :bad_params

  defp transcribed({:error, reason}) do
    Helyx.Reason.log_term("wire voice.transcribe failed", reason)
    Outbound.error("failed")
  end

  # The wire `voice` and `format` take the place of the server options.
  defp synthesize(opts, values) do
    if Keyword.has_key?(opts, :synthesizer) do
      wire = [voice: values["voice"], format: values["format"]]
      opts = Keyword.merge(opts, Enum.reject(wire, fn {_key, value} -> is_nil(value) end))
      values["text"] |> Helyx.Voice.synthesize(opts) |> synthesized()
    else
      {:error, "unavailable", "no voice synthesizer is configured"}
    end
  end

  defp synthesized({:ok, %{audio: audio, mime: mime}}),
    do: {:ok, %{"audio" => Base.encode64(audio), "mime_type" => mime}}

  defp synthesized({:error, reason}) do
    Helyx.Reason.log_term("wire voice.synthesize failed", reason)
    Outbound.error("failed")
  end

  # An absolute folder that exists; `Helyx.Files` keeps every path under it.
  defp folder(cwd) do
    if Path.type(cwd) == :absolute and File.dir?(cwd),
      do: {:ok, cwd},
      else: {:error, :invalid_cwd}
  end

  defp files({:ok, result}), do: {:ok, Wire.value(result)}

  defp files({:error, :outside_root}),
    do: {:error, "bad_params", "the path leaves the folder"}

  defp files({:error, :not_directory}),
    do: {:error, "bad_params", "the prefix is not a folder"}

  defp files({:error, reason}) when reason in [:enoent, :not_regular, :enotdir],
    do: {:error, :not_found}

  defp files({:error, text}) when is_binary(text), do: {:error, "failed", text}
  defp files({:error, reason}), do: {:error, "failed", Helyx.Reason.text(reason)}

  @doc false
  def scoped_search(core, params, scope) do
    with {:ok, spec} <- params_spec("sessions.search"),
         {:ok, values} <- typed(core, spec, params) do
      run(fn -> search(core, values, scope) end)
    else
      :bad_params -> Outbound.error("bad_params")
    end
  end

  defp search(core, values, scope) do
    store = if Helyx.Core.config(core, :sessions_dir), do: Helyx.Core.store(core)
    opts = values |> Map.take(~w(cwd limit)) |> keyword() |> Keyword.put(:scope, scope)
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

  defp result({:error, {:max_output_tokens_unsupported, _id}}), do: Outbound.error("failed")

  defp result({:error, code}) when code in @core_errors,
    do: {:error, Atom.to_string(code), String.replace(Atom.to_string(code), "_", " ")}

  defp fact(op, key), do: Keyword.get(facts(op), key, false)
  defp facts(op), do: Map.get(@ops, op, [])
end
